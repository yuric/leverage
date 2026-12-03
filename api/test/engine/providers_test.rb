require "test_helper"
require "fileutils"
require "tmpdir"

# Leverage::Providers (PRD FR-060, FR-061, FR-063; ADR 0022): the one place
# the server reads a provider's group, kind, whether it carries out work,
# whether it allows a single login, its display name and its harness's
# capabilities. Answered from the real descriptors, from made-up ones in a
# copy of the contract, and for the two review questions from the rows.
class ProvidersTest < ActiveSupport::TestCase
  P = Leverage::Providers

  REAL_CONTRACT = Rails.root.join("contract")

  teardown do
    Leverage::Contract.root = nil
    FileUtils.remove_entry(@contract) if @contract
  end

  # A copy of the whole contract, which the block may change, read in place
  # of the real one until teardown.
  def made_up_contract
    @contract = Dir.mktmpdir("contract")
    FileUtils.cp_r("#{REAL_CONTRACT}/.", @contract)
    yield Pathname.new(@contract)
    Leverage::Contract.root = @contract
  end

  def edit_json(path)
    data = JSON.parse(path.read)
    yield data
    path.write(JSON.pretty_generate(data))
  end

  # A made-up login provider "madeup" in its own group, on a made-up
  # command-line harness "madeup_cli" with the given capability, and a
  # made-up token provider "madeup_api" of the same group.
  def add_made_up_providers(root, can_review:, single_login: false)
    edit_json(root.join("registry.json")) do |registry|
      registry["credential_providers"] += [
        { "provider" => "madeup", "kind" => "login", "provider_group" => "madeup_group" },
        { "provider" => "madeup_api", "kind" => "api_token", "provider_group" => "madeup_group" }
      ]
    end
    root.join("providers/madeup.json").write(JSON.generate("schema_version" => 1, "provider" => "madeup",
      "display_name" => "Made-up Login", "runs_work" => true, "single_login" => single_login, "sources" => {}))
    root.join("providers/madeup_api.json").write(JSON.generate("schema_version" => 1, "provider" => "madeup_api",
      "display_name" => "Made-up API", "runs_work" => false, "single_login" => false, "sources" => {}))
    root.join("harnesses/madeup_cli.json").write(JSON.generate("schema_version" => 1, "harness" => "madeup_cli",
      "display_name" => "Made-up CLI", "runtime" => "cli_tool",
      "accepts" => { "logins" => [ "madeup" ], "api_token_wire_families" => [] },
      "can_review" => can_review, "can_act" => true, "can_run_commands" => true,
      "can_disable_file_and_shell_tools" => false, "best_effort_isolation" => false, "sources" => {}))
  end

  test "the real descriptors: every registry provider, in registry order, with its kind and group" do
    registry = Leverage::Contract.registry.fetch("credential_providers")
    assert_equal registry.map { |entry| entry.fetch("provider") }, P.names
    registry.each do |entry|
      assert_equal entry.fetch("kind"), P.kind(entry.fetch("provider"))
      assert_equal entry.fetch("provider_group"), P.group(entry.fetch("provider"))
      assert_equal entry.fetch("provider_group"), P.group!(entry.fetch("provider"))
      assert P.known?(entry.fetch("provider"))
    end
    assert_equal "anthropic", P.group("claude_api")
    assert_equal "openrouter", P.group("openrouter")
  end

  test "an unknown provider is its own group to group and an error to group!" do
    assert_equal "made-up-provider", P.group("made-up-provider")
    assert_nil P.group(nil)
    error = assert_raises(ArgumentError) { P.group!("made-up-provider") }
    assert_equal 'unknown provider "made-up-provider"', error.message
    assert_not P.known?("made-up-provider")
    assert_nil P.kind("made-up-provider")
    assert_not P.login?("made-up-provider")
    assert_not P.runs_work?("made-up-provider")
    assert_not P.single_login?("made-up-provider")
    assert_nil P.harness_for("made-up-provider")
    assert_not P.cannot_review?("made-up-provider")
    assert_not P.installs_tool?("made-up-provider")
  end

  test "the real descriptors: logins carry out work on one harness each, every token on opencode (FR-071, FR-075)" do
    tokens = %w[claude_api openai_api gemini_api grok_api openrouter]
    assert_equal %w[claude codex gemini grok], P.names.select { |provider| P.login?(provider) }
    assert_equal (%w[claude codex gemini grok] + tokens).sort, P.working.sort
    assert_equal({ "claude" => "claude_code", "codex" => "codex", "gemini" => "agy", "grok" => "grok" },
      (P.working - tokens).to_h { |provider| [ provider, P.harness_for(provider) ] })
    assert P.runs_work?("openrouter"), "FR-075: OpenRouter counts as its own provider"
    assert_equal "opencode", P.harness_for("openrouter")
    tokens.each do |token|
      assert_not P.login?(token), token
      assert P.runs_work?(token), token
      assert_equal "opencode", P.harness_for(token), token
      assert P.installs_tool?(token), token
    end
    %w[claude codex gemini grok].each { |login| assert P.installs_tool?(login), login }
  end

  test "the real descriptors: Gemini and Grok allow a single login, with their display names" do
    assert_equal %w[gemini grok], P.names.select { |provider| P.single_login?(provider) }
    assert_equal "Gemini", P.display_name("gemini")
    assert_equal "Grok", P.display_name("grok")
    assert_equal "Claude API", P.display_name("claude_api")
    assert_nil P.display_name("made-up-provider")
  end

  test "the real descriptors: only Antigravity cannot review, so only a Gemini login's harness cannot" do
    assert_equal %w[agy], %w[agy claude_code codex grok].reject { |harness| P.can_review?(harness) }
    assert_equal %w[gemini], P.names.select { |provider| P.cannot_review?(provider) }
    assert_not P.cannot_review?(nil)
    assert_raises(KeyError) { P.can_review?("made-up-harness") }
  end

  test "made-up descriptors: a new login, token and harness are answered from the files alone" do
    made_up_contract { |root| add_made_up_providers(root, can_review: false, single_login: true) }

    assert_includes P.names, "madeup"
    assert_equal "madeup_group", P.group("madeup")
    assert_equal "madeup_group", P.group!("madeup_api")
    assert P.login?("madeup")
    assert P.runs_work?("madeup")
    assert P.single_login?("madeup")
    assert_equal "Made-up Login", P.display_name("madeup")
    assert_equal "madeup_cli", P.harness_for("madeup")
    assert P.installs_tool?("madeup")
    assert_not P.can_review?("madeup_cli")
    assert P.cannot_review?("madeup")
    assert_not P.login?("madeup_api")
    assert_not P.runs_work?("madeup_api")
    assert_includes P.working, "madeup"
    assert_not_includes P.working, "madeup_api"
  end

  test "made-up descriptors: a token that carries out work counts as working, and is still no login" do
    made_up_contract do |root|
      add_made_up_providers(root, can_review: true)
      edit_json(root.join("providers/madeup_api.json")) { |descriptor| descriptor["runs_work"] = true }
    end

    assert P.runs_work?("madeup_api")
    assert_includes P.working, "madeup_api"
    assert_not P.login?("madeup_api")
    assert_not P.cannot_review?("madeup")
  end

  # ADR 0024 item 5: a token runs on the one harness whose accepted wire
  # families meet its provider's api.wire_families. A made-up harness
  # "madeup_tok" proves the path in place of opencode, which the copy loses.
  def add_token_harness(root, name: "madeup_tok", families: [ "openai_chat" ], can_review: true)
    FileUtils.rm_f(root.join("harnesses/opencode.json"))
    root.join("harnesses/#{name}.json").write(JSON.generate("schema_version" => 1, "harness" => name,
      "display_name" => "Made-up token CLI", "runtime" => "cli_tool",
      "accepts" => { "logins" => [], "api_token_wire_families" => families },
      "can_review" => can_review, "can_act" => true, "can_run_commands" => true,
      "can_disable_file_and_shell_tools" => false, "best_effort_isolation" => false,
      "key_hidden_from_commands" => false, "sources" => {}))
  end

  def speak(root, provider, families)
    edit_json(root.join("providers/#{provider}.json")) { |descriptor| descriptor["api"] = { "wire_families" => families } }
  end

  test "the real descriptors: every token provider speaks openai_chat, which opencode accepts" do
    %w[claude_api openai_api gemini_api grok_api openrouter].each do |token|
      assert_equal [ "openai_chat" ], P.wire_families(token), token
      assert_equal "opencode", P.harness_for(token), token
    end
    assert P.can_review?("opencode")
    assert_empty P.wire_families("claude")
    assert_empty P.wire_families("made-up-provider")
  end

  test "made-up descriptors: a token runs on the harness that accepts its provider's wire family" do
    made_up_contract do |root|
      add_made_up_providers(root, can_review: true)
      speak(root, "madeup_api", [ "openai_chat" ])
      add_token_harness(root)
    end

    assert_equal "madeup_tok", P.harness_for("madeup_api")
    %w[claude_api openai_api gemini_api grok_api openrouter].each { |token| assert_equal "madeup_tok", P.harness_for(token), token }
    assert_equal "madeup_cli", P.harness_for("madeup")
    assert_equal "claude_code", P.harness_for("claude")
    assert P.installs_tool?("madeup_api")
    assert_not P.cannot_review?("madeup_api")
    assert_not P.runs_work?("madeup_api"), "a harness does not switch a token on (FR-071)"
  end

  test "made-up descriptors: a token of another wire family, or of none, runs on no harness" do
    made_up_contract do |root|
      add_made_up_providers(root, can_review: true)
      speak(root, "madeup_api", [ "anthropic_messages" ])
      add_token_harness(root)
    end

    assert_nil P.harness_for("madeup_api")
    assert_not P.installs_tool?("madeup_api")
  end

  test "made-up descriptors: a token that two harnesses would accept runs on neither" do
    made_up_contract do |root|
      add_made_up_providers(root, can_review: true)
      speak(root, "madeup_api", [ "openai_chat" ])
      add_token_harness(root)
      add_token_harness(root, name: "madeup_other")
    end

    assert_nil P.harness_for("madeup_api")
    assert_nil P.harness_for("openrouter")
    assert_equal "madeup_cli", P.harness_for("madeup")
  end

  test "made-up descriptors: a token on a harness that cannot review cannot review" do
    made_up_contract do |root|
      add_made_up_providers(root, can_review: true)
      speak(root, "madeup_api", [ "openai_chat" ])
      add_token_harness(root, can_review: false)
    end

    assert P.cannot_review?("madeup_api")
  end

  test "FR-072: the real harnesses can act and run commands; an unknown harness is an error" do
    %w[agy claude_code codex grok opencode].each do |harness|
      assert P.can_act?(harness), harness
      assert P.can_run_commands?(harness), harness
    end
    %w[claude codex gemini grok].each do |login|
      assert P.acts?(login), login
      assert P.runs_commands?(login), login
    end
    # A token answers through opencode, the harness that accepts its wire
    # family (ADR 0024 items 1 and 5).
    assert P.acts?("openrouter"), "opencode runs an OpenRouter token"
    assert P.runs_commands?("openrouter"), "opencode runs an OpenRouter token"
    assert_not P.runs_commands?("made-up-provider")
    assert_raises(KeyError) { P.can_act?("made-up-harness") }
    assert_raises(KeyError) { P.can_run_commands?("made-up-harness") }
  end

  test "FR-072 made-up descriptors: a token's harness answers what it can do" do
    made_up_contract do |root|
      add_made_up_providers(root, can_review: true)
      speak(root, "madeup_api", [ "openai_chat" ])
      add_token_harness(root)
      edit_json(root.join("harnesses/madeup_tok.json")) do |harness|
        harness.merge!("can_act" => false, "can_run_commands" => false)
      end
    end

    assert_not P.can_act?("madeup_tok")
    assert_not P.can_run_commands?("madeup_tok")
    assert_not P.acts?("madeup_api")
    assert_not P.runs_commands?("madeup_api")
    assert P.acts?("madeup")
  end

  # FR-131, owner's decision of 2026-12-03 ("Allow best-effort"): no
  # shipping harness has verified isolation. Claude Code, Codex and opencode
  # run a mention reply or a recommendation under best-effort isolation;
  # Antigravity and Grok run neither.
  test "FR-131: reply isolation is best-effort on Claude Code, Codex and opencode, and none is verified" do
    %w[claude_code codex opencode].each do |harness|
      assert_equal "best_effort", P.reply_isolation_of(harness), harness
    end
    %w[agy grok].each { |harness| assert_nil P.reply_isolation_of(harness), harness }
    on, off = P.runnable.partition { |provider| P.reply_isolation(provider) }
    assert_equal %w[claude claude_api codex gemini_api grok_api openai_api openrouter], on.sort
    assert_equal %w[gemini grok], off.sort
    on.each { |provider| assert_equal "best_effort", P.reply_isolation(provider), provider }
    assert_nil P.reply_isolation("made-up-provider")
  end

  test "FR-131 made-up descriptors: verified wins, best-effort needs the owner's acceptance, else none" do
    made_up_contract do |root|
      add_made_up_providers(root, can_review: true)
      edit_json(root.join("harnesses/codex.json")) { |harness| harness["can_disable_file_and_shell_tools"] = true }
    end
    assert_equal "verified", P.reply_isolation("codex")
    assert_nil P.reply_isolation("madeup"), "a harness that states neither fact runs no reply"
    assert_equal "best_effort", P.reply_isolation("claude")

    made_up_contract do |root|
      edit_json(root.join("harnesses/claude_code.json")) { |harness| harness["best_effort_isolation"] = false }
    end
    assert_nil P.reply_isolation("claude")
  end

  test "FR-139: an app-run orchestrator that declared propose_solutions may take a recommendation under best-effort isolation" do
    scenario = Scenario.new
    app_run = scenario.seat(role: "orchestrator", credential: scenario.credential(provider: "codex"))
    own = scenario.seat(role: "orchestrator", provider: "codex")
    undeclared = scenario.seat(role: "orchestrator", credential: scenario.credential(provider: "claude", name: "Second"))
    [ app_run, own ].each do |seat|
      SeatCapability.create!(workspace_id: seat.workspace_id, seat_id: seat.id, capability: "propose_solutions")
    end

    assert Leverage::SolutionJobs.permitted?(app_run)
    assert Leverage::SolutionJobs.permitted?(own)
    assert_not Leverage::SolutionJobs.permitted?(undeclared), "the declared capability is still required"
    %w[gemini grok].each do |provider|
      seat = scenario.seat(role: "orchestrator", credential: scenario.credential(provider: provider))
      SeatCapability.create!(workspace_id: seat.workspace_id, seat_id: seat.id, capability: "propose_solutions")
      assert_not Leverage::SolutionJobs.permitted?(seat), "#{provider}: Antigravity and Grok run no recommendation"
    end

    made_up_contract do |root|
      edit_json(root.join("harnesses/codex.json")) { |harness| harness["best_effort_isolation"] = false }
    end
    assert_not Leverage::SolutionJobs.permitted?(app_run), "a harness with no reply isolation runs no recommendation"
    assert Leverage::SolutionJobs.permitted?(own), "a seat that connects on its own answers through its own client"
  end

  test "runnable: the providers that carry out work and that one harness accepts" do
    assert_equal %w[claude claude_api codex gemini gemini_api grok grok_api openai_api openrouter], P.runnable.sort

    made_up_contract do |root|
      add_made_up_providers(root, can_review: true)
      edit_json(root.join("providers/madeup_api.json")) { |descriptor| descriptor["runs_work"] = true }
      edit_json(root.join("providers/openrouter.json")) { |descriptor| descriptor["runs_work"] = true }
      add_token_harness(root)
    end

    assert_includes P.working, "madeup_api"
    assert_not_includes P.runnable, "madeup_api", "no harness accepts its wire family"
    assert_includes P.runnable, "openrouter"
    assert_includes P.runnable, "madeup"
  end

  test "a changed contract root is read afresh, and the default comes back after it" do
    made_up_contract { |root| add_made_up_providers(root, can_review: true) }
    assert P.known?("madeup")

    Leverage::Contract.root = nil
    assert_not P.known?("madeup")
  end

  test "FR-063: a General seat on a made-up harness that cannot review passes over that login for a review, as on Gemini" do
    made_up_contract do |root|
      edit_json(root.join("harnesses/codex.json")) { |descriptor| descriptor["can_review"] = false }
    end
    scenario = Scenario.new
    codex = scenario.credential(provider: "codex")
    claude = scenario.credential(provider: "claude")
    general = scenario.seat(role: "general", credential: codex)
    reviewer = scenario.seat(role: "reviewer", credential: codex)
    task = scenario.task(state: "in_review")
    review = Review.find_by!(task_id: task.id)
    now = scenario.database_now

    assert_equal claude, Leverage::Candidates.first_available(general, review, now)
    assert_equal codex, Leverage::Candidates.first_available(general, task, now)
    assert_equal codex, Leverage::Candidates.first_available(reviewer, review, now)
    assert Leverage::Eligibility.general_cannot_review?(general, "codex")
    assert_not Leverage::Eligibility.general_cannot_review?(reviewer, "codex")
    assert Leverage::Eligibility.general_cannot_review?(general, "gemini"),
      "with the made-up contract Antigravity is unchanged, so Gemini still cannot review"
  end

  test "FR-063: with the real descriptors a General seat on Gemini cannot review, and one on any other login can" do
    scenario = Scenario.new
    gemini = scenario.seat(role: "general", credential: scenario.credential(provider: "gemini"))
    own = scenario.seat(role: "general", provider: "gemini")

    assert Leverage::Eligibility.general_cannot_review?(gemini, "gemini")
    assert_not Leverage::Eligibility.general_cannot_review?(gemini, "codex")
    assert_not Leverage::Eligibility.general_cannot_review?(gemini, nil)
    assert_not Leverage::Eligibility.general_cannot_review?(own, "gemini"), "a seat that connects on its own is not run by the app"
  end

  test "the two review questions: the seat's (Eligibility) and the run's (the provider rule)" do
    scenario = Scenario.new
    codex = scenario.credential(provider: "codex")
    claude = scenario.credential(provider: "claude")
    app_run = scenario.seat(role: "reviewer", credential: codex)
    own = scenario.seat(role: "reviewer", provider: "grok_api")

    assert_equal "codex", P.seat_review_provider(app_run)
    assert_equal "codex", P.run_review_provider(app_run)
    assert_equal "grok_api", P.seat_review_provider(own)
    assert_equal "grok_api", P.run_review_provider(own)

    app_run.update_columns(run_credential_id: claude.id)
    assert_equal "claude", P.seat_review_provider(app_run)
    assert_equal "claude", P.run_review_provider(app_run)

    # They differ only for a seat that connects on its own and still names a
    # run's credential: the seat's question keeps its own provider.
    own.update_columns(run_credential_id: claude.id)
    assert_equal "grok_api", P.seat_review_provider(own)
    assert_equal "claude", P.run_review_provider(own)
  end
end
