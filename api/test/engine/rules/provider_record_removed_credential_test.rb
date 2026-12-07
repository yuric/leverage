require "test_helper"
require_relative "../entries/jobs_support"

# The providers that have built a task keep the provider of a credential
# the owner removed (PRD Shipped rules, the provider rule; the release
# acceptance line "including a provider the work reached by handoff").
# Remove deletes the credential's row (CR-32), and no event names a
# provider, so the record reads a removed credential's provider from its
# Add's run_add_checks request, which Remove keeps.
class ProviderRecordRemovedCredentialTest < ActiveSupport::TestCase
  include JobsSupport

  setup { use_scenario(lease_length_seconds: 3600) }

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
    built(@builder, [ @claude, @codex, @gemini ])
  end

  # A task the builder claims on the first credential and that is handed
  # off to each next one by a limit while the builder holds it (Working),
  # then submitted. The builder's run ends on its own credential.
  def built(builder, credentials)
    task = scenario.task(state: "working", builder: builder)
    assert_equal credentials.first.id, task.credential_id
    credentials.each_cons(2) do |from, to|
      assert_completed report_limit(from, builder, task: task, reset_at: from_now(3600))
      assert_equal to.id, task.reload.credential_id, "the work is handed off while the builder holds the task"
      scenario.run(builder, on: to)
    end
    assert_completed seat_command(builder, "acknowledge_briefing", { "id" => task.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task.reload, seat: builder) })
    criterion = Criterion.find_by!(task_id: task.id, kind: "build")
    assert_completed seat_command(builder, "pass_criterion", { "id" => task.id, "cid" => criterion.id,
      "evidence" => { "kind" => "link", "value" => "https://example.test/made-up-proof" } })
    assert_completed seat_command(builder, "submit", { "id" => task.id, "handoff_note" => "A made-up note.",
      "work_reference" => nil })
    scenario.run(builder)
    assert_equal "in_review", task.reload.state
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

  # The handoff path reads the same record (Handoff.continue_or_hold,
  # Candidates.passes_for_work?, Gating.provider_allowed?): a reviewer of
  # another provider that meets a limit never continues on a login of the
  # removed builder's provider. The reviewer is connected and claims the
  # review through the commands, so "No reviewer is eligible" follows as
  # in use.
  test "a reviewer's limit never hands the review to a login of a removed builder's provider" do
    task = handed_off_task
    grok = add_login("grok", "Made-up Grok")
    codex_two = add_login("codex", "Made-up Codex Two")
    assert_completed remove(@codex)
    item = no_reviewer_item(task)
    assert_equal "open", item&.state, "no seat may review once the Grok login is added"

    connected = assert_completed(owner_command("connect_seat", { "name" => "Made-up reviewer", "role" => "reviewer",
      "provider" => nil, "model" => nil, "effort" => nil, "strength_rank" => nil, "credential_id" => grok.id }))
    assert_equal "resolved", item.reload.state
    reviewer = scenario.run(Seat.find(connected.result.fetch("seat_id")))
    assert_completed seat_command(reviewer, "claim_review")
    review = Review.find_by!(task_id: task.id, verdict: nil)
    assert_equal [ reviewer.id, grok.id ], review.attributes.values_at("reviewer_seat_id", "credential_id")

    written = events_written { assert_completed(report_limit(grok, reviewer, review: review, reset_at: from_now(900))) }

    assert_equal %w[credential.limit_reached review.released inbox.opened job.queued], written.map(&:type)
    assert_empty written.select { |event| event.type == "credential.switched" }
    assert_equal [ nil, grok.id ], review.reload.attributes.values_at("reviewer_seat_id", "credential_id")
    refute_equal codex_two.id, review.credential_id
    reopened = no_reviewer_item(task)
    refute_equal item.id, reopened.id
    assert_equal "open", reopened.state
  end

  def no_reviewer_item(task)
    InboxItem.where(workspace_id: scenario.workspace_id, about_id: task.id, kind: "no_reviewer_eligible")
      .order(:opened_at, :created_at).last
  end

  # The seat's own provider counts only for a seat that held the task with
  # no credential. Remove clears a removed seat's credential_id (CR-32), so
  # the seat's row cannot say it had one: a seat that built on Claude,
  # was re-pointed to Codex, and was removed with the Codex login adds no
  # provider that never built (V116).
  test "a builder re-pointed to another provider and removed with its login adds no provider that never built" do
    scenario.with_shipped_rules
    claude = add_login("claude", "Made-up Claude")
    codex = add_login("codex", "Made-up Codex")
    builder = scenario.seat(credential: claude)
    task = built(builder, [ claude ])
    scenario.append("review.failed", task: task, subject: Review.where(task_id: task.id).order(:round).last,
      actor_kind: "seat", actor_id: scenario.seat(role: "reviewer").id,
      payload: { failed_criterion_ids: [], failed_rule_check_id: nil, lease_seat_id: builder.id, wait_cause: nil })
    assert_equal %w[anthropic], groups(task)

    assert_completed owner_command("change_seat", { "id" => builder.id, "credential_id" => codex.id,
      "model" => "gpt-6.2-sol" })
    assert_equal "codex", builder.reload.provider
    assert_completed owner_command("remove_seat", { "id" => builder.id })
    assert_completed remove(codex)

    assert_nil builder.reload.credential_id
    assert_equal %w[anthropic], groups(task)
    assert Leverage::Rules::ProviderRule.allowed?(task.id, "codex")
    refute Leverage::Rules::ProviderRule.allowed?(task.id, "claude")
  end

  # The other side of the same rule: a seat that connects on its own has no
  # login and never gets one (change_seat), so a lease it holds after a
  # build on a credential still counts its own provider.
  test "a self-connected seat leased after a build on a credential counts its own provider" do
    scenario.with_shipped_rules
    claude = add_login("claude", "Made-up Claude")
    builder = scenario.seat(credential: claude)
    task = built(builder, [ claude ])
    prompt = scenario.seat(provider: "gemini", credential: nil)
    scenario.append("review.failed", task: task, subject: Review.where(task_id: task.id).order(:round).last,
      actor_kind: "seat", actor_id: scenario.seat(role: "reviewer").id,
      payload: { failed_criterion_ids: [], failed_rule_check_id: nil, lease_seat_id: prompt.id, wait_cause: nil })

    assert_nil prompt.reload.credential_id
    assert_equal %w[anthropic google], groups(task)
    refute Leverage::Rules::ProviderRule.allowed?(task.id, "gemini")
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
      params: { "provider" => "codex", "credential_kind" => "login" }, result: result_body)
    builder = scenario.seat(credential: claude)
    task = scenario.task(state: "in_review", builder: builder)
    scenario.append("credential.switched", task: task, subject: codex,
      payload: { from_credential_id: claude.id, model: nil, seat_id: builder.id, review_id: nil, job_id: nil })
    scenario.append("credential.removed", subject: codex)
    codex.destroy!

    assert_equal %w[anthropic openai], groups(task)
    refute Leverage::Rules::ProviderRule.allowed?(task.id, "codex")
  end

  # A failed Add of a token deletes its row, and its id may then be added
  # again under another provider (add_credential refuses only an id with a
  # row, a removal, or an Add that Remove ended). The record reads the Add
  # whose checks passed.
  test "an id whose first Add failed under another provider keeps the provider of the Add that passed" do
    scenario.with_shipped_rules
    claude = add_login("claude", "Made-up Claude")
    id = SecureRandom.uuid
    failed = assert_completed(owner_command("add_credential",
      { "credential_id" => id, "kind" => "api_token", "provider" => "grok_api", "name" => "Made-up Grok token",
        "masked_label" => "••••••••", "model" => nil, "effort" => nil, "strength_rank" => nil }))
    assert_completed helper_command("report_request_result", { "id" => failed.result.fetch("helper_request_id"),
      "result" => result_body(checks: [ check("token_works", passed: false, failure: "rejected") ]) })
    refute Credential.exists?(id)
    added = assert_completed(owner_command("add_credential",
      { "credential_id" => id, "kind" => "login", "provider" => "codex", "name" => "Made-up Codex",
        "masked_label" => nil, "model" => nil, "effort" => nil, "strength_rank" => nil }))
    assert_completed helper_command("report_request_result",
      { "id" => added.result.fetch("helper_request_id"), "result" => result_body })
    codex = Credential.find(id)
    gemini = add_login("gemini", "Made-up Gemini")
    task = built(scenario.seat(credential: claude), [ claude, codex, gemini ])
    openai = Credential.where(workspace_id: scenario.workspace_id, provider: %w[codex openai_api])
    assert_equal [ codex.id ], openai.pluck(:id), "the task's only OpenAI record"

    assert_completed remove(codex)

    assert_equal 2, HelperRequest.where(kind: "run_add_checks", credential_id: id).count
    assert_equal %w[anthropic openai google], groups(task)
    refute Leverage::Rules::ProviderRule.allowed?(task.id, "codex")
    assert Leverage::Rules::ProviderRule.allowed?(task.id, "grok_api")
  end

  # The same rows, with the failed Adds finished after the one that passed,
  # so that they sort last: a token Add whose checks failed, and one an
  # earlier version marked finished with a failed check. Neither is read.
  test "a failed Add of the same id is never read, in any row order" do
    scenario.with_shipped_rules
    claude = scenario.credential(provider: "claude")
    codex = scenario.credential(provider: "codex")
    passed_at = scenario.database_now
    scenario.helper_request(kind: "run_add_checks", credential: codex, state: "finished", at: passed_at,
      params: { "provider" => "codex", "credential_kind" => "login" }, result: result_body)
    failed = [ "grok_api", "failed", 60 ], [ "gemini_api", "finished", 120 ]
    failed.each do |provider, state, later|
      scenario.helper_request(kind: "run_add_checks", credential: codex, state: state, at: passed_at + later,
        params: { "provider" => provider, "credential_kind" => "api_token" },
        result: result_body(checks: [ check("token_works", passed: false, failure: "rejected") ]))
    end
    builder = scenario.seat(credential: claude)
    task = scenario.task(state: "in_review", builder: builder)
    scenario.append("credential.switched", task: task, subject: codex,
      payload: { from_credential_id: claude.id, model: nil, seat_id: builder.id, review_id: nil, job_id: nil })
    scenario.append("credential.removed", subject: codex)
    codex.destroy!

    assert_equal %w[anthropic openai], groups(task)
    assert Leverage::Rules::ProviderRule.allowed?(task.id, "grok")
    assert Leverage::Rules::ProviderRule.allowed?(task.id, "gemini")
  end
end
