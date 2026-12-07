require_relative "test_helper"

# The short names a new app's name may start with (HA-28, HA-30).
class CatalogNamesTest < Minitest::Test
  def test_a_listed_short_name_is_kept
    assert_equal "pocket-to-do", Hosting::CatalogNames.short_name({ "id" => "pocket-to-do", "short_name" => "pocket-to-do" })
    assert_equal "app", Hosting::CatalogNames.short_name({ "id" => "x", "short_name" => "app" })
  end

  def test_any_other_short_name_becomes_app
    %w[notes my-notes pocket-to-do-two].each do |short_name|
      assert_equal "app", Hosting::CatalogNames.short_name({ "id" => "pocket-to-do", "short_name" => short_name }), short_name
    end
  end

  def test_no_entry_has_no_short_name
    assert_nil Hosting::CatalogNames.short_name(nil)
  end

  def test_the_list_is_frozen_and_holds_no_duplicates
    assert_predicate Hosting::CatalogNames::SHORT_NAMES, :frozen?
    assert_equal Hosting::CatalogNames::SHORT_NAMES.uniq, Hosting::CatalogNames::SHORT_NAMES
  end
end
