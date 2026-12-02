require_relative "test_helper"

# The verifier the hosting service sends the database instead of a
# password, checked against RFC 7677's SCRAM-SHA-256 exchange.
class ScramTest < Minitest::Test
  SALT = "W22ZaJ0SNY7soEsUEjb6gQ==".unpack1("m0")
  AUTH_MESSAGE = "n=user,r=rOprNGfwEbeRWgbNEkqO," \
                 "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096," \
                 "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0".freeze

  def test_rfc_7677_server_signature_and_client_proof
    verifier = Hosting::Scram.verifier("pencil", salt: SALT)
    match = %r{\ASCRAM-SHA-256\$4096:(?<salt>[^$]+)\$(?<stored>[^:]+):(?<server>.+)\z}.match(verifier)
    assert_equal "W22ZaJ0SNY7soEsUEjb6gQ==", match[:salt]
    server_key = match[:server].unpack1("m0")
    stored_key = match[:stored].unpack1("m0")

    assert_equal "6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=",
                 [OpenSSL::HMAC.digest("SHA256", server_key, AUTH_MESSAGE)].pack("m0")

    proof = "dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=".unpack1("m0")
    signature = OpenSSL::HMAC.digest("SHA256", stored_key, AUTH_MESSAGE)
    client_key = proof.bytes.zip(signature.bytes).map { |a, b| a ^ b }.pack("C*")
    assert_equal stored_key, OpenSSL::Digest::SHA256.digest(client_key)
  end

  def test_verifier_matches_the_pattern_written_into_sql
    assert_match Hosting::Scram::VERIFIER, Hosting::Scram.verifier("made-up password with 'quotes'")
    refute_match Hosting::Scram::VERIFIER, "SCRAM-SHA-256$4096:a$b:c'; DROP ROLE x; --"
  end
end
