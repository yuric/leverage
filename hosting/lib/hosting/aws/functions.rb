require "aws-sdk-lambda"

module Hosting
  module AwsAdapters
    # Lambda: the apps' functions and the hosting service's own invokes.
    class Functions
      WAIT_ATTEMPTS = 60
      WAIT_SECONDS = 5

      # clients: a Proc returning a client with a given read timeout, so the
      # router's 5- and 30-second waits are the HTTP client's own.
      def initialize(client:, client_for_timeout: nil)
        @client = client
        @client_for_timeout = client_for_timeout || ->(_seconds) { client }
      end

      def environment(name)
        @client.get_function_configuration(function_name: name).environment&.variables&.to_h
      rescue ::Aws::Lambda::Errors::ResourceNotFoundException
        nil
      end

      # Creates the function or updates its code and configuration, always
      # with the whole VpcConfig (the organization policy refuses a change
      # without it, HA-25), waits until it is updated, and publishes a
      # version beside the live one.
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
          @client.update_function_code(function_name: name, image_uri: config.fetch(:image_uri),
                                       architectures: config.fetch(:architectures))
          wait_updated(name)
        else
          @client.create_function(settings.merge(package_type: "Image", code: { image_uri: config.fetch(:image_uri) },
                                                 architectures: config.fetch(:architectures)))
          @client.wait_until(:function_active_v2, { function_name: name }, max_attempts: WAIT_ATTEMPTS, delay: WAIT_SECONDS)
        end
        @client.publish_version(function_name: name, description: config.fetch(:description)).version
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

      private

      def function_exists?(name)
        @client.get_function(function_name: name)
        true
      rescue ::Aws::Lambda::Errors::ResourceNotFoundException
        false
      end

      def wait_updated(name)
        @client.wait_until(:function_updated_v2, { function_name: name }, max_attempts: WAIT_ATTEMPTS, delay: WAIT_SECONDS)
      end
    end
  end
end
