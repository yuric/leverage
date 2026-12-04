### Fixed

- Edit contract keeps a task's Deploy a live app when its description or its
  place among the actions changes. It used to replace the action, and the
  hosting service, which binds the task's app to the action of its first push
  grant, then refused the next deploy `binding_mismatch` and left the place
  reserved with no action that could take it down.
