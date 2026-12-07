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
      def initialize(client:, sts:, account_id:, region:, push_role_arn:, ecr_for_credentials:,
                     download: ->(url, max_bytes, &block) { self.class.download(url, max_bytes, &block) })
        @client = client
        @sts = sts
        @account_id = account_id
        @region = region
        @push_role_arn = push_role_arn
        @ecr_for_credentials = ecr_for_credentials
        @download = download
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

      def ensure_repository(app_id)
        @client.create_repository(repository_name: self.class.repository_name(app_id),
                                  image_tag_mutability: "IMMUTABLE", image_scanning_configuration: { scan_on_push: false },
                                  encryption_configuration: { encryption_type: "AES256" })
      rescue ::Aws::ECR::Errors::RepositoryAlreadyExistsException
        nil
      end

      # The most images ECR lists in one page.
      IMAGES_PAGE = 1000

      # The images in the app's repository, IMAGES_PAGE to a call: each
      # one's digest, without "sha256:", and its compressed size as ECR
      # reports it. more: asked before each page after the first; once it
      # answers false the read stops, and the answer says it is not
      # complete. nil when there is no repository.
      def repository_images(app_id, more: -> { true })
        images = []
        complete = true
        first = @client.describe_images(repository_name: self.class.repository_name(app_id), max_results: IMAGES_PAGE)
        first.each_page do |page|
          page.image_details.each do |detail|
            images << { digest: detail.image_digest.to_s.delete_prefix("sha256:"), size_bytes: detail.image_size_in_bytes }
          end
          next if page.last_page? || more.call
          complete = false
          break
        end
        { images: images, complete: complete }
      rescue ::Aws::ECR::Errors::RepositoryNotFoundException
        nil
      end

      # A role session of `seconds` that may push only to this app's
      # repository, and a registry token made with it. The token is ECR's
      # regional authorization token, valid for 12 hours by AWS's
      # documentation (not measured here) whatever the
      # session's length, so expires_at is the token's own expiry. The
      # grant that hands it over is shorter (ControlApi::GRANT_SECONDS),
      # and a deploy runs only the grant's digest.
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

      # Returns nil once the image is not there (deleted now, or already
      # gone), or the failure code when ECR answered that it did not
      # delete it (BatchDeleteImage reports that in its reply, not as an
      # error).
      def delete_image(app_id, digest)
        reply = @client.batch_delete_image(repository_name: self.class.repository_name(app_id),
                                           image_ids: [{ image_digest: "sha256:#{digest}" }])
        reply.failures.to_a.map(&:failure_code).find { |code| code != "ImageNotFound" }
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
