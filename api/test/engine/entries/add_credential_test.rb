require "test_helper"
require "fileutils"
require "tmpdir"
require_relative "accounts_support"

# add_credential (PRD L595-L609; milestone 2 plan IN-22 to IN-24, CL-20,
# milestone 6 plan CR-7): the command inserts the credentials row at once,
# signed out and not yet added, queues the helper's add checks, and writes
# no event. The name is kept in the credential's own row and nowhere else.
class AddCredentialTest < ActiveSupport::TestCase
  include AccountsSupport

  setup { use_scenario }

  teardown do
    Leverage::Contract.root = nil
    FileUtils.remove_entry(@contract) if @contract
  end

  def body(id: SecureRandom.uuid, kind: "login", provider: "claude", name: "Made-up work account", **fields)
    { "credential_id" => id, "kind" => kind, "provider" => provider, "name" => name, "masked_label" => nil,
      "model" => nil, "effort" => nil, "strength_rank" => nil }.merge(fields.transform_keys(&:to_s))
  end

  test "it inserts the row signed out with the request's fields and the next position" do
    @scenario.credential(provider: "codex")
    id = SecureRandom.uuid

    outcome = assert_completed(owner_command("add_credential",
      body(id: id, model: "claude-opus-5-5", effort: "", strength_rank: 2)))

    row = Credential.find(id)
    assert_equal [ @scenario.workspace_id, "login", "claude", "Made-up work account", nil, "claude-opus-5-5", "", 2 ],
      [ row.workspace_id, row.kind, row.provider, row.name, row.masked_label, row.model, row.effort, row.strength_rank ]
    assert_equal [ "signed_out", nil ], [ row.state, row.last_verified_at ]
    assert_equal 2, row.position
    assert_equal id, outcome.result.fetch("credential_id")
  end

  test "it queues run_add_checks with the provider and kind, never the name, and writes no event" do
    id = SecureRandom.uuid
    written = events_written { @outcome = assert_completed(owner_command("add_credential", body(id: id))) }

    assert_empty written
    request = HelperRequest.find(@outcome.result.fetch("helper_request_id"))
    assert_equal [ "run_add_checks", "queued", id, nil ], [ request.kind, request.state, request.credential_id, request.seat_id ]
    assert_equal({ "provider" => "claude", "credential_kind" => "login" }, request.params)
    assert_not_nil request.requested_at
    assert_not_includes request.attributes.to_json, "Made-up work account", "params never holds a name"
    assert_equal [ "credential_id", "helper_request_id" ], @outcome.result.keys.sort
  end

  test "the name is in no commands row and no helper request" do
    key = new_key
    assert_completed(owner_command("add_credential", body(name: "Made-up secret-free name"), key: key))

    assert_not_includes Command.find_by!(key: key).attributes.to_json, "Made-up secret-free name"
    assert_not HelperRequest.where(workspace_id: @scenario.workspace_id).any? { |row| row.attributes.to_json.include?("Made-up secret-free name") }
  end

  %w[claude gemini].each do |provider|
    test "reopening Add for the same #{provider} login follows its picked-up request" do
      first = assert_completed(owner_command("add_credential", body(provider: provider, name: "Made-up twin")))
      request = HelperRequest.find(first.result.fetch("helper_request_id"))
      request.update!(state: "picked_up")
      Credential.find(request.credential_id).update!(name: "  Made-up twin ")
      counts = -> { [ Credential.count, HelperRequest.count, Event.count ] }
      before = counts.call

      repeat = assert_completed(owner_command("add_credential", body(provider: provider, name: "Made-up twin\t")))

      assert_equal first.result, repeat.result
      assert_equal before, counts.call
    end
  end

  test "the owner reads unfinished logins separately including a legacy row without a request" do
    outcome = assert_completed(owner_command("add_credential", body))
    HelperRequest.find(outcome.result.fetch("helper_request_id")).update!(progress: [
      { "check" => "tool_installed", "state" => "waiting_for_install" }
    ])
    orphan = scenario.credential(provider: "codex", name: "Made-up old login", added: false, position: 2)
    add_token(body(kind: "api_token", provider: "openrouter", masked_label: "••••••••"))
    list = Leverage::Reads::Credentials.call(scenario.workspace_id)

    assert_empty list.fetch(:credentials)
    pending = list.fetch(:pending_logins).index_by { |login| login.fetch(:id) }
    assert_equal [ orphan.id, outcome.result.fetch("credential_id") ].sort, pending.keys.sort
    assert_equal "interrupted", pending.fetch(orphan.id).fetch(:state)
    assert_equal "waiting_for_install", pending.fetch(outcome.result.fetch("credential_id")).fetch(:state)
    assert_equal outcome.result.fetch("helper_request_id"), pending.fetch(outcome.result.fetch("credential_id")).fetch(:helper_request_id)
  end

  test "pending edit and removal serialize with Add and emit no credential events" do
    id = SecureRandom.uuid
    add = assert_completed(owner_command("add_credential", body(id: id)))
    params = { "id" => id, "pending_login" => true }
    request_id = add.result.fetch("helper_request_id")
    assert_empty events_written {
      assert_completed owner_command("rename_credential", params.merge("name" => "  Corrected "))
      assert_equal "Corrected", Credential.find(id).name
      assert_completed owner_command("remove_credential", params)
      assert_completed helper_command("report_request_result", { "id" => request_id, "result" => result_body })
    }
    assert_not Credential.exists?(id)
    assert_nil HelperRequest.find(request_id).result
    assert_raises(T::Invalid) { owner_command("add_credential", body(id: id, name: "Corrected")) }
    assert_completed owner_command("add_credential", body(name: "Corrected"))
  end

  test "a pending edit or removal cannot affect a login whose add just succeeded" do
    id = SecureRandom.uuid
    add = assert_completed(owner_command("add_credential", body(id: id)))
    assert_completed helper_command("report_request_result", { "id" => add.result.fetch("helper_request_id"), "result" => result_body })
    params = { "id" => id, "pending_login" => true }
    assert_raises(T::NotFound) { owner_command("remove_credential", params) }
    assert_raises(T::NotFound) { owner_command("rename_credential", params.merge("name" => "Too late")) }
    assert_not_nil Credential.find(id).last_verified_at
  end

  test "explicit retry replaces the pending login and ignores late success of its old request" do
    old_id, new_id = SecureRandom.uuid, SecureRandom.uuid
    first = assert_completed owner_command("add_credential", body(id: old_id, provider: "gemini"))
    command = body(id: new_id, provider: "gemini", retry_login_id: old_id)
    key = new_key
    written = events_written do
      replacement = assert_completed owner_command("add_credential", command, key: key)
      assert_equal replacement.result, assert_completed(owner_command("add_credential", command, key: key)).result
      assert_raises(T::NotFound) { owner_command("add_credential", command.merge("credential_id" => SecureRandom.uuid)) }
      assert_completed helper_command("report_request_result", { "id" => first.result.fetch("helper_request_id"), "result" => result_body })
      assert_nil Credential.find(new_id).last_verified_at
      assert_completed helper_command("report_request_result", { "id" => replacement.result.fetch("helper_request_id"), "result" => result_body })
    end
    assert_equal [ "credential.added" ], written.map(&:type)
    assert_equal [ new_id ], Credential.where(workspace_id: scenario.workspace_id).pluck(:id)
  end

  test "after helper restart an unfinished login remains outside every verified-only selection" do
    verified = scenario.credential(provider: "codex")
    pending = assert_completed(owner_command("add_credential", body)).result.fetch("credential_id")
    assert_completed owner_command("issue_helper_token", { "name" => "Replacement helper" })

    assert_raises(T::NotFound) { owner_command("connect_seat", { "credential_id" => pending, "role" => "builder", "name" => "Example" }) }
    assert_raises(T::Invalid) { owner_command("reorder_credentials", { "order" => [ verified.id, pending ] }) }
    assert_completed owner_command("reorder_credentials", { "order" => [ verified.id ] })
    %w[refresh_usage verify_credential].each do |command|
      result = assert_completed owner_command(command)
      assert_equal [ verified.id ], HelperRequest.where(id: result.result.fetch("helper_request_ids")).pluck(:credential_id)
    end
    assert_raises(T::NotFound) { owner_command("verify_credential", { "id" => pending }) }
    assert_raises(T::Invalid) { owner_command("sign_in_again", { "id" => pending }) }
    seat = scenario.seat(credential: verified)
    assert_raises(T::Invalid) { owner_command("change_seat", { "id" => seat.id, "credential_id" => pending }) }
    assert_equal [ verified.id ], Leverage::Candidates.for(seat).map(&:id)
    list = Leverage::Reads::Credentials.call(scenario.workspace_id)
    assert_equal [ verified.id ], list.fetch(:credentials).map { |entry| entry.fetch(:credential).fetch(:id) }
    assert_equal "interrupted", list.fetch(:pending_logins).sole.fetch(:state)
  end

  test "a stale retry cannot replace a verified login or adopt a token's row or request" do
    token = add_token(body(kind: "api_token", provider: "openrouter", masked_label: "••••••••")).result
    login = assert_completed(owner_command("add_credential", body)).result
    assert_completed helper_command("report_request_result", { "id" => login.fetch("helper_request_id"), "result" => result_body })
    before = HelperRequest.count
    [ body(retry_login_id: login.fetch("credential_id")), body(retry_login_id: token.fetch("credential_id")),
      body(kind: "api_token", provider: "openrouter", masked_label: "••••••••", retry_login_id: token.fetch("credential_id")) ].each do |params|
      assert_raises(T::NotFound) { owner_command("add_credential", params) }
    end
    assert_equal before, HelperRequest.count
    assert_not_nil Credential.find(login.fetch("credential_id")).last_verified_at
    assert_nil Credential.find(token.fetch("credential_id")).last_verified_at
    assert_equal "queued", HelperRequest.find(token.fetch("helper_request_id")).state
  end

  test "Add trims names and rejects a blank name" do
    id = SecureRandom.uuid
    assert_completed owner_command("add_credential", body(id: id, name: "  Made-up account\t"))
    assert_equal "Made-up account", Credential.find(id).name
    assert_raises(T::Invalid) { owner_command("add_credential", body(name: " \t ")) }
  end

  test "Add recovers a legacy pending name without a helper request" do
    previous = scenario.credential(name: "  Made-up account ", added: false)
    assert_completed owner_command("add_credential", body(name: "\tMade-up account "))
    assert_not Credential.exists?(previous.id)
  end

  test "the same name with another provider is a new credential" do
    assert_completed(owner_command("add_credential", body(name: "Made-up shared name")))

    assert_completed(owner_command("add_credential", body(name: "Made-up shared name", provider: "codex")))
  end

  test "an added credential's name is duplicate_name too" do
    @scenario.credential(provider: "codex", name: "Made-up taken")

    assert_refused("duplicate_name", owner_command("add_credential", body(provider: "codex", name: "Made-up taken")))
  end

  %w[claude_api openai_api gemini_api grok_api openrouter].each do |provider|
    test "adding a token for #{provider} keeps the fixed mask and queues one add check" do
      params = body(kind: "api_token", provider: provider, name: "Made-up token name", masked_label: "••••••••")
      id = params.fetch("credential_id")
      written = events_written do
        @outcome = add_token(params)
      end

      assert_empty written
      row = Credential.find(id)
      assert_equal [ "api_token", provider, "Made-up token name", "••••••••", "signed_out", nil ],
        [ row.kind, row.provider, row.name, row.masked_label, row.state, row.last_verified_at ]
      requests = HelperRequest.where(workspace_id: @scenario.workspace_id)
      assert_equal 1, requests.count
      request = requests.first
      assert_equal({ "credential_id" => id, "helper_request_id" => request.id }, @outcome.result)
      assert_equal [ "run_add_checks", "queued", id, nil ], [ request.kind, request.state, request.credential_id, request.seat_id ]
      assert_equal({ "provider" => provider, "credential_kind" => "api_token" }, request.params)
      assert_not_includes request.attributes.to_json, "Made-up token name"
    end
  end

  test "an API token requires the fixed masked label" do
    params = body(kind: "api_token", provider: "claude_api")

    [ params, params.except("masked_label"), params.merge("masked_label" => "...made") ].each do |invalid|
      assert_raises(T::Invalid) { owner_command("add_credential", invalid) }
    end
    assert_not Credential.exists?(params.fetch("credential_id"))
    assert_empty HelperRequest.where(workspace_id: @scenario.workspace_id)
  end

  test "a login cannot have a masked label" do
    params = body(masked_label: "••••••••")

    assert_raises(T::Invalid) { owner_command("add_credential", params) }
    assert_not Credential.exists?(params.fetch("credential_id"))
    assert_empty HelperRequest.where(workspace_id: @scenario.workspace_id)
  end

  test "an API token of a login provider is invalid" do
    params = body(kind: "api_token", provider: "claude", masked_label: "••••••••")

    assert_raises(T::Invalid) { owner_command("add_credential", params) }
    assert_not Credential.exists?(params.fetch("credential_id"))
    assert_empty HelperRequest.where(workspace_id: @scenario.workspace_id)
  end

  test "a second token with the same name and provider is duplicate_name while the first still runs" do
    params = body(kind: "api_token", provider: "openrouter", name: "Made-up twin", masked_label: "••••••••")
    add_token(params)
    second = params.merge("credential_id" => SecureRandom.uuid)

    assert_refused("duplicate_name", owner_command("add_credential", second))
    assert_not Credential.exists?(second.fetch("credential_id"))
    assert_equal 1, HelperRequest.where(workspace_id: @scenario.workspace_id).count
  end

  test "a repeat of a token add key answers the same ids without another request or event" do
    key = new_key
    params = body(kind: "api_token", provider: "openai_api", masked_label: "••••••••")
    first = add_token(params, key: key)

    written = events_written do
      repeat = assert_completed(owner_command("add_credential", params, key: key))
      assert_equal first.result, repeat.result
    end

    assert_empty written
    assert_equal 1, Credential.where(workspace_id: @scenario.workspace_id).count
    assert_equal 1, HelperRequest.where(workspace_id: @scenario.workspace_id).count
  end

  test "a login of an API provider is invalid" do
    assert_raises(T::Invalid) { owner_command("add_credential", body(provider: "openrouter")) }
  end

  %w[claude codex gemini grok].each do |provider|
    test "multiple #{provider} logins are valid, also while the first add still runs" do
      first = assert_completed(owner_command("add_credential", body(provider: provider, name: "Made-up #{provider} 1")))
      second = assert_completed(owner_command("add_credential", body(provider: provider, name: "Made-up #{provider} 2")))

      assert_not_equal first.result.fetch("credential_id"), second.result.fetch("credential_id")
      assert_equal 2, Credential.where(workspace_id: @scenario.workspace_id, provider: provider).count
    end
  end

  test "an id that is already a credential is invalid" do
    taken = @scenario.credential(provider: "codex")

    assert_raises(T::Invalid) { owner_command("add_credential", body(id: taken.id, name: "Made-up new name")) }
    assert_equal "codex", taken.reload.provider
  end

  test "FR-064: Add sets single_login from the provider descriptor" do
    added = { "claude" => "login", "codex" => "login", "grok" => "login", "gemini" => "login", "grok_api" => "api_token" }
      .to_h do |provider, kind|
        id = SecureRandom.uuid
        masked = kind == "api_token" ? "••••••••" : nil
        assert_completed(owner_command("add_credential", body(id: id, kind: kind, provider: provider, masked_label: masked)))
        [ provider, Credential.find(id).single_login ]
      end

    assert_equal({ "claude" => false, "codex" => false, "grok" => false, "gemini" => false, "grok_api" => false }, added)
  end

  test "FR-064: a second login of a single-login descriptor is invalid (also while pending) and blocked by the database" do
    with_single_login_provider("grok") do
      id = SecureRandom.uuid
      assert_completed(owner_command("add_credential", body(id: id, provider: "grok", name: "Made-up Grok")))
      assert_equal true, Credential.find(id).single_login

      pending_error = assert_raises(T::Invalid) do
        owner_command("add_credential", body(provider: "grok", name: "Made-up other Grok"))
      end
      assert_includes pending_error.message, "A Mac holds one Grok login"
      assert_includes pending_error.message, "Open the unfinished login in Credentials."

      db_error = without_existing_login_check do
        assert_raises(T::Invalid) { owner_command("add_credential", body(provider: "grok", name: "Made-up db Grok")) }
      end
      assert_equal "A Mac holds one Grok login", db_error.message
      assert_equal 1, Credential.where(workspace_id: @scenario.workspace_id, provider: "grok").count
    end
  end

  test "FR-064: a provider that is not single-login still takes several logins without the application's check" do
    without_existing_login_check do
      %w[codex gemini grok].each do |provider|
        2.times { |n| assert_completed(owner_command("add_credential", body(provider: provider, name: "Made-up #{provider} #{n}"))) }
      end
    end

    %w[codex gemini grok].each do |provider|
      assert_equal 2, Credential.where(workspace_id: @scenario.workspace_id, provider: provider).count
    end
  end

  test "a removed credential id cannot be used for a new account" do
    removed = @scenario.credential(provider: "codex")
    assert_completed(owner_command("remove_credential", { "id" => removed.id }))

    assert_raises(T::Invalid) { owner_command("add_credential", body(id: removed.id)) }
    assert_not Credential.exists?(removed.id)
  end

  test "Retry after a failed add sends the same id again with a new key" do
    id = SecureRandom.uuid
    first = assert_completed(owner_command("add_credential", body(id: id)))
    assert_completed(helper_command("report_request_result",
      { "id" => first.result.fetch("helper_request_id"), "result" => result_body(outcome: "failed",
        checks: [ check("tool_installed", passed: false, failure: "not_installed") ]) }))
    assert_nil Credential.find(id).last_verified_at

    retry_outcome = assert_completed(owner_command("add_credential", body(id: id)))

    assert_not_equal id, retry_outcome.result.fetch("credential_id")
    assert Credential.exists?(retry_outcome.result.fetch("credential_id"))
  end

  # Milestone 3 plan HE-5: Add credential sets strength rank 1 when the
  # request names none, and keeps the model the request carries.
  # FR-082, ADR 0024 item 7: a token now takes a model from its provider's
  # catalog snapshot, so a listed one is accepted (below) and only an
  # unlisted one is refused here.
  test "login Add refuses unlisted models and nonempty efforts, and token Add refuses an unlisted model and any effort" do
    [ body(model: "made-up-model"), body(model: "claude-opus-5-5", effort: "high"),
      body(kind: "api_token", provider: "claude_api", masked_label: "••••••••", model: "claude-haiku-5-5"),
      body(kind: "api_token", provider: "claude_api", masked_label: "••••••••", effort: "high") ].each do |fields|
      assert_raises(T::Invalid) { owner_command("add_credential", fields) }
    end

    assert_empty Credential.where(workspace_id: scenario.workspace_id)
    assert_empty HelperRequest.where(workspace_id: scenario.workspace_id)
  end

  # FR-077, FR-082, ADR 0024 items 7 and 17.
  test "a token Add keeps a priced catalog model that takes tools and its per-run spend ceiling" do
    id = SecureRandom.uuid
    assert_completed(owner_command("add_credential", body(id: id, kind: "api_token", provider: "openrouter",
      masked_label: "••••••••", model: "anthropic/claude-sonnet-5.5", run_spend_ceiling: "2.00")))

    credential = Credential.find(id)
    assert_equal [ "anthropic/claude-sonnet-5.5", BigDecimal("2") ], [ credential.model, credential.run_spend_ceiling ]
  end

  test "a token Add with neither model nor ceiling still adds it, as the app before phase 2a sends it" do
    id = SecureRandom.uuid
    assert_completed(owner_command("add_credential", body(id: id, kind: "api_token", provider: "openrouter",
      masked_label: "••••••••")))

    assert_equal [ nil, nil ], Credential.find(id).attributes.values_at("model", "run_spend_ceiling")
  end

  test "a run spend ceiling must be a decimal more than zero, and only a token takes one" do
    token = { kind: "api_token", provider: "openrouter", masked_label: "••••••••", model: "anthropic/claude-sonnet-5.5" }
    [ body(**token, run_spend_ceiling: "0"), body(**token, run_spend_ceiling: "0.000000"),
      body(**token, run_spend_ceiling: "-1"), body(**token, run_spend_ceiling: "two"),
      body(**token, run_spend_ceiling: 2), body(**token, run_spend_ceiling: "100000000"),
      body(model: "claude-opus-5-5", run_spend_ceiling: "2.00") ].each do |fields|
      assert_raises(T::Invalid, fields.inspect) { owner_command("add_credential", fields) }
    end

    assert_empty Credential.where(workspace_id: scenario.workspace_id)
  end

  test "a token model the snapshot lists for another provider is refused" do
    assert_raises(T::Invalid) do
      owner_command("add_credential", body(kind: "api_token", provider: "openrouter", masked_label: "••••••••",
        model: "claude-sonnet-5-5", run_spend_ceiling: "2.00"))
    end
  end

  test "a request with no strength rank adds the login with rank 1 and the model it names" do
    id = SecureRandom.uuid
    assert_completed(owner_command("add_credential", body(id: id, model: "claude-opus-5-5")))

    assert_equal [ 1, "claude-opus-5-5", nil ], Credential.find(id).attributes.values_at("strength_rank", "model", "effort")
  end

  # The contract's words for AddCredentialRequest: a null model is the
  # tool's own default, and the server fills in nothing, the catalog's
  # default_model included.
  test "a login added with no model keeps none: the server fills in no catalog default" do
    refute_nil Leverage::Contract.models.fetch("providers").find { |entry| entry.fetch("provider") == "claude" }
      .fetch("default_model")
    id = SecureRandom.uuid
    assert_completed(owner_command("add_credential", body(id: id, model: nil)))

    assert_nil Credential.find(id).model
  end

  private

  # Passes over Add's own check for an existing login, so that only the
  # database stands between a workspace and a second single-login login.
  def without_existing_login_check
    entry = Leverage::Transitions::Entries::AddCredential
    original = entry.instance_method(:existing_login?)
    entry.define_method(:existing_login?) { |_ctx| false }
    yield
  ensure
    entry.define_method(:existing_login?, original)
    entry.send(:private, :existing_login?)
  end

  def with_single_login_provider(provider)
    @contract = Dir.mktmpdir("contract")
    FileUtils.cp_r("#{Rails.root.join("contract")}/.", @contract)
    path = Pathname.new(@contract).join("providers/#{provider}.json")
    data = JSON.parse(path.read)
    data["single_login"] = true
    path.write(JSON.pretty_generate(data))
    Leverage::Contract.root = @contract
    yield
  ensure
    Leverage::Contract.root = nil
  end

  def add_token(params, **options)
    assert_completed(owner_command("add_credential", params, **options))
  rescue T::Invalid
    flunk "Add rejected a token with the fixed mask and a matching provider"
  end
end
