require "test_helper"

class ModelCatalogTest < ActiveSupport::TestCase
  Catalog = Leverage::ModelCatalog

  test "the catalog validates the exact provider model and the model's documented effort" do
    assert_includes Catalog.models("claude"), "claude-opus-5-5"
    assert_includes Catalog.efforts("claude", "claude-opus-5-5"), "high"
    assert_empty Catalog.efforts("claude", "")
    assert_empty Catalog.efforts("gemini", "gemini-4-neon")

    assert_nil Catalog.problem(provider: "claude", model: "claude-opus-5-5", effort: "high", native: true)
    assert_match(/claude.*gpt-6.2-astra.*claude-opus-5-5/, Catalog.problem(provider: "claude", model: "gpt-6.2-astra", effort: "", native: false))
    assert_match(/claude-opus-5-5.*made-up.*high/, Catalog.problem(provider: "claude", model: "claude-opus-5-5", effort: "made-up", native: false))
  end

  test "driver support limits only Native effort; each Prompt model uses its own documented efforts" do
    catalog = Leverage::Contract.models.deep_dup
    model = catalog.fetch("providers").find { |entry| entry.fetch("provider") == "codex" }.fetch("models").first
    model["efforts"] = { "values" => [ "low" ] }

    original = Leverage::Contract.method(:models)
    Leverage::Contract.define_singleton_method(:models) { catalog }
    values = { provider: "codex", model: model.fetch("id"), effort: "low" }
    refute Catalog.native_effort?("codex")
    assert_nil Catalog.problem(**values, native: false)
    assert_match(/codex.*tool's default/, Catalog.problem(**values, native: true))
    assert_match(/model.*unknown/, Catalog.problem(**values, model: "", native: false))
  ensure
    Leverage::Contract.define_singleton_method(:models, original) if original
  end

  # FR-070, ADR 0024 item 14: a token provider's snapshot lists its models,
  # and only a login provider is a choice for a seat that connects on its own.
  test "a token provider's snapshot lists its models, and a login provider alone has login choices" do
    assert_includes Catalog.models("claude_api"), "claude-opus-5-5"
    assert_includes Catalog.models("openrouter"), "anthropic/claude-opus-5.5"
    assert Catalog.provider?("claude")
    assert_not Catalog.provider?("claude_api"), "a token provider is no login provider"
    assert Catalog.token_provider?("openrouter")
    assert_not Catalog.token_provider?("claude")
    assert_not Catalog.native_effort?("openrouter")
    assert_empty Catalog.efforts("openrouter", "anthropic/claude-opus-5.5")
    assert_nil Catalog.problem(provider: "openrouter", model: "anthropic/claude-opus-5.5", effort: "", native: true)
    assert_match(/openrouter has no model "made-up"/, Catalog.problem(provider: "openrouter", model: "made-up", effort: "", native: true))
  end

  test "a token model's price is exact, in US dollars per million tokens" do
    price = Catalog.price("claude_api", "claude-opus-5-5")
    assert_equal BigDecimal("4"), price.input
    assert_equal BigDecimal("20"), price.output
    assert_equal BigDecimal("0.2"), price.cache_read
    assert_equal BigDecimal("5"), price.cache_write
    assert_nil price.long_prompt
    assert_equal price.rates, price.rates_for(prompt_tokens: 900_000)

    assert_nil Catalog.price("gemini_api", "gemini-4-hydrogen").cache_write
    assert_equal BigDecimal("0.075"), Catalog.price("gemini_api", "gemini-4-hydrogen").cache_read
    assert_nil Catalog.price("claude_api", "made-up")
    assert_nil Catalog.price("claude", "claude-opus-5-5"), "a login is not priced"
    assert_nil Catalog.price("made-up-provider", "claude-opus-5-5")
  end

  test "a long prompt is priced at its tier from its first token" do
    price = Catalog.price("openai_api", "gpt-6.2-sol")
    assert_equal 272_001, price.long_prompt.from_prompt_tokens
    assert_equal BigDecimal("2"), price.rates_for(prompt_tokens: 272_000).input
    assert_equal BigDecimal("4"), price.rates_for(prompt_tokens: 272_001).input
    assert_equal BigDecimal("15"), price.rates_for(prompt_tokens: 300_000).output
    assert_nil Catalog.price("grok_api", "grok-4.7").rates_for(prompt_tokens: 250_000).cache_write
  end

  test "a token model says whether it supports tools, its context window and its vendor" do
    assert Catalog.supports_tools?("openrouter", "x-ai/grok-4.7")
    assert_equal 500_000, Catalog.context_window("openrouter", "x-ai/grok-4.7")
    assert_equal "xai", Catalog.vendor("openrouter", "x-ai/grok-4.7")
    assert_not Catalog.supports_tools?("openrouter", "made-up")
    assert_not Catalog.supports_tools?("claude", "claude-opus-5-5"), "a login's model is not a token model"
    assert_nil Catalog.context_window("claude", "claude-opus-5-5")
    assert_nil Catalog.vendor("claude", "claude-opus-5-5")
  end

  test "a token model that does not support tools says so" do
    catalog = Leverage::Contract.models.deep_dup
    model = catalog.fetch("providers").find { |entry| entry.fetch("provider") == "grok_api" }.fetch("models").first
    model["supports_tools"] = false

    original = Leverage::Contract.method(:models)
    Leverage::Contract.define_singleton_method(:models) { catalog }
    assert_not Catalog.supports_tools?("grok_api", model.fetch("id"))
  ensure
    Leverage::Contract.define_singleton_method(:models, original) if original
  end
end
