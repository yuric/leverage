module Leverage
  module Transitions
    module Entries
      # add_credential (milestone 2 plan IN-22 to IN-24 and milestone 6
      # plan CR-7, CR-29): inserts the credentials row at once, with the id the
      # owner's command supplies, the name, kind and provider, the request's
      # masked label, model, effort and strength rank, and the next
      # position, in state signed_out with no last_verified_at. Until the
      # helper reports every check passed it is not an added credential.
      # It queues run_add_checks for the helper, whose params hold the
      # provider and kind and never the name, and writes no event:
      # credential.added is written by report_request_result.
      #
      # A request with no strength rank adds the credential with rank 1, the
      # seats' default (milestone 3 plan HE-5); the model is the one the
      # request carries (the provider's default the app fills in).
      #
      # A token (FR-077, FR-082, ADR 0024 items 7 and 17) takes no effort; it
      # may carry a model its provider's catalog snapshot lists with a price
      # and tool support, and a per-run spend ceiling, a decimal more than
      # zero. A token without both is added but is no candidate until it has
      # them, so an app that sends neither still adds one. A login takes no
      # ceiling.
      #
      # A provider must match the kind, and only tokens carry the fixed
      # mask. A second login of a provider that allows a single login
      # (Providers.single_login?: Gemini and Grok) and a used credential id
      # are invalid. The row carries that single_login, and the database's
      # partial unique index refuses a second such login with the same
      # message if this check is ever passed over (FR-064). Duplicate names
      # are checked within the provider and kind. Reopening a matching login
      # follows its active request. Retry replaces the unverified row and
      # reserves a fresh credential id for the new helper settings folder.
      #
      # Params: "credential_id", "kind", "provider", "name", "masked_label",
      # "model", "effort", "strength_rank", "run_spend_ceiling".
      class AddCredential < Entry
        SINGLE_LOGIN_INDEX = "index_credentials_one_single_login_per_workspace".freeze

        def load(ctx)
          params = ctx.request.params
          @id, @kind, @provider, @name = params.values_at("credential_id", "kind", "provider", "name")
          raise Invalid, "The provider does not offer this credential kind" unless provider_matches_kind?

          @ceiling = SpendCeiling.parse(params["run_spend_ceiling"])
          validate_model(*params.values_at("model", "effort").map(&:to_s))

          expected_label = @kind == "api_token" ? "••••••••" : nil
          raise Invalid, "The masked label does not match the credential kind" unless params["masked_label"] == expected_label
          @name = Credential.trim_name(@name)
          raise Invalid, "A credential needs a name" if @name.blank?
          pending = Credential.pending_logins.where(workspace_id: ctx.workspace.id, provider: @provider)
          @pending = pending.detect { |row| Credential.trim_name(row.name) == @name } if @kind == "login"
          retry_id = params["retry_login_id"]
          raise NotFound, "No such unfinished login" if retry_id && retry_id != @pending&.id
          if @pending
            @resume = current_check(ctx) unless retry_id
            @id = SecureRandom.uuid if @id == @pending.id && !@resume
          elsif Providers.single_login?(@provider) && existing_login?(ctx)
            message = pending.exists? ? "#{one_login_message}. Open the unfinished login in Credentials." : one_login_message
            raise Invalid, message
          end
          raise Invalid, "That credential id is taken" if !(@resume && @resume.credential_id == @id) && credential_id_taken?(ctx)
        end

        def refusals(ctx)
          causes = [ state_refusal(nil) ]
          if Credential.name_taken?(workspace_id: ctx.workspace.id, kind: @kind, provider: @provider, name: @name, except: @pending&.id)
            causes << Refusal.new(code: "duplicate_name")
          end
          causes.compact
        end

        def perform(ctx)
          if @resume
            @result = { "credential_id" => @resume.credential_id, "helper_request_id" => @resume.id }
            return
          end

          params = ctx.request.params
          CredentialUse.discard_pending_login(ctx, @pending) if @pending
          credential = insert_row(ctx, params)
          request = SeatRuns.queue(ctx, "run_add_checks", credential_id: credential.id,
            params: { "provider" => @provider, "credential_kind" => @kind })
          @result = { "credential_id" => credential.id, "helper_request_id" => request.id }
        end

        private

        def current_check(ctx)
          HelperRequest.where(workspace_id: ctx.workspace.id, credential_id: @pending.id, kind: "run_add_checks",
            state: SeatRuns::UNFINISHED).order(:requested_at, :id).last
        end

        def insert_row(ctx, params)
          Credential.create!(id: @id, workspace_id: ctx.workspace.id, kind: @kind, provider: @provider,
            name: @name, masked_label: params["masked_label"], model: params["model"], effort: params["effort"],
            strength_rank: params["strength_rank"] || 1, position: next_position(ctx), state: "signed_out",
            last_verified_at: nil, single_login: Providers.single_login?(@provider), run_spend_ceiling: @ceiling)
        rescue ActiveRecord::RecordNotUnique => error
          raise unless error.message.include?(SINGLE_LOGIN_INDEX)

          raise Invalid, one_login_message
        end

        def one_login_message
          "A Mac holds one #{Providers.display_name(@provider)} login"
        end

        def validate_model(model, effort)
          if @kind == "api_token"
            raise Invalid, "An API token takes no effort" unless effort.empty?
            validate_token_model(model)
            return
          end

          raise Invalid, "A login has no run spend ceiling" unless @ceiling.nil?
          raise Invalid, "A login uses the tool's default for effort" unless effort.empty?

          problem = ModelCatalog.problem(provider: @provider, model: model, effort: effort, native: true)
          raise Invalid, problem if problem
        end

        # FR-070, FR-082: a token's model is one the catalog snapshot of its
        # provider lists with a price and tool support. A token added with
        # no model is kept, and is no candidate until it has one.
        def validate_token_model(model)
          return if model.empty?
          return if ModelCatalog.supports_tools?(@provider, model) && ModelCatalog.price(@provider, model)

          choices = ModelCatalog.models(@provider).select do |id|
            ModelCatalog.supports_tools?(@provider, id) && ModelCatalog.price(@provider, id)
          end
          raise Invalid, "#{Providers.display_name(@provider)} has no priced model #{model.inspect} that takes tools. " \
            "Pick #{choices.empty? ? 'none' : choices.join(', ')}."
        end

        def provider_matches_kind? =!@kind.nil? && Providers.kind(@provider) == @kind

        def existing_login?(ctx)
          Credential.exists?(workspace_id: ctx.workspace.id, kind: "login", provider: @provider)
        end

        def credential_id_taken?(ctx)
          @id.nil? || Credential.exists?(id: @id) ||
            HelperRequest.exists?(credential_id: @id, kind: "run_add_checks", state: "failed", result: nil) ||
            Event.exists?(workspace_id: ctx.workspace.id, task_id: nil, type: "credential.removed", subject_id: @id)
        end

        def next_position(ctx)
          Credential.where(workspace_id: ctx.workspace.id).maximum(:position).to_i + 1
        end
      end
    end
  end
end
