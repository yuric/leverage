require "aws-sdk-lambda"

module Hosting
  module AwsAdapters
    # Lambda: the apps' functions and the hosting service's own invokes.
    class Functions
      WAIT_ATTEMPTS = 60
      WAIT_SECONDS = 5

      attr_reader :client_for_timeout

      # clients: a Proc returning a client with a given read timeout, so the
      # router's 5- and 30-second waits are the HTTP client's own.
      def initialize(client:, client_for_timeout: nil)
        @client = client
        @client_for_timeout = client_for_timeout || ->(_seconds) { client }
      end

      # The environment of the function's unqualified configuration, or of
      # one published version (qualifier); nil when Lambda has no such
      # function or version. When Lambda could not read the environment
      # it answers Environment.Error and no variables: that raises
      # EnvironmentUnreadable, since a caller that took it for an empty
      # environment would decide no version holds a credential.
      def environment(name, qualifier: nil)
        environment = @client.get_function_configuration({ function_name: name, qualifier: qualifier }.compact).environment
        if environment&.error
          raise EnvironmentUnreadable, "#{name}:#{qualifier || "$LATEST"}: #{environment.error.error_code}"
        end
        environment&.variables&.to_h
      rescue ::Aws::Lambda::Errors::ResourceNotFoundException
        nil
      end

      # The function's revision (RevisionId), which Lambda moves on with
      # every change of its code or configuration (Generation).
      def revision(name)
        @client.get_function_configuration(function_name: name).revision_id
      end

      # Creates the function or updates its code and configuration, always
      # with the whole VpcConfig (the organization policy refuses a change
      # without it, HA-25), waits until it is updated, and publishes a
      # version beside the live one.
      #
      # Another deploy of the app may update the same function at any
      # moment, and PublishVersion copies whatever the unpublished code is
      # by then. So the version is bound to this call's own update: once
      # the update has finished, the function is read and must still hold
      # the code (CodeSha256) that update returned and the environment it
      # set, and the version is published only from that code and the
      # revision read (PublishVersion's CodeSha256 and RevisionId, which
      # Lambda refuses with PreconditionFailed when either has moved on).
      # Raises PublishConflict, with no version made, otherwise.
      def publish(config)
        name = config.fetch(:function_name)
        exists = environment(name) || function_exists?(name)
        settings = {
          function_name: name, role: config.fetch(:role), timeout: config.fetch(:timeout),
          memory_size: config.fetch(:memory_size), vpc_config: config.fetch(:vpc_config),
          environment: { variables: config.fetch(:environment) }
        }
        if exists
          @client.update_function_configuration(settings)
          wait_updated(name)
          code = @client.update_function_code(function_name: name, image_uri: config.fetch(:image_uri),
                                              architectures: config.fetch(:architectures)).code_sha_256
          wait_updated(name)
        else
          code = @client.create_function(settings.merge(package_type: "Image", code: { image_uri: config.fetch(:image_uri) },
                                                        architectures: config.fetch(:architectures))).code_sha_256
          @client.wait_until(:function_active_v2, { function_name: name }, max_attempts: WAIT_ATTEMPTS, delay: WAIT_SECONDS)
        end
        read = @client.get_function_configuration(function_name: name)
        unless read.code_sha_256 == code && read.environment&.variables.to_h == config.fetch(:environment)
          raise PublishConflict, "the function changed before its version was published"
        end
        @client.publish_version(function_name: name, description: config.fetch(:description),
                                code_sha_256: code, revision_id: read.revision_id).version
      rescue ::Aws::Lambda::Errors::PreconditionFailedException => e
        raise PublishConflict, e.class.name
      end

      # The image digest a published version runs, as Lambda resolved it
      # (Code.ResolvedImageUri, the repository@sha256:digest it pulled).
      # A version Lambda does not have raises VersionNotFound.
      def image_digest(name, version)
        uri = @client.get_function(function_name: name, qualifier: version).code&.resolved_image_uri
        uri&.split("@sha256:", 2)&.last
      rescue ::Aws::Lambda::Errors::ResourceNotFoundException => e
        raise VersionNotFound, e.class.name
      end

      # The function's versions whose description is the one given: a
      # deploy's versions (Deployer#record_version). None when there is no
      # function.
      def versions_described(name, description)
        versions = []
        marker = nil
        loop do
          page = @client.list_versions_by_function(function_name: name, marker: marker)
          versions.concat(page.versions.select { |version| version.description == description }.map(&:version))
          marker = page.next_marker
          break if marker.nil? || marker.empty?
        end
        versions
      rescue ::Aws::Lambda::Errors::ResourceNotFoundException
        []
      end

      def reserve_concurrency(name, count)
        @client.put_function_concurrency(function_name: name, reserved_concurrent_executions: count)
      end

      # A throttle is answered as a timeout (HA-17): an app has
      # Deployer::RESERVED_CONCURRENCY instances, so while one wakes Lambda
      # throttles the requests beyond them, which have not been answered yet.
      # It raises InvokeThrottled, a kind of InvokeTimeout, so a caller that
      # logs it can tell the two apart.
      def invoke(name, qualifier, payload, timeout:)
        params = { function_name: name, payload: JSON.generate(payload), invocation_type: "RequestResponse" }
        params[:qualifier] = qualifier if qualifier
        response = @client_for_timeout.call(timeout).invoke(params)
        { payload: response.payload.read, function_error: response.function_error }
      rescue ::Aws::Lambda::Errors::TooManyRequestsException => e
        raise InvokeThrottled, e.class.name
      rescue ::Aws::Lambda::Errors::ResourceNotFoundException => e
        # A version deleted since the caller read its route.
        raise VersionNotFound, e.class.name
      rescue Seahorse::Client::NetworkingError, Net::ReadTimeout => e
        raise InvokeTimeout, e.class.name
      end

      def invoke_async(name, payload, qualifier: nil)
        params = { function_name: name, payload: JSON.generate(payload), invocation_type: "Event" }
        params[:qualifier] = qualifier if qualifier
        @client.invoke(params)
      end

      def delete_version(name, version)
        @client.delete_function(function_name: name, qualifier: version)
      rescue ::Aws::Lambda::Errors::ResourceNotFoundException
        nil
      end

      def delete_function(name)
        @client.delete_function(function_name: name)
      rescue ::Aws::Lambda::Errors::ResourceNotFoundException
        nil
      end

      # Whether the function is there (Deployer#own_resource!).
      def function_exists?(name)
        @client.get_function(function_name: name)
        true
      rescue ::Aws::Lambda::Errors::ResourceNotFoundException
        false
      end

      private

      def wait_updated(name)
        @client.wait_until(:function_updated_v2, { function_name: name }, max_attempts: WAIT_ATTEMPTS, delay: WAIT_SECONDS)
      end
    end
  end
end
