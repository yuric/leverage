module Leverage
  module Transitions
    # The write behind a poll (PRD L217; milestone 2 plan EN-20, IN-10): a
    # seat's last polled time at most every 10 seconds, the helper's last
    # report every 15, a development owner's last use every 5 minutes, or
    # a hosted owner's first authenticated use. It is
    # not a command and writes no event; like every writer it takes the
    # workspace lock, and it takes it only when the write is due, so a poll
    # that is not due costs one SELECT and holds nothing.
    #
    #   Leverage::Transitions::RecordPoll.seat(seat)        # true when written
    module RecordPoll
      SEAT_SECONDS = 10
      HELPER_SECONDS = 15
      SESSION_SECONDS = 300

      module_function

      def seat(seat) = record(Seat, seat, :last_polled_at, SEAT_SECONDS)
      def helper(helper) = record(::Helper, helper, :last_reported_at, HELPER_SECONDS)
      def session(session)
        return record(Session, session, :last_used_at, SESSION_SECONDS) unless HostedAccount::HOSTED
        return if session.last_used_at

        # The first owner use confirms receipt of the local bearer before
        # seats and the helper can use the workspace.
        active = Session.transaction do
          WorkspaceLock.take(session.workspace_id)
          current = Session.uncached { Session.find_by(id: session.id) }
          raise Unauthenticated unless current
          next false unless Tokens.active_hosted_lease?(current)

          current.update!(last_used_at: Time.current) unless current.last_used_at
          true
        end
        raise Tokens::WorkspaceLocked unless active
      end

      # Writes the column of the row to the database clock if it is empty or
      # older than seconds. Returns whether it wrote.
      def record(model, row, column, seconds)
        return false unless model.where(id: row.id).where(due(column), seconds).exists?

        ActiveRecord::Base.transaction(requires_new: true) do
          _workspace, at = WorkspaceLock.take(row.workspace_id)
          # Again under the lock: a poll that took it first has written.
          model.where(id: row.id).where("#{column} IS NULL OR #{column} <= ?", at - seconds)
            .update_all(column => at) == 1
        end
      end

      def due(column) = "#{column} IS NULL OR #{column} <= clock_timestamp() - (? * interval '1 second')"
    end
  end
end
