### Fixed

- Edit contract keeps a task's Deploy a live app when its description or its
  place among the actions changes. It used to replace the action. The
  hosting service binds the task's app to the action of its first push
  grant, so it then refused the next deploy `binding_mismatch` and left the
  place reserved with no action that could take it down. A waived deploy
  whose removal is still pending or failed is kept the same way, so Try
  again still works.
- Approving Deploy a live app, from the Live app card or Needs you, now
  names the image digest shown. The server refuses an approval for any
  other image, and one from an earlier version of the app, which named
  only the action.
