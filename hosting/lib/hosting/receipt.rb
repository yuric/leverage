module Hosting
  # The signed deploy receipt (FR-178, HA-9; hosting-api.md, "The receipt").
  # The signature is ECDSA P-256 with SHA-256, DER, base64, over the JCS
  # bytes of every field but the signature.
  module Receipt
    module_function

    FIELDS = %w[key_id grant_id address image_digest action_id task_id workspace_id signed_at].freeze

    def canonical_bytes(fields)
      unsigned = fields.reject { |key, _| key == "signature" }
      raise ArgumentError, "a receipt has exactly #{FIELDS.join(", ")}" unless unsigned.keys.sort == FIELDS.sort
      raise ArgumentError, "every receipt field is a string" unless unsigned.values.all?(String)
      Jcs.canonicalize(unsigned)
    end

    # signer.sign(key_arn, bytes) returns the DER signature, as KMS does for
    # ECDSA_SHA_256 with the message type RAW.
    def sign(fields, key:, signer:)
      unsigned = fields.merge("key_id" => key.fetch("key_id"))
      der = signer.sign(key.fetch("key_arn"), canonical_bytes(unsigned))
      unsigned.merge("signature" => [der].pack("m0"))
    end

    # public_keys: {key_id => OpenSSL::PKey::EC}. What the local API does,
    # kept here so the tests check what the hosting service signs.
    def valid?(receipt, public_keys)
      key = public_keys[receipt["key_id"]]
      return false unless key && receipt["signature"].is_a?(String)
      der = receipt["signature"].unpack1("m0")
      key.verify("SHA256", der, canonical_bytes(receipt))
    rescue ArgumentError, OpenSSL::PKey::PKeyError
      false
    end
  end
end
