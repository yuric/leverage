require "test_helper"

class DirectingReplayTest < ActiveSupport::TestCase
  test "directing replay follows attempts, capabilities, labels and each response independently" do
    workspace = Workspace.create!
    at = Time.current.change(usec: 0)
    owner, seat, chat, mention, first, second, task, label, request, response, another = Array.new(11) { SecureRandom.uuid }
    project = Leverage::Replay.project(workspace.id)
    apply = ->(type, subject, payload = {}, task_id: nil) {
      event = Event.new(type: type, subject_id: subject, payload: payload, task_id: task_id,
        actor_kind: "owner", actor_id: owner, at: at)
      Leverage::Replay.apply(project, event, {})
    }
    apply.call("chat.message_posted", chat)
    assert_equal({ "author_kind" => "owner", "author_seat_id" => nil, "created_at" => at },
      project.fetch(:chat_messages).fetch(chat))
    apply.call("mention.created", mention)
    assert_equal({ "state" => "waiting", "rearm_required" => false }, project.fetch(:mentions).fetch(mention))
    old_account = SecureRandom.uuid
    new_account = SecureRandom.uuid
    apply.call("mention.started", mention, { "attempt_id" => first, "credential_id" => old_account })
    apply.call("mention.attempt_ended", mention, { "attempt_id" => first, "ending" => "timed_out" })
    assert_equal({ "state" => "waiting", "rearm_required" => true }, project.fetch(:mentions).fetch(mention))
    apply.call("mention.rearmed", mention, { "attempt_id" => first })
    assert_equal({ "state" => "waiting", "rearm_required" => false }, project.fetch(:mentions).fetch(mention))
    apply.call("mention.started", mention, { "attempt_id" => second, "credential_id" => new_account })
    apply.call("mention.replied", mention, { "attempt_id" => second })
    assert_equal({ "state" => "replied", "rearm_required" => false }, project.fetch(:mentions).fetch(mention))
    assert_equal [ "timed_out", old_account ], project.fetch(:mention_attempts).fetch(first).values_at("ending", "credential_id")
    assert_equal [ "replied", new_account ], project.fetch(:mention_attempts).fetch(second).values_at("ending", "credential_id")
    apply.call("chat.message_deleted", chat)
    assert_empty project.fetch(:chat_messages)
    apply.call("seat.capabilities_declared", seat, { "capabilities" => %w[mention propose_solutions] })
    apply.call("seat.capabilities_declared", seat, { "capabilities" => %w[mention] })
    assert_equal [ [ seat, "mention" ] ], project.fetch(:seat_capabilities).keys
    apply.call("task.labels_changed", nil, { "label_ids" => [ label ] }, task_id: task)
    assert_equal [ [ task, label ] ], project.fetch(:task_labels).keys
    apply.call("label.removed", label)
    assert_empty project.fetch(:task_labels)
    [ response, another ].each { |id| apply.call("access.response_saved", request, { "response_id" => id }) }
    apply.call("access.response_read", request, { "response_id" => response })
    assert_equal at, project.fetch(:access_responses).fetch(response).fetch("read_at")
    assert_nil project.fetch(:access_responses).fetch(another).fetch("read_at")
  end

  test "a failed attempt returns its mention to waiting with Ask again required" do
    projection = Leverage::Replay.project(Workspace.create!.id)
    mention = SecureRandom.uuid
    attempt = SecureRandom.uuid
    apply = ->(type, payload) {
      Leverage::Replay.project_directing(projection, Event.new(type: type, subject_id: mention, payload: payload))
    }
    apply.call("mention.created", {})
    apply.call("mention.started", { "attempt_id" => attempt, "credential_id" => nil })
    apply.call("mention.attempt_ended", { "attempt_id" => attempt, "ending" => "failed" })
    assert_equal({ "state" => "waiting", "rearm_required" => true }, projection.fetch(:mentions).fetch(mention))
    assert_equal "failed", projection.fetch(:mention_attempts).fetch(attempt).fetch("ending")
  end

  test "a withdrawal after an interrupted attempt clears the rearm requirement" do
    projection = Leverage::Replay.project(Workspace.create!.id)
    mention = SecureRandom.uuid
    attempt = SecureRandom.uuid
    apply = ->(type, payload) {
      Leverage::Replay.project_directing(projection, Event.new(type: type, subject_id: mention, payload: payload))
    }
    apply.call("mention.created", {})
    apply.call("mention.started", { "attempt_id" => attempt, "credential_id" => nil })
    apply.call("mention.attempt_ended", { "attempt_id" => attempt, "ending" => "interrupted" })
    assert_equal({ "state" => "waiting", "rearm_required" => true }, projection.fetch(:mentions).fetch(mention))
    apply.call("mention.withdrawn", {})
    assert_equal({ "state" => "withdrawn", "rearm_required" => false }, projection.fetch(:mentions).fetch(mention))
    assert_nil projection.fetch(:mention_attempts).fetch(attempt).fetch("credential_id")
  end

  test "FR-144: an exclusion lasts exactly while the entire open Blocked tag set and revisions match" do
    task, seat, tag, second = Array.new(4) { SecureRandom.uuid }
    blocked = { "kind" => "blocked", "state" => "open", "revision" => 1 }
    cases = [
      [ "task.tag_added", second, blocked, true ],
      [ "task.tag_added", second, blocked.merge("state" => "resolved"), false ],
      [ "task.tag_added", second, blocked.merge("kind" => "warning"), false ],
      [ "task.tag_changed", tag, blocked.merge("revision" => 2), true ],
      [ "task.tag_changed", tag, blocked.merge("revision" => 2, "kind" => "warning"), true ],
      [ "task.tag_resolved", tag, blocked.merge("revision" => 2, "state" => "resolved"), true ],
      [ "task.tag_removed", tag, blocked.merge("revision" => 2), true ]
    ]
    cases.each do |type, affected, attributes, lifts|
      project = Leverage::Replay.project(Workspace.create!.id)
      apply = ->(event_type, id, payload) {
        event = Event.new(type: event_type, subject_id: id, task_id: task, actor_kind: "seat", actor_id: seat, payload: payload)
        Leverage::Replay.project_directing(project, event)
      }
      apply.call("task.tag_added", tag, blocked)
      apply.call("task.released", task, { "reason" => "blocked", "tag_revisions" => [ { "tag_id" => tag, "revision" => 1 } ] })
      apply.call(type, affected, attributes)
      assert_equal lifts, project.fetch(:tag_release_exclusions).empty?, "#{type} #{attributes}"
    end
  end

  test "a delegation and a blocked release rebuild without reading the mutable tag rows" do
    project = Leverage::Replay.project(Workspace.create!.id)
    task, seat, tag, other = Array.new(4) { SecureRandom.uuid }
    project.fetch(:tasks)[task] = { "state" => "working", "holder_seat_id" => seat, "builder_seat_id" => seat }
    apply = ->(type, id, payload) {
      event = Event.new(type: type, subject_id: id, task_id: task, actor_kind: "seat", actor_id: seat, payload: payload)
      Leverage::Replay.apply(project, event, {})
    }
    apply.call("task.delegated", nil, { "delegate_seat_id" => seat })
    assert_equal seat, project.fetch(:tasks).fetch(task).fetch("delegate_seat_id")
    apply.call("task.delegation_cleared", nil, { "delegate_seat_id" => seat, "reason" => "gave_back" })
    assert_nil project.fetch(:tasks).fetch(task).fetch("delegate_seat_id")
    status = { "kind" => "blocked", "state" => "open", "revision" => 1 }
    apply.call("task.tag_added", tag, status)
    apply.call("task.released", nil, { "reason" => "blocked", "tag_revisions" => [ { "tag_id" => tag, "revision" => 1 } ] })
    excluded = project.fetch(:tag_release_exclusions)
    assert_equal({ "tag_revisions" => { tag => 1 } }, excluded.fetch([ task, seat ]))
    apply.call("task.tag_added", other, status.merge("kind" => "warning"))
    assert_equal 1, excluded.size
    apply.call("task.tag_resolved", tag, status.merge("revision" => 2, "state" => "resolved"))
    assert_empty excluded
    assert_equal status.merge("revision" => 2, "state" => "resolved", "task_id" => task), project.fetch(:task_tags).fetch(tag)
    apply.call("task.tag_removed", tag, status.merge("revision" => 3, "state" => "resolved"))
    refute project.fetch(:task_tags).key?(tag)
  end
end
