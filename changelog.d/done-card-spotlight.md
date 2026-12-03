### Fixed

- The setup spotlight lights the finished task on the task board, as a card
  in Board and as a row in List, once the board shows it Done. Before, it
  was never lit, and when setup learned the task was Done before the board
  did, the board scrolled to the card in the Working lane and left it out
  of view once it moved to Done. After Not now or Escape, changes to the
  board no longer scroll it back to the task.
