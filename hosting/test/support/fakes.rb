require "set"

# In-memory fakes of the adapters, so the domain tests run with no AWS.
# Each fake writes what it is asked to do to a shared journal, which the
# tests read to check order (teardown) and placement (HA-25).
module Fakes
  def self.copy(value)
    Marshal.load(Marshal.dump(value))
  end

  # The key-value store with the condition language of Hosting::Store.
  class KV
    INDEXES = { [:names, "by-account"] => "account_id", [:records, "by-account"] => "gsi1pk" }.freeze

    def initialize
      @tables = Hash.new { |hash, key| hash[key] = {} }
    end

    def get(table, key)
      Fakes.copy(@tables[table][key_of(table, key)])
    end

    def put(table, item, condition: nil)
      check!(@tables[table][key_of(table, item)], condition)
      @tables[table][key_of(table, item)] = Fakes.copy(item)
      nil
    end

    # All or nothing, as the adapter's write_all: every condition is
    # checked before anything is written. The fake answers at once, within
    # any timeout.
    def write_all(writes, timeout: nil)
      raise ArgumentError, "timeout" if timeout && !timeout.positive?
      failed = writes.each_index.reject do |i|
        write = writes[i]
        table = write[:put] || write[:update] || write[:check]
        key = write[:key] || write[:item]
        check!(@tables[table][key_of(table, key)], write[:condition])
        true
      rescue Hosting::ConditionFailed
        false
      end
      raise Hosting::ConditionFailed.new(failed: failed) unless failed.empty?
      writes.each do |write|
        if write[:put]
          @tables[write[:put]][key_of(write[:put], write[:item])] = Fakes.copy(write[:item])
        elsif write[:update]
          update(write[:update], write[:key], set: write.fetch(:set, {}), add: write.fetch(:add, {}), remove: write.fetch(:remove, []))
        end
      end
      nil
    end

    def update(table, key, set: {}, add: {}, remove: [], condition: nil, returning: :new, timeout: nil)
      current = @tables[table][key_of(table, key)]
      check!(current, condition)
      item = Fakes.copy(current || key)
      item.merge!(Fakes.copy(set))
      add.each { |attr, n| item[attr] = item[attr].to_i + n }
      remove.each { |attr| item.delete(attr) }
      @tables[table][key_of(table, key)] = item
      Fakes.copy(returning == :old ? current : item)
    end

    def update_checked(table, key, set: {}, condition: nil, checks: [])
      checks.each { |check_table, check_key, check_condition| check!(@tables[check_table][key_of(check_table, check_key)], check_condition) }
      update(table, key, set: set, condition: condition)
      nil
    end

    def delete(table, key, condition: nil)
      check!(@tables[table][key_of(table, key)], condition)
      @tables[table].delete(key_of(table, key))
    end

    def query(table, index:, key:, consistent: false)
      raise ArgumentError, "an index has no consistent read" if consistent && index
      attr, value = key.first
      attr = INDEXES.fetch([table, index]) if index
      read(table, consistent).values.select { |item| item[attr] == value }.map { |item| Fakes.copy(item) }
    end

    def scan(table, consistent: false)
      read(table, consistent).values.map { |item| Fakes.copy(item) }
    end

    # From now on, an eventually consistent query or scan of the table
    # answers the table as it is now, as a read that lags the writes
    # after it would, until settle!. A consistent read, and every get,
    # always answers the table as it is.
    def lag!(table)
      lagging[table] = Fakes.copy(@tables[table])
    end

    def settle!
      lagging.clear
    end

    # Several items as of one moment, as the adapter's TransactGetItems.
    def get_all(reads)
      reads.map { |table, key| Fakes.copy(@tables[table][key_of(table, key)]) }
    end

    # The items of the index's key whose attributes equal the given ones;
    # the fake always finishes in time.
    def count(table, index:, key:, equals:, timeout:)
      raise ArgumentError, "timeout" unless timeout.positive?

      query(table, index: index, key: key).count { |item| equals.all? { |attr, value| item[attr] == value } }
    end

    private

    def lagging
      @lagging ||= {}
    end

    def read(table, consistent)
      !consistent && lagging.key?(table) ? lagging[table] : @tables[table]
    end

    def key_of(table, item)
      Hosting::Store::KEYS.fetch(table).map { |attr| item.fetch(attr) }
    end

    def check!(item, condition)
      return unless condition
      ok = condition.all? do |kind, arg|
        case kind
        when :absent then item.nil?
        when :exists then !item.nil?
        # As DynamoDB: nil asks for the attribute to be absent
        # (attribute_not_exists), and an attribute written as null exists.
        when :equals then arg.all? { |attr, value| value.nil? ? !(item || {}).key?(attr) : (item || {})[attr] == value }
        # A null compares as nothing: only an absent attribute or a smaller
        # number passes.
        when :below then arg.all? { |attr, n| item.nil? || !item.key?(attr) || (!item[attr].nil? && item[attr] < n) }
        when :not_in then arg.all? { |attr, values| item.nil? || !values.include?(item[attr]) }
        # Below n, or at n with every value given.
        when :older
          arg.all? do |attr, (n, values)|
            item.nil? || !item.key?(attr) || (!item[attr].nil? && item[attr] < n) ||
              (item[attr] == n && values.all? { |other, value| item[other] == value })
          end
        else raise ArgumentError, kind.to_s
        end
      end
      raise Hosting::ConditionFailed unless ok
    end
  end

  class Accounts
    attr_accessor :sessions, :limits, :codes, :down
    attr_reader :checks

    def initialize
      @sessions = {}
      @limits = Hash.new(1)
      @codes = {}
      @down = false
      @checks = []
    end

    # A signed token names its session by its sub (World.mint); the check
    # records that name.
    def check_session(token)
      name = JSON.parse(Base64.urlsafe_decode64(token.split(".")[1]))["sub"]
      @checks << name
      raise Hosting::Error.new(502, "account_service_unavailable") if down
      Fakes.copy(sessions[name])
    end

    def live_apps_limit(account_id)
      raise Hosting::Error.new(502, "account_service_unavailable") if down
      limits[account_id]
    end

    def redeem_gate_code(code, host)
      redeemed = codes.delete(code)
      redeemed && redeemed["host"] == host ? redeemed : nil
    end
  end

  class Registry
    attr_reader :images, :repositories

    def initialize(journal)
      @journal = journal
      @images = Hash.new { |hash, key| hash[key] = {} }
      @repositories = {}
    end

    def repository_uri(app_id)
      "123456789012.dkr.ecr.us-east-1.amazonaws.com/apps/#{app_id}"
    end

    def ensure_repository(app_id)
      @journal << [:ensure_repository, app_id]
      @repositories[app_id] = true
    end

    def push_credentials(app_id, seconds)
      @journal << [:push_credentials, app_id, seconds]
      { registry: "123456789012.dkr.ecr.us-east-1.amazonaws.com", repository: repository_uri(app_id),
        username: "AWS", password: "made-up-registry-token", expires_at: nil }
    end

    # What a push with the grant's credentials leaves in the repository.
    def push(app_id, digest, size_bytes: 150_000_000, files: {})
      @images[app_id][digest] = { size_bytes: size_bytes, files: files }
    end

    def image(app_id, digest)
      image = @images[app_id][digest]
      image && { size_bytes: image[:size_bytes] }
    end

    # The app's repository as the adapter answers it: PAGE images to a
    # page, more asked before each page after the first; nil when the app
    # has no repository.
    # read_failures: raised by each read of that app's repository.
    # reads: the apps whose repositories were read, in order.
    PAGE = 1000
    attr_accessor :read_failures

    def reads
      @reads ||= []
    end

    def repository_images(app_id, more: -> { true })
      reads << app_id
      failure = (@read_failures ||= {})[app_id]
      raise failure if failure
      return nil unless @repositories.key?(app_id)
      all = @images[app_id].map { |digest, image| { digest: digest, size_bytes: image[:size_bytes] } }
      images = []
      all.each_slice(PAGE).with_index do |page, index|
        return { images: images, complete: false } unless index.zero? || more.call
        images.concat(page)
      end
      { images: images, complete: true }
    end

    # delete_refusals: the failure code the registry answers for a digest
    # it will not delete.
    attr_accessor :delete_refusals

    def delete_image(app_id, digest)
      @journal << [:delete_image, app_id, digest]
      refusal = (@delete_refusals ||= {})[digest]
      return refusal if refusal
      @images[app_id].delete(digest)
      nil
    end

    def delete_repository(app_id)
      @journal << [:delete_repository, app_id]
      @images.delete(app_id)
      @repositories.delete(app_id)
    end

    # The pushed files as one layer's events, as the adapter yields them
    # (:layer, then :file, path, bytes for each); the real adapter's caps
    # are LayerReader's, tested on their own.
    def site_files(app_id, digest, max_file_bytes:)
      raise Hosting::DeployFailure.new("image_not_found") unless @images[app_id].key?(digest)
      yield :layer
      @images[app_id].fetch(digest).fetch(:files).each { |path, bytes| yield :file, path, bytes }
    end
  end

  # Lambda's app functions as the adapter sees them. A function's
  # unpublished code and configuration ($LATEST, :config) carry a revision
  # that every change moves on, and a version is a copy of $LATEST when it
  # is published.
  class Functions
    attr_reader :functions, :async, :handlers
    # during_publish: called once with the function's name, after a
    # publication changed $LATEST and before its version is made, as
    # another deploy's update landing in between (update_code).
    # unbound: a publication copies whatever $LATEST is by then, as
    # PublishVersion does when it is not bound to a revision.
    attr_accessor :during_publish, :unbound
    # connect: called with a version's DATABASE_URL, says whether it opens.
    attr_accessor :connect

    def initialize(journal, clock)
      @journal = journal
      @clock = clock
      @functions = {}
      @async = []
      # name => callable(payload, qualifier, timeout) returning the payload
      # string, or raising Hosting::InvokeTimeout.
      @handlers = {}
      @during_publish = nil
      @unbound = false
    end

    def environment(name, qualifier: nil)
      return @functions.dig(name, :config, :environment) unless qualifier
      @functions.dig(name, :versions, qualifier, :environment)
    end

    # As GetFunctionConfiguration's RevisionId (Hosting::Generation).
    def revision(name)
      @functions.fetch(name).fetch(:revision)
    end

    # As the adapter: changes $LATEST to the configuration given, then
    # publishes a version only while $LATEST is still that revision, and
    # raises Hosting::PublishConflict, with no version made, when another
    # change came in between.
    def publish(config)
      @journal << [:publish, config]
      name = config[:function_name]
      function = (@functions[name] ||= { versions: {}, next: 1, revision: 0 })
      function[:config] = Fakes.copy(config)
      function[:revision] += 1
      bound = function[:revision]
      if (hook = during_publish)
        self.during_publish = nil
        hook.call(name)
      end
      raise Hosting::PublishConflict, "the function changed before its version was published" if !unbound && function[:revision] != bound
      version = function[:next].to_s
      function[:next] += 1
      function[:versions][version] = Fakes.copy(function[:config])
      version
    end

    # Another deploy's code update of $LATEST.
    def update_code(name, image_uri)
      @journal << [:update_code, name, image_uri]
      function = @functions.fetch(name)
      function[:config] = Fakes.copy(function[:config]).merge(image_uri: image_uri)
      function[:revision] += 1
    end

    # The image digest a published version runs, as Lambda resolved it.
    # A function or version that is not there raises, as GetFunction's
    # ResourceNotFoundException does through the adapter.
    def image_digest(name, version)
      config = @functions.dig(name, :versions, version)
      raise Hosting::VersionNotFound, "#{name}:#{version}" unless config
      config[:image_uri]&.split("@sha256:", 2)&.last
    end

    def reserve_concurrency(name, count)
      @journal << [:reserve_concurrency, name, count]
      @functions.fetch(name)[:concurrency] = count
    end

    # A version deleted from a function that is there raises, as Invoke's
    # ResourceNotFoundException does through the adapter.
    def invoke(name, qualifier, payload, timeout:)
      @journal << [:invoke, name, qualifier, timeout]
      if qualifier && @functions.key?(name) && !@functions[name][:versions].key?(qualifier)
        raise Hosting::VersionNotFound, "#{name}:#{qualifier}"
      end
      handler = @handlers.fetch(name) { ->(event, version, _timeout) { healthy_app(event, version, name) } }
      { payload: handler.call(payload, qualifier, timeout), function_error: nil }
    rescue FunctionError => e
      { payload: e.message, function_error: "Unhandled" }
    end

    # A web app on the generated events front: a pass-through event gets
    # the front's body alone, as the Lambda Web Adapter hands it over, and
    # an HTTP event a 200. A version that holds a DATABASE_URL opens a
    # connection with it first (connect, the world's database), and fails
    # its migration or answers 500 when that is refused.
    def healthy_app(payload, qualifier, name)
      url = qualifier && @functions.dig(name, :versions, qualifier, :environment, "DATABASE_URL")
      connected = url.nil? || connect.nil? || connect.call(url)
      if payload == Hosting::AppEvents::MIGRATE
        return JSON.generate(connected ? Hosting::AppEvents::MIGRATED : { "leverage" => "migrate", "status" => 500 })
      end
      JSON.generate({ "statusCode" => connected ? 200 : 500, "headers" => {}, "body" => connected ? "ok" : "no database" })
    end

    def invoke_async(name, payload, qualifier: nil)
      @journal << [:invoke_async, name, qualifier]
      @async << [name, payload, qualifier]
    end

    def versions_described(name, description)
      (@functions.dig(name, :versions) || {}).select { |_, config| config[:description] == description }.keys
    end

    def delete_version(name, version)
      @journal << [:delete_version, name, version]
      @functions.dig(name, :versions)&.delete(version)
    end

    def function_exists?(name)
      @functions.key?(name)
    end

    def delete_function(name)
      @journal << [:delete_function, name]
      @functions.delete(name)
    end
  end

  class FunctionError < StandardError; end

  # Answers the hosting service's statements as PostgreSQL would, for the
  # few the hosting service reads, and says whether a session could
  # connect (connects?), so a test can try a credential as a fresh
  # connection would.
  class Database
    FENCED = /\ADO \$fence\$ BEGIN INSERT INTO leverage_database_fences AS f VALUES \('(\w+)', (\d+)\) .*? END IF; (.*); END \$fence\$\z/m
    # The administrator: owns a database made with no OWNER.
    ADMIN = "leverage_admin".freeze

    # statements: what ran, a fenced statement as its inner statements;
    # sent: every statement as sent. fences: each login's fence. roles:
    # login => { inherit:, set: (the administrator's membership),
    # verifier:, limit: }. databases: name => owner.
    # open_sessions: login => how many sessions it holds (session!).
    # rows: database name => what a test's app wrote in it; they follow a
    # rename and go with the database.
    attr_reader :statements, :sent, :roles, :databases, :sizes, :fences, :open_sessions, :rows
    attr_accessor :fail_on

    # The tables made in the administrator's database.
    def tables
      @tables ||= Set.new
    end

    # [statement, seconds] of each statement sent with a timeout.
    def timeouts
      @timeouts ||= []
    end

    def initialize(journal)
      @journal = journal
      @statements = []
      @sent = []
      @roles = {}
      @databases = {}
      @sizes = {}
      @fences = {}
      @open_sessions = Hash.new(0)
      @rows = Hash.new { |rows, name| rows[name] = [] }
      @fail_on = nil
      # Databases that allow no connection (ALLOW_CONNECTIONS false).
      @sealed = Set.new
    end

    # Whether a session may connect to the database: it is there and not
    # sealed.
    def connectable?(name)
      @databases.key?(name) && !@sealed.include?(name)
    end

    # Whether a new session of the login with this password opens the
    # database now: the database allows connections, the login is there,
    # may hold a connection and has this password.
    def connects?(login, password, name = login)
      role = @roles[login]
      return false unless connectable?(name) && role && role[:limit] != 0 && role[:verifier]
      salt, stored = role[:verifier].match(%r{\ASCRAM-SHA-256\$4096:([A-Za-z0-9+/=]+)\$([A-Za-z0-9+/=]+):}).captures
      Hosting::Scram.keys(password, salt.unpack1("m0"))[:stored_key] == stored.unpack1("m0")
    end

    # A session of the login that stays connected, as an app's pooled
    # connection does, until the cluster ends it (pg_terminate_backend) or
    # its database is dropped. Refused as a new connection would be.
    def session!(login)
      raise "connection refused" unless connectable?(login) && @roles.dig(login, :limit).to_i != 0
      @open_sessions[login] += 1
    end

    # The same from a DATABASE_URL, as an app's version holds it.
    def opens?(url)
      uri = URI.parse(url)
      connects?(uri.user, uri.password, uri.path.delete_prefix("/"))
    end

    # The inner statement of a fenced one, or the statement.
    def self.inner(sql)
      sql[FENCED, 3] || sql
    end

    # Refuses what Aurora PostgreSQL 17 refuses its administrator, a member
    # of rds_superuser that is not a superuser (spike item 4): a database
    # owned by a login it may not SET ROLE to, dropping or renaming a
    # database whose owner's rights it does not inherit, and NOSUPERUSER or
    # NOREPLICATION in ALTER ROLE. A fenced statement (AppDatabase.fenced)
    # runs only while the login's fence is at most its token, which it
    # then raises to; its statements run all or none, as one transaction.
    # A statement given a timeout is recorded with it (timeouts).
    def execute(sql, timeout: nil)
      timeouts << [sql, timeout] if timeout
      @sent << sql
      fenced = FENCED.match(sql)
      return statement(sql) unless fenced
      login, token, inner = fenced.captures
      token = Integer(token)
      raise "ERROR: leverage_fenced" if @fences[login] && @fences[login] > token
      kept = Marshal.load(Marshal.dump([@roles, @databases, @sealed]))
      begin
        result = inner == "NULL" ? [] : inner.split("; ").map { |one| statement(one) }.last
      rescue StandardError
        @roles, @databases, @sealed = kept
        raise
      end
      @fences[login] = token
      result
    end

    private

    def owned!(name)
      raise "database \"#{name}\" does not exist" unless @databases.key?(name)
      owner = @databases[name]
      raise "must be owner of database #{name}" unless owner == ADMIN || @roles.dig(owner, :inherit)
    end

    def role!(login)
      @roles.fetch(login) { raise "role \"#{login}\" does not exist" }
    end

    def statement(sql)
      @journal << [:sql, sql]
      @statements << sql
      raise "made-up database failure" if fail_on && sql.include?(fail_on)
      case sql
      when /\ASELECT 1 FROM pg_roles WHERE rolname = '(\w+)'\z/ then @roles.key?(Regexp.last_match(1)) ? [[1]] : []
      when /\ASELECT 1 FROM pg_database WHERE datname = '(\w+)'\z/ then @databases.key?(Regexp.last_match(1)) ? [[1]] : []
      when /\ASELECT 1 FROM pg_tables WHERE tablename = '(\w+)'\z/ then tables.include?(Regexp.last_match(1)) ? [[1]] : []
      when /\ACREATE TABLE IF NOT EXISTS (\w+) / then tables << Regexp.last_match(1) && []
      when /\ASELECT rolconnlimit FROM pg_roles WHERE rolname = '(\w+)'\z/
        role = @roles[Regexp.last_match(1)]
        role ? [[role.fetch(:limit, -1)]] : []
      when /\ASELECT rolname, rolconnlimit FROM pg_roles /
        @roles.select { |login, _| login.start_with?("app_") }.map { |login, role| [login, role.fetch(:limit, -1)] }
      when /pg_terminate_backend\(pid\) FROM pg_stat_activity WHERE (?:usename|datname) = '(\w+)'\z/
        @open_sessions.delete(Regexp.last_match(1))
        []
      when /\ASELECT count\(\*\) FROM pg_stat_activity WHERE usename = '(\w+)'\z/ then [[@open_sessions.fetch(Regexp.last_match(1), 0)]]
      when /\ASELECT usename, count\(\*\) FROM pg_stat_activity /
        @open_sessions.select { |login, count| login.start_with?("app_") && count.positive? }.to_a
      when /\ACREATE ROLE (\w+) WITH .* CONNECTION LIMIT (\d+) PASSWORD '([^']+)'\z/
        login, limit, verifier = Regexp.last_match.captures
        raise "role \"#{login}\" already exists" if @roles.key?(login)
        @roles[login] = { limit: Integer(limit), verifier: verifier }
        []
      when /\AALTER ROLE \w+ WITH .*\b(NOSUPERUSER|NOREPLICATION)\b/ then raise "permission denied to alter role"
      when /\AALTER ROLE (\w+) WITH .* PASSWORD '([^']+)'\z/
        role!(Regexp.last_match(1))[:verifier] = Regexp.last_match(2)
        []
      when /\AALTER ROLE (\w+) CONNECTION LIMIT (\d+)\z/
        role!(Regexp.last_match(1))[:limit] = Integer(Regexp.last_match(2))
        []
      when /\AALTER ROLE (\w+) /
        role!(Regexp.last_match(1))
        []
      when /\AGRANT (\w+) TO CURRENT_USER WITH INHERIT (TRUE|FALSE), SET (TRUE|FALSE)\z/
        login, inherit, set = Regexp.last_match.captures
        role!(login).merge!(inherit: inherit == "TRUE", set: set == "TRUE")
        []
      when /\ACREATE DATABASE (\w+)(?: OWNER (\w+))?( ALLOW_CONNECTIONS false)?\z/
        name, owner, sealed = Regexp.last_match.captures
        raise "must be able to SET ROLE \"#{owner}\"" if owner && !role!(owner)[:set]
        raise "database \"#{name}\" already exists" if @databases.key?(name)
        @databases[name] = owner || ADMIN
        @sealed << name if sealed
        []
      when /\AALTER DATABASE (\w+) ALLOW_CONNECTIONS (true|false)\z/
        name, allow = Regexp.last_match.captures
        owned!(name)
        allow == "true" ? @sealed.delete(name) : @sealed << name
        []
      when /\ASELECT datname FROM pg_database WHERE starts_with\(datname, '(\w+)'\)\z/
        prefix = Regexp.last_match(1)
        @databases.keys.select { |name| name.start_with?(prefix) }.map { |name| [name] }
      when /\ASELECT datname FROM pg_database WHERE datname LIKE 'making\\_app\\_%' OR datname LIKE 'dropping\\_app\\_%'\z/
        @databases.keys.select { |name| name.start_with?("making_app_", "dropping_app_") }.map { |name| [name] }
      when /\AALTER DATABASE (\w+) RENAME TO (\w+)\z/
        name, to = Regexp.last_match.captures
        owned!(name)
        raise "database \"#{to}\" already exists" if @databases.key?(to)
        @databases[to] = @databases.delete(name)
        @sealed << to if @sealed.delete?(name)
        @sizes[to] = @sizes.delete(name) if @sizes.key?(name)
        @rows[to] = @rows.delete(name) if @rows.key?(name)
        []
      when /\AALTER DATABASE (\w+) OWNER TO (\w+)\z/
        name, owner = Regexp.last_match.captures
        owned!(name)
        raise "must be able to SET ROLE \"#{owner}\"" unless role!(owner)[:set]
        @databases[name] = owner
        []
      when /\ADROP DATABASE IF EXISTS (\w+)/
        name = Regexp.last_match(1)
        owned!(name) if @databases.key?(name)
        @databases.delete(name)
        @sealed.delete(name)
        @sizes.delete(name)
        @rows.delete(name)
        @open_sessions.delete(name.delete_prefix("dropping_"))
        []
      when /\ADROP ROLE IF EXISTS (\w+)/
        login = Regexp.last_match(1)
        raise "role \"#{login}\" cannot be dropped" if @databases.value?(login)
        @roles.delete(login)
        []
      when /\ASELECT datname, pg_database_size\(datname\) FROM pg_database WHERE datname = '(\w+)'\z/
        name = Regexp.last_match(1)
        @databases.key?(name) ? [[name, @sizes.fetch(name, 0)]] : []
      when /pg_database_size/ then @sizes.map { |name, bytes| [name, bytes] }
      else []
      end || []
    end
  end

  class Signer
    attr_reader :key, :signed, :public_key_reads

    def initialize
      @key = OpenSSL::PKey::EC.generate("prime256v1")
      @signed = []
      @public_key_reads = 0
    end

    def sign(key_arn, bytes)
      @signed << [key_arn, bytes]
      @key.sign("SHA256", bytes)
    end

    def public_key(_key_arn)
      @public_key_reads += 1
      @key.public_to_der
    end
  end

  class Sites
    attr_reader :objects

    def initialize(journal)
      @journal = journal
      @objects = {}
    end

    def put(key, bytes, content_type)
      @objects[key] = { body: bytes, content_type: content_type }
    end

    def size(key)
      @objects[key]&.fetch(:body)&.bytesize
    end

    def get(key)
      @objects[key]
    end

    def delete_prefix(prefix)
      @journal << [:delete_prefix, prefix]
      @objects.delete_if { |key, _| key.start_with?(prefix) }
    end
  end

  class Logs
    attr_accessor :rows

    def initialize
      @rows = {}
    end

    def query(_from, _to, query)
      @rows.find { |part, _| query.include?(part) }&.last || []
    end
  end

  class Metrics
    # How many seconds ago the router last answered (nil: not within any
    # window asked), and whether the cluster held a connection throughout.
    attr_accessor :database_state, :router_request_age, :connections_held
    # The `since` of each connections_held_since? call, in order.
    attr_reader :held_since_asked

    def initialize
      @router_request_age = 0
      @connections_held = false
      @held_since_asked = []
    end

    def router_requests_within?(seconds) = !@router_request_age.nil? && @router_request_age <= seconds

    def connections_held_since?(since)
      @held_since_asked << since
      @connections_held
    end
  end

  # The CloudFront key value store the viewer function reads: name =>
  # the site's prefix, for a shared static app alone (lib/hosting/edge_sites.rb).
  class Edge
    ATTEMPTS = 5

    attr_reader :entries, :etag
    # down: every call fails. before_write: called once, after a write
    # read the store's ETag and passed its fence and before the write
    # lands, as a write delayed in flight.
    attr_accessor :down, :before_write

    def initialize(journal)
      @journal = journal
      @entries = {}
      @down = false
      @etag = 0
      @before_write = nil
    end

    # As the adapter: each attempt reads the ETag, asks the fence, and
    # writes only if the ETag has not changed since; a changed one is a
    # conflict, tried again. :written, or :fenced when the fence refused.
    def put(name, prefix, fence: nil)
      raise "made-up key value store failure" if down
      ATTEMPTS.times do
        seen = @etag
        return :fenced if fence && !fence.call
        if (delayed = before_write)
          self.before_write = nil
          delayed.call
        end
        next unless seen == @etag
        @journal << [:edge_put, name, prefix]
        @entries[name] = prefix
        @etag += 1
        return :written
      end
      raise "made-up key value store conflict"
    end

    # A write in flight that read the ETag `seen` and passed its fence
    # lands now, as the store answers it: only while the ETag is unchanged.
    # Returns whether it landed.
    def land(name, prefix, seen)
      return false unless seen == @etag
      @journal << [:edge_put, name, prefix]
      @entries[name] = prefix
      @etag += 1
      true
    end

    # A name that is not there changes nothing, as the store answers.
    def delete(name)
      raise "made-up key value store failure" if down
      @journal << [:edge_delete, name]
      @etag += 1 if @entries.key?(name)
      @entries.delete(name)
    end

    # A write that changes the ETag and no app's name.
    def invalidate
      raise "made-up key value store failure" if down
      @journal << [:edge_invalidate]
      @etag += 1
    end

    def list
      raise "made-up key value store failure" if down
      @entries.dup
    end
  end

  # The Lambda concurrency settings the budget's stop changes.
  class Concurrency
    attr_reader :reserved

    def initialize
      @reserved = {}
    end

    def reserve_concurrency(name, count)
      @reserved[name] = count
    end
  end
end
