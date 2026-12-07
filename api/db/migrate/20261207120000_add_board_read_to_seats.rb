# FR-213 to FR-215, ADR 0044 (proposed, behind LEVERAGE_BOARD_READ_ENABLED):
# Read the board, a fourth seat permission that is off for every seat that
# exists and for a new one, with the projects it may read; and the board
# read's rate-limit count, one row per read in the last 60 seconds, keyed
# by seat (decision 9). Seats and the count are outside the replay.
class AddBoardReadToSeats < ActiveRecord::Migration[8.1]
  def change
    add_column :seats, :may_read_board, :boolean, null: false, default: false
    add_column :seats, :board_project_ids, :uuid, array: true, null: false, default: []

    create_table :board_read_counts, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true, index: false
      t.references :seat, type: :uuid, null: false, foreign_key: true, index: false
      t.timestamptz :read_at, null: false
      t.index [ :seat_id, :read_at ]
    end
  end
end
