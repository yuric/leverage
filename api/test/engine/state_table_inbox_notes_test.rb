require "test_helper"
require_relative "entries/jobs_support"

class StateTableInboxNotesTest < ActiveSupport::TestCase
  include JobsSupport
  COMMANDS = %w[add_inbox_note].freeze

  StateTableCases.define(self, COMMANDS) do |kase|
    use_scenario
    item = InboxItem.create!(workspace_id: scenario.workspace_id, about_kind: "workspace", about_id: scenario.workspace_id,
      kind: "agent_tasks_at_limit", choices: [ "other" ], facts: {}, opened_at: scenario.database_now)
    text = "Use this workspace for the example."
    params = { "id" => item.id, "text" => text, "binding" => { "item_id" => item.id, "revision" => 1,
      "choice" => "other", "shown_values" => { "text" => text } } }
    events = events_written { assert_completed(owner_command(kase.command, params)) }
    assert_equal kase.events + [ "inbox.revised" ], types(events)
    assert_equal [ item.id, item.id ], events.map(&:subject_id)
    assert_equal text, InboxNote.find(events.first.payload.fetch("note_id")).text
  end
end
