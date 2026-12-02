# FR-125 to FR-136 and FR-154: chat, mentions, and their paid attempts.
class CreateDirectingChat < ActiveRecord::Migration[8.1]
  def up
    # A task's deleted comments may still be named by a retained mention.
    change_column_null :comments, :text, true
    add_column :comments, :content_deleted_at, :timestamptz
    add_check_constraint :comments, "(text IS NULL) = (content_deleted_at IS NOT NULL)", name: "comments_deleted_text"
    create_chat_messages
    create_mentions
    add_foreign_key :chat_messages, :mentions, column: :reply_to_mention_id
    create_mention_attempts
    create_seat_capabilities
  end

  def down
    drop_table :seat_capabilities
    drop_table :mention_attempts
    remove_foreign_key :chat_messages, :mentions, column: :reply_to_mention_id
    drop_table :mentions
    drop_table :chat_messages
    # Earlier versions removed the rows of erased comments.
    execute "DELETE FROM comments WHERE content_deleted_at IS NOT NULL"
    remove_column :comments, :content_deleted_at
    change_column_null :comments, :text, false
  end

  private

  def create_chat_messages
    create_table :chat_messages, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true, index: false
      t.text :author_kind, null: false
      t.references :author_seat, type: :uuid, foreign_key: { to_table: :seats }, index: false
      t.text :text
      t.references :task, type: :uuid, foreign_key: true
      t.uuid :reply_to_mention_id, index: { unique: true }
      t.boolean :task_requested, null: false, default: false
      t.references :requested_project, type: :uuid, foreign_key: { to_table: :projects }, index: false
      t.references :requested_task, type: :uuid, foreign_key: { to_table: :tasks }, index: { unique: true }
      t.timestamptz :request_lapsed_at
      t.timestamptz :created_at, null: false
      t.timestamptz :deleted_at

      t.index [ :workspace_id, :created_at, :id ]
      t.check_constraint "(author_kind = 'owner' AND author_seat_id IS NULL) OR " \
        "(author_kind = 'seat' AND author_seat_id IS NOT NULL)", name: "chat_messages_author"
      t.check_constraint "char_length(text) BETWEEN 1 AND 4000 AND text !~ '^[[:space:]]|[[:space:]]$'",
        name: "chat_messages_trimmed_text"
      t.check_constraint "(text IS NULL) = (deleted_at IS NOT NULL)", name: "chat_messages_deleted_text"
      t.check_constraint "(task_requested AND author_kind = 'owner' AND num_nonnulls(requested_task_id, request_lapsed_at) <= 1) OR " \
        "(NOT task_requested AND num_nonnulls(requested_project_id, requested_task_id, request_lapsed_at) = 0)",
        name: "chat_messages_task_request"
    end
  end

  def create_mentions
    create_table :mentions, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true, index: false
      t.text :author_kind, null: false
      t.references :author_seat, type: :uuid, foreign_key: { to_table: :seats }, index: false
      t.references :owner_chat_message, type: :uuid, foreign_key: { to_table: :chat_messages }
      t.references :owner_comment, type: :uuid, foreign_key: { to_table: :comments }
      t.boolean :routed_as_orchestrator, null: false, default: false
      t.references :source_chat_message, type: :uuid, foreign_key: { to_table: :chat_messages }
      t.references :source_comment, type: :uuid, foreign_key: { to_table: :comments }
      # No seat id means the mention is for the workspace owner.
      t.references :seat, type: :uuid, foreign_key: true, index: false
      t.references :task, type: :uuid, foreign_key: true
      t.references :billing_project, type: :uuid, foreign_key: { to_table: :projects }
      t.text :state, null: false, default: "waiting"
      t.boolean :rearm_required, null: false, default: false
      t.references :reply_chat_message, type: :uuid, foreign_key: { to_table: :chat_messages }, index: { unique: true }
      t.references :reply_comment, type: :uuid, foreign_key: { to_table: :comments }, index: { unique: true }
      t.jsonb :reply_outcomes, null: false, default: []
      t.timestamptz :opened_at, null: false
      t.timestamptz :closed_at

      t.index [ :workspace_id, :seat_id, :opened_at ], where: "state = 'waiting' AND NOT rearm_required",
        name: "index_mentions_waiting_for_seat"
      t.index [ :workspace_id, :opened_at ], where: "author_kind = 'seat'",
        name: "index_mentions_agent_window"
      t.index [ :workspace_id, :author_seat_id, :opened_at ], where: "seat_id IS NULL AND closed_at IS NULL",
        name: "index_mentions_open_for_owner"
      t.check_constraint "(author_kind = 'owner' AND author_seat_id IS NULL AND seat_id IS NOT NULL) OR " \
        "(author_kind = 'seat' AND author_seat_id IS NOT NULL)", name: "mentions_author_and_target"
      t.check_constraint "num_nonnulls(owner_chat_message_id, owner_comment_id) = 1", name: "mentions_one_owner_message"
      t.check_constraint "num_nonnulls(source_chat_message_id, source_comment_id) = 1 AND " \
        "(source_comment_id IS NULL) = (task_id IS NULL)", name: "mentions_one_source"
      t.check_constraint "num_nonnulls(reply_chat_message_id, reply_comment_id) <= 1", name: "mentions_one_reply"
      t.check_constraint "(closed_at IS NOT NULL) = (state IN ('replied', 'withdrawn')) AND " \
        "(closed_at IS NULL OR closed_at >= opened_at)", name: "mentions_closed_state"
      t.check_constraint "state IN ('waiting', 'started', 'replied', 'withdrawn')", name: "mentions_state"
      t.check_constraint "NOT rearm_required OR state = 'waiting'", name: "mentions_rearm_only_waiting"
      t.check_constraint "jsonb_typeof(reply_outcomes) = 'array'", name: "mentions_array_reply_outcomes"
    end
  end

  def create_mention_attempts
    create_table :mention_attempts, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true, index: false
      t.references :mention, type: :uuid, null: false, foreign_key: true
      t.timestamptz :opened_at, null: false
      t.timestamptz :ends_at, null: false
      t.timestamptz :ended_at
      t.text :ending
      t.bigint :tokens
      t.decimal :spend, precision: 14, scale: 6
      t.timestamptz :reported_at

      t.index :mention_id, unique: true, where: "ended_at IS NULL", name: "index_mention_attempts_one_open"
      t.index [ :workspace_id, :ends_at ], where: "ended_at IS NULL", name: "index_mention_attempts_due"
      t.check_constraint "ends_at > opened_at AND (ended_at IS NULL OR ended_at >= opened_at) AND " \
        "(ending IS NULL) = (ended_at IS NULL)", name: "mention_attempts_ending"
      t.check_constraint "ending IN ('replied', 'timed_out', 'interrupted')", name: "mention_attempts_ending_kind"
      t.check_constraint "num_nonnulls(tokens, spend, reported_at) IN (0, 3) AND tokens >= 0 AND spend >= 0",
        name: "mention_attempts_report"
    end
  end

  def create_seat_capabilities
    create_table :seat_capabilities, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true, index: false
      t.references :seat, type: :uuid, null: false, foreign_key: true, index: false
      t.text :capability, null: false

      t.index [ :seat_id, :capability ], unique: true
      t.index [ :workspace_id, :capability ]
      t.check_constraint "capability IN ('mention', 'propose_solutions')", name: "seat_capabilities_kind"
    end
  end
end
