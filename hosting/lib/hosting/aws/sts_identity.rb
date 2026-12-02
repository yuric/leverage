require "aws-sigv4"
require "securerandom"

module Hosting
  module AwsAdapters
    # The identity header of hosting-api.md, "The identity header": an
    # sts:GetCallerIdentity request signed with the function's role, whose
    # signed headers name the account service as the audience, bind the
    # outer call's digest and carry a random nonce of 128 bits, so two
    # identical calls in the same second are distinct headers that the
    # account service's replay check tells apart. The hosting service never
    # sends it to STS itself.
    class StsIdentity
      URL = "https://sts.us-east-1.amazonaws.com/".freeze
      BODY = "Action=GetCallerIdentity&Version=2011-06-15".freeze
      AUDIENCE = "leverage-accounts".freeze

      def initialize(credentials_provider:, clock: -> { Time.now }, nonce: -> { SecureRandom.urlsafe_base64(16) })
        @signer = ::Aws::Sigv4::Signer.new(service: "sts", region: "us-east-1", credentials_provider: credentials_provider,
                                           apply_checksum_header: false)
        @clock = clock
        @nonce = nonce
      end

      def call(method, path, body)
        headers = {
          "Content-Type" => "application/x-www-form-urlencoded; charset=utf-8",
          "Host" => "sts.us-east-1.amazonaws.com",
          "X-Leverage-Audience" => AUDIENCE,
          "X-Leverage-Nonce" => @nonce.call,
          "X-Leverage-Request-Digest" => AccountsClient.request_digest(method, path, body),
          "X-Amz-Date" => @clock.call.utc.strftime("%Y%m%dT%H%M%SZ")
        }
        signature = @signer.sign_request(http_method: "POST", url: URL, headers: headers, body: BODY)
        all = headers.merge(signature.headers.to_h { |key, value| [canonical(key), value] })
        [JSON.generate({ "method" => "POST", "url" => URL, "body" => BODY, "headers" => all })].pack("m0")
      end

      private

      def canonical(name)
        name.split("-").map(&:capitalize).join("-")
      end
    end
  end
end
