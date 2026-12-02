### Security

- Hosted apps: only the helper the Leverage app launches gets the hosted
  session, over its standard input; the session's Keychain item names the
  app alone, and a public build has the hosting origin compiled in
  (FR-188).
- The work snapshot and the image leave out `.git`, `node_modules`, `.env`
  and `.env.*` and `.DS_Store` at any depth, and the deploy reads the app's
  manifest from the approved snapshot only, checked strictly (FR-174,
  FR-177).

### Fixed

- Hosted apps: the deploy request names the snapshot recorded with the
  image, so a deploy no longer stops with an invalid manifest (FR-177).
- Every push has a tag of its own, and the deploy receipt reaches the
  server exactly as the hosting service signed it (FR-177, FR-178).
- Building an app needs Docker Desktop's containerd image store. Without
  it, Build not possible says to turn it on in Docker Desktop's settings
  (FR-175).
