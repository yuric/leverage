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

  # The name check (HA-28): a name holding a blocked word anywhere, read as
  # a person reads it, is refused.
  def test_the_name_check
    %w[my-paypa1-login lever-age leverage ageoflever login signin verify account secure wallet bank paypal apple google
       microsoft amazon stripe my-bank-app LOGIN g00gle paypa1 s3cure 5tripe sign-in wal1et ama-z0n bank4].each do |name|
      assert Hosting::Ids.blocked_name?(name), name
    end
    %w[pocket-to-do birthday-sam notes party a 7 to-do my-app-2 lever age banjo].each do |name|
      refute Hosting::Ids.blocked_name?(name), name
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
    # l, 2, 3, 4 would read "paypa-l234": paypal.
    assert_equal "paypa-aaaa", Hosting::Ids.app_name("paypa", Draws.new([11, 28, 29, 30, 0, 0, 0, 0]), check_words: true)
    assert_equal "paypa-l234", Hosting::Ids.app_name("paypa", Draws.new([11, 28, 29, 30]))
    # "app" then l, e, 2, 3 reads "apple".
    assert_equal "app-aaaa", Hosting::Ids.app_name(nil, Draws.new([11, 4, 28, 29, 0, 0, 0, 0]), check_words: true)
  end

  def test_the_error_when_no_draw_is_free_or_allowed
    error = assert_raises(ArgumentError) do
      Hosting::Ids.app_name("paypa", Draws.new([11, 0, 0, 0] * Hosting::Ids::NAME_ATTEMPTS), check_words: true)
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
    assert_equal 63, name.length
    assert_equal "#{long}-#{"a" * 20}", name
    assert_raises(ArgumentError) { Hosting::Ids.app_name("notes", Draws.new([0] * 4), length: 3) }
  end
end
