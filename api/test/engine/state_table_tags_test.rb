require "test_helper"
require_relative "entries/jobs_support"

class StateTableTagsTest < ActiveSupport::TestCase
  include JobsSupport

  COMMANDS = %w[add_tag change_tag remove_tag resolve_tag downgrade_tag offer_blocked_task_again remove_wait].freeze

  StateTableCases.define(self, COMMANDS) do |kase|
    use_scenario
    seat = own_seat
    task = kase.from == "finishing" ? scenario.finishing_task(builder: seat) : scenario.task(state: kase.from, builder: seat)
    tag = scenario.blocked_tag(task)
    request = tag_request(kase.command, task, tag, seat)
    events = events_written do
      outcome = T.apply(request)
      if kase.invalid_state?
        ctx = scenario.context(request: request)
        entry = T::Table.entry_for(kase.command).new
        entry.load(ctx)
        refusals = entry.refusals(ctx)
        assert_includes refusals.map { |r| r.is_a?(T::Refusal) ? r.code : r }, "invalid_state"
        assert_refused(T::Precedence.first(refusals).code, outcome)
      else
        assert_completed(outcome)
      end
    end
    assert_equal kase.events, types(events)
    assert_equal kase.to || kase.from, task.reload.state
  end

  private

  def tag_request(command, task, tag, seat)
    params = { "id" => task.id, "tid" => tag.id, "revision" => tag.revision }
    case command
    when "add_tag"
      owner_request(command, { "id" => task.id, "kind" => "warning", "statement" => "Check the example." })
    when "change_tag"
      owner_request(command, params.merge("kind" => "warning"))
    when "downgrade_tag"
      seat_request(seat, command, params.merge("reason" => "The example is available."))
    when "remove_wait"
      named = scenario.task(state: "cancelled")
      TaskTag.create!(workspace_id: task.workspace_id, task_id: task.id, kind: "wait", target_task_id: named.id,
        added_at: Time.current, added_by_kind: "owner")
      owner_request(command, { "id" => task.id })
    when "offer_blocked_task_again"
      TagReleaseExclusion.create!(workspace_id: task.workspace_id, task_id: task.id, seat_id: seat.id,
        tag_revisions: { tag.id => tag.revision })
      owner_request(command, { "id" => task.id, "seat_ids" => [ seat.id ] })
    else
      owner_request(command, params)
    end
  end
end
