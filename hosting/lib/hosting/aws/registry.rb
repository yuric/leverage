require "aws-sdk-ecr"
require "aws-sdk-sts"
require "net/http"
require "tempfile"

module Hosting
  module AwsAdapters
    # ECR: one repository per app, push credentials scoped to it, and the
    # static site's files read from the pushed image (ADR 0030, Pushing and
    # images).
    class Registry
      PUSH_ACTIONS = %w[
        ecr:BatchCheckLayerAvailability ecr:InitiateLayerUpload ecr:UploadLayerPart
        ecr:CompleteLayerUpload ecr:PutImage ecr:BatchGetImage
      ].freeze
      MAX_LAYER_BYTES = 512 * 1024 * 1024

      # download: callable(url, max_bytes) { |file| } (Registry.download in
      # production), so the tests hand layers over without a network.
      # log: one JSON line per call, as Deps#log (handlers.rb).
      def initialize(client:, sts:, account_id:, region:, push_role_arn:, ecr_for_credentials:,
                     download: ->(url, max_bytes, &block) { self.class.download(url, max_bytes, &block) },
                     log: ->(line) { $stdout.puts(JSON.generate(line)) })
        @client = client
        @sts = sts
        @account_id = account_id
        @region = region
        @push_role_arn = push_role_arn
        @ecr_for_credentials = ecr_for_credentials
        @download = download
        @log = log
      end

      def self.repository_name(app_id)
        raise ArgumentError, "bad app id" unless Ids::APP_ID.match?(app_id)
        "apps/#{app_id}"
      end

      def registry_host
        "#{@account_id}.dkr.ecr.#{@region}.amazonaws.com"
      end

      def repository_uri(app_id)
        "#{registry_host}/#{self.class.repository_name(app_id)}"
      end

      # The images a repository keeps: ECR expires all but the newest
      # KEPT_IMAGES, pushed or not deployed. A deploy keeps at most two
      # (the live digest and, until its cleanup, the one it replaced), so
      # the rule bounds only what pushes beyond that leave.
      KEPT_IMAGES = 3
      LIFECYCLE_POLICY = JSON.generate({ "rules" => [{
                                         "rulePriority" => 1, "description" => "Keep the newest #{KEPT_IMAGES} images",
                                         "selection" => { "tagStatus" => "any", "countType" => "imageCountMoreThan",
                                                          "countNumber" => KEPT_IMAGES },
                                         "action" => { "type" => "expire" }
                                       }] })

      # Makes the repository if it is not there, and puts its lifecycle
      # policy on every call, so a repository made before the policy, or
      # one whose policy was changed, gets it at its next grant. Putting
      # the same policy again changes nothing. The control function's role
      # needs ecr:PutLifecyclePolicy on the apps' repositories. A policy
      # that cannot be put, for want of that permission or any other AWS
      # error, is logged (image_lifecycle_failed) and the grant goes on:
      # the size cap and the image store's alarm still hold, and the next
      # grant tries the policy again. A repository that cannot be made
      # still fails the call.
      def ensure_repository(app_id)
        name = self.class.repository_name(app_id)
        begin
          @client.create_repository(repository_name: name,
                                    image_tag_mutability: "IMMUTABLE", image_scanning_configuration: { scan_on_push: false },
                                    encryption_configuration: { encryption_type: "AES256" })
        rescue ::Aws::ECR::Errors::RepositoryAlreadyExistsException
          nil
        end
        begin
          @client.put_lifecycle_policy(repository_name: name, lifecycle_policy_text: LIFECYCLE_POLICY)
        rescue ::Aws::Errors::ServiceError, ::Seahorse::Client::NetworkingError => e
          @log.call({ "event" => "image_lifecycle_failed", "repository" => name, "error" => e.class.name })
        end
        nil
      end

      # Every image in the app's repository, by its compressed size as ECR
      # reports it, over every page; nil when there is no repository.
      def repository_bytes(app_id)
        @client.describe_images(repository_name: self.class.repository_name(app_id))
               .each_page.sum { |page| page.image_details.sum { |detail| detail.image_size_in_bytes.to_i } }
      rescue ::Aws::ECR::Errors::RepositoryNotFoundException
        nil
      end

      # A role session of `seconds` that may push only to this app's
      # repository, and a registry token made with it. The token is ECR's
      # regional authorization token: it lasts 12 hours whatever the
      # session's length and keeps working after the session ends, so
      # expires_at is the token's own expiry. The grant that hands it over
      # is shorter (ControlApi::GRANT_SECONDS), and a deploy runs only the
      # grant's digest.
      def push_credentials(app_id, seconds)
        arn = "arn:aws:ecr:#{@region}:#{@account_id}:repository/#{self.class.repository_name(app_id)}"
        policy = { "Version" => "2012-10-17", "Statement" => [
          { "Effect" => "Allow", "Action" => "ecr:GetAuthorizationToken", "Resource" => "*" },
          { "Effect" => "Allow", "Action" => PUSH_ACTIONS, "Resource" => arn }
        ] }
        session = @sts.assume_role(role_arn: @push_role_arn, role_session_name: "push-#{app_id}",
                                   duration_seconds: seconds, policy: JSON.generate(policy)).credentials
        token = @ecr_for_credentials.call(session).get_authorization_token.authorization_data.first
        username, password = token.authorization_token.unpack1("m").split(":", 2)
        { registry: registry_host, repository: repository_uri(app_id), username: username, password: password,
          expires_at: token.expires_at || session.expiration }
      end

      def image(app_id, digest)
        detail = @client.describe_images(repository_name: self.class.repository_name(app_id),
                                         image_ids: [{ image_digest: "sha256:#{digest}" }]).image_details.first
        detail && { size_bytes: detail.image_size_in_bytes }
      rescue ::Aws::ECR::Errors::ImageNotFoundException, ::Aws::ECR::Errors::RepositoryNotFoundException
        nil
      end

      def delete_image(app_id, digest)
        @client.batch_delete_image(repository_name: self.class.repository_name(app_id), image_ids: [{ image_digest: "sha256:#{digest}" }])
      rescue ::Aws::ECR::Errors::RepositoryNotFoundException
        nil
      end

      def delete_repository(app_id)
        @client.delete_repository(repository_name: self.class.repository_name(app_id), force: true)
      rescue ::Aws::ECR::Errors::RepositoryNotFoundException
        nil
      end

      # Yields :layer before each of the image's layers, in order, then the
      # layer's events from LayerReader (:file, :remove, :clear, :dir), which
      # LayerReader::Overlay merges. Each layer streams to a temporary
      # file, at most MAX_LAYER_BYTES, and is read from there with the caps
      # of LayerReader; no whole layer is ever held in memory. Runs only in
      # the site unpacker, whose role can read the apps' repositories and
      # write the sites bucket and nothing else.
      def site_files(app_id, digest, max_file_bytes:, budget: LayerReader::Budget.new)
        name = self.class.repository_name(app_id)
        image = @client.batch_get_image(repository_name: name, image_ids: [{ image_digest: "sha256:#{digest}" }],
                                        accepted_media_types: ["application/vnd.oci.image.manifest.v1+json",
                                                               "application/vnd.docker.distribution.manifest.v2+json"]).images.first
        raise DeployFailure.new("image_not_found") unless image
        manifest = JSON.parse(image.image_manifest)
        Array(manifest["layers"]).each do |layer|
          raise DeployFailure.new("image_invalid", "a layer is over #{MAX_LAYER_BYTES} bytes") if layer["size"].to_i > MAX_LAYER_BYTES
          url = @client.get_download_url_for_layer(repository_name: name, layer_digest: layer["digest"]).download_url
          yield :layer
          @download.call(url, MAX_LAYER_BYTES) do |file|
            LayerReader.each_site_file(file, budget: budget, max_file_bytes: max_file_bytes) { |*event| yield(*event) }
          end
        end
      end

      # Streams the layer at url into a temporary file, refusing it once it
      # passes max_bytes, and yields the file from its start.
      def self.download(url, max_bytes, http: Net::HTTP)
        uri = URI(url)
        Tempfile.create("layer", binmode: true) do |file|
          http.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 10, read_timeout: 60) do |connection|
            connection.request_get(uri.request_uri) do |response|
              raise DeployFailure.new("image_invalid", "the layer could not be read") unless response.is_a?(Net::HTTPSuccess)
              written = 0
              response.read_body do |chunk|
                written += chunk.bytesize
                raise DeployFailure.new("image_invalid", "a layer is over #{max_bytes} bytes") if written > max_bytes
                file.write(chunk)
              end
            end
          end
          file.rewind
          yield file
        end
      end
    end
  end
end
