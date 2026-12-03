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
end
