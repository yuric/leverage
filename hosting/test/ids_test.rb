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

  # --- The full readings tables (HA-28) -----------------------------------
  #
  # How a person may read a name: i and l read as one letter (ONE_LIKE),
  # each of EITHER_DIGITS reads as its letter or is dropped, and rn and vv
  # read as m and w (LETTER_PAIRS). The API's prefix_problem test holds the
  # same tables: keep them equal.

  # The letters EITHER_DIGITS reads each digit as, but 1, which is spelled
  # with i and l below.
  DIGIT_LETTERS = { "0" => "o", "3" => "e", "4" => "a", "5" => "s", "7" => "t", "8" => "b" }.freeze

  # Each word of the shared lists (LEVERAGE_NAMES, SIGN_IN_WORDS, BRANDS,
  # which the account service's cross-check holds to
  # api/contract/app_names.json), spelled each way a reading allows, is
  # refused as the word itself is.
  def test_each_listed_word_is_refused_in_each_reading
    {
      "leverage" => Hosting::Ids::LEVERAGE_NAMES, "sign_in" => Hosting::Ids::SIGN_IN_WORDS, "brand" => Hosting::Ids::BRANDS
    }.each do |refusal, words|
      words.each do |word|
        spellings = %w[1 i l].map { |one| word.tr("il", one * 2) }
        spellings += DIGIT_LETTERS.filter_map { |digit, letter| word.tr(letter, digit) if word.include?(letter) }
        spellings << word.gsub("m", "rn") << word.gsub("w", "vv")
        (spellings.uniq - [word]).each do |name|
          assert_equal [refusal], [Hosting::Ids.word_refusal(name)], "#{name} (#{word})"
          refute Hosting::Ids.rename_prefix?(name), name
        end
      end
    end
  end

  # Lookalikes, each with the check that refuses it: 1 reads as l or i, 4 as
  # a, 8 as b, 7 as t ("s7ripe"), and rn and vv as m and w. Each of
  # EITHER_DIGITS reads as its letter or is dropped independently ("log4in",
  # "sign7in", "amaz8on", "lever-4-age", "b0ank", "bank1", "0paypal",
  # "l0everage"), including when one is read as a letter and another is
  # dropped in the same part ("l0gin4", "s3cure7", "5ecure8", "b4nk4",
  # "b4nk7", "8ank8", "le7ver4ge", "p4y7pal"); 1, i and l mixed in one word
  # ("1og1n", "iogin"); a word whose own letter pairs with a neighbour
  # ("ageoflevern"); and two digits read as letters together ("4cc0unt").
  LOOKALIKES = {
    "s1gn1n" => "sign_in", "l0g1n" => "sign_in", "ver1fy" => "sign_in", "b4nk" => "sign_in", "8ank" => "sign_in",
    "4ccount" => "sign_in", "4cc0unt" => "sign_in", "vvallet" => "sign_in", "s1gnin" => "sign_in", "53cure" => "sign_in",
    "my-1ogin" => "sign_in", "v-verify" => "sign_in", "1og1n" => "sign_in", "iog1n" => "sign_in", "iogin" => "sign_in",
    "1ogln" => "sign_in", "slgnin" => "sign_in", "verlfy" => "sign_in", "log4in" => "sign_in", "sign7in" => "sign_in",
    "my-l0g1n-page" => "sign_in", "l0gin4" => "sign_in", "s3cure7" => "sign_in", "5ecure8" => "sign_in",
    "b4nk4" => "sign_in", "b4nk7" => "sign_in", "8ank8" => "sign_in", "4ccount4" => "sign_in", "w4llet7" => "sign_in",
    "7b4nk" => "sign_in", "b4n7k" => "sign_in", "b0ank" => "sign_in", "bank1" => "sign_in", "w0allet" => "sign_in",
    "str1pe" => "brand", "s7ripe" => "brand", "5tr1p3" => "brand", "p4ypal" => "brand", "4pple" => "brand",
    "4pplesauce" => "brand", "my-4pple" => "brand", "4mazon" => "brand", "amaz8on" => "brand", "rnicrosoft" => "brand",
    "rnicrosoft-tips" => "brand", "arnazon" => "brand", "mlcrosoft" => "brand", "paypa1" => "brand", "g00gle" => "brand",
    "p4y7pal" => "brand", "am4z8on" => "brand", "4pp7le" => "brand", "0paypal" => "brand", "1apple" => "brand",
    "s0tripe" => "brand",
    "lever4ge" => "leverage", "l3v3r4g3" => "leverage", "ieverage" => "leverage", "lever-4-age" => "leverage",
    "ageoflevern" => "leverage", "ageoflever-n" => "leverage", "le7ver4ge" => "leverage", "l0everage" => "leverage"
  }.freeze

  # Lookalikes that pass: a reading never makes a name refused that its
  # letters would not be. Since D51b a sign-in word's spelling inside a
  # longer part passes ("vverify", "vvvallet", "mylog1n", "b4nking"), and a
  # brand's past the start of a part ("pine4pple").
  LOOKALIKES_PASSING = %w[pocket-to-do birthday-sam banjo 4-you 8-ball 7-up barn vivid vverify vvvallet mylog1n 8anking
                          b4nking pine4pple rnybank].freeze

  def test_the_lookalikes_table
    LOOKALIKES.each do |name, refusal|
      assert_equal [refusal], [Hosting::Ids.word_refusal(name)], name
      refute Hosting::Ids.rename_prefix?(name), name
    end
    LOOKALIKES_PASSING.each do |name|
      assert_equal [nil], [Hosting::Ids.word_refusal(name)], name
      assert Hosting::Ids.rename_prefix?(name), name
    end
  end

  # A drawn suffix that a reading makes refused, by the Leverage-name or
  # the sign-in check (four characters cannot start a brand), is drawn
  # again; it is kept when the name is not checked. The draws: r, n
  # ("ageofleve-rn" reads "ageoflever"); r ("age-of-leve-r", the whole
  # name read, not its last parts); e, v, e, r ("ageofi-ever", i as l); 4,
  # g, 3, 1 ("lever-4g31"); 8, a, n, k, b, 4, n, k and 8, 4, n, k (the part
  # reads "bank").
  def test_a_drawn_suffix_a_reading_makes_refused_is_drawn_again
    {
      ["ageofleve", [17, 13, 0, 0]] => "ageofleve-rnaa", ["age-of-leve", [17, 0, 0, 0]] => "age-of-leve-raaa",
      ["ageofi", [4, 21, 4, 17]] => "ageofi-ever", ["lever", [30, 6, 29, 27]] => "lever-4g31",
      ["app", [34, 0, 13, 10]] => "app-8ank", ["app", [1, 30, 13, 10]] => "app-b4nk", ["app", [34, 30, 13, 10]] => "app-84nk"
    }.each do |(prefix, draw), drawn|
      assert_equal drawn, Hosting::Ids.app_name(prefix, Draws.new(draw)), drawn
      assert_equal "#{prefix}-aaaa", Hosting::Ids.app_name(prefix, Draws.new(draw + [0, 0, 0, 0]), check_words: true), drawn
    end
  end

  # A prefix the check refuses, by any of the three checks, makes every
  # draw refused when the name is checked: no draw is kept.
  def test_a_refused_prefix_refuses_every_draw
    %w[my-bank apple leverage].each do |prefix|
      error = assert_raises(ArgumentError, prefix) do
        Hosting::Ids.app_name(prefix, Draws.new([0] * 4 * Hosting::Ids::NAME_ATTEMPTS), check_words: true)
      end
      assert_equal "no free or allowed name drawn", error.message, prefix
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

  # A blocked draw is drawn again; when every draw is refused, the error
  # says so rather than naming only reserved names.
  def test_every_draw_refused_names_both_causes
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
