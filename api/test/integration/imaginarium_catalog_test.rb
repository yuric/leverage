require "test_helper"
require "base64"
require_relative "../support/http_calls"

class ImaginariumCatalogReadTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  setup do
    @scenario = Scenario.new
  end

  test "only owners with a signed-in session can read the catalog" do
    [ nil, @scenario.helper_token ].each do |token|
      call("get_imaginarium_catalog", token: token)

      assert_response :unauthorized
      assert_response_matches_contract
      assert_equal "unauthenticated", response.parsed_body.dig("error", "code")
    end
  end

  test "the first release serves every seeded option with cover artwork" do
    seeded = JSON.parse(Rails.root.join("db/imaginarium_catalog.json").read)

    catalog = read_catalog

    assert_equal seeded, catalog
    assert_equal 8, catalog.fetch("categories").size
    assert_equal 32, catalog.fetch("entries").size
    catalog.fetch("entries").each do |entry|
      image = Base64.strict_decode64(entry.fetch("image"))
      assert image.start_with?("\xff\xd8".b), entry.fetch("id")
      assert image.end_with?("\xff\xd9".b), entry.fetch("id")
    end
  end

  test "publishing a revision updates the displayed entries and their content" do
    previous = read_catalog
    revised = previous.deep_dup
    revised["version"] += 1
    entries = revised.fetch("entries")
    glass_portfolio = entries.find { |entry| entry.fetch("id") == "glass-portfolio" }
    pocket_todo = entries.find { |entry| entry.fetch("id") == "pocket-to-do" }
    pocket_todo.merge!(
      "description" => "An updated description for Pocket to-do.",
      "prompt" => "Build a to-do app that reflects {look} and includes {extras}.",
      "image" => glass_portfolio.fetch("image")
    )
    entries.delete(glass_portfolio)
    entries << glass_portfolio.merge("id" => "photography-portfolio", "title" => "Photography portfolio")

    ImaginariumCatalog.publish!(revised)

    current = read_catalog
    assert_equal revised, current
    assert_equal previous.fetch("version") + 1, current.fetch("version")
    updated = current.fetch("entries").find { |entry| entry.fetch("id") == "pocket-to-do" }
    original = previous.fetch("entries").find { |entry| entry.fetch("id") == "pocket-to-do" }
    %w[description prompt image].each { |field| refute_equal original.fetch(field), updated.fetch(field) }
    ids = current.fetch("entries").pluck("id")
    assert_includes ids, "photography-portfolio"
    refute_includes ids, "glass-portfolio"
  end

  private

  def read_catalog
    call("get_imaginarium_catalog", token: @scenario.owner_token)
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body
  end
end
