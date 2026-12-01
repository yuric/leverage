require "bigdecimal"

module Leverage
  # The contract's model choices (contract/models.json). For a login
  # provider: a Prompt seat reports its actual model and effort, and a Native
  # seat uses the tool's defaults for empty choices and can set effort only
  # if the runner passes it. For a token provider (FR-070, ADR 0024 item 14):
  # a dated snapshot of the models its chat endpoint serves, each with its
  # vendor, whether it supports tools, its context window and its price.
  module ModelCatalog
    # Prices of one kind of request, in US dollars per million tokens, as
    # BigDecimal. cache_write is nil where the vendor states no price for a
    # write; written tokens then count at input.
    Rates = Data.define(:input, :output, :cache_read, :cache_write)
    # The rates of a request whose prompt (input, cache reads and cache
    # writes) has at least from_prompt_tokens tokens, for the whole request.
    LongPrompt = Data.define(:from_prompt_tokens, :rates)

    # A token model's price, from the vendor's pricing page.
    Price = Data.define(:rates, :long_prompt) do
      def input = rates.input
      def output = rates.output
      def cache_read = rates.cache_read
      def cache_write = rates.cache_write

      # The rates of one request whose prompt has prompt_tokens tokens.
      def rates_for(prompt_tokens:)
        long_prompt && prompt_tokens >= long_prompt.from_prompt_tokens ? long_prompt.rates : rates
      end
    end

    module_function

    # Whether the provider has login choices: a login provider of the
    # catalog. A token provider's snapshot is no login choice.
    def provider?(provider) = provider_entry(provider)&.key?("native_effort") == true

    # Whether the provider has a token snapshot.
    def token_provider?(provider)
      entry = provider_entry(provider)
      !entry.nil? && !entry.key?("native_effort")
    end

    def models(provider) = entries(provider).map { |model| model.fetch("id") }
    def native_effort?(provider) = provider_entry(provider)&.dig("native_effort", "value") == true

    def efforts(provider, model)
      entry = entries(provider).find { |candidate| candidate.fetch("id") == model }
      entry&.dig("efforts", "values") || []
    end

    def reportable_models(provider)
      entries(provider).map { |model| { id: model.fetch("id"), efforts: model.dig("efforts", "values") || [] } }
    end

    # A token model's price, or nil for a model the snapshot does not list
    # (a run on it is refused, FR-077) and for a login's model.
    def price(provider, model)
      price = token_model(provider, model)&.fetch("price")
      return if price.nil?

      long = price["long_prompt"]
      Price.new(rates: rates(price),
        long_prompt: long && LongPrompt.new(from_prompt_tokens: long.fetch("from_prompt_tokens"), rates: rates(long)))
    end

    # Whether a token model takes tool definitions. A model that does not,
    # or one the snapshot does not list, is never a seat's model (FR-070).
    def supports_tools?(provider, model) = token_model(provider, model)&.fetch("supports_tools") == true

    # A token model's context window in tokens; nil for a model the snapshot does not list.
    def context_window(provider, model) = token_model(provider, model)&.fetch("context_window")

    # Who makes a token model (FR-075); nil for a model the snapshot does not list.
    def vendor(provider, model) = token_model(provider, model)&.fetch("vendor")

    def problem(provider:, model:, effort:, native:)
      model = model.to_s
      effort = effort.to_s
      default = native ? "the tool's default" : "null if unknown"
      unless model.empty?
        choices = models(provider)
        unless choices.include?(model)
          return "#{provider} has no model #{model.inspect}. Pick #{choices_with_default(choices, default)}."
        end
      end

      return if effort.empty?
      return "Choose a model before setting effort. With the model unknown or set to the tool's default, use #{default} for effort." if model.empty?
      return "The #{provider} runner only accepts the tool's default for effort." if native && !native_effort?(provider)

      choices = efforts(provider, model)
      return if choices.include?(effort)

      "#{model} has no effort #{effort.inspect}. Pick #{choices_with_default(choices, default)}."
    end

    def choices_with_default(choices, default)
      choices.empty? ? default : "#{choices.join(', ')}, or #{default}"
    end
    private_class_method :choices_with_default

    def rates(prices)
      cache_write = prices.fetch("cache_write")
      Rates.new(input: BigDecimal(prices.fetch("input")), output: BigDecimal(prices.fetch("output")),
        cache_read: BigDecimal(prices.fetch("cache_read")), cache_write: cache_write && BigDecimal(cache_write))
    end
    private_class_method :rates

    def token_model(provider, model)
      return unless token_provider?(provider)

      entries(provider).find { |candidate| candidate.fetch("id") == model }
    end
    private_class_method :token_model

    def entries(provider) = provider_entry(provider)&.fetch("models") || []
    private_class_method :entries

    def provider_entry(provider)
      Contract.models.fetch("providers").find { |entry| entry.fetch("provider") == provider }
    end
    private_class_method :provider_entry
  end
end
