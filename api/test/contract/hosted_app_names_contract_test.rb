require_relative "contract_helper"

# HA-28: the name rule of a rename's prefix. app_names.json holds the word
# lists and the cases every copy of the rule is checked against: this API's
# (Leverage::HostedApps), the Mac app's (AppNamePrefix, in
# LiveAppRenameTests) and the hosting service's (Hosting::Ids, through the
# account service's hosted_name_rules_cross_check_test.rb, which mounts
# this file).
class HostedAppNamesContractTest < Minitest::Test
  include ContractTestHelpers

  H = Leverage::HostedApps

  def names = Leverage::Contract.load("app_names.json")

  def test_the_file_has_its_shape
    assert_empty meta_errors("app_names", names)
  end

  def test_the_api_holds_the_files_lists
    assert_equal names.fetch("leverage_names"), H::LEVERAGE_NAMES
    assert_equal names.fetch("sign_in_words"), H::SIGN_IN_WORDS
    assert_equal names.fetch("brands"), H::BRANDS
  end

  def test_the_api_refuses_each_case_as_the_file_says
    names.fetch("cases").each do |entry|
      # In arrays: a verdict may be nil, which assert_equal will not take.
      assert_equal [ entry["refused"] ], [ H.prefix_refusal(entry["prefix"]) ], entry["prefix"].inspect
      assert_equal entry["refused"].nil?, H.prefix_problem(entry["prefix"]).nil?, entry["prefix"].inspect
    end
  end

  # The file's cases cover every verdict and the ruling's own names
  # (D51b): blog-index, bankside-cafe and secured-notes pass, and
  # apple-pie-recipes is refused.
  def test_the_cases_cover_each_verdict_and_the_rulings_names
    verdicts = names.fetch("cases").to_h { |entry| [ entry["prefix"], entry["refused"] ] }
    assert_equal [ nil, "brand", "form", "leverage", "sign_in" ], verdicts.values.uniq.sort_by(&:to_s)
    %w[blog-index bankside-cafe secured-notes].each { |name| assert_nil verdicts.fetch(name), name }
    assert_equal "brand", verdicts.fetch("apple-pie-recipes")
  end

  # Each digit in a name is read as the letter it resembles or dropped,
  # each one either way: each blocked word, as written and with each letter
  # a digit resembles written as that digit, with one of those digits, or
  # all of them, before, between or after its letters, is refused as the
  # word is. The table is the rule's, written out, so that the test fails
  # if the code reads fewer digits.
  LOOKALIKE_DIGITS = { "o" => "0", "i" => "1", "l" => "1", "e" => "3", "a" => "4", "s" => "5", "t" => "7", "b" => "8" }.freeze

  def test_each_digit_is_read_as_its_letter_or_dropped
    digits = LOOKALIKE_DIGITS.values.uniq
    { "leverage" => H::LEVERAGE_NAMES, "sign_in" => H::SIGN_IN_WORDS, "brand" => H::BRANDS }.each do |refusal, words|
      words.each do |word|
        written = [ word ] + word.chars.each_index.filter_map do |i|
          (digit = LOOKALIKE_DIGITS[word[i]]) && word.dup.tap { |form| form[i] = digit }
        end
        written.product(digits + [ digits.join ]).each do |form, extra|
          (0..form.length).each do |i|
            name = form.dup.insert(i, extra)
            assert_equal refusal, H.prefix_refusal(name), name
          end
        end
      end
    end
  end

  def test_each_refusal_says_which_word
    assert_includes H.prefix_problem("my-leverage-app"), "\"leverage\""
    assert_includes H.prefix_problem("my-bank"), "\"bank\""
    assert_includes H.prefix_problem("apple-pie-recipes"), "\"apple\""
    assert_includes H.prefix_problem("a--b"), "1 to 42"
  end
end
