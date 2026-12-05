module Leverage
  module Transitions
    module Entries
      # The sweep's timer for hosted requests (timers.json
      # hosted_request_timeout; PRD FR-173, FR-175, FR-180): a snapshot_work,
      # build_image or deploy_app request with no progress for 120 seconds
      # holds its task, at the request's due time, with snapshot_failed,
      # build_unavailable or deploy_failed. The cause is no_helper_running,
      # or hosting_unreachable for a deploy while the helper still reports.
      # A task with any open hold is skipped until it has none (the
      # re-review, N7). A still-unfinished request can finish late and close
      # the hold. A request a helper restart failed needs an owner retry.
      class HostedRequestTimeout < Entry
        BATCH = 100

        def perform(ctx)
          limit = Integer(ctx.request.params.fetch("limit", BATCH))
          timed_out = HostedApps.due_requests(ctx.workspace.id, ctx.at, limit: limit).map do |request, task, action, due_at|
            HostedApps.time_out(ctx, request, task, action, due_at)
            request.id
          end
          @result = { "timed_out_request_ids" => timed_out }
        end
      end
    end
  end
end
