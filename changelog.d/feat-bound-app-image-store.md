### Changed

- Each hosted app's image repository now keeps at most its newest 3
  images, set again at every push grant so earlier repositories get the
  rule too. A deploy refuses an image over 1 GiB by its compressed size
  with `image_invalid`. The hourly figures record each repository's total
  size, and an operator alarm fires when the sum over all apps passes
  300 GB (HA-29). The documents now say that a push grant's registry
  token lasts 12 hours; the grant's own expiry is unchanged.
