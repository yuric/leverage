require_relative "test_helper"

# RFC 8785's own test vectors: section 3.2.2's example, section 3.2.3's
# sorting example and rows of Appendix B's number table. (The escapes below are
# the RFC's, written as JSON and Ruby escapes.)
class JcsTest < Minitest::Test
  RFC_INPUT = <<~'JSON'.freeze
    {
      "numbers": [333333333.33333329, 1E30, 4.50, 2e-3, 0.000000000000000000000000001],
      "string": "\u20ac$\u000F\u000aA'\u0042\u0022\u005c\\\"\/",
      "literals": [null, true, false]
    }
  JSON

  RFC_BYTES = %w[
    7b 22 6c 69 74 65 72 61 6c 73 22 3a 5b 6e 75 6c 6c 2c 74 72
    75 65 2c 66 61 6c 73 65 5d 2c 22 6e 75 6d 62 65 72 73 22 3a
    5b 33 33 33 33 33 33 33 33 33 2e 33 33 33 33 33 33 33 2c 31
    65 2b 33 30 2c 34 2e 35 2c 30 2e 30 30 32 2c 31 65 2d 32 37
    5d 2c 22 73 74 72 69 6e 67 22 3a 22 e2 82 ac 24 5c 75 30 30
    30 66 5c 6e 41 27 42 5c 22 5c 5c 5c 5c 5c 22 2f 22 7d
  ].join

  def test_rfc_8785_example_bytes
    canonical = Hosting::Jcs.canonicalize(JSON.parse(RFC_INPUT))
    assert_equal Encoding::UTF_8, canonical.encoding
    assert_equal RFC_BYTES, canonical.unpack1("H*")
  end

  def test_rfc_8785_sorting_by_utf16_code_units
    input = JSON.parse(<<~'JSON')
      {
        "\u20ac": "Euro Sign",
        "\r": "Carriage Return",
        "\ufb33": "Hebrew Letter Dalet With Dagesh",
        "1": "One",
        "\ud83d\ude00": "Emoji: Grinning Face",
        "\u0080": "Control",
        "\u00f6": "Latin Small Letter O With Diaeresis"
      }
    JSON
    values = JSON.parse(Hosting::Jcs.canonicalize(input)).values
    assert_equal [
      "Carriage Return", "One", "Control", "Latin Small Letter O With Diaeresis",
      "Euro Sign", "Emoji: Grinning Face", "Hebrew Letter Dalet With Dagesh"
    ], values
  end

  def test_rfc_8785_appendix_b_numbers
    {
      "0000000000000000" => "0",
      "8000000000000000" => "0",
      "0000000000000001" => "5e-324",
      "7fefffffffffffff" => "1.7976931348623157e+308",
      "4340000000000000" => "9007199254740992",
      "44b52d02c7e14af5" => "9.999999999999997e+22",
      "44b52d02c7e14af6" => "1e+23",
      "444b1ae4d6e2ef4e" => "999999999999999700000",
      "444b1ae4d6e2ef50" => "1e+21",
      "3eb0c6f7a0b5ed8d" => "0.000001",
      "41b3de4355555555" => "333333333.3333333",
      "43143ff3c1cb0959" => "1424953923781206.2"
    }.each do |hex, expected|
      number = [hex].pack("H*").unpack1("G")
      assert_equal expected, Hosting::Jcs.canonicalize(number), hex
    end
  end

  def test_integers_and_refusals
    assert_equal "[1,-2,0]", Hosting::Jcs.canonicalize([1, -2, 0])
    assert_raises(ArgumentError) { Hosting::Jcs.canonicalize(Float::NAN) }
    assert_raises(ArgumentError) { Hosting::Jcs.canonicalize(Float::INFINITY) }
    assert_raises(ArgumentError) { Hosting::Jcs.canonicalize(2**60) }
    assert_raises(ArgumentError) { Hosting::Jcs.canonicalize(Object.new) }
  end

  # Only quote, backslash and characters below U+0020 are escaped; DEL,
  # slash and U+2028 are written as they are.
  def test_control_characters_are_escaped_and_others_are_not
    input = "\u001f\b\t\f\r\"\\/\u007f\u2028"
    expected = '"\\u001f\\b\\t\\f\\r\\"\\\\/' + "\u007f\u2028" + '"'
    assert_equal expected, Hosting::Jcs.canonicalize(input)
  end
end
