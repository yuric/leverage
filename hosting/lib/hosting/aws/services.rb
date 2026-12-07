require "aws-sdk-cloudwatch"
require "aws-sdk-cloudwatchlogs"
require "aws-sdk-kms"
require "aws-sdk-rdsdataservice"
require "aws-sdk-s3"
require "aws-sdk-secretsmanager"
require "timeout"

module Hosting
  module AwsAdapters
    # The RDS Data API with the administrator secret (ADR 0030, Database).
    class DataApi
      # A paused cluster answers DatabaseResumingException, having cancelled
      # the statement, while it resumes: about 15 seconds, and 30 or more
      # after a day asleep, by AWS's account (ADR 0030, Waking and warm
      # invokes), and 14 to 15 seconds in the spike (checklist item 1); the
      # SDK does not retry it. Each statement waits up to four times 15,
      # for every caller (the deploy worker, a removal or teardown, the
      # hourly figures) except the minute's guard, which waits for none.
      # Every statement they run is safe to repeat.
      #
      # The wait is measured on a monotonic clock from the statement's first
      # request, and counts each request's own time as well as the pauses.
      # After each pause the clock is read again: another request is made
      # only with time left, and it is given only that time (a client whose
      # read timeout is what is left, in whole seconds, and which does not
      # retry), so a request that starts late cannot answer after the wait
      # has ended. A request cut off that way raises the cluster's last
      # DatabaseResumingException. The first request has the default
      # client's own timeouts: the wait is for a resume, not a limit on a
      # statement of an awake cluster.
      RESUME_WAIT = 60
      RESUME_PAUSE = 5
      # Of what is left of the wait, a repeated request may spend this
      # long connecting; the rest is its read timeout.
      CONNECT_SECONDS = 1
      RESUMING = ::Aws::RDSDataService::Errors::DatabaseResumingException
      CLOCK_ID = Process::CLOCK_MONOTONIC

      attr_reader :resume_wait, :client_for_timeout

      # client_for_timeout: a Proc returning a client with the given
      # connect and read timeouts in seconds, for the requests after a
      # pause.
      def initialize(client:, cluster_arn:, secret_arn:, resume_wait: RESUME_WAIT, client_for_timeout: nil,
                     clock: -> { Process.clock_gettime(CLOCK_ID) }, sleeper: ->(seconds) { sleep(seconds) })
        @client = client
        @client_for_timeout = client_for_timeout || ->(_connect, _read) { client }
        @cluster_arn = cluster_arn
        @secret_arn = secret_arn
        @resume_wait = resume_wait
        @clock = clock
        @sleeper = sleeper
      end

      # A statement of a resuming cluster is repeated for at most
      # resume_wait seconds from its first request. A repeated request
      # starts only with two whole seconds left, has one of them to connect
      # and the rest to read, so the two together fit what is left, and is
      # never retried by the SDK. A read timeout bounds each read, not the
      # whole answer, so the clock is read once more when the answer is
      # there: one that came after the wait is not taken, and the statement
      # fails as still resuming.
      #
      # timeout: for a caller with a deadline (the minute guard's drops),
      # the whole seconds the statement may take at most: its first
      # request is given one of them to connect and the rest to read, and
      # the wait for a resume ends no later. At least two. A read timeout
      # bounds each read, not the answer, so the whole request is also
      # bounded by that deadline on the monotonic clock: cut off when it
      # passes, and an answer that comes after it is not taken
      # (Timeout::Error either way).
      def execute(sql, timeout: nil)
        started = @clock.call
        ends = timeout && started + timeout
        deadline = started + (timeout ? [@resume_wait, timeout].min : @resume_wait)
        client = timeout ? bounded_client(timeout.floor) : @client
        resuming = nil
        begin
          response = within(ends) do
            client.execute_statement(resource_arn: @cluster_arn, secret_arn: @secret_arn, database: "postgres", sql: sql)
          end
          raise resuming if resuming && @clock.call > deadline
        rescue RESUMING => e
          resuming = e
          client = next_client(resuming, deadline)
          retry
        rescue Seahorse::Client::NetworkingError => e
          # A connect error or a cut-off read of a repeated request while
          # the cluster resumes: go round again if time is left, else the
          # wait ends as "still resuming". The first request's is the
          # caller's as it is.
          raise e unless resuming
          client = next_client(resuming, deadline)
          retry
        end
        Array(response.records).map do |record|
          record.map { |field| field.to_h.values.first }
        end
      end

      private

      # Pauses, then the client for the next request, given what is left of
      # the wait; raises the resuming answer when there is no time for one.
      def next_client(resuming, deadline)
        raise resuming if @clock.call + RESUME_PAUSE >= deadline
        @sleeper.call(RESUME_PAUSE)
        left = (deadline - @clock.call).floor
        raise resuming if left <= CONNECT_SECONDS
        @client_for_timeout.call(CONNECT_SECONDS, left - CONNECT_SECONDS)
      end

      # The request, given until ends at most (nil: no bound of its own).
      def within(ends)
        return yield unless ends
        left = ends - @clock.call
        raise Timeout::Error, "the statement's time is up" unless left.positive?
        answer = Timeout.timeout(left) { yield }
        raise Timeout::Error, "the statement answered after its time" if @clock.call > ends
        answer
      end

      def bounded_client(seconds)
        raise ArgumentError, "a statement needs a second to connect and one to read" if seconds <= CONNECT_SECONDS
        @client_for_timeout.call(CONNECT_SECONDS, seconds - CONNECT_SECONDS)
      end
    end

    # KMS: the receipt key, whose private half never leaves KMS.
    class Signer
      def initialize(client:)
        @client = client
      end

      def sign(key_arn, bytes)
        @client.sign(key_id: key_arn, message: bytes, message_type: "RAW", signing_algorithm: "ECDSA_SHA_256").signature
      end

      def public_key(key_arn)
        @client.get_public_key(key_id: key_arn).public_key
      end
    end

    # S3: the static sites' files.
    class Sites
      def initialize(client:, bucket:)
        @client = client
        @bucket = bucket
      end

      def put(key, bytes, content_type)
        @client.put_object(bucket: @bucket, key: key, body: bytes, content_type: content_type)
      end

      def size(key)
        @client.head_object(bucket: @bucket, key: key).content_length
      # Without ListBucket, S3 answers 403 for a key that is not there.
      rescue ::Aws::S3::Errors::NotFound, ::Aws::S3::Errors::NoSuchKey, ::Aws::S3::Errors::Forbidden
        nil
      end

      def get(key)
        object = @client.get_object(bucket: @bucket, key: key)
        { body: object.body.read.b, content_type: object.content_type, size: object.content_length }
      rescue ::Aws::S3::Errors::NoSuchKey
        nil
      end

      def delete_prefix(prefix)
        @client.list_objects_v2(bucket: @bucket, prefix: prefix).each_page do |page|
          keys = page.contents.map { |object| { key: object.key } }
          @client.delete_objects(bucket: @bucket, delete: { objects: keys, quiet: true }) unless keys.empty?
        end
      end
    end

    # CloudWatch Logs Insights over the router's lines (HA-20).
    class Logs
      POLL_SECONDS = 1
      MAX_POLLS = 120

      def initialize(client:, log_group:, sleeper: ->(seconds) { sleep(seconds) })
        @client = client
        @log_group = log_group
        @sleeper = sleeper
      end

      def query(from, to, query)
        id = @client.start_query(log_group_name: @log_group, start_time: from.to_i, end_time: to.to_i,
                                 query_string: query, limit: 10_000).query_id
        MAX_POLLS.times do
          result = @client.get_query_results(query_id: id)
          if result.status == "Complete"
            return result.results.map { |row| row.to_h { |field| [field.field, field.value] } }
          end
          raise "Logs Insights query #{result.status}" if %w[Failed Cancelled Timeout].include?(result.status)
          @sleeper.call(POLL_SECONDS)
        end
        raise "Logs Insights query did not finish"
      end
    end

    # CloudWatch: whether the shared cluster is awake, asleep, or not known,
    # and whether an app may be using it (Jobs#guard_path).
    class Metrics
      FRESH_SECONDS = 180
      ROUTER = "leverage-hosting-router".freeze
      def initialize(client:, cluster_id:, clock: -> { Time.now })
        @client = client
        @cluster_id = cluster_id
        @clock = clock
      end

      # :awake or :asleep from a datapoint under 3 minutes old; :unknown when
      # there is none or the newest is older, which callers treat as "leave
      # the cluster alone".
      def database_state
        now = @clock.call
        result = @client.get_metric_statistics(
          namespace: "AWS/RDS", metric_name: "ServerlessDatabaseCapacity",
          dimensions: [{ name: "DBClusterIdentifier", value: @cluster_id }],
          start_time: now - 300, end_time: now, period: 60, statistics: ["Maximum"]
        )
        latest = result.datapoints.max_by(&:timestamp)
        return :unknown unless latest&.maximum && now - latest.timestamp <= FRESH_SECONDS
        latest.maximum.positive? ? :awake : :asleep
      end

      # Whether the router was invoked in the last `seconds`: every visit
      # to an app goes through it, though the hosting service's own events
      # do not (Store#app_activity_at). Lambda writes no datapoint for a
      # minute without invocations.
      def router_requests_within?(seconds)
        now = @clock.call
        result = @client.get_metric_statistics(
          namespace: "AWS/Lambda", metric_name: "Invocations",
          dimensions: [{ name: "FunctionName", value: ROUTER }],
          start_time: now - seconds, end_time: now, period: 60, statistics: ["Sum"]
        )
        result.datapoints.any? { |point| point.sum.to_f.positive? }
      end

      # Whether the cluster held at least one connection in every minute
      # since `since` that has a datapoint, and there was one: a missing
      # datapoint counts as no connection.
      def connections_held_since?(since)
        now = @clock.call
        result = @client.get_metric_statistics(
          namespace: "AWS/RDS", metric_name: "DatabaseConnections",
          dimensions: [{ name: "DBClusterIdentifier", value: @cluster_id }],
          start_time: since, end_time: now, period: 60, statistics: ["Minimum"]
        )
        points = result.datapoints
        points.any? && points.all? { |point| point.minimum.to_f >= 1 }
      end
    end

    # The router's secret, read at the version the service stack pins and
    # never at whatever version is current, so a key written to the secret
    # changes nothing until the stack names its version
    # (infra/hosted-apps/README.md, Router key).
    # A key is the 64 letters and digits the data stack generates and
    # change-router-key.sh writes; anything else is refused.
    class RouterSecret
      FORM = /\A[0-9A-Za-z]{64}\z/

      def self.read(client:, secret_arn:, version_id:)
        raise ArgumentError, "the router's key version is not set" if version_id.to_s.empty?
        key = JSON.parse(client.get_secret_value(secret_id: secret_arn, version_id: version_id).secret_string).fetch("key")
        raise ArgumentError, "the router's key at #{version_id} is not a key" unless key.is_a?(String) && key.match?(FORM)
        key
      end
    end
  end
end
