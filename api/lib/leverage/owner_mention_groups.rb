module Leverage
  # One Needs you item per mentioning agent, with one independently closable entry per source.
  module OwnerMentionGroups
    KIND = "agent_mentioned_you".freeze
    module_function

    def group(mention)
      InboxItem.where(workspace_id: mention.workspace_id, kind: KIND, about_kind: "seat", about_id: mention.author_seat_id, state: "open")
    end

    def add(ctx, mention, cause)
      item = group(mention).first
      if item
        item.update!(facts: item.facts.merge("mention_ids" => item.facts.fetch("mention_ids") + [ mention.id ]))
        InboxItems.revise(ctx, item, cause: cause)
      else
        item = group(mention).create!(choices: InboxSolutions.choice_ids(KIND), opened_at: ctx.at,
          facts: { seat_id: mention.author_seat_id, mention_ids: [ mention.id ] })
        ctx.emit("inbox.opened", subject: item, actor_kind: "app", actor_id: nil, cause_id: cause.id, payload: { kind: KIND })
      end
    end

    def remove(ctx, mention, cause)
      item = group(mention).sole
      ids = item.facts.fetch("mention_ids") - [ mention.id ]
      item.update!(facts: item.facts.merge("mention_ids" => ids))
      if ids.any?
        InboxItems.revise(ctx, item, cause: cause)
      else
        actor, id = ctx.actor
        choice = { "reply_to_agent_mention" => "reply", "dismiss_agent_mention" => "dismiss" }[ctx.request.command]
        item.update!(state: "resolved", resolved_by_kind: actor, resolved_by_id: id, resolved_at: ctx.at)
        ctx.emit("inbox.resolved", subject: item, cause_id: cause.id, payload: { choice: choice })
      end
    end
  end
end
