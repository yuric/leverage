require "test_helper"

# The deploy receipt's canonical bytes and signature (PRD FR-178; ADR 0030,
# Receipts; RFC 8785).
class DeployReceiptsTest < ActiveSupport::TestCase
  R = Leverage::DeployReceipts

  EXAMPLE = {
    "key_id" => "example-key", "grant_id" => "example-grant", "address" => "https://pocket-to-do-7k2q.apps.example",
    "image_digest" => "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",
    "action_id" => "00000000-0000-4000-8000-000000000301", "task_id" => "00000000-0000-4000-8000-000000000302",
    "workspace_id" => "00000000-0000-4000-8000-000000000303", "signed_at" => "2026-01-01T00:00:00.000Z",
    "signature" => "MEUCIQDexample+example/example=="
  }.freeze

  # The hosting API spec's vector: the example receipt's canonical line and
  # its SHA-256.
  test "the canonical bytes are the JCS form of every field but the signature" do
    bytes = R.canonical_bytes(EXAMPLE)
    assert_equal '{"action_id":"00000000-0000-4000-8000-000000000301","address":"https://pocket-to-do-7k2q.apps.example",' \
                 '"grant_id":"example-grant","image_digest":"5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",' \
                 '"key_id":"example-key","signed_at":"2026-01-01T00:00:00.000Z","task_id":"00000000-0000-4000-8000-000000000302",' \
                 '"workspace_id":"00000000-0000-4000-8000-000000000303"}', bytes
    assert_equal "c656357aadf26ace2fc12493f94b2097e65e82b15af149603ca690bc68ed276a", Digest::SHA256.hexdigest(bytes)
  end

  test "JCS escapes control characters and sorts by UTF-16 code units" do
    assert_equal '{"a":"\\n\\u001f\\"\\\\é/","b":1}', R.canonicalize({ "b" => 1, "a" => "\n\u001f\"\\é/" })
    # U+1F600 (a surrogate pair, D83D) sorts before U+FB01 (FB01) in UTF-16.
    assert_equal "{\"\u{1F600}\":1,\"\u{FB01}\":2}", R.canonicalize({ "\u{FB01}" => 2, "\u{1F600}" => 1 })
  end

  test "a signature verifies against the named key, and nothing else does" do
    key = OpenSSL::PKey::EC.generate("prime256v1")
    other = OpenSSL::PKey::EC.generate("prime256v1")
    keys = { "hosting-test-key" => key.public_to_pem }
    receipt = R.sign(EXAMPLE.merge("key_id" => "hosting-test-key"), key)

    assert R.signature_valid?(receipt, keys: keys)
    refute R.signature_valid?(receipt.merge("address" => "https://another.apps.example"), keys: keys)
    refute R.signature_valid?(receipt.merge("key_id" => "unknown"), keys: keys)
    refute R.signature_valid?(R.sign(receipt, other), keys: keys)
    refute R.signature_valid?(receipt.merge("signature" => "not base64!"), keys: keys)
    refute R.signature_valid?(receipt, keys: {})
  end

  test "the keys come from configuration, current and next" do
    current = OpenSSL::PKey::EC.generate("prime256v1")
    upcoming = OpenSSL::PKey::EC.generate("prime256v1")
    config = { "hosting-1" => current.public_to_pem, "hosting-2" => upcoming.public_to_pem }.to_json
    keys = R.keys_from(config)
    assert_equal %w[hosting-1 hosting-2], keys.keys
    assert R.signature_valid?(R.sign(EXAMPLE.merge("key_id" => "hosting-2"), upcoming), keys: keys)
    assert_equal({}, R.keys_from(nil))
    assert_equal({}, R.keys_from(""))
  end
end
