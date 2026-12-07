require_relative "test_helper"

# App names (HA-26): the catalog entry's short name and four random letters
# and digits, never a reserved name.
class IdsTest < Minitest::Test
  # Draws the given indexes in turn, as Random#rand(n) would.
  class Draws
    def initialize(indexes)
      @indexes = indexes.dup
    end

    def rand(_limit)
      @indexes.shift or raise "no draw left"
    end
  end

  def test_the_reserved_names_are_hard_coded
    assert_equal %w[accounts admin api app apps help login mail status www], Hosting::Ids::RESERVED_NAMES.sort
    Hosting::Ids::RESERVED_NAMES.each { |name| assert Hosting::Ids.reserved_name?(name), name }
    refute Hosting::Ids.reserved_name?("pocket-to-do-7k2q")
    refute Hosting::Ids.reserved_name?("accounts-7k2q")
  end

  def test_a_name_is_the_short_name_and_four_letters_and_digits
    assert_equal "pocket-to-do-aaaa", Hosting::Ids.app_name("pocket-to-do", Draws.new([0, 0, 0, 0]))
    assert_equal "app-9999", Hosting::Ids.app_name(nil, Draws.new([35, 35, 35, 35]))
    assert_raises(ArgumentError) { Hosting::Ids.app_name("Bad Name", Draws.new([])) }
  end

  # A drawn name that is reserved is drawn again, never returned.
  def test_a_reserved_name_is_never_returned
    assert_equal "app-bbbb", Hosting::Ids.app_name(nil, Draws.new([0, 0, 0, 0, 1, 1, 1, 1]), reserved: %w[app-aaaa])
    assert_raises(ArgumentError) do
      Hosting::Ids.app_name(nil, Draws.new([0] * 4 * Hosting::Ids::NAME_ATTEMPTS), reserved: %w[app-aaaa])
    end
  end

  def test_no_drawn_name_is_reserved
    random = Random.new(7)
    (Hosting::Ids::RESERVED_NAMES + [nil]).each do |short_name|
      200.times do
        name = Hosting::Ids.app_name(short_name, random)
        refute Hosting::Ids.reserved_name?(name), name
        assert_operator name.length, :<=, 63
      end
    end
  end

  # The name check (HA-28), each part read as a person reads it:
  # Leverage's own names refused anywhere, with the hyphens dropped; a
  # sign-in word only as a whole part between hyphens; a brand at the start
  # of a part. api/contract/app_names.json holds the cases every copy of
  # the rule is tested against; the account service's cross-check runs
  # them on this copy. A word split by a hyphen ("sign-in", "ama-z0n") now
  # passes, as the whole-part rule intends (D51b).
  def test_the_name_check
    {
      "leverage" => %w[leverage lever-age ageoflever my-leverage-app],
      "sign_in" => %w[my-paypa1-login login signin verify account secure wallet bank my-bank-app LOGIN s3cure wal1et bank4],
      # A brand at the start of a longer part too: applesauce, my-paypalshop.
      "brand" => %w[paypal apple google microsoft amazon stripe g00gle paypa1 5tripe apple-pie-recipes applesauce
                    my-paypalshop googlefan-club]
    }.each do |refusal, names|
      names.each do |name|
        assert Hosting::Ids.blocked_name?(name), name
        assert_equal refusal, Hosting::Ids.word_refusal(name), name
      end
    end
    %w[pocket-to-do birthday-sam notes party a 7 to-do my-app-2 lever age banjo sign-in ama-z0n blog-index bankside-cafe
       secured-notes pineapple-shop mylogin my-mybank].each do |name|
      refute Hosting::Ids.blocked_name?(name), name
    end
  end

  def test_the_word_lists
    assert_equal %w[leverage ageoflever], Hosting::Ids::LEVERAGE_NAMES
    assert_equal %w[login signin verify account secure wallet bank], Hosting::Ids::SIGN_IN_WORDS
    assert_equal %w[paypal apple google microsoft amazon stripe], Hosting::Ids::BRANDS
  end

  # An admin may allow a brand, and nothing else the check refuses.
  def test_an_admin_may_allow_a_brand_only
    %w[apple-pie-recipes app1e g00gle-fan].each do |name|
      refute Hosting::Ids.rename_prefix?(name), name
      assert Hosting::Ids.rename_prefix?(name, allow_brand: true), name
    end
    %w[apple-login leverage-apple my-bank a--b].each do |name|
      refute Hosting::Ids.rename_prefix?(name, allow_brand: true), name
    end
  end

  # Each digit in a name is read as the letter it resembles or dropped,
  # each one either way: each blocked word, as written and with each letter
  # a digit resembles written as that digit, with one of those digits, or
  # all of them, before, between or after its letters, is refused as the
  # word is. The table is the rule's, written out, so that the test fails
  # if the code reads fewer digits.
  LOOKALIKE_DIGITS = { "o" => "0", "i" => "1", "l" => "1", "e" => "3", "a" => "4", "s" => "5", "t" => "7",
                       "b" => "8" }.freeze

  def test_each_digit_is_read_as_its_letter_or_dropped
    digits = LOOKALIKE_DIGITS.values.uniq
    { "leverage" => Hosting::Ids::LEVERAGE_NAMES, "sign_in" => Hosting::Ids::SIGN_IN_WORDS,
      "brand" => Hosting::Ids::BRANDS }.each do |refusal, words|
      words.each do |word|
        written = [word] + word.chars.each_index.filter_map do |i|
          (digit = LOOKALIKE_DIGITS[word[i]]) && word.dup.tap { |form| form[i] = digit }
        end
        written.product(digits + [digits.join]).each do |form, extra|
          (0..form.length).each do |i|
            name = form.dup.insert(i, extra)
            assert_equal refusal, Hosting::Ids.word_refusal(name), name
          end
        end
      end
    end
  end

  # Each lookalike is read before the digits are dropped.
  def test_each_lookalike_is_mapped_before_digits_go
    { "g00gle" => "0", "paypa1" => "1", "s3cure" => "3", "5tripe" => "5" }.each do |name, digit|
      assert Hosting::Ids.blocked_name?(name), "#{name} (#{digit})"
      refute Hosting::Ids.blocked_name?(name.delete(digit)), "#{name} without #{digit}"
    end
  end

  # The four drawn characters of a new or a renamed app's name never
  # complete a blocked word when asked to check (check_words: true): that
  # draw is drawn again.
  def test_a_checked_draw_that_completes_a_blocked_word_is_drawn_again
    # a, g, e, 1 would read "lever-age1": leverage, across the hyphen.
    assert_equal "lever-aaaa", Hosting::Ids.app_name("lever", Draws.new([0, 6, 4, 27, 0, 0, 0, 0]), check_words: true)
    assert_equal "lever-age1", Hosting::Ids.app_name("lever", Draws.new([0, 6, 4, 27]))
    # b, a, n, k would make the part "bank".
    assert_equal "app-aaaa", Hosting::Ids.app_name(nil, Draws.new([1, 0, 13, 10, 0, 0, 0, 0]), check_words: true)
    # A brand split by the hyphen is no brand at the start of a part (D51b):
    # "paypa-l234" and "app-le23" are kept.
    assert_equal "paypa-l234", Hosting::Ids.app_name("paypa", Draws.new([11, 28, 29, 30]), check_words: true)
    assert_equal "app-le23", Hosting::Ids.app_name(nil, Draws.new([11, 4, 28, 29]), check_words: true)
  end

  # An admin's allowed brand does not refuse every draw: a draw is drawn
  # again only for what else it would make refused.
  def test_an_allowed_brand_is_not_drawn_again
    assert_equal "apple-pie-aaaa",
                 Hosting::Ids.app_name("apple-pie", Draws.new([0, 0, 0, 0]), check_words: true, allow_brand: true)
    assert_equal "apple-aaaa",
                 Hosting::Ids.app_name("apple", Draws.new([1, 0, 13, 10, 0, 0, 0, 0]), check_words: true, allow_brand: true)
  end

  def test_the_error_when_no_draw_is_free_or_allowed
    error = assert_raises(ArgumentError) do
      Hosting::Ids.app_name("lever", Draws.new([0, 6, 4, 27] * Hosting::Ids::NAME_ATTEMPTS), check_words: true)
    end
    assert_equal "no free or allowed name drawn", error.message
  end

  # The hosting service's list of catalog short names (CatalogNames) is the
  # one list: each entry's short name, as the API derives it from the id
  # (HostedApps.catalog_entry), must pass a new app's check.
  def test_every_catalog_entry_makes_an_acceptable_short_name
    assert_equal 32, Hosting::CatalogNames::SHORT_NAMES.size
    Hosting::CatalogNames::SHORT_NAMES.each do |id|
      short = id.downcase.gsub(/[^a-z0-9-]+/, "-")[0, 42].gsub(/\A-+|-+\z/, "")
      assert Hosting::Ids.rename_prefix?(short), id
      assert_equal({ "short_name" => short }, Hosting::Check.new_short_name({ "short_name" => short }), id)
    end
  end

  # A longer suffix (length:), as a new app's name takes after names were
  # found taken; never past the 63 characters of a DNS label.
  def test_a_longer_suffix_within_a_dns_label
    assert_equal "notes-aaaaaa", Hosting::Ids.app_name("notes", Draws.new([0] * 6), length: 6)
    long = "a" * 42
    name = Hosting::Ids.app_name(long, Draws.new([0] * 63), length: 40)
    assert_equal "#{long}-#{"a" * Hosting::Ids::MAX_SUFFIX_LENGTH}", name
    assert_operator name.length, :<=, Hosting::Ids::NAME_LENGTH
    assert_raises(ArgumentError) { Hosting::Ids.app_name("notes", Draws.new([0] * 4), length: 3) }
    assert_equal Hosting::Ids::MAX_SUFFIX_LENGTH, Hosting::Ids::SUFFIX_LENGTH + Hosting::ControlApi::NAME_ATTEMPTS - 1
  end

  # A longer suffix that spells a blocked part is drawn again, as a
  # four-character one is.
  def test_a_longer_checked_suffix_that_forms_a_blocked_part_is_drawn_again
    index = ->(text) { text.chars.map { |c| Hosting::Ids::NAME_SUFFIX.index(c) } }
    { "wallet" => 6, "secure" => 6, "paypal7" => 7, "account42" => 9 }.each do |word, length|
      draws = Draws.new(index.call(word) + [0] * length)
      assert_equal "notes-#{"a" * length}", Hosting::Ids.app_name("notes", draws, check_words: true, length: length), word
      assert_equal "notes-#{word}", Hosting::Ids.app_name("notes", Draws.new(index.call(word)), length: length), word
    end
  end

  # The prefix of a name with 4 to 11 drawn characters; a longer last part
  # is part of the prefix.
  def test_the_prefix_of_a_name_with_a_longer_suffix
    assert_equal "pocket-to-do", Hosting::Ids.prefix_of("pocket-to-do-ab12")
    assert_equal "pocket-to-do", Hosting::Ids.prefix_of("pocket-to-do-ab12cde")
    assert_equal "pocket-to-do", Hosting::Ids.prefix_of("pocket-to-do-ab12cdefghi")
    assert_equal "link-in-bio-page", Hosting::Ids.prefix_of("link-in-bio-page-x1y2")
    assert_equal "pocket-to-do-ab12cdefghij", Hosting::Ids.prefix_of("pocket-to-do-ab12cdefghij")
    assert_equal "pocket-to-do-abc", Hosting::Ids.prefix_of("pocket-to-do-abc")
  end
end
