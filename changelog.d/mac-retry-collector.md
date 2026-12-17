### Fixed

- Leverage keeps retrying unsent interaction batches during temporary
  collection outages while recording stays enabled and the app stays
  open. The queue remains limited to memory and stops on sign-out.
