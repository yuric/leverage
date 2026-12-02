require "test_helper"
require_relative "../engine/entries/jobs_support"

class ChatReadsTest < CommittingTestCase
  include JobsSupport
  include OpenapiAssertions

  setup do
    use_scenario
    @seat = own_seat(name: "Made-up builder")
    assert_completed seat_command(@seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
  end

  test "chat pages return 50 messages oldest first, keep title and state only, and show tombstones" do
    task = scenario.task(title: "Private task title", details: "Private task details")
    start = scenario.database_now - 60
    rows = 53.times.map do |index|
      ChatMessage.create!(workspace_id: scenario.workspace_id, author_kind: "owner",
        text: "Message #{index}", task_id: task.id, created_at: start + index.seconds)
    end
    assert_completed owner_command("delete_chat_message", { "id" => rows.last.id })

    newest = json(Leverage::Reads::Chat.call(scenario.workspace_id))
    assert_matches_component("ChatPage", newest)
    assert_equal rows.drop(3).map(&:id), newest.fetch("messages").pluck("id")
    assert_equal({ "title" => task.title, "state" => task.state }, newest.fetch("messages").first.fetch("attached_task"))
    assert_nil newest.fetch("messages").last.fetch("text")
    assert newest.fetch("messages").last.fetch("deleted_at")
    refute_includes newest.to_json, task.details
    older = Leverage::Reads::Chat.call(scenario.workspace_id, before: newest.fetch("before"))
    assert_equal rows.first(3).map(&:id), older.fetch(:messages).pluck(:id)
    assert_nil older.fetch(:before)
  end

  test "an owner chat mention grants 20 preceding messages and a single open attempt to its own seat" do
    21.times { |index| assert_completed owner_command("post_chat_message", { "text" => "Message #{index}" }) }
    project = scenario.project
    attached = scenario.task(details: "Private task contract")
    posted = post("Please draft a task", @seat, task_id: attached.id, new_task_request: { "project_id" => project.id })
    mention = posted.fetch("mention_ids").sole
    attempt = start(mention, @seat)

    material = json(Leverage::Reads::MentionMaterial.call(@seat, mention, attempt))
    assert_matches_component("MentionMaterial", material)
    assert_equal [ "chat", { "project_id" => project.id }, [ "owner", "orchestrator" ] ],
      material.values_at("kind", "task_request", "aliases")
    assert_equal (1..20).map { |i| "Message #{i}" }, material.fetch("previous").pluck("text")
    refute material.key?("material")
    refute_includes material.to_json, attached.details
    assert_equal "forbidden", Leverage::Reads::MentionMaterial.call(own_seat, mention, attempt).code
    assert_equal "invalid_state", Leverage::Reads::MentionMaterial.call(@seat, mention, SecureRandom.uuid).code

    assert_completed owner_command("delete_chat_message", { "id" => posted.fetch("message_id") })
    assert_equal "invalid_state", Leverage::Reads::MentionMaterial.call(@seat, mention, attempt).code
    owner_chat = json(Leverage::Reads::Chat.call(scenario.workspace_id, owner: true))
    assert_matches_component("OwnerChatPage", owner_chat)
    assert_nil owner_chat.fetch("messages").last.dig("message", "text")
    refute_includes owner_chat.to_json, "Please draft a task"
  end

  test "a task comment grants full material from the owner and only its reply to the agent-mentioned orchestrator" do
    task = scenario.task(state: "ready", details: "Private task contract")
    orchestrator = own_seat(role: "orchestrator", name: "Made-up orchestrator")
    assert_completed seat_command(orchestrator, "declare_capabilities", { "capabilities" => [ "mention" ] })
    comment_id = post_comment(task, @seat)
    mention = Mention.find_by!(source_comment_id: comment_id, seat_id: @seat.id)
    attempt = start(mention.id, @seat)

    material = json(Leverage::Reads::MentionMaterial.call(@seat, mention.id, attempt))
    assert_matches_component("MentionMaterial", material)
    assert_equal "task", material.fetch("kind")
    assert_equal task.details, material.dig("material", "contract", "details")
    assert_equal task.work_reference, material.dig("material", "work_reference")
    assert_equal [ comment_id ], material.dig("material", "comments").pluck("id")
    refute material.dig("material", "comments").sole.key?("mention_ids")

    result = reply(mention.id, attempt, @seat, [ { "alias" => "orchestrator" } ])
    routed = result.fetch("outcomes").sole.fetch("mention_id")
    routed_attempt = start(routed, orchestrator)
    agent_material = json(Leverage::Reads::MentionMaterial.call(orchestrator, routed, routed_attempt))
    assert_matches_component("MentionMaterial", agent_material)
    assert_equal "agent", agent_material.fetch("kind")
    assert_equal({ "title" => task.title, "state" => task.state }, agent_material.dig("opening_message", "attached_task"))
    assert_equal "A made-up reply", agent_material.dig("opening_message", "text")
    refute agent_material.key?("material")
    refute agent_material.key?("previous")
    refute_includes agent_material.to_json, task.details

    page = json(Leverage::Reads::TaskPage.call(scenario.workspace_id, task.id))
    assert_matches_component("TaskPage", page)
    assert_equal [ mention.id ], page.fetch("comments").find { |row| row.fetch("id") == comment_id }.fetch("mention_ids")
    assert_equal [ @seat.name, orchestrator.name ], page.fetch("mentions").pluck("seat_name")
  end

  test "owner mention status distinguishes ended attempts with the same ending and keeps the field out of agent reads" do
    task = scenario.task
    chat_mention = post("A chat request", @seat).fetch("mention_ids").sole
    comment = post_comment(task, @seat)
    task_mention = Mention.find_by!(source_comment_id: comment, seat_id: @seat.id).id
    [ chat_mention, task_mention ].each do |mention|
      shape = -> do
        if mention == chat_mention
          Leverage::Reads::Chat.call(scenario.workspace_id, owner: true).fetch(:messages).sole.fetch(:mentions).sole
        else
          Leverage::Reads::TaskPage.call(scenario.workspace_id, task.id).fetch(:mentions).sole
        end
      end
      assert_nil shape.call.fetch(:latest_attempt_id)
      first = start(mention, @seat)
      material = Leverage::Reads::MentionMaterial.call(@seat, mention, first)
      refute material.key?(:latest_attempt_id)
      refute_includes material.to_json, "latest_attempt_id"
      expire(first)
      assert_equal [ first, "timed_out", true ], shape.call.values_at(:latest_attempt_id, :ending, :can_ask_again)

      key = new_key
      assert_completed owner_command("ask_mention_again", { "id" => mention }, key: key)
      assert_equal [ first, false ], shape.call.values_at(:latest_attempt_id, :can_ask_again)
      second = start(mention, @seat)
      expire(second)
      assert_equal [ second, "timed_out", true ], shape.call.values_at(:latest_attempt_id, :ending, :can_ask_again)
      assert_empty events_written { assert_completed owner_command("ask_mention_again", { "id" => mention }, key: key) }
      assert shape.call.fetch(:can_ask_again)
    end
    seat_chat = Leverage::Reads::Chat.call(scenario.workspace_id, seat: @seat)
    refute_includes seat_chat.to_json, "latest_attempt_id"
  end

  test "a task created from a mention appears under its reply only on the owner chat" do
    project = scenario.project(name: "Made-up destination")
    result = post("Add a task", @seat, new_task_request: { "project_id" => project.id })
    id = result.fetch("mention_ids").sole
    attempt = start(id, @seat)
    created = assert_completed(seat_command(@seat, "add_task", contract_body.slice("title", "details", "criteria")
      .merge("mention_id" => id))).result.fetch("task_id")
    reply(id, attempt, @seat, [])

    owner = json(Leverage::Reads::Chat.call(scenario.workspace_id, owner: true))
    assert_matches_component("OwnerChatPage", owner)
    assert_nil owner.fetch("messages").first.fetch("requested_task")
    assert_equal [ created, project.id, project.name ],
      owner.fetch("messages").last.fetch("requested_task").values_at("id", "project_id", "project_name")
    agent = json(Leverage::Reads::Chat.call(scenario.workspace_id))
    assert_matches_component("ChatPage", agent)
    refute_includes agent.to_json, created
  end

  test "Needs you shows two independent actionable entries with bound Reply and Dismiss choices" do
    task = scenario.task
    chat_mention = post("A chat mention", @seat).fetch("mention_ids").sole
    comment_id = post_comment(task, @seat)
    task_mention = Mention.find_by!(source_comment_id: comment_id, seat_id: @seat.id).id
    created = [ chat_mention, task_mention ].map do |id|
      reply(id, start(id, @seat), @seat, [ { "alias" => "owner" } ])
    end
    entry_ids = created.map { |result| result.fetch("outcomes").sole.fetch("mention_id") }

    item = json(Leverage::Reads::Inbox.call(scenario.workspace_id)).fetch("items").sole
    assert_matches_component("InboxItem", item)
    assert_equal @seat.name, item.fetch("agent_name")
    assert_equal [ [ entry_ids[0], "chat", nil ], [ entry_ids[1], "task", task.id ] ],
      item.fetch("mentions").map { |row| row.values_at("mention_id", "source", "task_id") }
    picks = item.fetch("solutions").reject { |row| row.fetch("choice") == "other" }
    assert_equal entry_ids.flat_map { |id| [ [ "reply", id ], [ "dismiss", id ] ] },
      picks.map { |option| [ option.fetch("choice"), option.dig("shown_values", "mention_id") ] }
  end

  test "the floor counts a live reply when alone and shows it separately while the builder holds work" do
    @seat.update!(last_polled_at: scenario.database_now)
    posted = post("A floor mention", @seat)
    id = posted.fetch("mention_ids").sole
    attempt = start(id, @seat)

    floor = json(Leverage::Reads::AgentFloor.call(scenario.workspace_id, since: 1.hour.ago))
    assert_matches_component("AgentFloor", floor)
    card = floor.fetch("cards").sole
    assert_equal [ "replying_in_chat", attempt, card.fetch("reply_started_at") ], card.values_at("state", "open_mention_attempt_id", "since")

    scenario.task(state: "working", builder: @seat)
    card = json(Leverage::Reads::AgentFloor.call(scenario.workspace_id, since: 1.hour.ago)).fetch("cards").sole
    assert_equal [ "working", attempt ], card.values_at("state", "open_mention_attempt_id")
    assert card.fetch("reply_started_at")
    expired = MentionAttempt.find(attempt).ends_at
    card = Leverage::Reads::AgentFloor.new(scenario.workspace_id, expired).read(1.hour.ago).fetch(:cards).sole
    assert_nil card.fetch(:open_mention_attempt_id)
  end

  test "a removed recipient keeps its name and a deleted attachment keeps only the deleted task display" do
    task = scenario.task(state: "done", title: "Erased task title", details: "Erased task details")
    kept = scenario.task
    assert_completed owner_command("add_tag", { "id" => kept.id, "kind" => "warning", "target_task_id" => task.id })
    post("A kept message", @seat, task_id: task.id)
    comment = post_comment(task, @seat)
    mention = Mention.find_by!(source_comment_id: comment, seat_id: @seat.id).id
    reply(mention, start(mention, @seat), @seat, [])
    assert_completed owner_command("remove_seat", { "id" => @seat.id })
    assert_completed owner_command("delete_content", { "task_id" => task.id })

    row = Leverage::Reads::Chat.call(scenario.workspace_id, owner: true).fetch(:messages).sole
    assert_equal [ @seat.name, "withdrawn" ], row.fetch(:mentions).sole.values_at(:seat_name, :state)
    assert_equal({ title: "a deleted task", state: "done" }, row.dig(:message, :attached_task))
    tag = Leverage::Reads::TaskPage.call(scenario.workspace_id, kept.id).fetch(:tags).sole
    assert_equal "a deleted task", tag.dig("related_task", "title")
    deleted_page = Leverage::Reads::TaskPage.call(scenario.workspace_id, task.id)
    assert_empty deleted_page.fetch(:comments)
    assert_empty deleted_page.fetch(:mentions)
    refute_includes deleted_page.to_json, "A made-up reply"

    export = Leverage::Reads::WorkspaceExport.call(scenario.workspace_id)
    refute_includes export.fetch(:tasks).pluck(:id), task.id
    refute_includes export.to_json, "Erased task details"
    refute_includes export.to_json, "A made-up request"
    refute_includes export.to_json, "A made-up reply"
  end

  private

  def json(value) = JSON.parse(JSON.generate(value))

  def post(text, seat, **fields)
    assert_completed(owner_command("post_chat_message", { "text" => text, "mentioned_seat_ids" => [ seat.id ] }
      .merge(fields.stringify_keys))).result
  end

  def post_comment(task, seat)
    assert_completed(owner_command("add_comment", { "id" => task.id, "text" => "A made-up request",
      "mentioned_seat_ids" => [ seat.id ] })).result.fetch("comment_id")
  end

  def start(mention, seat)
    assert_completed(seat_command(seat, "start_mention", { "id" => mention })).result.fetch("attempt_id")
  end

  def expire(attempt)
    deadline = scenario.database_now - 1.second
    MentionAttempt.find(attempt).update!(opened_at: deadline - 10.minutes, ends_at: deadline)
    assert_completed Leverage::Sweep.timer(scenario.workspace_id, "mention_attempt_expiry")
  end

  def reply(mention, attempt, seat, targets)
    assert_completed(seat_command(seat, "reply_to_mention", { "id" => mention, "attempt_id" => attempt,
      "text" => "A made-up reply", "mentions" => targets })).result
  end
end
