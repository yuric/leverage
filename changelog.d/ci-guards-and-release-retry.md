### Fixed

- The Mac beta release checks the whole migration history of `main` before
  it saves a checkpoint, so a rejected commit no longer holds back the next
  run. It stops on a withdrawn build before registering it, and records a
  legacy release as complete only while all three of its files are the
  ones it verified. CI judges each pull request's migrations against its
  base and replays the history on every push to `main`.
