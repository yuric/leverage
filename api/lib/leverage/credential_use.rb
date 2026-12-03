module Leverage
  # The references that stop Remove, and those it clears before deleting
  # a credential (PRD, Credentials, CR-32). The caller holds the workspace lock.
  module CredentialUse
    module_function

    # A token that stopped working is the exception (FR-065): the tasks
    # waiting on it under a credential_signed_out hold that names it, those
    # holds and their items do not keep it, so that Remove, one of its
    # token_stopped item's two choices, can end the wait.
    def in_use?(credential)
      named = { workspace_id: credential.workspace_id, credential_id: credential.id }
      stopped = stopped_token_holds(credential)
      seats = Seat.where(workspace_id: credential.workspace_id, removed_at: nil)
      seats.where(credential_id: credential.id).or(seats.where(run_credential_id: credential.id)).exists? ||
        Task.where(named).where.not(state: %w[done cancelled]).where.not(id: stopped.select(:task_id)).exists? ||
        Review.exists?(**named, verdict: nil) ||
        Job.exists?(**named, state: %w[queued claimed]) ||
        Hold.where(**named, closed_at: nil).where.not(id: stopped.select(:id)).exists? ||
        open_items_beside(InboxItem.where(**named, state: "open"), stopped).exists?
    end

    # The items of scope that are not on one of the holds (an item with no
    # hold included, which NOT IN alone would leave out).
    def open_items_beside(scope, holds)
      scope.where(hold_id: nil).or(scope.where.not(hold_id: holds.select(:id)))
    end
    private_class_method :open_items_beside

    # The open credential_signed_out holds that name a signed-out token.
    def stopped_token_holds(credential)
      return Hold.none unless credential.token? && credential.state == "signed_out"

      Hold.where(workspace_id: credential.workspace_id, credential_id: credential.id, closed_at: nil,
        reason: "credential_signed_out")
    end

    # A replacement has its own id and therefore its own helper settings folder.
    # Mark even a previously failed Add so a delayed report is harmless and
    # the old id cannot later name another account.
    def discard_pending_login(ctx, credential)
      requests = HelperRequest.where(workspace_id: ctx.workspace.id, credential_id: credential.id, kind: "run_add_checks")
      if requests.empty?
        SeatRuns.queue(ctx, "run_add_checks", credential_id: credential.id,
          params: { "provider" => credential.provider, "credential_kind" => "login" })
      end
      requests.update_all(state: "failed", result: nil, finished_at: ctx.at, updated_at: ctx.at)
      credential.destroy!
    end

    def release(ctx, credential)
      removed = Seat.where(workspace_id: ctx.workspace.id).where.not(removed_at: nil)
      removed.where(credential_id: credential.id).update_all(credential_id: nil, updated_at: ctx.at)
      removed.where(run_credential_id: credential.id).update_all(run_credential_id: nil, updated_at: ctx.at)
      HelperRequest.where(workspace_id: ctx.workspace.id, credential_id: credential.id, state: SeatRuns::UNFINISHED)
        .where.not(kind: "stop_seat").update_all(state: "failed", result: nil, finished_at: ctx.at, updated_at: ctx.at)
    end
  end
end
