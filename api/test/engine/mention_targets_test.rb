require "test_helper"
require_relative "entries/gated_flow_support"
require_relative "reply_isolation_off"

class MentionTargetsTest < ActiveSupport::TestCase
  include GatedFlowSupport
  include OpenapiAssertions
  include ReplyIsolationOff

  setup { use_scenario }

  test "closed descendants still use the owner message's three entries" do
    author = capable_seat(role: "orchestrator")
    withdrawn_target = capable_seat
    remaining_target = capable_seat
    origin = open_from_owner(author)
    first = post_reply(author, origin, [ target("owner"), target(withdrawn_target), target(remaining_target) ])
    owner_id, withdrawn_id, remaining_id = first.fetch("outcomes").pluck("mention_id")
    assert first.fetch("outcomes").all? { |entry| entry.fetch("outcome") == "admitted" }
    assert_completed owner_command("dismiss_agent_mention", { "id" => owner_id })
    assert_completed owner_command("withdraw_mention", { "id" => withdrawn_id })

    branch = started(remaining_target, remaining_id)
    follow = post_reply(remaining_target, branch, [ target("owner") ])
    assert_equal [ "mention_limit", nil ], follow.fetch("outcomes").sole.values_at("outcome", "mention_id")
    assert_equal 3, agent_mentions.where(owner_chat_message_id: Mention.find(origin.first).owner_chat_message_id).count
    assert_equal "A made-up reply", ChatMessage.find(follow.fetch("reply_id")).text

    separate = post_reply(remaining_target, open_from_owner(remaining_target), [ target("owner") ])
    assert_equal "admitted", separate.fetch("outcomes").sole.fetch("outcome")
  end

  test "the twenty-entry workspace limit counts other roots and admits more after the rolling hour" do
    author = capable_seat(role: "orchestrator")
    targets = Array.new(3) { own_seat }
    entries = targets.map { |seat| target(seat) }

    6.times do
      result = post_reply(author, open_from_owner(author), entries)
      assert_equal Array.new(3, "admitted"), result.fetch("outcomes").pluck("outcome")
    end
    assert_equal 18, agent_mentions.count
    aged = agent_mentions.order(:opened_at, :id).first
    assert_completed owner_command("withdraw_mention", { "id" => aged.id })

    boundary = post_reply(author, open_from_owner(author), entries)
    assert_equal [ "admitted", "admitted", "mention_limit" ], boundary.fetch("outcomes").pluck("outcome")
    assert_equal 20, agent_mentions.count

    saturated = post_reply(author, open_from_owner(author), entries.first(1))
    assert_equal [ "mention_limit", nil ], saturated.fetch("outcomes").sole.values_at("outcome", "mention_id")
    aged.update!(opened_at: scenario.database_now - 61.minutes)
    after = post_reply(author, open_from_owner(author), entries.first(2))
    assert_equal [ "admitted", "mention_limit" ], after.fetch("outcomes").pluck("outcome")
    assert_equal 21, agent_mentions.count
  end

  test "alias and direct seat IDs deduplicate in input order and typed outcomes survive a retry" do
    author = capable_seat(role: "orchestrator")
    hub = capable_seat(role: "orchestrator", last_polled_at: scenario.database_now)
    origin = open_from_owner(author)
    entries = [ { "seat_id" => hub.id.upcase }, target("orchestrator"), target(hub), target("owner"), target("owner") ]
    key = new_key
    first = post_reply(author, origin, entries, key: key)

    assert_matches_component("MentionReplyResult", first)
    assert_equal entries, first.fetch("outcomes").pluck("target")
    assert_equal %w[admitted duplicate duplicate admitted duplicate], first.fetch("outcomes").pluck("outcome")
    assert_equal [ nil, hub.id ], agent_mentions.pluck(:seat_id).sort_by(&:to_s)
    assert_equal first.fetch("outcomes"), Mention.find(origin.first).reply_outcomes

    assert_completed owner_command("change_seat", { "id" => hub.id, "enabled" => false })
    written = events_written { assert_equal first, post_reply(author, origin, entries, key: key) }
    assert_empty written
    rows = Leverage::Reads::Chat.call(scenario.workspace_id, owner: true).fetch(:messages)
    displayed = rows.find { |row| row.dig(:message, :id) == first.fetch("reply_id") }
    assert_equal first.fetch("outcomes"), displayed.fetch(:outcomes)
  end

  test "an agent's typed @name in its reply text opens no mention" do
    author = capable_seat(role: "orchestrator")
    named = capable_seat(name: "Made-up Helper")
    attempt = open_from_owner(author)
    id, run = attempt
    result = assert_completed(seat_command(author, "reply_to_mention", { "id" => id, "attempt_id" => run,
      "text" => "Over to you, @Made-up Helper and @owner.", "mentions" => [] })).result
    assert_empty result.fetch("outcomes")
    assert_empty agent_mentions
    assert_empty Mention.where(workspace_id: scenario.workspace_id, seat_id: named.id)
    assert_equal "Over to you, @Made-up Helper and @owner.", ChatMessage.find(result.fetch("reply_id")).text
  end

  test "wrong roles and unknown or out-of-workspace IDs refuse the whole reply" do
    author = capable_seat
    reader = own_seat
    attempt = open_from_owner(author)
    written = events_written { assert_refused "forbidden", send_reply(author, attempt, [ target("owner"), target(reader) ]) }
    assert_empty written
    assert_empty agent_mentions
    post_reply(author, attempt, [])

    orchestrator = capable_seat(role: "orchestrator")
    open = open_from_owner(orchestrator)
    foreign = Scenario.new.seat
    [ target(foreign), { "seat_id" => SecureRandom.uuid } ].each do |entry|
      written = events_written { assert_refused "invalid_state", send_reply(orchestrator, open, [ target("owner"), entry ]) }
      assert_empty written
    end
    assert_empty agent_mentions
    assert_equal "started", Mention.find(open.first).state
    assert_equal "admitted", post_reply(orchestrator, open, [ target("owner") ]).fetch("outcomes").sole.fetch("outcome")
  end

  %w[disabled removed].each do |state|
    test "a #{state} workspace seat has a per-entry outcome and uses no quota" do
      author = capable_seat(role: "orchestrator")
      unavailable = own_seat
      available = Array.new(2) { own_seat }
      if state == "disabled"
        assert_completed owner_command("change_seat", { "id" => unavailable.id, "enabled" => false })
      else
        assert_completed owner_command("remove_seat", { "id" => unavailable.id })
      end
      attempt = open_from_owner(author)
      entries = [ target(unavailable), target("owner"), *available.map { |seat| target(seat) } ]
      key = new_key
      result = post_reply(author, attempt, entries, key: key)
      outcomes = result.fetch("outcomes")

      assert_equal entries, outcomes.pluck("target")
      assert_equal %w[invalid_state admitted admitted admitted], outcomes.pluck("outcome")
      assert_nil outcomes.first.fetch("mention_id")
      assert_equal 3, agent_mentions.count
      assert_equal "A made-up reply", ChatMessage.find(result.fetch("reply_id")).text
      assert_matches_component("MentionReplyResult", result)
      assert_empty events_written { assert_equal result, post_reply(author, attempt, entries, key: key) }

      messages = Leverage::Reads::Chat.call(scenario.workspace_id, owner: true).fetch(:messages)
      row = messages.find { |message| message.dig(:message, :id) == result.fetch("reply_id") }
      assert_equal outcomes, row.fetch(:outcomes)
    end
  end

  test "a seat disabled between reading mention material and replying does not block other entries" do
    author = capable_seat(role: "orchestrator")
    recipient = own_seat
    attempt = open_from_owner(author)
    assert_includes Leverage::Reads::MentionMaterial.call(author, *attempt).fetch(:enabled_seats).pluck(:id), recipient.id
    assert_completed owner_command("change_seat", { "id" => recipient.id, "enabled" => false })

    result = post_reply(author, attempt, [ target(recipient), target("owner") ])
    assert_equal [ [ "invalid_state", nil ], [ "admitted", agent_mentions.sole.id ] ],
      result.fetch("outcomes").map { |entry| entry.values_at("outcome", "mention_id") }
  end

  test "orchestrator routing uses role first, latest poll within a role and job standing" do
    author = capable_seat
    time = scenario.database_now
    older = capable_seat(role: "orchestrator", last_polled_at: time - 20.seconds)
    newer = capable_seat(role: "orchestrator", last_polled_at: time - 10.seconds)
    general_old = capable_seat(role: "general", last_polled_at: time - 5.seconds)
    general_new = capable_seat(role: "general", last_polled_at: time - 2.seconds)
    capable_seat(role: "orchestrator", last_polled_at: time, paused: true)
    capable_seat(role: "orchestrator", last_polled_at: time, may_work: false)
    own_seat(role: "orchestrator", last_polled_at: time)

    assert_equal newer.id, route_to_orchestrator(author).seat_id
    assert_completed owner_command("change_seat", { "id" => newer.id, "enabled" => false })
    assert_equal older.id, route_to_orchestrator(author).seat_id
    assert_completed owner_command("remove_seat", { "id" => older.id })
    routed = route_to_orchestrator(author)
    assert_equal general_new.id, routed.seat_id
    assert routed.routed_as_orchestrator
    assert_completed owner_command("remove_seat", { "id" => general_new.id })
    assert_equal general_old.id, route_to_orchestrator(author).seat_id
    assert_completed owner_command("remove_seat", { "id" => general_old.id })
    none = post_reply(author, open_from_owner(author), [ target("orchestrator"), target("owner") ])
    assert_equal %w[no_orchestrator admitted], none.fetch("outcomes").pluck("outcome")
    assert_nil none.fetch("outcomes").first.fetch("mention_id")
  end

  # FR-131: the alias skips an app-run orchestrator whose harness has no reply
  # isolation, even one that declared mention (on a contract copy where
  # Grok has none; it is best-effort in the shipping contract).
  test "orchestrator routing skips an app-run seat that cannot reply" do
    author = capable_seat
    time = scenario.database_now
    fallback = capable_seat(role: "orchestrator", last_polled_at: time - 10.seconds)
    unisolated = app_run_seat("grok", role: "orchestrator", last_polled_at: time)
    assert_equal unisolated.id, route_to_orchestrator(author).seat_id
    without_reply_isolation("grok") { assert_equal fallback.id, route_to_orchestrator(author).seat_id }
  end

  # FR-131, FR-154: among the seats the alias may open for, one whose
  # harness passes a flag meant to restrict its tools for a reply comes
  # before one whose reply runs with full tools (Antigravity): the harness
  # descriptor's reply_restricts_tools. The latest poll decides within each
  # group, and role still comes first. A seat that connects on its own runs
  # nothing Leverage starts, so it counts with the first group.
  test "orchestrator routing prefers a harness that restricts a reply's tools, then the latest poll" do
    author = capable_seat
    time = scenario.database_now
    full_tools = app_run_seat("gemini", role: "orchestrator", last_polled_at: time)
    older = app_run_seat("claude", role: "orchestrator", last_polled_at: time - 20.seconds)
    newer = app_run_seat("codex", role: "orchestrator", last_polled_at: time - 10.seconds)
    refute Leverage::Providers.reply_restricts_tools?(full_tools)
    assert Leverage::Providers.reply_restricts_tools?(newer)

    assert_equal newer.id, route_to_orchestrator(author).seat_id
    assert_completed owner_command("remove_seat", { "id" => newer.id })
    assert_equal older.id, route_to_orchestrator(author).seat_id
    own = capable_seat(role: "orchestrator", last_polled_at: time - 5.seconds)
    assert_equal own.id, route_to_orchestrator(author).seat_id
    assert_completed owner_command("remove_seat", { "id" => own.id })
    assert_completed owner_command("remove_seat", { "id" => older.id })
    assert_equal full_tools.id, route_to_orchestrator(author).seat_id, "with no other, the full-tools seat is still chosen"
  end

  test "an orchestrator cannot name itself by ID or receive its own alias" do
    time = scenario.database_now
    author = capable_seat(role: "orchestrator", last_polled_at: time)
    backup = capable_seat(role: "general", last_polled_at: time - 10.seconds)
    attempt = open_from_owner(author)
    material = Leverage::Reads::MentionMaterial.call(author, *attempt)
    refute_includes material.fetch(:enabled_seats).pluck(:id), author.id
    recipient = own_seat
    entries = [ { "seat_id" => author.id.upcase }, target("owner"), target(backup), target(recipient) ]
    key = new_key
    result = post_reply(author, attempt, entries, key: key)
    assert_equal %w[invalid_state admitted admitted admitted], result.fetch("outcomes").pluck("outcome")
    assert_nil result.fetch("outcomes").first.fetch("mention_id")
    assert_equal 3, agent_mentions.count
    assert_equal "A made-up reply", ChatMessage.find(result.fetch("reply_id")).text
    assert_matches_component("MentionReplyResult", result)
    assert_empty events_written { assert_equal result, post_reply(author, attempt, entries, key: key) }

    result = post_reply(author, open_from_owner(author), [ target("orchestrator") ])
    assert_equal backup.id, Mention.find(result.fetch("outcomes").sole.fetch("mention_id")).seat_id
    assert_completed owner_command("remove_seat", { "id" => backup.id })
    alone = post_reply(author, open_from_owner(author), [ target("orchestrator"), target("owner") ])
    assert_equal %w[no_orchestrator admitted], alone.fetch("outcomes").pluck("outcome")
  end

  test "a General seat can name an agent only on the attempt routed as orchestrator" do
    author = capable_seat
    general = capable_seat(role: "general")
    recipient = own_seat
    direct = open_from_owner(general)
    assert_empty Leverage::Reads::MentionMaterial.call(general, *direct).fetch(:enabled_seats)
    assert_refused "forbidden", send_reply(general, direct, [ target(recipient) ])
    assert_empty events_written { assert_refused "forbidden", send_reply(general, direct, [ target(general), target("owner") ]) }
    post_reply(general, direct, [])

    routed = route_to_orchestrator(author)
    assert_equal general.id, routed.seat_id
    elevated = started(general, routed.id)
    assert_includes Leverage::Reads::MentionMaterial.call(general, *elevated).fetch(:enabled_seats).pluck(:id), recipient.id
    result = post_reply(general, elevated, [ target(general), target(recipient) ])
    refused, admitted = result.fetch("outcomes")
    assert_equal [ "invalid_state", nil ], refused.values_at("outcome", "mention_id")
    assert_equal recipient.id, Mention.find(admitted.fetch("mention_id")).seat_id

    fresh = open_from_owner(general)
    assert_refused "forbidden", send_reply(general, fresh, [ target(recipient) ])
  end

  test "Reply and Dismiss bind to one group's current entry and preserve its source" do
    sender = capable_seat
    project = scenario.project
    task = scenario.task(project: project)
    from_chat = post_reply(sender, open_from_owner(sender), [ target("owner") ])
    comment = assert_completed(owner_command("add_comment", { "id" => task.id, "text" => "A made-up task request",
      "mentioned_seat_ids" => [ sender.id ] })).result.fetch("comment_id")
    from_task = post_reply(sender, started(sender, Mention.find_by!(source_comment_id: comment).id), [ target("owner") ])
    chat_id = from_chat.fetch("outcomes").sole.fetch("mention_id")
    task_id = from_task.fetch("outcomes").sole.fetch("mention_id")
    item = InboxItem.find_by!(workspace_id: scenario.workspace_id, kind: "agent_mentioned_you")
    original_revision = item.revision
    old_dismiss = binding(item, "dismiss", chat_id)
    task_reply = binding(item, "reply", task_id)

    written = events_written do
      assert_refused "invalid_state", owner_command("reply_to_agent_mention",
        { "id" => chat_id, "text" => "Wrong source", "binding" => task_reply })
      assert_refused "invalid_state", owner_command("dismiss_agent_mention", { "id" => task_id, "binding" => old_dismiss })
    end
    assert_empty written
    assert_equal [ chat_id, task_id ], item.reload.facts.fetch("mention_ids")

    chat_count = ChatMessage.where(workspace_id: scenario.workspace_id).count
    assert_completed owner_command("reply_to_agent_mention",
      { "id" => task_id, "text" => "A made-up owner's task reply", "binding" => task_reply })
    closed = Mention.find(task_id)
    assert_equal "replied", closed.state
    assert_equal chat_count, ChatMessage.where(workspace_id: scenario.workspace_id).count
    assert_equal [ task.id, "owner", "A made-up owner's task reply" ],
      Comment.find(closed.reply_comment_id).values_at(:task_id, :author_kind, :text)
    followup = Mention.find_by!(source_comment_id: closed.reply_comment_id)
    assert_equal [ sender.id, task.id, comment, project.id ], followup.values_at(:seat_id, :task_id, :owner_comment_id, :billing_project_id)
    assert_equal [ "open", original_revision + 1, [ chat_id ] ], [ item.reload.state, item.revision, item.facts.fetch("mention_ids") ]

    assert_refused "invalid_state", owner_command("dismiss_agent_mention", { "id" => chat_id, "binding" => old_dismiss })
    assert_completed owner_command("dismiss_agent_mention", { "id" => chat_id, "binding" => binding(item, "dismiss", chat_id) })
    assert_equal "withdrawn", Mention.find(chat_id).state
    assert_equal "A made-up reply", ChatMessage.find(from_chat.fetch("reply_id")).text
    assert_equal [ "resolved", [] ], [ item.reload.state, item.facts.fetch("mention_ids") ]
  end

  test "a removed sender's entries can still be dismissed and each source remains visible" do
    sender = capable_seat
    opened = 2.times.map do
      post_reply(sender, open_from_owner(sender), [ target("owner") ]).fetch("outcomes").sole.fetch("mention_id")
    end
    item = InboxItem.find_by!(workspace_id: scenario.workspace_id, kind: "agent_mentioned_you")
    selected = binding(item, "reply", opened.first)
    selected_dismiss = binding(item, "dismiss", opened.first)
    events = events_written { assert_completed owner_command("remove_seat", { "id" => sender.id }) }
    revision = events.select { |event| event.type == "inbox.revised" }.sole
    assert_equal [ item.id, selected.fetch("revision") + 1, events.first.id ],
      [ revision.subject_id, revision.payload.fetch("revision"), revision.cause_id ]

    fields = Leverage::InboxSolutions.new(scenario.workspace_id, [ item.reload ]).fields(item)
    assert_equal opened, fields.fetch(:mentions).pluck(:mention_id)
    assert_equal %w[dismiss dismiss other], fields.fetch(:solutions).pluck(:choice)
    assert_equal opened, fields.fetch(:solutions).filter_map { |option| option.dig(:shown_values, "mention_id") }
    written = events_written do
      assert_refused "invalid_state", owner_command("reply_to_agent_mention",
        { "id" => opened.first, "text" => "A response to the old option.", "binding" => selected })
      assert_refused "invalid_state", owner_command("dismiss_agent_mention",
        { "id" => opened.first, "binding" => selected_dismiss })
    end
    assert_empty written
    assert_completed owner_command("dismiss_agent_mention", { "id" => opened.first, "binding" => binding(item, "dismiss", opened.first) })
    assert_equal [ opened.last ], item.reload.facts.fetch("mention_ids")
  end

  private

  def capable_seat(**columns)
    seat = own_seat(**columns)
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
    seat
  end

  def app_run_seat(provider, **columns)
    seat = scenario.seat(credential: scenario.credential(provider: provider), **columns)
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
    seat
  end

  def started(seat, mention_id)
    attempt = assert_completed(seat_command(seat, "start_mention", { "id" => mention_id })).result.fetch("attempt_id")
    [ mention_id, attempt ]
  end

  def open_from_owner(seat)
    posted = assert_completed owner_command("post_chat_message",
      { "text" => "A made-up owner message", "mentioned_seat_ids" => [ seat.id ] })
    started(seat, posted.result.fetch("mention_ids").sole)
  end

  def target(value) = value.is_a?(Seat) ? { "seat_id" => value.id } : { "alias" => value }

  def send_reply(seat, attempt, entries, key: new_key)
    id, run = attempt
    seat_command(seat, "reply_to_mention", { "id" => id, "attempt_id" => run, "text" => "A made-up reply", "mentions" => entries }, key: key)
  end

  def post_reply(seat, attempt, entries, **options) = assert_completed(send_reply(seat, attempt, entries, **options)).result

  def route_to_orchestrator(author)
    result = post_reply(author, open_from_owner(author), [ target("orchestrator") ])
    Mention.find(result.fetch("outcomes").sole.fetch("mention_id"))
  end

  def agent_mentions = Mention.where(workspace_id: scenario.workspace_id, author_kind: "seat")

  def binding(item, choice, id)
    { "item_id" => item.id, "revision" => item.revision, "choice" => choice, "shown_values" => { "mention_id" => id } }
  end
end
