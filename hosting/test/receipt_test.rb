require_relative "test_helper"

class ReceiptTest < Minitest::Test
  EXAMPLE = {
    "key_id" => "example-key", "grant_id" => "example-grant", "address" => "https://pocket-to-do-7k2q.apps.example",
    "image_digest" => "5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",
    "action_id" => "00000000-0000-4000-8000-000000000301", "task_id" => "00000000-0000-4000-8000-000000000302",
    "workspace_id" => "00000000-0000-4000-8000-000000000303", "signed_at" => "2026-01-01T00:00:00.000Z"
  }.freeze

  # The canonical bytes and hash hosting-api.md prints for the contract's
  # example receipt.
  def test_canonical_bytes_of_the_documented_example
    bytes = Hosting::Receipt.canonical_bytes(EXAMPLE.merge("signature" => "ignored"))
    assert_equal '{"action_id":"00000000-0000-4000-8000-000000000301","address":"https://pocket-to-do-7k2q.apps.example",' \
                 '"grant_id":"example-grant","image_digest":"5d1e3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e",' \
                 '"key_id":"example-key","signed_at":"2026-01-01T00:00:00.000Z","task_id":"00000000-0000-4000-8000-000000000302",' \
                 '"workspace_id":"00000000-0000-4000-8000-000000000303"}', bytes
    assert_equal "c656357aadf26ace2fc12493f94b2097e65e82b15af149603ca690bc68ed276a", OpenSSL::Digest::SHA256.hexdigest(bytes)
  end

  def test_a_signed_receipt_verifies_and_any_change_breaks_it
    signer = Fakes::Signer.new
    key = { "key_id" => "hosting-p256-1", "key_arn" => "arn:aws:kms:us-east-1:123456789012:key/k" }
    receipt = Hosting::Receipt.sign(EXAMPLE.except("key_id"), key: key, signer: signer)
    keys = { "hosting-p256-1" => OpenSSL::PKey.read(signer.public_key(nil)) }

    assert_equal (Hosting::Receipt::FIELDS + ["signature"]).sort, receipt.keys.sort
    assert_match(%r{\A[A-Za-z0-9+/]+={0,2}\z}, receipt["signature"])
    assert_operator receipt["signature"].length, :<=, 512
    assert Hosting::Receipt.valid?(receipt, keys)
    assert_equal key["key_arn"], signer.signed.last.first

    %w[image_digest action_id task_id workspace_id grant_id address signed_at].each do |field|
      changed = receipt[field][0..-2] + (receipt[field][-1] == "0" ? "1" : "0")
      refute Hosting::Receipt.valid?(receipt.merge(field => changed), keys), field
    end
    refute Hosting::Receipt.valid?(receipt.merge("key_id" => "hosting-p256-2"), keys)
    refute Hosting::Receipt.valid?(receipt.merge("extra" => "x"), keys)
  end

  def test_a_receipt_with_a_missing_field_cannot_be_signed
    assert_raises(ArgumentError) do
      Hosting::Receipt.sign(EXAMPLE.except("key_id", "task_id"), key: { "key_id" => "k", "key_arn" => "a" }, signer: Fakes::Signer.new)
    end
  end
end
