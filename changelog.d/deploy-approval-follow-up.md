### Fixed

- The Live app card's Approve deploy and Stop send what the card showed
  when you clicked, so a refresh just before the request goes out can no
  longer approve or stop the next image. Stop on a deploy now names the
  approval item and the digest shown, as Approve deploy does.
- Let it through once on a check that stopped Deploy a live app no longer
  approves the deploy: it asks for your approval of the image, with its
  digest, in Needs you.
- Edit contract and Complete contract refuse to remove Deploy a live app,
  and say why, while the hosting service may hold a place for its app or
  is still taking it down. Cancel still takes the app down.
- A waived Deploy a live app stays waived through a rename or a reorder of
  the contract, whether or not its app was already taken down.
- Try again on a failed teardown of a waived deploy works in Backlog,
  Ready, Working and In review too, and Cancel asks for that teardown
  again instead of leaving the app with no way to remove it.
