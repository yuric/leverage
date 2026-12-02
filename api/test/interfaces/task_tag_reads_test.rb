require "test_helper"
require_relative "../engine/entries/jobs_support"

class TaskTagReadsTest < CommittingTestCase
  include JobsSupport

  setup do
    use_scenario
    @project = scenario.project
    @builder = own_seat
    @task = scenario.task(state: "ready", project: @project)
    @named = scenario.task(state: "in_review", title: "Related task", project: @project, work_reference: "https://example.test/related")
    @review = Review.find_by!(task_id: @named.id)
    @review.update!(handoff_note: "First related handoff")
  end

  def add(task, kind, fields)
    assert_completed(owner_command("add_tag", fields.merge("id" => task.id, "kind" => kind))).result.fetch("tag_id")
  end

  test "the owner reads outgoing and inverse named tags without changing lanes" do
    id = add(@task, "blocked", "target_task_id" => @named.id)
    page = Leverage::Reads::TaskPage.call(scenario.workspace_id, @task.id).deep_stringify_keys
    inverse = Leverage::Reads::TaskPage.call(scenario.workspace_id, @named.id).deep_stringify_keys.fetch("inverse_tags").sole
    assert_equal page.fetch("tags").sole, inverse
    assert_equal [ id, @named.id, @task.title, @named.title ], [ inverse.dig("tag", "id"), inverse.dig("tag", "target_task_id"),
      inverse.dig("source_task", "title"), inverse.dig("related_task", "title") ]
    card = Leverage::Reads::Board.call(scenario.workspace_id).deep_stringify_keys.fetch("tasks").find { |row| row.dig("task", "id") == @task.id }
    assert_equal [ false, [], [ inverse ] ], card.values_at("blocked", "hold_reasons", "tags")
  end

  test "the reviewer sees resolved Blocked tags before warnings and only the latest round of each related task" do
    caution = add(@task, "warning", "statement" => "Use the sample.")
    id = add(@task, "blocked", "target_task_id" => @named.id)
    assert_completed(owner_command("resolve_tag", { "id" => @task.id, "tid" => id, "revision" => 1 }))
    Review.create!(workspace_id: scenario.workspace_id, task_id: @named.id, round: @review.round + 1)
    reviewer = own_seat(role: "reviewer")
    review = Review.create!(workspace_id: scenario.workspace_id, task_id: @task.id, round: @task.round)
    material = Leverage::Briefing.for(review, seat: reviewer).fetch("tags")
    assert_equal [ id, caution ], material.map { |entry| entry.dig("tag", "id") }
    assert_equal "owner", material.first.dig("tag", "resolution_source")
    assert_nil material.first.fetch("last_handoff_note")
  end

  test "downgrading, changing back to Blocked and removing update the hash while a Warning leaves it unchanged" do
    task = scenario.task(state: "working", builder: @builder)
    hash = -> { Leverage::Briefing.hash_for(task, seat: @builder) }
    baseline = hash.call
    warning = add(task, "warning", "statement" => "Check the samples.")
    assert_equal baseline, hash.call

    blocker = add(task, "blocked", "target_task_id" => @named.id)
    blocked = hash.call
    refute_equal baseline, blocked
    ids = { "id" => task.id, "tid" => blocker }
    assert_completed seat_command(@builder, "downgrade_tag", ids.merge("revision" => 1, "reason" => "The samples are optional."))
    assert_equal baseline, hash.call
    assert_completed owner_command("change_tag", ids.merge("revision" => 2, "kind" => "blocked"))
    revised = hash.call
    refute_equal baseline, revised
    refute_equal blocked, revised, "the same open tag now has a different revision"
    assert_completed owner_command("remove_tag", { "id" => task.id, "tid" => warning, "revision" => 1 })
    assert_equal revised, hash.call
    assert_completed owner_command("remove_tag", ids.merge("revision" => 3))
    assert_equal baseline, hash.call
  end

  test "claim never stores related references or notes and a retry reads fresh material under current project access" do
    add(@task, "warning", "statement" => "A caution.")
    first_hash = Leverage::Briefing.hash_for(@task, @builder)
    id = add(@task, "blocked", "target_task_id" => @named.id)
    key = new_key
    claim = assert_completed(seat_command(@builder, "claim", {}, key: key))
    tag = claim.result.fetch("briefing").fetch("tags").first
    assert_equal [ id, @named.work_reference, "First related handoff" ], [ tag.dig("tag", "id"), tag["work_reference"], tag["last_handoff_note"] ]
    hash = claim.result.dig("briefing", "hash")
    refute_equal first_hash, hash
    receipt = Command.find_by!(workspace_id: scenario.workspace_id, key: key).result.to_json
    refute_includes receipt, @named.work_reference
    refute_includes receipt, "First related handoff"
    @review.update!(handoff_note: "Second related handoff")
    @named.update!(work_reference: "https://example.test/new")
    retry_result = assert_completed(seat_command(@builder, "claim", {}, key: key)).result
    assert_equal [ @named.work_reference, @review.handoff_note ], retry_result.dig("briefing", "tags").first.values_at("work_reference", "last_handoff_note")
    add(@task, "warning", "statement" => "Another caution.")
    assert_equal hash, Leverage::Briefing.hash_for(@task, @builder)
    @named.update!(project_id: nil)
    material = Leverage::Briefing.for(@task, @builder).fetch("tags").first
    assert_nil material["work_reference"]
    assert_nil material["last_handoff_note"]
    assert_equal @named.title, material.dig("related_task", "title")
    assert_equal [ nil, nil ], assert_completed(seat_command(@builder, "claim", {}, key: key)).result.dig("briefing", "tags").first
      .values_at("work_reference", "last_handoff_note")
  end
end
