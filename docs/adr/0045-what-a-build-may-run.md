# 0045. What a build may run

Status: Proposed

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, for item 5 of
[#59](https://github.com/yuric/leverage/issues/59) (tracker item N7), in
pull request [#424](https://github.com/yuric/leverage/pull/424), and
revised there after its first, second, third and fourth adversarial
reviews. It
waits for the owner.
It changes what a build's tool may do on the owner's Mac, so it needs the
owner's acceptance and a security review before any code follows it. Its
requirements are FR-216 to FR-218 in the
[PRD](../PRD.md#what-a-build-may-run-functional-requirements). It does not
change [ADR 0033](0033-best-effort-isolation-for-app-run-replies.md):
mention replies and recommendations keep their flags and get no build
commands.

## Context

The runner starts every build's tool in its work folder in a mode that
edits files, and passes nothing about commands. The flags are in
`mac/Sources/LeverageRunner/Harnesses/`:

- Claude Code: `--permission-mode acceptEdits`, with `--setting-sources
  user` on an account folder that holds no allow-list
  (`ClaudeCode/ClaudeCodeTranslation.swift`, `arguments`). In one
  maintainer run of `scripts/real_harness_facts.sh` on 2026-12-05 (Claude
  Code 2.1.325) the build ran no command and answered with an access
  request ([#376](https://github.com/yuric/leverage/issues/376)).
- Codex: `--sandbox workspace-write` (`Codex/CodexTranslation.swift`). Its
  commands run, but the sandbox lets it write only inside the work folder.
  No real Codex build has been run, so whether it can run tests, and
  whether its sandbox stops the network, is unverified.
- Grok Build: `--permission-mode acceptEdits` (`Grok/GrokTranslation.swift`).
  Never run as a build; unverified.
- Antigravity: `--mode accept-edits` (`Agy/AgyTranslation.swift`). Never
  run as a build for commands; unverified.
- opencode: the `leverage-build` agent keeps opencode's defaults, edits and
  the shell allowed (`OpenCode/OpenCodeTranslation.swift`, `configuration`),
  read from opencode's source and not run.

Every harness descriptor says `can_run_commands: true` with evidence
`unverified`, and the Claude Code descriptor's note records the run above.
FR-072 passes a harness whose `can_run_commands` is false over for a build
with a build criterion (`api/lib/leverage/providers.rb`,
`api/lib/leverage/candidates.rb`). Recording false for Claude Code would
take Claude logins off most builds. Keeping true offers them builds they
cannot verify.

The first version of this ADR let a build run `git commit` and write the
repository's git folders. Its review found that a git command runs code
the build can write: hooks, `core.fsmonitor`, `core.hooksPath`, filters
and diff programs, so a planted `post-commit` hook could push, and write
access to the common git folder allowed rewriting any branch. It also
found that the entry rules were a list of refused characters that let
`env git push`, `sh -c` and `npm test) Bash(git push` through. This
version answers both.

## Decision

0. **Everything here is behind a server switch, off by default.** By the
   owner's condition for every #59 proposal (relayed 2026-12-07), build
   commands and the runner's commit ship behind a switch in the API's own
   configuration, named like `LEVERAGE_RENAMES_ENABLED` (for example
   `LEVERAGE_BUILD_COMMANDS_ENABLED`, off unless it is `true`). No owner
   command, seat call or app control sets it, and the public app's native
   workspace never sets it. While it is off the API refuses the commands
   that set a list or the commit setting, the project's read reports
   neither as offered so the app hides the controls, and every briefing
   carries an empty list and no commit, so the runner passes no command
   and commits nothing. Nothing the owner sees changes until the owner
   turns it on (FR-216).
1. **The owner names what a build may run, per project** (FR-216). A
   project, not a task, holds the list, because task text is something a
   seat may write, and a project's tasks share one set of checks. The
   list is in the briefing, so a builder knows what it may run.
2. **Entries are allow-listed, checked twice.** FR-216 admits only words
   of letters, digits and `. _ - : = / +`, separated by single spaces.
   That keeps an entry one program with its arguments, and keeps it from
   widening the tool's rule it is written into: no quote, parenthesis,
   comma, `*` or `\` can close a Claude Code `Bash(...)` rule and open
   another. Programs that would run something other than the entry are
   refused by name: shells, interpreters and package runners that take
   code on the command line, programs that run another program (`env`,
   `xargs`, `sudo`, `timeout`, `nohup` and the like), network tools and
   version control programs. The contract keeps that list, so the server
   and the runner refuse the same entries. The server refuses them when
   the owner sets the list, and the runner refuses them again before it
   passes a list.
3. **Only a build's run gets them.** The runner passes the list to a
   build's run on a criterion or a blocker, never to a review, a rule
   check, a job, a mention reply, a recommendation, or a run that carries
   out an outward action (FR-217).
4. **Each harness says how, with evidence and a rendering test.** Each
   harness descriptor gains how an entry is written into the tool's rule,
   whether the tool then runs only the listed commands, and whether its
   sandbox stops the network. Each fact has a source and evidence like
   the others. A test renders every admitted entry for each harness and
   shows that the rule admits that entry and nothing wider. The candidates
   below are from each tool's help or documentation and none has been run
   for this purpose:
   - Claude Code: one `--allowedTools "Bash(<entry>:*)"` per entry.
     Limits commands to the list if the rule does what its documentation
     says, including for a compound command. No network sandbox.
   - Codex: commands already run in its sandbox, which by its
     documentation has no network in `workspace-write`. Not limited to the
     list.
   - opencode: `bash` permission rules on `leverage-build` that allow each
     entry and deny the rest. Limits commands if the rules work as its
     source reads. No network sandbox.
   - Grok Build and Antigravity: no mechanism is known. Their descriptors
     say so, and the list is passed to neither until one is shown.
5. **The runner commits, not the build** (FR-218). A build gets no git
   entry and no write access to a git folder outside its work folder. When
   the owner turns on Commit after each build, the runner commits after a
   build's run that ends with evidence. One principle governs the commit,
   after four reviews each found another way a raw commit can differ from
   what the owner's git would make: **the runner commits only a plain
   repository from a clean starting state. Anything it cannot show to be
   plain, it does not commit, and it says why in the seat's log and the
   run's transcript; the build's changes stay in the work folder for the
   owner.** It never tries to reproduce what git would do for a feature it
   does not handle.

   The runner checks, before the tool runs and again after it ends:

   - **The top level and the branch.** The work folder is the repository's
     top level, a branch is checked out, and the repository's folders, its
     top level, the branch and its commit, read by the recording commands
     below, are the same after the run as before. A work folder below the
     top is not committed: a tree read with `--full-tree` set against a
     walk of one subfolder would drop every path outside it, and
     `check-ignore` would skip the `.gitignore` files above it.
   - **A plain configuration.** The repository's configuration, read with
     its includes by `config -z --list`, has `core.repositoryformatversion`
     0 or unset and no `extensions.*` key, which keeps out partial clones,
     worktree configuration and every other extension, and sets none of
     `core.sparseCheckout`, `index.sparse`, `core.splitIndex` or
     `core.autocrlf` to anything but false, and no `core.attributesFile`.
     The refusal names the key.
   - **A plain index.** The runner copies the index of the recorded
     `--absolute-git-dir`, opened without following a link and only if it
     is a regular file, into its own git folder and reads the copy with
     `ls-files -s -v -z`. It refuses when the copy cannot be read (a split
     index cannot, because its shared index is not beside the copy), when
     any entry is skip-worktree (`S`, which a sparse checkout sets),
     assume-unchanged (a lowercase letter) or unmerged, and when the
     entries are not exactly the recorded commit's tree, which also
     refuses a staged change and an intent-to-add entry. The walk below
     would otherwise read a path missing from disk as deleted, and commit
     a local edit git was told to ignore.
   - **No attribute the runner does not apply.** The runner hashes each
     file's bytes as they are, so a clean filter (git-crypt, Git LFS) or an
     end-of-line conversion would be skipped: a secret committed in plain
     text, a large file committed whole, a CRLF file not normalized. So
     `check-attr -z --stdin filter text eol ident working-tree-encoding`,
     run in its own git folder with `--work-tree` and a copy of
     `info/attributes`, is given every path to commit, and the runner
     refuses when any has one of those attributes set to anything but
     unset or unspecified (`text=auto` included), or when `check-attr`
     fails or reaches its time limit.
   - **A clean start.** Before the tool runs, the walk below matches the
     recorded tree: every recorded file is there with the same mode and
     blob (hashed without writing), and no new file is there that is not
     ignored. Otherwise the run commits nothing and says "work folder had
     uncommitted changes", so the owner's own uncommitted work is never
     committed as the build's. The owner commits or stashes it first; a
     build whose commit was refused leaves the folder unclean, so the next
     build also commits nothing until the owner does.

   Its second review showed that plumbing run in the repository still runs
   what the repository configures: `update-index --add <path>` and
   `diff-files` ran a planted clean filter, and `git commit` ran a
   `gpg.program` reached through an included configuration with
   `commit.gpgsign`, with a stripped environment and
   `core.hooksPath=/dev/null`. Git cannot turn off includes in a
   repository's own configuration, which a build can write. So the runner
   keeps the repository's configuration out of every step that could run a
   program:

   - **Its own git folder.** For each check and commit it makes a
     temporary git folder: `HEAD`, empty `refs` and `objects`, a `config`
     that sets only `core.bare` and its author and committer, and copies
     of the repository's `info/exclude` and `info/attributes`, each opened
     with `O_NOFOLLOW` and `O_NONBLOCK` and copied only if it is a regular
     file (a missing one is fine; anything else commits nothing). Every
     step but the recording commands and `update-ref` runs with `GIT_DIR`
     on that folder, `GIT_INDEX_FILE` on an index in it,
     `GIT_OBJECT_DIRECTORY` on the repository's object folder, and that
     folder as the working directory.
   - **The tool has ended.** Before the walk the runner ends the tool's
     whole process group, as it does on a stop, so nothing the build
     started is still changing the work folder.
   - **Its own walk.** It walks the work folder itself, never descending
     into the top level's `.git`, a nested repository below the top (a
     folder that holds a `.git`), or a link. It opens each folder and file
     relative to its parent folder's descriptor (`openat` with
     `O_NOFOLLOW`, and `O_DIRECTORY` for a folder), from the work folder
     down, so a folder swapped for a link part way through cannot lead it
     outside the work folder; ending the process group does not cover a
     process that left it, so the walk does not rely on it. It reads each
     path with `fstatat` without following a link: a regular file is
     committed as `100644` or `100755`, a symbolic link is committed as a
     link (`120000`) whose blob is its target path, and anything else is
     left out. It never asks git which files changed.
   - **A time limit on every step.** Each git command runs under a time
     limit, and a step that reaches it is ended and nothing is committed:
     a `.gitignore` that is a named pipe would otherwise hold
     `check-ignore` forever.
   - **The recording commands**, run in the work folder with the
     repository's own configuration, before the tool runs and after it
     ends: `config -z --list`, then `rev-parse --absolute-git-dir
     --git-common-dir --show-toplevel`, `symbolic-ref -q HEAD` and
     `rev-parse --verify -q HEAD^{commit}`, each with `-c
     protocol.allow=never`. They read configuration, refs and objects. An
     earlier version of this ADR said they run no program; the fourth
     review showed one did: in a partial clone whose commit was missing,
     `rev-parse --verify HEAD^{commit}` fetched it through a planted
     `core.sshCommand`. So every step runs with `GIT_NO_LAZY_FETCH=1`,
     the recording commands and `update-ref` also refuse every transport,
     and the configuration read comes first and refuses a partial clone
     before any object is read.
   - **Only these git commands** to commit, in this order, after the
     after-run checks above:
     1. The runner creates the repository's `index.lock`, beside the
        recorded index, with `O_CREAT|O_EXCL`; if it exists, the owner's
        git is at work and nothing is committed. It holds the lock until
        step 11 and removes it on any failure, so no owner command can
        write the index between the index check and the new index.
     2. `ls-tree -r -z --full-tree <recorded commit>`, which reads the
        recorded tree so that a deleted file drops out and a submodule
        entry is kept;
     3. `ls-files -s -v -z` on the copy of the index, read under the lock,
        which must still be the recorded tree with no bit set, so a change
        the owner staged during the run means nothing is committed;
     4. `--work-tree <work folder> check-ignore -z --stdin`, given the new
        paths, which reads `.gitignore` files and the copied exclude file
        to leave ignored new files out;
     5. `--work-tree <work folder> check-attr -z --stdin filter text eol
        ident working-tree-encoding`, given every path to commit;
     6. `hash-object -w --no-filters --stdin`, given each file's bytes by
        the runner, so git opens no path;
     7. `update-index -z --index-info`, which builds the runner's index
        from those entries;
     8. `write-tree`;
     9. `commit-tree --no-gpg-sign <tree> -p <recorded commit>`;
     10. `read-tree -m <tree>`, with `GIT_INDEX_FILE` on the held lock
         file, into which the runner first wrote the copy it checked in
         step 3. `-m` keeps the stat data of unchanged entries, so the
         owner's next `git status` rereads only the changed files. Git
         writes it through `index.lock.lock` and renames it over the lock.
     11. `--git-dir <the repository's common git folder> -c
         protocol.allow=never -c core.hooksPath=/dev/null update-ref
         --no-deref -m <message> refs/heads/<the recorded branch> <new>
         <recorded commit>`, run from the runner's own folder, so the
         branch moves only if it still points at the recorded commit, and
         `--no-deref` writes that ref itself, never a branch a symbolic
         ref names. Besides the recording commands, this is the only step
         that reads the repository's configuration; `update-ref` runs no
         filter, monitor or signing program, and the option turns off the
         `reference-transaction` hook. When it succeeds the runner renames
         the lock over the index, so the index holds the new tree and the
         owner's `git status` shows no staged change; without this the
         owner's next commit would undo the build. If that rename fails
         the commit stands, and the runner removes the lock and says that
         the index was not updated.
   - **Forbidden:** `git commit`, `add`, `status`, `diff`, `diff-files`,
     `update-index` given a path, `hash-object` given a path, `read-tree`
     with `-u`, and any command run with the repository as `GIT_DIR` other
     than the recording commands and step 11.
   - **The environment, exactly:** git is run as `/usr/bin/git`, by its
     absolute path, in an emptied environment that holds only
     `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null`,
     `GIT_PAGER=cat`, `GIT_TERMINAL_PROMPT=0` and `GIT_NO_LAZY_FETCH=1`,
     plus `GIT_DIR`, `GIT_INDEX_FILE` and `GIT_OBJECT_DIRECTORY` for the
     steps in its own git folder. No `HOME`, `PATH`, SSH, credential or
     other git variable is passed. Each item has its own test (FR-218's
     acceptance criteria).

   It never pushes, fetches or merges. Its commit stays on the Mac until
   an outward action the owner approves pushes or merges it. Because the
   owner's global configuration is not read, a new file ignored only by
   the owner's global excludes file is committed unless a `.gitignore` or
   `info/exclude` names it, and attributes or `core.autocrlf` set only in
   the owner's global configuration are not checked.

   This was tried on 2026-12-07 with Apple git 2.50.1 (`/usr/bin/git`), in
   a scratch repository whose configuration included a file that planted
   clean, smudge and `process` filters, `textconv`, `diff.external`,
   `core.fsmonitor`, `core.hooksPath`, `commit.gpgsign` with a
   `gpg.program` and, in a second run, with `gpg.format ssh` and a
   `gpg.ssh.program`, with `* filter=x diff=x` in both `.gitattributes`
   and `.git/info/attributes`, `reference-transaction`,
   `post-index-change` and the commit hooks in both hook folders, and a
   symbolic link to a file outside the repository. The steps then in this
   ADR ran no planted program, wrote an unsigned commit with the edit, the
   deletion and the new file, left out the ignored file, committed the
   link as `120000` with its target path as its blob, and moved `main`. In
   the same environment, `update-index --add`, `diff-files` and `git
   commit` ran the planted monitor and `process` filter, `git commit` with
   those two turned off ran the planted `gpg.program` or
   `gpg.ssh.program`, and `hash-object --no-filters link` hashed the
   outside file's content.

   The third review, the same day with the same git, found that the index
   kept the old tree, that a named pipe as `.gitignore` held
   `check-ignore`, and that `check-ignore` with a subfolder as its work
   tree did not read the `.gitignore` above it. The new index, the time
   limits and the top-level rule answer those.

   The fourth review, the same day with the same git, found that hashing
   raw bytes skipped a filter (a secret committed in plain text) and
   `text=auto`; that the walk read a sparse checkout's absent paths as
   deleted and committed a local edit under skip-worktree; that the
   recording commands ran a planted `core.sshCommand` through a partial
   clone's lazy fetch; that the owner's uncommitted work from before the
   run was committed as the build's; and that the owner's git could write
   the index between `update-ref` and `read-tree`. The principle above and
   its checks answer those. A script of the steps above was then run
   against each case with the same git: a filter named in
   `.gitattributes`, `text=auto` on a CRLF file and an LFS-style filter
   named only in `info/attributes` were each refused before the run; a
   sparse checkout was refused by its configuration and, with that
   configuration removed, by its skip-worktree entry, as were a lone
   skip-worktree entry, an assume-unchanged entry, an intent-to-add entry
   and a split index; the partial clone was refused by its configuration
   with no planted program run, and its `rev-parse` alone ran none with
   `GIT_NO_LAZY_FETCH=1` (with `protocol.allow=never` alone git refused
   the transport; with neither it ran the program); an owner's edit and an
   untracked file before the run were refused; an `index.lock` taken
   during the run was refused and left in place; the planted repository,
   with no attribute naming a filter, was committed with no planted
   program run, an unsigned commit, the link as a link and `git status`
   clean afterwards, as was a linked worktree; and the same repository
   with `* filter=x` added by the build was refused after the run. The
   scripts were not kept; phase 2's tests repeat each case.
6. **`can_run_commands` gets real evidence.** A harness's fact names, as
   its evidence, a run of `scripts/real_harness_facts.sh` in which its
   build ran a project's build command under the runner's flags. Until
   that run exists, the value stays as recorded, and FR-072 is unchanged.

## What a seat must never gain

- A mode or flag that skips permissions (`bypassPermissions`,
  `--dangerously-skip-permissions`, `--always-approve`, Codex's
  `danger-full-access`).
- An entry it wrote itself. The list comes only from the owner's command,
  never from task text, a comment, a brief, a briefing or a file in the
  work folder.
- A git command, or write access to any folder outside its work folder.
- Code it wrote that the runner's commit runs: a hook, a monitor, a
  filter, a diff program, a signing program or included configuration.
- A file outside its work folder read into a commit through a symbolic
  link.
- The seat's own token or a provider secret in the tool's environment,
  which stays as it is today.
- A way to turn the switch on. It lives only in the server's
  configuration.

## What this does not protect

An allow-list of commands is not a sandbox. A build can edit files, and a
listed command such as `npm test`, `make test` or `swift test` runs code
the project defines: the build can change that code and then run it, with
the owner's own rights on the Mac. Refusing programs by name closes only
the direct routes: an entry such as `npm` or `make`, with the arguments a
build may add (`npm exec`, `make --eval`), or a test script the build
rewrote, reaches any command. No entry names a push, but on a tool
whose sandbox does not stop the network, Claude Code and opencode among
them, that code can reach the network and push with the owner's git
credentials, an SSH agent or the Keychain. The guarantee that a build
cannot push holds only where the tool's sandbox stops the network, which
for Codex is its documentation's claim and not verified. The owner
accepts this when adding an entry, and the place where the owner sets the
list says so in plain words.

A build can already write a repository's `.git` folder when it lies inside
the work folder, as it does for an ordinary clone; that is true today and
this ADR does not change it. Hooks or configuration planted there never
run in the runner's commit, but they would run in the owner's own later
git commands. Whether the runner should refuse a run that changed `.git`
is left open.

Claude Code's `Bash(<prefix>:*)` rule is said by its documentation to
check each part of a compound command such as `npm test && git push`
separately. That is not verified, and the harness facts check of phase 2
must try it before the Claude Code descriptor records that its tool runs
only the listed commands.

## Alternatives

- **Let the build run `git commit`** (this ADR's first version). Rejected
  after review: git runs hooks, monitors, filters and diff programs the
  build can write, and the git folder grant allowed rewriting branches.
- **Plumbing run in the repository, with its configuration scrubbed**
  (this ADR's second version). Rejected after review: the repository's
  own configuration sits in the work folder, git cannot turn off its
  includes, and `update-index --add`, `diff-files` and `git commit` ran a
  planted filter or signing program.
- **Apply filters and end-of-line conversion in the runner's commit**, or
  handle sparse checkouts and partial clones. Rejected after the fourth
  review: each needs the repository's configuration or a fetch, which can
  run code the build wrote, and each review found another feature the raw
  commit got wrong. Refusing what is not plain is the narrowest rule.
- **Refuse characters by a denylist.** Rejected after review: quotes,
  parentheses, commas, `*`, `\` and line breaks slipped through and could
  widen a tool's rule.
- **A list derived from the task's criteria.** Rejected: criteria are task
  text a seat with Create tasks may write, so a seat could grant itself a
  command.
- **A permission mode that skips permissions, in a container or VM.** The
  most capable and the riskiest, and it depends on a runtime Leverage does
  not have
  ([ADR 0032](0032-evaluate-an-app-managed-linux-runtime.md), Proposed).
  Left for later. It is also the only option here that would stop the
  network on every harness.
- **Record `can_run_commands: false` for Claude Code.** No security change,
  but Claude logins would build only tasks with no build criterion.
- **One list for the whole workspace.** Simpler, but every project would
  get every other project's commands.

## Consequences

- Builds on Claude Code and opencode can run the owner's listed checks and
  nothing else, if their rules behave as their documentation or source
  says, but what those checks run can reach the network.
- On Codex the list adds nothing to what a build can run.
- Commits come from the runner on every harness, so they do not depend on
  what a tool lets a build do.
- Many ordinary repositories are not committed: one that uses Git LFS, a
  filter or an end-of-line attribute (`* text=auto` is common), a sparse
  checkout, a partial clone or any repository extension, and any work
  folder with uncommitted changes before the run. The build's changes
  stay in the work folder, and the run's transcript says why.
- The owner has to set the list per project, and turn on the commit,
  after turning on the server switch. An empty list and the commit off
  keep today's behaviour.
- Reviews stay read-only. Whether a reviewer may run the same list on a
  work snapshot is left open (#424 lists it).
- Phase 2 adds the switch, the events, the owner commands, the refusal and
  its program list, the briefing fields, the descriptor fields, the
  runner's per-harness rendering and its commit, and the harness facts
  check's case. It also updates
  [DEPLOY.md](../DEPLOY.md#folders-a-tool-may-change).
