require "test_helper"
require_relative "../db/rows"

class DirectingLogAuditTest < ActiveSupport::TestCase
  include DbRows

  START = Time.utc(2026, 11, 25, 9).freeze

  test "mention spending stays on its captured project and the mentioned seat can report each attempt once" do
    opened = open_mention
    later_project = insert("projects", workspace_id: workspace, name: "The task's later project")
    sql("UPDATE tasks SET project_id = $2 WHERE id = $1", opened[:task], later_project)
    write("task.changed", 15, subject: [ nil, nil ], actor: [ "owner", user ], task_id: opened[:task], project_id: later_project,
      payload: { priority: "normal", project_id: later_project, budget_cap: nil })
    expired = expire(opened)
    spent = write("cost.reported", 620, subject: [ "mention_attempt", opened[:attempt] ], project_id: opened[:project],
      actor: [ "seat", opened[:seat] ], payload: { tokens: 7, spend: 0.01 })
    assert_empty audit, audit.join("\n")

    write("cost.reported", 630, subject: [ "mention_attempt", opened[:attempt] ], project_id: later_project,
      actor: [ "seat", seat ], payload: { tokens: 9, spend: 0.02 })
    findings = audit(after_seq: find(spent).seq)
    assert finding?(findings, "mention cost", "already reported")
    assert finding?(findings, "mention cost", "captured project")
    assert finding?(findings, "mention cost", "mentioned seat")
    assert_operator find(expired).seq, :<, find(spent).seq
  end

  test "the expiry belongs to its attempt and an old attempt cannot reply after rearming" do
    opened = open_mention
    expire(opened)
    write("mention.rearmed", 620, subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      payload: { attempt_id: opened[:attempt] }, project_id: opened[:project])
    next_attempt = SecureRandom.uuid
    write("mention.started", 630, subject: [ "mention", opened[:mention] ], actor: [ "seat", opened[:seat] ],
      payload: { attempt_id: next_attempt, credential_id: nil }, project_id: opened[:project])
    key = SecureRandom.uuid
    reply = SecureRandom.uuid
    post = write("chat.message_posted", 640, subject: [ "chat_message", reply ], actor: [ "seat", opened[:seat] ],
      key: key, payload: { task_id: nil, reply_to_mention_id: opened[:mention] })
    write("mention.replied", 640, subject: [ "mention", opened[:mention] ], actor: [ "seat", opened[:seat] ],
      key: key, project_id: opened[:project], cause_id: post,
      payload: { attempt_id: opened[:attempt], reply_chat_message_id: reply, reply_comment_id: nil })
    assert finding?(audit, "mention reply", "open attempt")
  end

  test "a timed out mention needs its keyless timer at the recorded deadline" do
    opened = open_mention
    write("mention.attempt_ended", 615, subject: [ "mention", opened[:mention] ], project_id: opened[:project],
      key: nil, effective: 611, payload: { attempt_id: opened[:attempt], ending: "timed_out" })
    assert finding?(audit, "mention timeout", "deadline")
  end

  test "a failed attempt is ended by its mentioned seat before the deadline and may be rearmed" do
    opened = open_mention
    failure = { attempt_id: opened[:attempt], ending: "failed" }
    write("mention.attempt_ended", 300, subject: [ "mention", opened[:mention] ], actor: [ "seat", opened[:seat] ],
      project_id: opened[:project], payload: failure, version: 2)
    rearm = write("mention.rearmed", 320, subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      payload: { attempt_id: opened[:attempt] }, project_id: opened[:project])
    assert_empty audit, audit.join("\n")

    second = SecureRandom.uuid
    write("mention.started", 330, subject: [ "mention", opened[:mention] ], actor: [ "seat", opened[:seat] ],
      payload: { attempt_id: second, credential_id: nil }, project_id: opened[:project])
    write("mention.attempt_ended", 340, subject: [ "mention", opened[:mention] ], actor: [ "seat", seat ],
      project_id: opened[:project], payload: { attempt_id: second, ending: "failed" }, version: 2)
    assert finding?(audit(after_seq: find(rearm).seq), "mention failure", "mentioned seat")
  end

  test "a failure after the deadline, under the app or with a task is not the seat's report" do
    [ { actor: [ "app", nil ], at: 300 }, { at: 700 }, { at: 300, task: true }, { at: 300, key: nil } ].each do |shape|
      opened = open_mention
      fields = { subject: [ "mention", opened[:mention] ], actor: shape.fetch(:actor, [ "seat", opened[:seat] ]),
        project_id: opened[:project], payload: { attempt_id: opened[:attempt], ending: "failed" }, version: 2 }
      fields[:key] = shape[:key] if shape.key?(:key)
      fields.merge!(task_id: opened[:task], round: 0) if shape[:task]
      failed = write("mention.attempt_ended", shape.fetch(:at), **fields)
      assert finding?(audit(after_seq: find(failed).seq - 1), "mention failure"), shape.inspect
    end
  end

  test "a waiting mention is not offered again until the owner rearms its latest ended attempt" do
    opened = open_mention
    expire(opened)
    premature = write("mention.started", 620, subject: [ "mention", opened[:mention] ], actor: [ "seat", opened[:seat] ],
      payload: { attempt_id: SecureRandom.uuid, credential_id: nil }, project_id: opened[:project])
    assert finding?(audit(after_seq: find(premature).seq - 1), "mention start", "requires Ask again")

    write("mention.rearmed", 625, subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      payload: { attempt_id: opened[:attempt] }, project_id: opened[:project])
    second = SecureRandom.uuid
    write("mention.started", 630, subject: [ "mention", opened[:mention] ], actor: [ "seat", opened[:seat] ],
      payload: { attempt_id: second, credential_id: nil }, project_id: opened[:project])
    write("mention.attempt_ended", 1230, subject: [ "mention", opened[:mention] ], project_id: opened[:project],
      key: nil, payload: { attempt_id: second, ending: "timed_out" })
    rearm = write("mention.rearmed", 1240, subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      payload: { attempt_id: second }, project_id: opened[:project])
    assert_empty audit(after_seq: find(premature).seq)
    write("mention.rearmed", 1250, subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      payload: { attempt_id: second }, project_id: opened[:project])
    assert finding?(audit(after_seq: find(rearm).seq), "mention rearm", "latest ended attempt")
  end

  test "a helper cannot use a mention interruption to name a task or another seat's work" do
    account = credential
    opened = open_mention(credential_id: account)
    helper = insert("helpers", workspace_id: workspace, name: "Made-up helper", token_hash: "made-up-hash")
    task_id = task
    write("credential.signed_out", 20, subject: [ "credential", account ], actor: [ "app", helper ],
      task_id: task_id, project_id: opened[:project],
      payload: { seat_id: seat, review_id: nil, job_id: nil, mention_attempt_id: opened[:attempt] }, version: 2)
    findings = audit
    assert finding?(findings, "mention interruption", "task")
    assert finding?(findings, "mention interruption", "mentioned seat")
    assert finding?(findings, "mention interruption", "end the current attempt")
  end

  test "interrupting a current attempt leaves a linked ending and a later interruption leaves no second ending" do
    account = credential
    opened = open_mention(credential_id: account)
    helper = insert("helpers", workspace_id: workspace, name: "Made-up helper", token_hash: "made-up-hash")
    actor = [ "app", helper ]
    payload = { seat_id: opened[:seat], review_id: nil, job_id: nil, mention_attempt_id: opened[:attempt] }
    key = SecureRandom.uuid
    signed_out = write("credential.signed_out", 20, subject: [ "credential", account ], actor: actor, key: key,
      project_id: opened[:project], payload: payload, version: 2)
    write("mention.attempt_ended", 20, subject: [ "mention", opened[:mention] ], actor: actor, key: key,
      project_id: opened[:project], cause_id: signed_out, payload: { attempt_id: opened[:attempt], ending: "interrupted" })
    write("credential.signed_out", 30, subject: [ "credential", account ], actor: actor,
      project_id: opened[:project], payload: payload, version: 2)
    assert_empty audit, audit.join("\n")
  end

  test "a late helper report must name the credential bound to that attempt at start" do
    old_account = credential
    new_account = credential
    opened = open_mention(credential_id: old_account)
    expire(opened)
    write("mention.rearmed", 620, subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      payload: { attempt_id: opened[:attempt] }, project_id: opened[:project])
    fresh = SecureRandom.uuid
    write("mention.started", 630, subject: [ "mention", opened[:mention] ], actor: [ "seat", opened[:seat] ],
      payload: { attempt_id: fresh, credential_id: new_account }, project_id: opened[:project])
    helper = insert("helpers", workspace_id: workspace, name: "Made-up helper", token_hash: "made-up-hash")
    fields = { actor: [ "app", helper ], project_id: opened[:project], version: 2,
      payload: { seat_id: opened[:seat], review_id: nil, job_id: nil, mention_attempt_id: opened[:attempt] } }
    valid = write("credential.signed_out", 640, subject: [ "credential", old_account ], **fields)
    sql("DELETE FROM credentials WHERE id = $1", old_account)
    assert_empty audit, audit.join("\n")

    write("credential.signed_out", 650, subject: [ "credential", new_account ], **fields)
    assert finding?(audit(after_seq: find(valid).seq), "mention interruption", "captured credential")
  end

  test "a helper cannot report an interruption for a Prompt attempt with no credential" do
    opened = open_mention
    expire(opened)
    helper = insert("helpers", workspace_id: workspace, name: "Made-up helper", token_hash: "made-up-hash")
    write("credential.signed_out", 620, subject: [ "credential", credential ], actor: [ "app", helper ],
      project_id: opened[:project], version: 2,
      payload: { seat_id: opened[:seat], review_id: nil, job_id: nil, mention_attempt_id: opened[:attempt] })
    assert finding?(audit, "mention interruption", "captured credential")
  end

  test "a live mention must end its attempt when withdrawn and may never rearm afterwards" do
    opened = open_mention
    write("mention.withdrawn", 20, subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      project_id: opened[:project], payload: {})
    write("mention.rearmed", 25, subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      project_id: opened[:project], payload: { attempt_id: opened[:attempt] })

    findings = audit
    assert finding?(findings, "mention withdrawal", "end its live attempt")
    assert finding?(findings, "mention rearm", "latest ended attempt")
  end

  test "withdrawing a started mention only accepts ending before withdrawal in the same owner command" do
    opened = open_mention
    args = { subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      project_id: opened[:project], key: SecureRandom.uuid }
    write("chat.message_deleted", 20, **args.merge(subject: [ "chat_message", opened[:message] ]), payload: {})
    write("mention.withdrawn", 20, **args, payload: {})
    write("mention.attempt_ended", 20, **args, payload: { attempt_id: opened[:attempt], ending: "interrupted" })
    assert finding?(audit, "mention withdrawal", "end its live attempt")

    another = open_mention
    args = { subject: [ "mention", another[:mention] ], actor: [ "owner", user ],
      project_id: another[:project], key: SecureRandom.uuid }
    deleted = write("chat.message_deleted", 30, **args.merge(subject: [ "chat_message", another[:message] ]), payload: {})
    write("mention.attempt_ended", 30, **args, cause_id: deleted, payload: { attempt_id: another[:attempt], ending: "interrupted" })
    write("mention.withdrawn", 30, **args, cause_id: deleted, payload: {})
    assert_empty audit(after_seq: find(deleted).seq - 1)
  end

  test "posting an agent's chat reply also closes that attempt in the same command" do
    opened = open_mention
    write("chat.message_posted", 20, subject: [ "chat_message", SecureRandom.uuid ], actor: [ "seat", opened[:seat] ],
      payload: { task_id: nil, reply_to_mention_id: opened[:mention] })
    assert finding?(audit, "chat reply", "no matching mention")
  end

  test "replacing a capability declaration removes the ability to start mentions" do
    opened = open_mention
    expire(opened)
    write("seat.capabilities_declared", 620, subject: [ "seat", opened[:seat] ], actor: [ "seat", opened[:seat] ],
      payload: { capabilities: [ "propose_solutions" ] })
    write("mention.rearmed", 625, subject: [ "mention", opened[:mention] ], actor: [ "owner", user ],
      payload: { attempt_id: opened[:attempt] }, project_id: opened[:project])
    write("mention.started", 630, subject: [ "mention", opened[:mention] ], actor: [ "seat", opened[:seat] ],
      payload: { attempt_id: SecureRandom.uuid, credential_id: nil }, project_id: opened[:project])
    assert finding?(audit, "mention start", "declared")
  end

  test "an access response can be read once, on its request with its asking seat and keyed by its identity" do
    task_id = task
    asker = seat
    asked_at = START
    hold = insert("holds", workspace_id: workspace, task_id: task_id, reason: "access", opened_at: asked_at,
      opened_by_kind: "seat", opened_by_id: asker)
    request = insert("access_requests", workspace_id: workspace, task_id: task_id, hold_id: hold, asking_seat_id: asker, opened_at: asked_at)
    response = insert("access_responses", workspace_id: workspace, access_request_id: request, created_at: asked_at,
      text: "Made-up response", settles: false, read_at: asked_at + 10.seconds)
    saved = write("access.response_saved", 5, subject: [ "access_request", request ], actor: [ "owner", user ],
      task_id: task_id, payload: { response_id: response, asking_seat_id: asker })
    read = write("access.response_read", 10, subject: [ "access_request", request ], task_id: task_id,
      key: "access-read-#{response}", payload: { response_id: response, asking_seat_id: asker })
    before = find(saved).seq - 1
    assert_empty audit(after_seq: before).grep(/access response/)

    write("access.response_read", 15, subject: [ "access_request", request ], task_id: task_id,
      payload: { response_id: response, asking_seat_id: seat })
    findings = audit(after_seq: find(read).seq)
    assert finding?(findings, "access response read", "already read")
    assert finding?(findings, "access response read", "asking seat")
    assert finding?(findings, "access response read", "response id as its key")
  end

  test "a task-mention comment pairs its reply and cannot carry lease renewal checks" do
    task_id, asker, comment, mention, attempt, key = Array.new(6) { SecureRandom.uuid }
    at = START
    metadata = { workspace_id: workspace, task_id: task_id, round: 0, actor_kind: "seat", actor_id: asker, at: at,
      effective_at: at, command_id: key }
    comment_event = Event.new(**metadata, seq: 1, id: SecureRandom.uuid, type: "comment.added",
      subject_kind: "comment", subject_id: comment, payload: { task_id: task_id, author_seat_id: asker })
    reply_event = Event.new(**metadata, seq: 2, id: SecureRandom.uuid, type: "mention.replied", cause_id: comment_event.id,
      subject_kind: "mention", subject_id: mention, payload: { attempt_id: attempt, reply_chat_message_id: nil, reply_comment_id: comment })
    assert_empty Leverage::LogAudit.comment_findings([ comment_event, reply_event ], nil, "task reply")

    renewed = Event.new(**metadata, seq: 3, id: SecureRandom.uuid, type: "check.finished", cause_id: comment_event.id,
      payload: { hook: "comment.added", effect: "claim_renewed", subject_kind: "event", subject_id: comment_event.id })
    assert finding?(Leverage::LogAudit.comment_findings([ comment_event, reply_event, renewed ], nil, "task reply"),
      "comment.added", "metadata")
  end

  test "cross-task automatic tag resolution must come from the named task reaching Done in the command" do
    main = task
    dependent = task
    tag = insert("task_tags", workspace_id: workspace, task_id: dependent, target_task_id: main, kind: "blocked", state: "resolved",
      revision: 2, resolution_source: "named_task_done", added_by_kind: "owner", added_at: START)
    common = { workspace_id: workspace, round: 0, at: START, effective_at: START, actor_kind: "seat", actor_id: seat,
      command_id: SecureRandom.uuid }
    passed = Event.new(**common, seq: 1, id: SecureRandom.uuid, type: "review.passed", task_id: main, payload: {})
    done = Event.new(**common, seq: 2, id: SecureRandom.uuid, type: "task.done", task_id: main, payload: {})
    resolved = Event.new(**common, seq: 3, id: SecureRandom.uuid, type: "task.tag_resolved", task_id: dependent,
      subject_kind: "task_tag", subject_id: tag, cause_id: done.id,
      payload: { kind: "blocked", state: "resolved", revision: 2, resolution_source: "named_task_done" })
    states = { main => "in_review", dependent => "working" }
    assert_empty Leverage::LogAudit.match("pass_review", [ passed, done, resolved ], states)
    resolved.cause_id = passed.id
    assert_equal [ "touches 2 tasks" ], Leverage::LogAudit.match("pass_review", [ passed, done, resolved ], states)
  end

  private

  def finding?(findings, *parts) = findings.any? { |finding| parts.all? { |part| finding.include?(part) } }
  def audit(after_seq: 0) = Leverage::LogAudit.call(workspace, after_seq: after_seq)
  def find(id) = Event.find(id)

  def write(type, time, subject:, payload:, actor: [ "app", nil ], key: SecureRandom.uuid, effective: time, version: 1, **fields)
    kind, id = subject
    event(type: type, at: START + time, effective_at: START + effective, actor_kind: actor.first, actor_id: actor.last,
      command_id: key, subject_kind: kind, subject_id: id, schema_version: version, payload: payload, **fields)
  end

  def open_mention(credential_id: nil)
    target = seat
    source, mention, attempt = Array.new(3) { SecureRandom.uuid }
    project = insert("projects", workspace_id: workspace, name: "Made-up billing project")
    task_id = insert("tasks", workspace_id: workspace, project_id: project, title: "Made-up attachment", state: "backlog")
    created = write("task.created", 0, subject: [ nil, nil ], actor: [ "owner", user ], task_id: task_id, project_id: project,
      payload: { state: "backlog", added_action_ids: [], added_criterion_ids: [], imaginarium_entry: nil, mention_id: nil }, version: 4)
    Leverage::Steps.on_event(nil, find(created))
    write("seat.capabilities_declared", 1, subject: [ "seat", target ], actor: [ "seat", target ],
      payload: { capabilities: %w[mention propose_solutions] })
    key = SecureRandom.uuid
    post = write("chat.message_posted", 5, subject: [ "chat_message", source ], actor: [ "owner", user ], key: key,
      payload: { task_id: task_id, reply_to_mention_id: nil })
    write("mention.created", 5, subject: [ "mention", mention ], actor: [ "owner", user ], key: key, cause_id: post,
      project_id: project, payload: { seat_id: target, source_chat_message_id: source, source_comment_id: nil,
                                     owner_chat_message_id: source, owner_comment_id: nil, billing_project_id: project,
                                     routed_as_orchestrator: false })
    write("mention.started", 10, subject: [ "mention", mention ], actor: [ "seat", target ], project_id: project,
      payload: { attempt_id: attempt, credential_id: credential_id })
    { message: source, mention: mention, attempt: attempt, seat: target, project: project, task: task_id }
  end

  def expire(opened)
    write("mention.attempt_ended", 615, subject: [ "mention", opened[:mention] ], project_id: opened[:project],
      key: nil, effective: 610, payload: { attempt_id: opened[:attempt], ending: "timed_out" })
  end
end
