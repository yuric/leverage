module Leverage
  module Transitions
    module Entries
      # Remove checks live references before deleting the credential (CR-32).
      # Its absence may change which candidates a held task can wait for.
      # A token that stopped working is removed while tasks wait on it
      # (FR-065, CredentialUse): each such hold closes when its seat has an
      # available candidate, and otherwise its token_stopped item is
      # resolved and the item for what still blocks the task opens. Either
      # resolution carries the choice remove.
      class RemoveCredential < Entry
        CHOICE = "remove".freeze

        def load(ctx)
          scope = ctx.request.params["pending_login"] == true ? Credential.pending_logins : Credential.added
          @credential = scope.find_by(workspace_id: ctx.workspace.id, id: ctx.request.params["id"])
          raise NotFound, "No such credential" unless @credential
        end

        def refusals(_ctx)
          causes = [ state_refusal(nil) ]
          causes << Refusal.new(code: "credential_in_use") if CredentialUse.in_use?(@credential)
          causes.compact
        end

        def perform(ctx)
          if @credential.last_verified_at.nil?
            CredentialUse.discard_pending_login(ctx, @credential)
            return
          end
          CredentialUse.release(ctx, @credential)
          removed = ctx.emit("credential.removed", subject: @credential, payload: {})
          @credential.destroy!
          AgentManagement.scrub_removed_credential(ctx.workspace.id, @credential.id)
          Handoff.reevaluate(ctx, cause: removed, choice: CHOICE)
        end
      end
    end
  end
end
