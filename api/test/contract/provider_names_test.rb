require_relative "contract_helper"
require "tmpdir"

# PRD FR-060: the server reads every fact about a provider from
# Leverage::Providers, and no other server code names a provider. This reads
# the Ruby under api/lib/ and api/app/ for a provider name written as a
# string, and allows it only in Leverage::Providers itself. Names come from
# the registry, so a new provider is covered without a change here.
class ProviderNamesTest < Minitest::Test
  include ContractTestHelpers

  API_ROOT = File.expand_path("../..", __dir__)
  ALLOWED = %w[lib/leverage/providers.rb].freeze

  def provider_names
    registry.fetch("credential_providers").map { |entry| entry.fetch("provider") }
  end

  # A provider name as a whole string or symbol literal: "gemini", 'grok',
  # :codex, or %w[... gemini ...].
  def pattern(names)
    alternatives = names.map { |name| Regexp.escape(name) }.join("|")
    /(["'])(#{alternatives})\1|(?<![\w:]):(#{alternatives})\b|%[wi][\[(].*\b(#{alternatives})\b/
  end

  def offences(files, names)
    files.flat_map do |path|
      File.readlines(path).each_with_index.filter_map do |line, index|
        next if line.lstrip.start_with?("#")

        "#{path.delete_prefix("#{API_ROOT}/")}:#{index + 1}: #{line.strip}" if line.match?(pattern(names))
      end
    end
  end

  def server_files
    Dir.glob(File.join(API_ROOT, "{lib,app}", "**", "*.rb")).sort
      .reject { |path| ALLOWED.include?(path.delete_prefix("#{API_ROOT}/")) }
  end

  def test_no_server_code_outside_providers_names_a_provider
    assert_empty offences(server_files, provider_names)
  end

  def test_the_check_finds_each_way_of_naming_a_provider
    Dir.mktmpdir do |dir|
      path = File.join(dir, "made_up.rb")
      File.write(path, <<~RUBY)
        # "gemini" in a comment is prose, not code
        a = provider == "gemini"
        b = { 'grok' => 1 }
        c = :codex
        d = %w[claude other]
        e = "geminis are not a provider"
        f = Leverage::Providers.group(provider)
      RUBY
      found = offences([ path ], provider_names).map { |line| line[/:(\d+):/, 1].to_i }
      assert_equal [ 2, 3, 4, 5 ], found
    end
  end
end
