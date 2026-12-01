require_relative "contract_helper"
require "ipaddr"
require "uri"

# api/contract/providers/<id>.json and api/contract/harnesses/<id>.json: the
# provider and harness descriptors of ADR 0022 (PRD, Providers and
# harnesses). One provider file per registry credential provider and one
# harness file per harness, each with a schema version (FR-059); every base
# address on the schema's host allow-list, and no loopback host anywhere in
# it (FR-078). Each fact cites where today's code or documents state it.
class ProvidersContractTest < Minitest::Test
  include ContractTestHelpers

  # The objects whose keys are each one fact with a source of its own.
  NESTED_FACTS = %w[api accepts tool].freeze
  ID_KEYS = %w[schema_version provider harness sources].freeze
  LOOPBACK_NAMES = /\A(localhost|.*\.localhost)\z/i

  def descriptors(folder)
    Dir.glob(File.join(CONTRACT_ROOT, folder, "*.json")).sort.to_h do |path|
      [ File.basename(path, ".json"), JSON.parse(File.read(path)) ]
    end
  end

  def providers = descriptors("providers")
  def harnesses = descriptors("harnesses")
  def provider_schema = Leverage::Contract.meta_schema("providers")
  def harness_schema = Leverage::Contract.meta_schema("harnesses")
  def registry_providers = registry.fetch("credential_providers")
  def allowed_hosts = provider_schema.dig("$defs", "allowed_host", "enum")

  def fact_paths(descriptor)
    descriptor.flat_map do |key, value|
      next [] if ID_KEYS.include?(key)
      next value.keys.map { |inner| "#{key}.#{inner}" } if NESTED_FACTS.include?(key) && value.is_a?(Hash)

      [ key ]
    end
  end

  def loopback?(host)
    name = host.to_s.delete_prefix("[").delete_suffix("]")
    return true if name.match?(LOOPBACK_NAMES)

    address = IPAddr.new(name)
    address.loopback? || address == IPAddr.new("0.0.0.0") || address == IPAddr.new("::")
  rescue IPAddr::InvalidAddressError
    false
  end

  def test_every_provider_file_follows_its_schema
    refute_empty providers
    providers.each { |name, descriptor| assert_empty meta_errors("providers", descriptor), name }
  end

  def test_every_harness_file_follows_its_schema
    refute_empty harnesses
    harnesses.each { |name, descriptor| assert_empty meta_errors("harnesses", descriptor), name }
  end

  def test_a_file_is_named_after_what_it_describes
    providers.each { |name, descriptor| assert_equal name, descriptor["provider"] }
    harnesses.each { |name, descriptor| assert_equal name, descriptor["harness"] }
  end

  # FR-059: every kind of credential the registry lists has one provider file,
  # and no provider file names a provider the registry does not list.
  def test_every_registry_provider_has_exactly_one_provider_file
    assert_equal registry_providers.map { |entry| entry["provider"] }.sort, providers.keys.sort
  end

  def test_a_token_describes_its_api_and_a_login_does_not
    kinds = registry_providers.to_h { |entry| [ entry["provider"], entry["kind"] ] }
    providers.each do |name, descriptor|
      assert_equal kinds.fetch(name) == "api_token", descriptor.key?("api"), name
    end
  end

  # FR-071: every token provider ships saying it does not carry out work.
  def test_no_token_provider_carries_out_work
    tokens = registry_providers.select { |entry| entry["kind"] == "api_token" }.map { |entry| entry["provider"] }
    tokens.each { |name| assert_equal false, providers.fetch(name)["runs_work"], name }
  end

  def test_only_a_login_allows_a_single_login
    logins = registry_providers.select { |entry| entry["kind"] == "login" }.map { |entry| entry["provider"] }
    providers.each do |name, descriptor|
      refute descriptor["single_login"], "#{name} is no login" unless logins.include?(name)
    end
  end

  # A harness accepts registry logins only, and each provider that carries
  # out work runs on exactly one harness, so the harness of a credential is
  # a function of its provider (proposal, section 1.2).
  def test_each_provider_that_carries_out_work_runs_on_exactly_one_harness
    logins = registry_providers.select { |entry| entry["kind"] == "login" }.map { |entry| entry["provider"] }
    accepted = harnesses.values.flat_map { |harness| harness.dig("accepts", "logins") }
    assert_empty accepted - logins, "a harness accepts a provider that is no registry login"
    workers = providers.select { |_, descriptor| descriptor["runs_work"] }.keys
    assert_equal workers.sort, accepted.sort
  end

  def test_a_harness_accepts_only_wire_families_a_provider_speaks
    spoken = providers.values.flat_map { |descriptor| descriptor.dig("api", "wire_families") || [] }
    harnesses.each do |name, harness|
      assert_empty harness.dig("accepts", "api_token_wire_families") - spoken, name
    end
  end

  def test_a_cli_tool_harness_names_its_tool_and_no_other_does
    harnesses.each do |name, harness|
      assert_equal harness["runtime"] == "cli_tool", harness.key?("tool"), name
    end
  end

  def test_every_fact_cites_its_source_and_every_source_names_a_fact
    providers.merge(harnesses.transform_keys { |name| "harness #{name}" }).each do |name, descriptor|
      assert_equal fact_paths(descriptor).sort, descriptor.fetch("sources").keys.sort, name
    end
  end

  # FR-078: a base address's host is on the schema's allow-list.
  def test_every_base_address_is_https_on_an_allowed_host
    providers.each do |name, descriptor|
      next unless descriptor.key?("api")

      uri = URI.parse(descriptor.dig("api", "base_url"))
      assert_equal "https", uri.scheme, name
      assert_includes allowed_hosts, uri.host, name
      assert_nil uri.userinfo, name
      assert_equal 443, uri.port, name
    end
  end

  # FR-078: no contract file can add a loopback host to the allow-list.
  def test_the_allow_list_holds_no_loopback_host
    refute_empty allowed_hosts
    allowed_hosts.each { |host| refute loopback?(host), host }
    %w[localhost 127.0.0.1 ::1 [::1] 0.0.0.0 api.localhost].each { |host| assert loopback?(host), host }
  end

  def test_the_base_address_pattern_is_the_allow_list
    hosts = allowed_hosts.map { |host| Regexp.escape(host) }.join("|")
    expected = "^https://(#{hosts})(/[A-Za-z0-9._~-]+)*$"
    assert_equal expected, provider_schema.dig("$defs", "base_url", "pattern")
  end

  def test_the_schema_refuses_an_address_off_the_allow_list
    descriptor = providers.fetch("openrouter")
    [
      "https://127.0.0.1/v1", "https://localhost/v1", "https://[::1]/v1", "http://openrouter.ai/api/v1",
      "https://openrouter.ai:8443/api/v1", "https://user@openrouter.ai/api/v1", "https://example.com/v1",
      "https://openrouter.ai.example.com/api/v1", "https://openrouter.ai/api/v1?x=1"
    ].each do |address|
      doctored = descriptor.merge("api" => descriptor["api"].merge("base_url" => address))
      refute_empty meta_errors("providers", doctored), address
    end
  end

  # A harness's extra search folders are relative to the home folder and
  # stay inside it: no absolute path, no `.` or `..` part (ADR 0022 step 7).
  def test_the_schema_refuses_an_extra_search_folder_outside_home
    descriptor = harnesses.fetch("grok")
    assert_equal [ ".grok/bin" ], descriptor.dig("tool", "extra_search_folders")
    [ "/opt/grok/bin", "../grok/bin", ".grok/../../bin", "..", ".", "./bin", "bin/", "~/.grok/bin", "a//b", "" ].each do |folder|
      doctored = descriptor.merge("tool" => descriptor["tool"].merge("extra_search_folders" => [ folder ]))
      refute_empty meta_errors("harnesses", doctored), folder
    end
  end

  def test_only_grok_has_an_extra_search_folder
    folders = harnesses.transform_values { |harness| harness.dig("tool", "extra_search_folders") }
    assert_equal({ "agy" => [], "claude_code" => [], "codex" => [], "grok" => [ ".grok/bin" ] }, folders)
  end

  def test_the_schemas_refuse_an_unknown_schema_version
    refute_empty meta_errors("providers", providers.fetch("claude").merge("schema_version" => 2))
    refute_empty meta_errors("harnesses", harnesses.fetch("codex").merge("schema_version" => 2))
  end

  # The descriptors use the kit's evidence levels (ProviderCatalog.swift's
  # Evidence); the model catalog admits a subset of them.
  def test_one_evidence_vocabulary
    levels = provider_schema.dig("$defs", "evidence", "enum")
    assert_equal levels, harness_schema.dig("$defs", "evidence", "enum")
    assert_empty Leverage::Contract.models.fetch("evidence_levels") - levels
  end
end
