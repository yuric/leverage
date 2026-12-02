module Hosting
  # The SCRAM-SHA-256 verifier PostgreSQL stores for a password (RFC 5802,
  # RFC 7677), so that the hosting service sends the database only the
  # verifier and never the plain password (ADR 0030, Database).
  module Scram
    module_function

    ITERATIONS = 4096
    VERIFIER = %r{\ASCRAM-SHA-256\$4096:[A-Za-z0-9+/=]+\$[A-Za-z0-9+/=]+:[A-Za-z0-9+/=]+\z}

    def keys(password, salt, iterations = ITERATIONS)
      salted = OpenSSL::KDF.pbkdf2_hmac(password, salt: salt, iterations: iterations, length: 32, hash: "sha256")
      client_key = OpenSSL::HMAC.digest("SHA256", salted, "Client Key")
      {
        stored_key: OpenSSL::Digest::SHA256.digest(client_key),
        server_key: OpenSSL::HMAC.digest("SHA256", salted, "Server Key")
      }
    end

    def verifier(password, salt: SecureRandom.random_bytes(16))
      k = keys(password, salt)
      "SCRAM-SHA-256$#{ITERATIONS}:#{b64(salt)}$#{b64(k[:stored_key])}:#{b64(k[:server_key])}"
    end

    def b64(bytes)
      [bytes].pack("m0")
    end
  end
end
