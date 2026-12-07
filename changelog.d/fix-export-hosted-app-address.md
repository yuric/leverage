### Fixed

- Export Workspace now keeps a hosted app's address and its push grant.
  Each outward action in `workspace.json` carries `app_address` and
  `grant_id`, null unless a deploy action has them; the address is null
  once the app is removed. `workspace.md` lists both under the deploy
  action. The file's format version is now 3;
  the Mac still reads versions 1 and 2. No registry credential or other
  secret is exported.
