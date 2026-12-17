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

  def test_mention_isolation_is_explicit_and_sourced_for_each_harness
    field = "can_disable_file_and_shell_tools"
    harnesses.each do |name, descriptor|
      assert_includes [ true, false ], descriptor[field], name
      refute_empty meta_errors("harnesses", descriptor.except(field)), name
      fact = descriptor.fetch("sources").fetch(field)
      assert_match(/\d+\.\d+/, fact.fetch("note"), "#{name}: identify the tool version inspected")
      refute_equal "unverified", fact.fetch("evidence"), name if descriptor.fetch(field)
    end
  end

  # FR-038, the owner's answer of 2026-12-03 ("Per harness, automatic"):
  # whether an agent the app runs on the harness has an image tool is a
  # fact of the harness. Each value is what one real run on 2026-12-03
  # showed, and a harness never run says false (IMPLEMENTATION.md
  # question 36).
  def test_image_tool_is_explicit_and_sourced_for_each_harness
    field = "has_image_tool"
    shown = { "agy" => true, "claude_code" => false, "codex" => true, "grok" => false, "opencode" => false }
    assert_equal shown, harnesses.transform_values { |descriptor| descriptor[field] }
    harnesses.each do |name, descriptor|
      refute_empty meta_errors("harnesses", descriptor.except(field)), name
      fact = descriptor.fetch("sources").fetch(field)
      assert_match(/2026-12-03|never run/, fact.fetch("note"), name)
      assert_equal "probe", fact.fetch("evidence"), name if descriptor.fetch(field)
    end
    assert_equal "unverified", harnesses.dig("opencode", "sources", field, "evidence")
  end

  def test_account_hooks_and_plugins_must_be_isolated_to_offer_mentions
    # These inspected releases still load settings outside the per-run tool policy.
    %w[claude_code agy opencode].each do |name|
      descriptor = harnesses.fetch(name)
      refute descriptor.fetch("can_disable_file_and_shell_tools"), name
      fact = descriptor.dig("sources", "can_disable_file_and_shell_tools")
      assert_equal "unverified", fact.fetch("evidence"), name
      assert_match(/hook|plugin/i, fact.fetch("note"), name)
    end
  end

  # The owner's decision of 2026-12-03 ("Allow best-effort", Directing
  # PRD, Decided questions) and "I want anti-gravity and grok to work" (the
  # same day): every shipping harness runs a mention reply or a
  # recommendation with what its tool offers, and the fact says plainly that
  # the isolation is not verified. Antigravity's and Grok's notes quote the
  # owner and say what is not turned off.
  def test_best_effort_isolation_is_explicit_and_cites_the_owners_decision
    field = "best_effort_isolation"
    harnesses.each do |name, descriptor|
      assert_includes [ true, false ], descriptor[field], name
      refute_empty meta_errors("harnesses", descriptor.except(field)), name
      fact = descriptor.fetch("sources").fetch(field)
      assert_equal "PRD", fact.fetch("evidence"), name
      assert_match(%r{docs/directing/PRD\.md}, fact.fetch("source"), name)
      next unless descriptor.fetch(field)

      assert_match(/best-effort/i, fact.fetch("note"), name)
      assert_match(/not verified/i, fact.fetch("note"), name)
    end
    %w[agy claude_code codex grok opencode].each do |name|
      assert harnesses.fetch(name).fetch(field), "#{name}: the owner allowed best-effort isolation"
    end
    %w[agy grok].each do |name|
      assert_includes harnesses.fetch(name).fetch("sources").fetch(field).fetch("note"),
        "I want anti-gravity and grok to work", name
    end
    assert_match(/no flag turns off/i, harnesses.fetch("agy").fetch("sources").fetch(field).fetch("note"))
    assert_match(/answered a plain prompt in one maintainer run on 2026-12-03, grok 1\.0\.100/i, harnesses.fetch("grok").fetch("sources").fetch(field).fetch("note"))
  end

  # Whether a reply's isolated invocation passes a flag meant to restrict
  # the tool (FR-131): read-only flags, a read-only agent or plan mode. Only
  # Antigravity's runs with full tools. The fact says what is passed, not
  # that it holds; the orchestrator alias prefers a harness that sets it.
  def test_reply_restricts_tools_is_explicit_and_sourced_to_the_isolated_invocation
    field = "reply_restricts_tools"
    harnesses.each do |name, descriptor|
      assert_includes [ true, false ], descriptor[field], name
      refute_empty meta_errors("harnesses", descriptor.except(field)), name
      fact = descriptor.fetch("sources").fetch(field)
      assert_match(%r{mac/Sources/LeverageRunner/Harnesses/}, fact.fetch("source"), name)
      assert_match(/not verified/i, fact.fetch("note"), name)
    end
    assert_equal({ "agy" => false, "claude_code" => true, "codex" => true, "grok" => true, "opencode" => true },
      harnesses.transform_values { |descriptor| descriptor.fetch(field) })
  end

  # FR-221, ADR 0046 item 3: each harness states whether its usage reading
  # includes subagents and the way to turn them off, each with its source
  # and the tool version it was checked on. No reading is shown to include
  # them. opencode's deny rule is read from its documentation at 2.4.3 and
  # never run, so its evidence is not probe and the runner applies it to
  # no run until the maintainer's probe passes (IMPLEMENTATION.md
  # question 63); no other harness names a way.
  def test_subagent_facts_are_explicit_sourced_and_unverified
    %w[subagent_usage_read subagent_off].each do |field|
      harnesses.each do |name, descriptor|
        refute_empty meta_errors("harnesses", descriptor.except(field)), "#{name} #{field}"
        assert descriptor.fetch("sources").key?(field), "#{name} #{field}"
        refute_includes %w[probe probe\ (full\ environment)], descriptor.dig("sources", field, "evidence"), "#{name} #{field}"
      end
    end
    assert_equal({ "agy" => "unknown", "claude_code" => "unknown", "codex" => "unknown", "grok" => "false",
                   "opencode" => "unknown" }, harnesses.transform_values { |descriptor| descriptor.dig("subagent_usage_read", "value") })
    assert_equal({ "agy" => "none", "claude_code" => "none", "codex" => "none", "grok" => "none",
                   "opencode" => "build_agent_deny_rule" }, harnesses.transform_values { |descriptor| descriptor.dig("subagent_off", "way") })
    opencode = harnesses.fetch("opencode")
    assert_equal "2.4.3", opencode.dig("subagent_off", "tool_version")
    assert_equal "documented", opencode.dig("sources", "subagent_off", "evidence")
    assert_match(/never run/, opencode.dig("sources", "subagent_off", "note"))
  end

  def test_a_subagent_way_or_a_full_reading_names_its_tool_version_format
    descriptor = harnesses.fetch("codex")
    bad = descriptor.merge("subagent_off" => { "way" => "build_agent_deny_rule", "tool_version" => "2.4" })
    refute_empty meta_errors("harnesses", bad)
    bad = descriptor.merge("subagent_usage_read" => { "value" => "yes", "tool_version" => nil })
    refute_empty meta_errors("harnesses", bad)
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

  # FR-071, ADR 0024 item 21: a token provider carries out work only when
  # its descriptor names a chat endpoint with documented evidence and one
  # harness accepts its wire family.
  def test_a_token_provider_carries_out_work_only_on_a_documented_endpoint_that_a_harness_accepts
    tokens = registry_providers.select { |entry| entry["kind"] == "api_token" }.map { |entry| entry["provider"] }
    tokens.each do |name|
      descriptor = providers.fetch(name)
      next unless descriptor["runs_work"]

      spoken = descriptor.dig("api", "wire_families") || []
      takers = harnesses.select { |_, harness| harness.dig("accepts", "api_token_wire_families").intersect?(spoken) }
      assert_equal 1, takers.size, name
      %w[api.wire_families api.chat_base_url].each do |fact|
        assert_equal "documented", descriptor.dig("sources", fact, "evidence"), "#{name}: #{fact}"
      end
    end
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
    tokens = workers.reject { |name| logins.include?(name) }
    assert_equal (workers - tokens).sort, accepted.sort
    tokens.each do |name|
      spoken = providers.fetch(name).dig("api", "wire_families") || []
      takers = harnesses.select { |_, harness| harness.dig("accepts", "api_token_wire_families").intersect?(spoken) }
      assert_equal 1, takers.size, name
    end
  end

  # ADR 0024 item 5: a token's harness follows from its provider, so no two
  # harnesses accept one provider's wire families.
  def test_no_token_provider_is_accepted_by_two_harnesses
    providers.each do |name, descriptor|
      spoken = descriptor.dig("api", "wire_families") || []
      takers = harnesses.select { |_, harness| harness.dig("accepts", "api_token_wire_families").intersect?(spoken) }
      assert_operator takers.size, :<=, 1, "#{name}: #{takers.keys.join(", ")}"
    end
  end

  # ADR 0024 item 5, FR-078: a provider's chat endpoint facts come together,
  # and the chat base address is https on an allowed host.
  def test_a_chat_endpoint_names_its_wire_families_address_and_rules_together
    providers.each do |name, descriptor|
      api = descriptor["api"] or next
      keys = %w[wire_families chat_base_url http_outcomes].map { |key| api.key?(key) }
      assert_includes [ [ true ] * 3, [ false ] * 3 ], keys, name
      next unless api.key?("chat_base_url")

      uri = URI.parse(api["chat_base_url"])
      assert_equal "https", uri.scheme, name
      assert_includes allowed_hosts, uri.host, name
      assert_nil uri.userinfo, name
      assert_equal 443, uri.port, name
    end
  end

  # FR-067, ADR 0024 items 10 to 13: a 403 rule names an error code, a limit
  # names an error code or a header and its window, a header is one the
  # provider allows, and every rule is invented until a reply is recorded.
  def test_http_outcome_rules_keep_the_fr_067_bounds
    windows = Leverage::Contract.list("limit_windows")
    providers.each do |name, descriptor|
      (descriptor.dig("api", "http_outcomes") || []).each_with_index do |rule, index|
        where = "#{name} rule #{index}"
        refute_empty rule["error_code"].to_a, where if rule["status"] == 403
        if rule["outcome"] == "limit"
          assert rule.key?("error_code") || rule.key?("header"), where
          assert_includes windows, rule["window"], where
        else
          refute rule.key?("window"), where
        end
        assert_includes descriptor.dig("api", "response_headers"), rule["header"], where if rule["header"]
        rule["error_code"].to_a.each { |code| assert_operator code.bytesize, :<=, 64, where }
        assert_match(%r{\A[a-z_]+/#{name}/run-[a-z0-9-]+\.json\z}, rule["reply"], where)
      end
    end
  end

  def test_the_schema_refuses_a_403_rule_with_no_error_code_and_a_limit_with_no_window
    descriptor = providers.fetch("openrouter")
    [
      { "status" => 403, "outcome" => "signed_out", "reply" => "opencode/openrouter/run-forbidden.json", "basis" => "invented" },
      { "status" => 402, "error_code" => [ "402" ], "outcome" => "limit", "reply" => "opencode/openrouter/run-limit-spend.json",
        "basis" => "invented" },
      { "status" => 429, "outcome" => "limit", "window" => "spend", "reply" => "opencode/openrouter/run-rate-limited.json",
        "basis" => "invented" },
      { "status" => 401, "outcome" => "signed_out", "window" => "spend", "reply" => "opencode/openrouter/run-signed-out.json",
        "basis" => "invented" }
    ].each do |rule|
      doctored = descriptor.merge("api" => descriptor["api"].merge("http_outcomes" => [ rule ]))
      refute_empty meta_errors("providers", doctored), rule.inspect
    end
  end

  # FR-069, ADR 0024 items 8 and 9: a command-line harness that runs tokens
  # names its key variable and records whether it hides the key from its
  # commands; no other harness names either.
  def test_a_harness_names_a_key_exactly_when_it_runs_tokens
    harnesses.each do |name, harness|
      runs_tokens = harness.dig("accepts", "api_token_wire_families").any?
      assert_equal runs_tokens && harness["runtime"] == "cli_tool", !harness.dig("tool", "key_variable").nil?, name
      assert_equal !harness.dig("tool", "key_variable").nil?, harness.key?("key_hidden_from_commands"), name
    end
    doctored = JSON.parse(JSON.generate(harnesses.fetch("grok")))
    doctored["tool"]["key_variable"] = "MADE_UP_KEY"
    refute_empty meta_errors("harnesses", doctored), "a key variable without key_hidden_from_commands"
  end

  # ADR 0024 item 6: start_seat names its harness, one of the harness files.
  def test_the_helper_request_names_a_harness_of_the_harness_files
    enum = Leverage::Contract.openapi.dig("components", "schemas", "HelperRequestParams", "properties", "harness", "enum")
    assert_equal harnesses.keys.sort, enum.sort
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

  def test_installers_allow_the_vendors_bootstrap_download_hosts
    { "claude_code" => "downloads.claude.ai", "codex" => "releases.openai.com" }.each do |harness, host|
      assert_includes harnesses.fetch(harness).dig("tool", "installer", "allowed_hosts"), host
    end
  end

  # An installer is installed from what its vendor documents. The schema
  # allows none (Add credential then asks the owner to install the tool);
  # in this release every command-line harness's tool has one, Grok
  # Build's included (owner ruling, 2026-12-07).
  def test_an_installer_is_documented_and_this_releases_harnesses_have_one
    harnesses.each do |name, harness|
      next if harness.dig("tool", "installer").nil?

      assert_equal "documented", harness.dig("sources", "tool.installer", "evidence"), name
    end
    with_installer = harnesses.select { |_, harness| harness.dig("tool", "installer") }.keys.sort
    assert_equal %w[agy claude_code codex grok opencode], with_installer
  end

  # The command Add credential offers to copy is the vendor's documented one.
  def test_an_installers_documentation_names_its_manual_command
    harnesses.each_value do |harness|
      installer = harness.dig("tool", "installer")
      command = case installer&.fetch("kind")
      when "script" then "curl -fsSL #{installer.fetch('url')} | #{File.basename(installer.fetch('shell'))}"
      when "binary" then "curl -fsSL #{installer.fetch('manual_script')} | bash"
      end
      next unless command

      assert_includes harness.dig("sources", "tool.installer", "note"), command
    end
  end

  # A binary installer fetches only from its own hosts, and its program's
  # address names the version it fetched.
  def test_a_binary_installer_fetches_only_from_its_hosts
    harnesses.each do |name, harness|
      installer = harness.dig("tool", "installer")
      next unless installer && installer["kind"] == "binary"

      addresses = [ installer.fetch("url"), installer.fetch("binary_url").sub("{version}", "1.0.0"),
                    installer.fetch("manual_script") ]
      addresses.each do |address|
        host = address[%r{\Ahttps://([a-z0-9.-]+)/}, 1]
        refute_nil host, "#{name}: #{address} is not HTTPS"
        assert_includes installer.fetch("allowed_hosts"), host, name
      end
      assert_includes installer.fetch("binary_url"), "{version}", name
    end
    assert_equal "5Y6N3AJ54S", harnesses.fetch("grok").dig("tool", "installer", "signing_team")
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

  # A harness's set_environment is fixed values for its tool, never one of
  # the variables Leverage itself sets or passes on: not the tool's PATH,
  # HOME, TMPDIR, LANG or USER, no LEVERAGE_, DYLD_ or LD_ variable, and not the
  # harness's own key or account folder variable.
  def test_the_schema_refuses_a_set_environment_variable_leverage_sets
    descriptor = harnesses.fetch("grok")
    assert_equal({ "GROK_DISABLE_AUTOUPDATER" => "1" }, descriptor.dig("tool", "set_environment"))
    %w[PATH HOME TMPDIR LANG USER LEVERAGE_HELPER_TOKEN LEVERAGE_SEAT_TOKEN DYLD_INSERT_LIBRARIES
       DYLD_LIBRARY_PATH LD_PRELOAD LD_LIBRARY_PATH].each do |name|
      doctored = descriptor.merge("tool" => descriptor["tool"].merge("set_environment" => { name => "1" }))
      refute_empty meta_errors("harnesses", doctored), name
    end
    allowed = descriptor.merge("tool" => descriptor["tool"].merge("set_environment" => { "PATHS_EXTRA" => "1" }))
    assert_empty meta_errors("harnesses", allowed)
  end

  def test_set_environment_never_names_the_key_or_account_folder_variable
    harnesses.each do |name, descriptor|
      tool = descriptor["tool"] || {}
      named = tool.fetch("set_environment", {}).keys +
        tool.fetch("account_set_environment", {}).keys +
        tool.fetch("account_home_passthrough", {}).keys +
        [ tool["account_socket_variable"] ].compact +
        tool.dig("sign_in", "set_environment")&.keys.to_a
      [ tool["key_variable"], tool["account_folder_variable"] ].compact.each do |variable|
        refute_includes named, variable, name
      end
    end
  end

  def test_account_scoped_environment_fields_follow_safe_variable_rules
    agy = harnesses.fetch("agy")
    assert_nil agy.dig("tool", "set_environment"), "agy file-token flag must be account-scoped so dev login keeps Keychain"
    assert_equal({ "AGY_CLI_FORCE_FILE_TOKEN_STORAGE" => "1" }, agy.dig("tool", "account_set_environment"))
    assert_equal ".gitconfig", agy.dig("tool", "account_home_passthrough", "GIT_CONFIG_GLOBAL")

    grok = harnesses.fetch("grok")
    assert_equal "GROK_LEADER_SOCKET", grok.dig("tool", "account_socket_variable")

    %w[PATH HOME TMPDIR LANG USER LEVERAGE_HELPER_TOKEN DYLD_INSERT_LIBRARIES LD_PRELOAD].each do |name|
      bad_account_env = agy.merge("tool" => agy["tool"].merge("account_set_environment" => { name => "1" }))
      refute_empty meta_errors("harnesses", bad_account_env), "account_set_environment #{name}"
      bad_socket = grok.merge("tool" => grok["tool"].merge("account_socket_variable" => name))
      refute_empty meta_errors("harnesses", bad_socket), "account_socket_variable #{name}"
      bad_passthrough = agy.merge("tool" => agy["tool"].merge("account_home_passthrough" => { name => ".gitconfig" }))
      refute_empty meta_errors("harnesses", bad_passthrough), "account_home_passthrough #{name}"
    end
    bad_traversal = agy.merge("tool" => agy["tool"].merge("account_home_passthrough" => { "GIT_CONFIG_GLOBAL" => "../escape" }))
    refute_empty meta_errors("harnesses", bad_traversal)
  end

  def test_sign_in_acp_and_schema_guards
    agy = harnesses.fetch("agy")
    assert_equal %w[login --no-browser], agy.dig("tool", "sign_in", "arguments")
    assert_equal [ "acp" ], agy.dig("tool", "sign_in", "acp_fallback_arguments")
    assert_equal "no", agy.dig("tool", "sign_in", "opens_browser_itself")
    assert_equal "yes", agy.dig("tool", "sign_in", "reads_from_terminal")
    assert_equal %w[oauth-personal oauth-business], agy.dig("tool", "sign_in", "acp_auth_methods")
    assert_nil agy.dig("tool", "sign_in", "set_environment")
    assert_equal [ "accounts.google.com" ], agy.dig("tool", "sign_in", "url_hosts")

    %w[acp_fallback_arguments acp_auth_methods url_hosts].each do |name|
      incomplete = agy["tool"]["sign_in"].except(name)
      refute_empty meta_errors("harnesses", agy.merge("tool" => agy["tool"].merge("sign_in" => incomplete))), name
    end

    %w[PATH HOME TMPDIR LANG USER LEVERAGE_HELPER_TOKEN DYLD_INSERT_LIBRARIES LD_PRELOAD].each do |name|
      bad_sign_in = agy["tool"]["sign_in"].merge("set_environment" => { name => "1" })
      doctored = agy.merge("tool" => agy["tool"].merge("sign_in" => bad_sign_in))
      refute_empty meta_errors("harnesses", doctored), name
    end

    bad_hosts = agy["tool"]["sign_in"].merge("url_hosts" => [])
    refute_empty meta_errors("harnesses", agy.merge("tool" => agy["tool"].merge("sign_in" => bad_hosts)))

    [ [], %w[BAD_ID], %w[a b c d e], nil ].each do |bad_methods|
      bad_sign_in = agy["tool"]["sign_in"].merge("acp_auth_methods" => bad_methods)
      doctored = agy.merge("tool" => agy["tool"].merge("sign_in" => bad_sign_in))
      refute_empty meta_errors("harnesses", doctored), bad_methods.inspect
    end

    no_args = agy["tool"]["sign_in"].merge("arguments" => [])
    refute_empty meta_errors("harnesses", agy.merge("tool" => agy["tool"].merge("sign_in" => no_args)))
    null_args = agy["tool"]["sign_in"].merge("arguments" => nil)
    refute_empty meta_errors("harnesses", agy.merge("tool" => agy["tool"].merge("sign_in" => null_args)))
  end

  # opencode's installer puts it in ~/.opencode/bin (ADR 0024).
  def test_only_grok_and_opencode_have_an_extra_search_folder
    folders = harnesses.transform_values { |harness| harness.dig("tool", "extra_search_folders") }
    assert_equal({ "agy" => [], "claude_code" => [], "codex" => [], "grok" => [ ".grok/bin" ],
                   "opencode" => [ ".opencode/bin" ] }, folders)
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
