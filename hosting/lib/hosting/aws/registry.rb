require "aws-sdk-ecr"
require "aws-sdk-sts"
require "net/http"
require "stringio"
require "rubygems/package"
require "zlib"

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
      SITE_ROOT = "site/".freeze
      MAX_LAYER_BYTES = 512 * 1024 * 1024

      def initialize(client:, sts:, account_id:, region:, push_role_arn:, ecr_for_credentials:)
        @client = client
        @sts = sts
        @account_id = account_id
        @region = region
        @push_role_arn = push_role_arn
        @ecr_for_credentials = ecr_for_credentials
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

      # A 15-minute role session that may push only to this app's
      # repository, and a registry token made with it.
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
          expires_at: [token.expires_at, session.expiration].compact.min }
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

      # Yields each regular file under /site/ in the image's layers, later
      # layers winning, as [path below /site/, bytes].
      def site_files(app_id, digest)
        name = self.class.repository_name(app_id)
        image = @client.batch_get_image(repository_name: name, image_ids: [{ image_digest: "sha256:#{digest}" }],
                                        accepted_media_types: ["application/vnd.oci.image.manifest.v1+json",
                                                               "application/vnd.docker.distribution.manifest.v2+json"]).images.first
        raise DeployFailure.new("image_not_found") unless image
        manifest = JSON.parse(image.image_manifest)
        files = {}
        Array(manifest["layers"]).each do |layer|
          url = @client.get_download_url_for_layer(repository_name: name, layer_digest: layer["digest"]).download_url
          read_layer(url, layer["mediaType"].to_s) { |path, bytes| files[path] = bytes }
        end
        files.each { |path, bytes| yield path, bytes }
      end

      private

      def read_layer(url, media_type)
        bytes = Net::HTTP.get_response(URI(url)).tap { |r| raise DeployFailure.new("image_invalid") unless r.is_a?(Net::HTTPSuccess) }.body
        raise DeployFailure.new("image_invalid") if bytes.bytesize > MAX_LAYER_BYTES
        io = StringIO.new(bytes)
        io = Zlib::GzipReader.new(io) if media_type.end_with?("gzip") || bytes.start_with?("\x1f\x8b".b)
        Gem::Package::TarReader.new(io).each do |entry|
          path = entry.full_name.delete_prefix("./").delete_prefix("/")
          next unless entry.file? && path.start_with?(SITE_ROOT)
          relative = path.delete_prefix(SITE_ROOT)
          next if relative.empty? || File.basename(relative).start_with?(".wh.")
          yield relative, entry.read.to_s
        end
      end
    end
  end
end
