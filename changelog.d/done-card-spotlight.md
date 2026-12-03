### Fixed

- The setup spotlight lights the finished task on the task board, as a card
  in Board and as a row's title in List, once the board shows it Done.
  Before, it was never lit, and when setup learned the task was Done before
  the board did, the board scrolled to the card in the Working lane and left
  it out of view once it moved to Done. After Not now or Escape, changes to
  the board no longer scroll it back to the task.
- The spotlight's note moves to a side with room, above the control if need
  be, instead of covering the lit control or its arrow.
- The spotlight waits while Manage labels, a view's settings or a task's
  labels are open on the task board.
