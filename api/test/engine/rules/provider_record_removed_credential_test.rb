require "test_helper"
require_relative "../entries/accounts_support"

# The providers that have built a task keep the provider of a credential
# the owner removed (PRD Shipped rules, the provider rule; the release
# acceptance line "including a provider the work reached by handoff").
# Remove deletes the credential's row (CR-32), and no event names a
# provider, so the record reads a removed credential's provider from its
# Add's run_add_checks request, which Remove keeps.
class ProviderRecordRemovedCredentialTest < ActiveSupport::TestCase
  include AccountsSupport

  setup { use_scenario }

  # A login added the way the owner adds one: add_credential, then every
  # check passed.
  def add_login(provider, name)
    added = assert_completed(owner_command("add_credential",
      { "credential_id" => SecureRandom.uuid, "kind" => "login", "provider" => provider, "name" => name,
        "masked_label" => nil, "model" => nil, "effort" => nil, "strength_rank" => nil }))
    assert_completed helper_command("report_request_result",
      { "id" => added.result.fetch("helper_request_id"), "result" => result_body })
    Credential.find(added.result.fetch("credential_id"))
  end

  # A task awaiting review whose build work went Claude, then Codex, then
  # Gemini, by handoff. The builder's seat is back on Claude and the task
  # records Gemini, so Codex is the one credential Remove accepts.
  def handed_off_task(off: [])
    scenario.with_shipped_rules(off: off)
    @claude = add_login("claude", "Made-up Claude")
    @codex = add_login("codex", "Made-up Codex")
    @gemini = add_login("gemini", "Made-up Gemini")
    @builder = scenario.seat(credential: @claude)
    task = scenario.task(state: "in_review", builder: @builder)
    scenario.append("credential.switched", task: task, subject: @codex,
      payload: { from_credential_id: @claude.id, model: nil, seat_id: @builder.id, review_id: nil, job_id: nil })
    scenario.append("credential.switched", task: task, subject: @gemini,
      payload: { from_credential_id: @codex.id, model: nil, seat_id: @builder.id, review_id: nil, job_id: nil })
    task.update!(credential_id: @gemini.id)
    task
  end

  def groups(task) = Leverage::Rules::ProviderRecord.groups(task.id)
  def remove(credential) = owner_command("remove_credential", { "id" => credential.id })

  test "removing a middle builder's credential keeps its provider refused" do
    task = handed_off_task
    assert_equal %w[anthropic openai google], groups(task)

    assert_completed remove(@codex)

    refute Credential.exists?(@codex.id)
    assert_equal %w[anthropic openai google], groups(task)
    refute Leverage::Rules::ProviderRule.allowed?(task.id, "codex")
    reviewer = scenario.seat(role: "reviewer", credential: add_login("codex", "Made-up Codex Two"))
    assert Leverage::Rules::ProviderRule.refuses?(reviewer, task.reload)
  end

  test "removing the first builder's credential keeps its provider refused" do
    task = handed_off_task
    @builder.update!(credential_id: @codex.id, run_credential_id: @codex.id)

    assert_completed remove(@claude)

    assert_equal %w[anthropic openai google], groups(task)
    refute Leverage::Rules::ProviderRule.allowed?(task.id, "claude")
    assert Leverage::Rules::ProviderRule.allowed?(task.id, "grok")
  end

  test "the last builder's credential stays in use while the task is open, and keeps its provider once removed" do
    task = handed_off_task
    assert_refused "credential_in_use", remove(@gemini)

    task.update!(state: "done")
    assert_completed remove(@gemini)

    assert_equal %w[anthropic openai google], groups(task)
    refute Leverage::Rules::ProviderRule.allowed?(task.id, "gemini")
  end

  test "a login of the removed provider added again is still refused, and the provider counts once" do
    task = handed_off_task
    assert_completed remove(@codex)
    again = add_login("codex", "Made-up Codex")

    refute_equal @codex.id, again.id
    assert_equal %w[anthropic openai google], groups(task)
    reviewer = scenario.seat(role: "reviewer", credential: again)
    assert Leverage::Rules::ProviderRule.refuses?(reviewer, task.reload)
  end

  test "with the provider rule off a reviewer of the removed provider may review" do
    task = handed_off_task(off: [ "different_provider_review" ])
    assert_completed remove(@codex)

    assert_equal %w[anthropic openai google], groups(task)
    assert Leverage::Rules::ProviderRule.allowed?(task.id, "codex")
    reviewer = scenario.seat(role: "reviewer", credential: add_login("codex", "Made-up Codex Two"))
    refute Leverage::Rules::ProviderRule.refuses?(reviewer, task.reload)
  end

  # The scenario writes the handoff's events itself, so the audit reads
  # only what Remove and the commands after it wrote.
  test "the log still replays and passes its audit after the removal" do
    task = handed_off_task
    start = scenario.workspace.reload.last_seq
    assert_completed remove(@codex)
    add_login("codex", "Made-up Codex Two")

    assert_equal %w[anthropic openai google], groups(task)
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: start)
  end

  # A database where Remove ran before this change holds the same rows:
  # the credential.removed event, no credentials row, and the Add's
  # run_add_checks request, which Remove has never deleted. The record is
  # read when asked, so it gives the right answer there with no migration.
  test "a removal already in the database before the change is read the same way" do
    scenario.with_shipped_rules
    claude = scenario.credential(provider: "claude")
    codex = scenario.credential(provider: "codex")
    scenario.helper_request(kind: "run_add_checks", credential: codex, state: "finished",
      params: { "provider" => "codex", "credential_kind" => "login" })
    builder = scenario.seat(credential: claude)
    task = scenario.task(state: "in_review", builder: builder)
    scenario.append("credential.switched", task: task, subject: codex,
      payload: { from_credential_id: claude.id, model: nil, seat_id: builder.id, review_id: nil, job_id: nil })
    scenario.append("credential.removed", subject: codex)
    codex.destroy!

    assert_equal %w[anthropic openai], groups(task)
    refute Leverage::Rules::ProviderRule.allowed?(task.id, "codex")
  end
end
