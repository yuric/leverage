class CreateComments < ActiveRecord::Migration[8.1]
  def change
    create_table :comments, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true
      t.references :task, type: :uuid, null: false, foreign_key: true, index: false
      t.references :author_seat, type: :uuid, foreign_key: { to_table: :seats }, index: false
      t.text :author_kind, null: false
      t.text :text, null: false
      t.timestamptz :created_at, null: false
      t.index [ :task_id, :created_at, :id ]
      t.check_constraint "(author_kind = 'owner' AND author_seat_id IS NULL) OR " \
        "(author_kind = 'seat' AND author_seat_id IS NOT NULL)", name: "comments_author"
      t.check_constraint "char_length(text) BETWEEN 1 AND 4000", name: "comments_text_length"
    end
  end
end
