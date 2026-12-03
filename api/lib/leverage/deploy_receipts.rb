require "base64"
require "json"
require "json_schemer"
require "openssl"

module Leverage
  # The hosting service's signed deploy receipt (PRD FR-178; ADR 0030,
  # Receipts; the contract's DeployReceipt). The signed bytes are the RFC
  # 8785 (JCS) canonical form of every receipt field but signature; the
  # signature is ECDSA P-256 with SHA-256, the DER SEQUENCE { r, s } that
  # AWS KMS returns, in standard base64, by the public key key_id names.
  #
  # The hosting service's current and next public keys come from the
  # configuration: LEVERAGE_HOSTING_KEYS, a JSON object of key ID to PEM
  # public key (decisions.md, The receipt keys). With none configured every
  # receipt fails its signature check, and the FR-170 check refuses a
  # deploy (HostedApps.check_actions!). Tests install their own with keys=.
  module DeployReceipts
    SIGNATURE = "signature".freeze
    ENV_KEYS = "LEVERAGE_HOSTING_KEYS".freeze

    class << self
      # Tests only: the keys to check against instead of the configuration's.
      attr_writer :keys

      # { key_id => PEM } the receipt checks use.
      def keys = @keys || keys_from(ENV.fetch(ENV_KEYS, nil))

      # Tests only: these keys inside the block.
      def with_keys(keys)
        saved = @keys
        @keys = keys
        yield
      ensure
        @keys = saved
      end
    end

    module_function

    def keys_from(text)
      return {} if text.blank?

      parsed = JSON.parse(text)
      parsed.is_a?(Hash) ? parsed.select { |id, pem| id.is_a?(String) && pem.is_a?(String) } : {}
    rescue JSON::ParserError
      {}
    end

    # Whether at least one configured key is a public key a receipt can be
    # checked against (FR-170: without one no deploy is added).
    def usable_key?(keys = DeployReceipts.keys) = keys.any? { |id, pem| usable_entry?(id, pem) }

    # A key a receipt can name (its key_id is valid under the contract's
    # DeployReceipt schema) and check against (a P-256 public key).
    def usable_entry?(id, pem)
      key_id?(id) && p256?(OpenSSL::PKey.read(pem))
    rescue OpenSSL::PKey::PKeyError, ArgumentError
      false
    end

    # The contract's own rule for a receipt's key_id, not a copy of it.
    def key_id?(id)
      @key_id_schema ||= JSONSchemer.schema(Contract.openapi.dig("components", "schemas", "DeployReceipt", "properties", "key_id"))
      @key_id_schema.valid?(id)
    end

    # FR-178: the receipt's signature is ECDSA P-256. A key of another curve
    # or kind is no receipt key, so a key configured by mistake accepts
    # nothing.
    def p256?(key) = key.is_a?(OpenSSL::PKey::EC) && key.public? && key.group.curve_name == "prime256v1"

    # Why the configured keys accept no receipt, or nil when they hold one.
    # The keys are set when the hosting service is deployed
    # (docs/DEPLOY.md, Hosted apps); until then no deploy can succeed.
    def configuration_warning(text)
      return if usable_key?(keys_from(text))

      state = if text.blank? then "is empty"
      elsif keys_from(text).empty? then "holds no key ID and PEM public key"
      else "holds no P-256 public key under a key ID a receipt can name"
      end
      "#{ENV_KEYS} #{state}: no deploy receipt is accepted, so no Hosted apps deploy can finish. " \
        "Set it to the hosting service's receipt public keys (docs/DEPLOY.md, Hosted apps)."
    end

    # The server's startup check (config/initializers/deploy_receipts.rb).
    def warn_if_unconfigured(logger, env: ENV)
      warning = configuration_warning(env.fetch(ENV_KEYS, nil))
      logger.warn(warning) if warning
    end

    # The receipt's signed bytes, a UTF-8 String.
    def canonical_bytes(receipt) = canonicalize(receipt.to_h.transform_keys(&:to_s).except(SIGNATURE))

    # Whether the receipt's signature verifies with the key its key_id names.
    def signature_valid?(receipt, keys: DeployReceipts.keys)
      receipt = receipt.to_h.transform_keys(&:to_s)
      pem = keys[receipt["key_id"]] if key_id?(receipt["key_id"])
      signature = decode(receipt[SIGNATURE])
      return false unless pem && signature

      key = OpenSSL::PKey.read(pem)
      p256?(key) && key.verify("SHA256", signature, canonical_bytes(receipt))
    rescue OpenSSL::PKey::PKeyError, ArgumentError
      false
    end

    # Tests only: the receipt signed with a private key.
    def sign(receipt, private_key)
      receipt = receipt.to_h.transform_keys(&:to_s)
      receipt.merge(SIGNATURE => Base64.strict_encode64(private_key.sign("SHA256", canonical_bytes(receipt))))
    end

    # RFC 8785: members sorted by their names' UTF-16 code units, no
    # whitespace, strings escaped as ECMAScript's JSON.stringify does.
    def canonicalize(value)
      case value
      when Hash
        members = value.map { |key, item| [ key.to_s, item ] }.sort_by { |key, _| key.encode("UTF-16BE").unpack("n*") }
        "{#{members.map { |key, item| "#{string(key)}:#{canonicalize(item)}" }.join(",")}}"
      when Array then "[#{value.map { |item| canonicalize(item) }.join(",")}]"
      when String then string(value)
      when Integer then value.to_s
      when true, false, nil then value.inspect.sub("nil", "null")
      else raise ArgumentError, "a receipt holds strings, integers, booleans and null, not #{value.class}"
      end
    end

    ESCAPES = { "\"" => "\\\"", "\\" => "\\\\", "\b" => "\\b", "\f" => "\\f", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t" }.freeze

    def string(text)
      escaped = text.to_s.encode("UTF-8").gsub(/["\\\u0000-\u001f]/) do |char|
        ESCAPES.fetch(char) { format("\\u%04x", char.ord) }
      end
      "\"#{escaped}\""
    end

    def decode(text)
      return unless text.is_a?(String) && text.match?(/\A[A-Za-z0-9+\/]+={0,2}\z/)

      Base64.strict_decode64(text)
    rescue ArgumentError
      nil
    end

    private_class_method :string, :decode
  end
end
