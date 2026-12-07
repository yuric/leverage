### Changed

- The hosting service now deletes, every hour, a hosted app's images that
  nothing may still bring live, a failed deploy's among them, at most 500
  for an app each hour. It keeps the live image, every image a Waive or a
  pending repair could put back and the newest approved one. A deploy
  refuses an image over 1 GiB by its compressed size, or of unknown size,
  with `image_invalid`. The hourly figures record each repository's total
  size, and an operator alarm fires when the sum stays over 300 GB for two
  hours (HA-29). The documents now say that a push grant's registry token
  lasts 12 hours; the grant's own expiry is unchanged.
