### Added

- Read the board (proposed, FR-213 to FR-215), built behind the API's
  `LEVERAGE_BOARD_READ_ENABLED` setting, which is off and which no public
  build sets: nothing changes while it is off. With it on, the owner can
  let a seat read the board of named projects in Connect and Change, and
  the seat reads each task's state, holder and whether it is held, with a
  count per project of three kinds of Needs you item, from
  `GET /v1/board`, paged and limited to 30 reads a minute.
