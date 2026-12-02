module Leverage
  module Transitions
    module Entries
      class AddInboxNote < Entry
        def load(ctx)
          @item = InboxItem.find_by(workspace_id: ctx.workspace.id, id: ctx.request.params["id"]) || raise(NotFound, "No such item")
          @text = ctx.request.params.fetch("text").strip
          raise Invalid, "Enter note text between 1 and 4000 characters." unless @text.length.between?(1, 4000)
        end

        def refusals(ctx)
          return [] if ctx.request.params["binding"] && @item.state == "open" && @item.about_kind != "task"

          [ "invalid_state" ]
        end

        def perform(ctx)
          note = InboxNote.create!(workspace_id: ctx.workspace.id, inbox_item_id: @item.id, text: @text, created_at: ctx.at)
          project_id = @item.about_id if @item.about_kind == "project"
          event = ctx.emit("inbox.note_added", project_id: project_id, subject: @item, payload: { note_id: note.id })
          InboxItems.revise(ctx, @item, cause: event)
          @result = { "note_id" => note.id }
        end
      end
    end
  end
end
