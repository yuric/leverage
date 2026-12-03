module Leverage
  module Transitions
    module Entries
      class DeclareCapabilities < Entry
        def load(ctx)
          @seat = Seat.find_by!(workspace_id: ctx.workspace.id, id: ctx.request.caller_id, removed_at: nil)
          @capabilities = ctx.request.params.fetch("capabilities")
          unless Http::RequestSchema.schemer.ref("#/components/schemas/CapabilitiesRequest").valid?({ "capabilities" => @capabilities })
            raise Invalid, "Invalid capabilities."
          end
        end

        def perform(ctx)
          scope = SeatCapability.where(workspace_id: @seat.workspace_id, seat_id: @seat.id)
          scope.where.not(capability: @capabilities).delete_all
          (@capabilities - scope.pluck(:capability)).each { |value| scope.create!(capability: value) }
          declared = ctx.emit("seat.capabilities_declared", subject: @seat, payload: { capabilities: @capabilities })
          ImageTool.release(ctx, @seat, @capabilities, cause: declared)
        end
      end
    end
  end
end
