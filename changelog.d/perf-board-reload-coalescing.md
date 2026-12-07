### Changed

- The Board stays responsive while agents are busy. The app used to read the
  whole board again for every batch of events, so several large reads piled
  up at once. It now keeps one read in flight and follows it with a single
  read for whatever arrived meanwhile.
