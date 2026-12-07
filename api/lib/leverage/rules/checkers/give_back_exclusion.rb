module Leverage
  module Rules
    module Checkers
      # Claim standing is derived from release and owner-action events. The
      # releasing seat, rather than the last holder on the task, matters.
      module GiveBackExclusion
        KEY = "give_back_exclusion".freeze
        OWNER_RESETS = %w[task.contract_changed task.ready task.promoted task.returned_for_rework question.answered].freeze

        module_function

        def blocking(workspace_id)
          Catalog.enabled(workspace_id).find { |entry| entry.rule.key == KEY && entry.version.on_fail == "block" }
        end

        def releases(task, review_id: nil, before: nil)
          active_releases(task.workspace_id, review_id: review_id, before: before)
            .where(task_id: task.id).order(:seq).pluck(:actor_id, :id).to_h
        end

        # releases(task, review_id:) for each of the reviews, as one read:
        # a Hash of each review id to its seat id => release event id, with
        # an entry for every review that has releases. What re-evaluating
        # "No reviewer is eligible" asks of all the waiting reviews under
        # the workspace lock. A review's event is the task's (subject_id
        # names the review), so no task is needed.
        def releases_by_review(workspace_id, review_ids)
          return {} if review_ids.empty?

          active_releases(workspace_id, review_id: review_ids).order(:seq).pluck(:subject_id, :actor_id, :id)
            .each_with_object({}) { |(review_id, seat_id, id), found| (found[review_id] ||= {})[seat_id] = id }
        end

        # A release stops excluding its seat when the owner changes the task
        # or the builder submits a new work reference. Historical audits must
        # see only resets that had occurred by the event they are checking.
        def active_releases(workspace_id, review_id: nil, before: nil)
          releases = Event.where(workspace_id: workspace_id, actor_kind: "seat")
          releases = if review_id
            releases.where(type: "review.released", subject_id: review_id, cause_id: nil)
          else
            releases.where(type: "task.released").where("payload->>'reason' = 'unable_to_continue'")
          end
          resets = Event.from("events AS resets").select("1")
            .where("resets.workspace_id = events.workspace_id AND resets.task_id = events.task_id AND resets.seq > events.seq")
            .where("(resets.actor_kind = 'owner' AND resets.type IN (?)) OR " \
                   "(resets.type = 'task.submitted' AND resets.payload->>'work_reference_changed' = 'true')", OWNER_RESETS)
          if before
            releases = releases.where("events.seq < ?", before)
            resets = resets.where("resets.seq < ?", before)
          end
          releases.where.not(resets.arel.exists)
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
