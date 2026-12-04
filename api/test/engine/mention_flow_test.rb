require "test_helper"
require_relative "entries/gated_flow_support"
require_relative "reply_isolation_off"

class MentionFlowTest < ActiveSupport::TestCase
  include GatedFlowSupport
  include ReplyIsolationOff

  setup do
    use_scenario
    @seat = scenario.seat
    @other = scenario.seat
  end

  def declare(seat)
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
  end

  def post(text, *seats, **extra)
    assert_completed owner_command("post_chat_message", { "text" => text, "mentioned_seat_ids" => seats.map(&:id) }.merge(extra.stringify_keys))
  end

  def start(seat, id)
    assert_completed(seat_command(seat, "start_mention", { "id" => id })).result.fetch("attempt_id")
  end

  test "two mentioned builders each reply once while keeping their work and another seat cannot start their attempt" do
    [ @seat, @other ].each { |seat| declare(seat) }
    held = scenario.task(state: "working", builder: @seat)
    lease = held.lease_due_at
    result = post("  Please check this.  ", @seat, @other).result
    ids = result.fetch("mention_ids")
    assert_equal "Please check this.", ChatMessage.find(result.fetch("message_id")).text
    assert_equal ids.first, Leverage::Reads::NextItem.call(@seat).fetch("id")
    assert_refused "forbidden", seat_command(@other, "start_mention", { "id" => ids.first })
    [ @seat, @other ].zip(ids).each do |seat, id|
      attempt = start(seat, id)
      assert_refused "invalid_state", seat_command(seat, "start_mention", { "id" => id })
      body = { "id" => id, "attempt_id" => attempt, "text" => " Checked. " }
      key = new_key
      reply = assert_completed(seat_command(seat, "reply_to_mention", body, key: key))
      assert_empty events_written { assert_equal reply.result, assert_completed(seat_command(seat, "reply_to_mention", body, key: key)).result }
      assert_refused "invalid_state", seat_command(seat, "reply_to_mention", body)
      assert_equal "replied", MentionAttempt.find(attempt).ending
    end
    assert_equal [ lease, @seat.id ], held.reload.values_at(:lease_due_at, :holder_seat_id)
    assert_equal 3, ChatMessage.where(workspace_id: scenario.workspace_id).count
  end

  test "an undeclared or paused seat or a paused billing project cannot start a mention" do
    project = scenario.project
    task = scenario.task(project: project)
    id = post("Please check.", @seat, task_id: task.id).result.fetch("mention_ids").sole
    assert_nil Leverage::Mentions.offer(@seat)
    refute_equal "mention", Leverage::Reads::NextItem.call(@seat).fetch("kind")
    assert_refused "invalid_state", seat_command(@seat, "start_mention", { "id" => id })
    declare(@seat)
    assert_equal id, Leverage::Mentions.offer(@seat)
    @seat.update!(paused: true)
    assert_refused "invalid_state", seat_command(@seat, "start_mention", { "id" => id })
    @seat.update!(paused: false)
    assert_completed owner_command("pause_project", { "id" => project.id })
    refute_equal "mention", Leverage::Reads::NextItem.call(@seat).fetch("kind")
    assert_refused "invalid_state", seat_command(@seat, "start_mention", { "id" => id })
  end

  # FR-131: an app-run seat replies only on a harness with reply isolation.
  # Every shipping harness is best-effort, so the refusal is tested on a copy
  # of the contract that takes it from Antigravity and Grok: the server then
  # neither offers nor starts a mention for an app-run seat on them, even one
  # that declared mention. A seat that connects on its own answers through
  # its own client.
  test "FR-131: an app-run seat on a harness without reply isolation is neither offered nor started a mention" do
    gemini = scenario.seat(credential: scenario.credential(provider: "gemini"))
    grok = scenario.seat(credential: scenario.credential(provider: "grok"))
    claude = scenario.seat(credential: scenario.credential(provider: "claude", name: "Second"))
    own = scenario.seat(provider: "gemini")
    seats = [ gemini, grok, claude, own ]
    seats.each { |seat| declare(seat) }
    assert seats.all? { |seat| Leverage::Mentions.capable?(seat) }, "all five shipping harnesses are best-effort"
    ids = post("Please check.", *seats).result.fetch("mention_ids")
    without_reply_isolation("agy", "grok") { refused_and_allowed(seats, ids) }
  end

  def refused_and_allowed(seats, ids)
    gemini, grok, claude, own = seats
    [ gemini, grok ].zip(ids).each do |seat, id|
      assert_not Leverage::Mentions.capable?(seat), seat.provider
      assert_nil Leverage::Mentions.offer(seat), seat.provider
      assert_refused "invalid_state", seat_command(seat, "start_mention", { "id" => id })
    end
    [ claude, own ].zip(ids.last(2)).each do |seat, id|
      assert Leverage::Mentions.capable?(seat), seat.provider
      assert_equal id, Leverage::Mentions.offer(seat)
      start(seat, id)
    end
    mentions = Mention.where(id: ids).to_a
    rows = Leverage::Reads::MentionStatuses.new(scenario.workspace_id, mentions).rows(mentions)
    replies = rows.to_h { |row| [ row.fetch(:seat_id), row.fetch(:can_reply) ] }
    assert_equal({ gemini.id => false, grok.id => false, claude.id => true, own.id => true }, replies)
  end

  test "late usage charges the original project once, runs its budget policy and appears as replying in Analytics" do
    declare(@seat)
    project = scenario.project(budget: 1)
    target = scenario.task(project: project)
    working = scenario.task(state: "working", builder: @seat)
    working.update!(budget_cap: 1)
    lease = working.lease_due_at
    scenario.rule(key: "project_budget_pause", origin: "shipped")
    id = post("Please review.", @seat, task_id: target.id).result.fetch("mention_ids").sole
    attempt = start(@seat, id)
    assert_completed owner_command("change_task_project", { "id" => target.id, "project_id" => nil })
    assert_completed owner_command("withdraw_mention", { "id" => id })
    params = { "id" => id, "attempt_id" => attempt, "tokens" => 23, "spend" => 1.25 }
    assert_refused "forbidden", seat_command(@other, "report_mention_cost", params)
    key = new_key
    events = events_written { assert_completed seat_command(@seat, "report_mention_cost", params, key: key) }
    cost = events.find { |event| event.type == "cost.reported" }
    assert_equal [ "mention_attempt", attempt, project.id, nil, nil ], cost.values_at(:subject_kind, :subject_id, :project_id, :task_id, :round)
    assert_equal false, cost.payload.fetch("run_ceiling_reached")
    refute MentionAttempt.find(attempt).run_ceiling_reached
    assert_empty events_written { assert_completed seat_command(@seat, "report_mention_cost", params, key: key) }
    assert_refused "invalid_state", seat_command(@seat, "report_mention_cost", params)
    assert project.reload.paused
    assert_equal 1.25, project.spent
    assert_equal [ 0, lease ], working.reload.values_at(:spent, :lease_due_at)
    assert_equal 0, target.reload.spent
    spend = Leverage::Reads::Analytics.call(scenario.workspace_id, period: "last_7_days", time_zone: "UTC", project_id: project.id).fetch(:spend)
    assert_equal [ { work: "replying", tokens: 23, spend: 1.25 } ], spend.fetch(:by_work)
    assert_empty spend.fetch(:top_tasks)
  end

  test "sweep ends an attempt at its deadline and Ask again starts a separate attempt" do
    declare(@seat)
    id = post("Please review.", @seat).result.fetch("mention_ids").sole
    old = MentionAttempt.find(start(@seat, id))
    due = scenario.database_now - 1.second
    old.update!(opened_at: due - 10.minutes, ends_at: due)
    events = events_written { Leverage::Sweep.sweep_workspace(scenario.workspace_id) }
    timeout = events.find { |event| event.type == "mention.attempt_ended" }
    assert_equal [ due, nil, nil, "app" ], timeout.values_at(:effective_at, :command_id, :actor_id, :actor_kind)
    assert_equal "timed_out", old.reload.ending
    assert_refused "invalid_state", seat_command(@seat, "reply_to_mention", { "id" => id, "attempt_id" => old.id, "text" => "Late." })
    refute_equal "mention", Leverage::Reads::NextItem.call(@seat).fetch("kind")
    assert_completed owner_command("ask_mention_again", { "id" => id })
    fresh = start(@seat, id)
    refute_equal fresh, old.id
    assert_completed seat_command(@seat, "report_mention_cost", { "id" => id, "attempt_id" => old.id, "spend" => 1, "tokens" => 2 })
    assert_nil MentionAttempt.find(fresh).reported_at
    assert_nil MentionAttempt.find(fresh).ending
  end

  test "a failed run ends its attempt at once, the timer never fires for it and Ask again starts a separate attempt" do
    declare(@seat)
    task = scenario.task(state: "working", builder: @seat)
    lease = task.lease_due_at
    id = post("Please review.", @seat).result.fetch("mention_ids").sole
    attempt = MentionAttempt.find(start(@seat, id))
    params = { "id" => id, "attempt_id" => attempt.id }
    assert_refused "forbidden", seat_command(@other, "fail_mention", params)
    key = new_key
    written = events_written { assert_completed seat_command(@seat, "fail_mention", params, key: key) }
    assert_equal %w[mention.attempt_ended], written.map(&:type)
    ended = written.sole
    assert_equal [ 2, { "attempt_id" => attempt.id, "ending" => "failed" } ], [ ended.schema_version, ended.payload ]
    assert_equal [ "seat", @seat.id, key, nil ], ended.values_at(:actor_kind, :actor_id, :command_id, :task_id)
    assert_equal ended.at, ended.effective_at
    assert_equal [ "failed", ended.at ], attempt.reload.values_at(:ending, :ended_at)
    assert_operator attempt.ended_at, :<, attempt.ends_at
    assert_equal [ "waiting", true ], Mention.find(id).values_at(:state, :rearm_required)
    assert_empty events_written { assert_completed seat_command(@seat, "fail_mention", params, key: key) }
    assert_refused "invalid_state", seat_command(@seat, "fail_mention", params)
    assert_refused "invalid_state", seat_command(@seat, "reply_to_mention", params.merge("text" => "Late."))
    refute_equal "mention", Leverage::Reads::NextItem.call(@seat).fetch("kind")
    assert_equal [ @seat.id, lease ], task.reload.values_at(:holder_seat_id, :lease_due_at)

    due = scenario.database_now - 1.second
    attempt.update_columns(opened_at: due - 10.minutes, ends_at: due)
    assert_empty events_written { Leverage::Sweep.sweep_workspace(scenario.workspace_id) }.select { |event| event.type == "mention.attempt_ended" }
    assert_equal "failed", attempt.reload.ending
    assert_completed seat_command(@seat, "report_mention_cost", params.merge("tokens" => 3, "spend" => 0.5))
    assert_completed owner_command("ask_mention_again", { "id" => id })
    fresh = start(@seat, id)
    refute_equal fresh, attempt.id
    assert_nil MentionAttempt.find(fresh).ending
    assert_refused "invalid_state", seat_command(@seat, "fail_mention", params)
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: 0).grep(/mention/)
  end

  test "a failure is refused for a withdrawn, replied or elapsed attempt" do
    declare(@seat)
    ids = 3.times.map { post("Please review.", @seat).result.fetch("mention_ids").sole }
    withdrawn, replied, elapsed = ids.map { |id| [ id, start(@seat, id) ] }
    assert_completed owner_command("withdraw_mention", { "id" => withdrawn.first })
    assert_completed seat_command(@seat, "reply_to_mention", { "id" => replied.first, "attempt_id" => replied.last, "text" => "Done." })
    due = scenario.database_now - 1.second
    MentionAttempt.find(elapsed.last).update_columns(opened_at: due - 10.minutes, ends_at: due)
    [ withdrawn, replied, elapsed ].each do |id, attempt|
      assert_empty events_written {
        assert_refused "invalid_state", seat_command(@seat, "fail_mention", { "id" => id, "attempt_id" => attempt })
      }
    end
    assert_equal "interrupted", MentionAttempt.find(withdrawn.last).ending
    assert_equal "replied", MentionAttempt.find(replied.last).ending
    assert_nil MentionAttempt.find(elapsed.last).ending
  end

  test "withdrawing an elapsed attempt records its timer deadline before the owner withdrawal" do
    declare(@seat)
    id = post("Please check the example.", @seat).result.fetch("mention_ids").sole
    attempt = MentionAttempt.find(start(@seat, id))
    deadline = attempt.ends_at
    clock = Leverage::WorkspaceLock.method(:clock)
    Leverage::WorkspaceLock.define_singleton_method(:clock) { deadline + 1.second }
    key = new_key
    written = events_written { assert_completed owner_command("withdraw_mention", { "id" => id }, key: key) }
    assert_equal %w[mention.attempt_ended mention.withdrawn], written.map(&:type)
    assert_equal [ "timed_out", deadline ], attempt.reload.values_at(:ending, :ended_at)
    assert_equal [ deadline, "app", nil, nil ], written.first.values_at(:effective_at, :actor_kind, :actor_id, :command_id)
    assert_equal [ "owner", key ], written.last.values_at(:actor_kind, :command_id)
    assert_equal [ "withdrawn", false ], Mention.find(id).values_at(:state, :rearm_required)
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  ensure
    Leverage::WorkspaceLock.define_singleton_method(:clock, clock) if clock
  end

  test "a reply's run ceiling is recorded on one attempt and never opens a task budget hold" do
    declare(@seat)
    task = scenario.task(state: "working", builder: @seat)
    lease = task.lease_due_at
    id = post("Please check the example.", @seat, task_id: task.id).result.fetch("mention_ids").sole
    attempt = start(@seat, id)
    assert_completed owner_command("withdraw_mention", { "id" => id })
    params = { "id" => id, "attempt_id" => attempt, "tokens" => 2, "spend" => 0.25, "run_ceiling_reached" => true }
    key = new_key
    written = events_written { assert_completed seat_command(@seat, "report_mention_cost", params, key: key) }
    assert_equal %w[cost.reported], written.map(&:type)
    event = written.sole
    assert_equal [ 2, { "tokens" => 2, "spend" => 0.25, "run_ceiling_reached" => true } ], [ event.schema_version, event.payload ]
    assert MentionAttempt.find(attempt).run_ceiling_reached
    assert_equal [ @seat.id, lease, 0 ], task.reload.values_at(:holder_seat_id, :lease_due_at, :spent)
    assert_empty Hold.where(task_id: task.id)
    assert_empty events_written { assert_completed seat_command(@seat, "report_mention_cost", params, key: key) }
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    MentionAttempt.transaction(requires_new: true) do
      MentionAttempt.find(attempt).update!(run_ceiling_reached: false)
      assert Leverage::Replay.diff(scenario.workspace_id).any? { |difference| difference.include?("run_ceiling_reached") }
      assert Leverage::LogAudit.call(scenario.workspace_id, after_seq: event.seq - 1).any? { |finding| finding.include?("run ceiling") }
      raise ActiveRecord::Rollback
    end
  end

  %w[change_seat remove_seat cancel delete_content delete_chat_message].each do |operation|
    test "#{operation} withdraws waiting and started mentions together and preserves posted replies" do
      declare(@seat)
      task = scenario.task(state: operation == "delete_content" ? "done" : "ready")
      received = 3.times.map do
        post("Please check.", @seat, task_id: task.id).result
      end
      waiting, active, replied = received.map { |post| post.fetch("mention_ids").sole }
      run = start(@seat, active)
      completed = start(@seat, replied)
      reply = assert_completed seat_command(@seat, "reply_to_mention", { "id" => replied, "attempt_id" => completed, "text" => "Already sent." })
      params = case operation
      when "change_seat" then { "id" => @seat.id, "enabled" => false }
      when "remove_seat" then { "id" => @seat.id }
      when "delete_content" then { "task_id" => task.id }
      when "cancel" then { "id" => task.id }
      when "delete_chat_message" then { "id" => received[1].fetch("message_id") }
      end
      assert_completed owner_command(operation, params)
      expected_wait = operation == "delete_chat_message" ? "waiting" : "withdrawn"
      assert_equal expected_wait, Mention.find(waiting).state
      assert_equal "withdrawn", Mention.find(active).state
      assert_equal "interrupted", MentionAttempt.find(run).ending
      assert_equal "replied", Mention.find(replied).state
      assert_equal "Already sent.", ChatMessage.find(reply.result.fetch("reply_id")).text
      assert_refused "invalid_state", seat_command(@seat, "reply_to_mention", { "id" => active, "attempt_id" => run, "text" => "Late." })
      assert_instance_of Leverage::Transitions::Refusal, Leverage::Reads::MentionMaterial.call(@seat, active, run)
    end
  end

  test "task mention replies bypass the comment renewal rule and chat stays out of the briefing" do
    declare(@seat)
    project = scenario.project
    task = scenario.task(state: "working", builder: @seat, project: project)
    scenario.rule(key: "comment_renews_claim", origin: "shipped")
    before = Leverage::Briefing.response(task, seat: @seat)
    post("A private room sentence", @other, task_id: task.id)
    assert_equal before, Leverage::Briefing.response(task.reload, seat: @seat)
    posted = assert_completed owner_command("add_comment", { "id" => task.id, "text" => "Please check.", "mentioned_seat_ids" => [ @seat.id ] })
    id = posted.result.fetch("mention_ids").sole
    run = start(@seat, id)
    lease = task.reload.lease_due_at
    events = events_written do
      assert_completed seat_command(@seat, "reply_to_mention", { "id" => id, "attempt_id" => run, "text" => "Only on the task." })
    end
    assert_equal %w[comment.added mention.replied], events.map(&:type)
    assert_equal lease, task.reload.lease_due_at
    refute ChatMessage.where(workspace_id: scenario.workspace_id, text: "Only on the task.").exists?
  end
end
