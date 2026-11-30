module Leverage
  module Rules
    module Checkers
      # Claim standing is derived from release and owner-action events. The
      # releasing seat, rather than the last holder on the task, matters.
      module GiveBackExclusion
        KEY = "give_back_exclusion".freeze
        OWNER_RESETS = %w[task.contract_changed task.ready task.promoted task.returned_for_rework question.answered].freeze
        HISTORY = [ *OWNER_RESETS, "task.submitted", "task.released", "review.released" ].freeze

        module_function

        def blocking(workspace_id)
          Catalog.enabled(workspace_id).find { |entry| entry.rule.key == KEY && entry.version.on_fail == "block" }
        end

        def releases(task, review_id: nil, before: nil)
          by_seat = {}
          history = Event.where(workspace_id: task.workspace_id, task_id: task.id, type: HISTORY).order(:seq)
          history = history.where("seq < ?", before) if before
          history.each do |event|
            if reset?(event)
              by_seat.clear
            elsif event.actor_kind == "seat" && released?(event, review_id)
              by_seat[event.actor_id] = event.id
            end
          end
          by_seat
        end

        def reset?(event)
          return event.payload["work_reference_changed"] if event.type == "task.submitted"

          event.actor_kind == "owner" && OWNER_RESETS.include?(event.type)
        end

        def released?(event, review_id)
          if review_id
            event.type == "review.released" && event.subject_id == review_id && event.cause_id.nil?
          else
            event.type == "task.released" && event.payload["reason"] == "unable_to_continue"
          end
        end

        def call(version:, request:, task:)
          answer(release_for(task, request))
        end

        def release_for(task, request)
          if request.hook == "review.assign"
            review = Review.find_by(workspace_id: task.workspace_id, task_id: task.id, round: task.round)
            return unless review
          end

          releases(task, review_id: review&.id)[request.subject_id]
        end

        def answer(release)
          reason = "You gave this work back. Wait for the owner to act before taking it again." if release
          AppCheckers::Result.new(result: release ? "failed" : "passed", reason: reason, effect: nil)
        end
      end
    end
  end
end
