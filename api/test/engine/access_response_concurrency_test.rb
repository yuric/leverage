require "test_helper"
require_relative "entries/jobs_support"

class AccessResponseConcurrencyTest < CommittingTestCase
  include JobsSupport

  test "a response saved during the first read stays unread until it is actually returned" do
    builder = scenario.seat
    task = scenario.task(state: "working", builder: builder)
    access = seat_command(builder, "request_access", { "id" => task.id, "description" => "Read the folder." }).result
    id = access.fetch("access_request_id")
    params = { "id" => task.id, "rid" => id, "text" => "First." }
    assert_completed owner_command("save_access_response", params)
    pool = ActiveRecord::Base.connection_pool
    locked = Queue.new
    resume = Queue.new
    pid = Queue.new
    reader = Thread.new do
      pool.with_connection do
        # Stop after choosing the unread responses, before marking them.
        notify = lambda do |*, payload|
          if Thread.current[:pause_access_read] && payload[:sql].include?('FROM "access_responses"')
            Thread.current[:pause_access_read] = false
            locked.push(true)
            resume.pop
          end
        end
        Thread.current[:pause_access_read] = true
        ActiveSupport::Notifications.subscribed(notify, "sql.active_record") do
          T::ReadAccessResponses.call(builder, task.id, id)
        end
      end
    end

    assert locked.pop(timeout: 10), "the first read did not reach the responses"
    writer = Thread.new do
      pool.with_connection do |connection|
        pid.push(connection.select_value("SELECT pg_backend_pid()"))
        owner_command("save_access_response", params.merge("text" => "Second."))
      end
    end
    backend = Integer(pid.pop(timeout: 10))
    Timeout.timeout(10) do
      ActiveRecord::Base.uncached do
        sleep 0.01 until pool.lease_connection.select_value("SELECT cardinality(pg_blocking_pids(#{backend})) > 0")
      end
    end
    resume.push(true)
    assert_equal [ "First." ], reader.value.fetch(:responses).pluck(:text)
    assert_completed writer.value
    rows = AccessResponse.where(access_request_id: id).order(:created_at)
    first, second = rows.to_a
    assert first.read_at
    assert_nil second.read_at

    assert_equal id, Leverage::Reads::NextItem.call(builder).fetch("id")
    2.times do
      shown = T::ReadAccessResponses.call(builder, task.id, id).fetch(:responses)
      assert_equal [ first.id, second.id ], shown.pluck(:id)
      assert shown.all? { |row| row.fetch(:read_at) }
    end
    events = Event.where(workspace_id: scenario.workspace_id, subject_id: id, type: "access.response_read").order(:seq)
    assert_equal [ first.id, second.id ].map { |rid| AccessRequest.response_read_key(rid) }, events.pluck(:command_id)
  ensure
    resume&.push(true)
    reader&.join(10)
    writer&.join(10)
  end
end
