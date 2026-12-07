# 0045. What a build may run

Status: Proposed

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, for item 5 of
[#59](https://github.com/yuric/leverage/issues/59) (tracker item N7), in
pull request [#424](https://github.com/yuric/leverage/pull/424). Rounds 1
to 5 of its adversarial review examined a design in which the runner
committed a build's work; that design was withdrawn on 2026-12-07 by the
orchestrator's ruling under the owner's delegation, for the reasons under
[Open](#open). It waits for the owner.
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

The first review of this ADR also found that entry rules written as a list
of refused characters let `env git push`, `sh -c` and
`npm test) Bash(git push` through. Decision 2 answers that.

## Decision

0. **Everything here is behind a server switch, off by default.** By the
   owner's condition for every #59 proposal (relayed 2026-12-07), build
   commands and the ready to commit summary ship behind a switch in the
   API's own configuration, named like `LEVERAGE_RENAMES_ENABLED` (for
   example `LEVERAGE_BUILD_COMMANDS_ENABLED`, off unless it is `true`). No
   owner command, seat call or app control sets it, and the public app's
   native workspace never sets it. While it is off the API refuses the
   command that sets a list, the project's read reports the list as not
   offered so the app hides the control, and every briefing carries an
   empty list and a field, false, that says whether the runner makes the
   walks of decision 5 and writes the summary. The runner then makes no
   walk, passes no list and writes no summary, and its arguments to the
   tool are today's. Nothing the owner sees changes until the owner turns it on
   (FR-216).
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
   version control programs. Also refused by name, because each runs
   another program or reaches outside the work folder: `arch`,
   `caffeinate`, `nice`, `time`, `sandbox-exec`, `script`, `osascript`,
   `open`, `launchctl` and `docker`; `find`, because a build may add
   `-exec` after any entry; and the runners `pnpm dlx`, `yarn dlx`,
   `bundle exec`, `uv run` and `xcrun`, which fetch or run another
   program as `npx` does. An entry that is only the leading part of a
   refused entry is refused too, because a build may add the rest:
   `bundle`, `uv`, `pnpm`, `yarn` and `xcrun`. A project that needs one
   of those wrappers lists the program it runs directly, such as
   `rspec`, `pytest` or `xcodebuild`. Whether `swift` runs code given on
   its command line (`swift -e`) is unverified; phase 2
   checks it. Refusing these
   limits only what an entry names directly: a listed program can still
   run anything, as [What this does not protect](#what-this-does-not-protect)
   says. The contract keeps that list, so the server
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
     says, including for a compound command. Claude Code has a Bash
     sandbox setting that the runner does not turn on today and that has
     not been tried. By its documentation
     (code.claude.com/docs/en/sandboxing, read 2026-12-07), a command
     that fails under the sandbox may be retried outside it with
     `dangerouslyDisableSandbox`, and an allow rule that matches the
     command, such as the runner's `Bash(<entry>:*)`, approves that
     retry with no prompt; it can also allow sandboxed commands without
     a prompt. So the runner's `--settings` would set `sandbox.enabled: true`, `sandbox.network.allowedDomains: []`, `sandbox.allowUnsandboxedCommands: false` and `sandbox.autoAllowBashIfSandboxed: false`, with no `excludedCommands`.
     Phase 2's harness facts check tries those settings and must show
     three things: a listed command that fails on the network is not
     retried outside the sandbox; an unlisted command is still refused;
     and the network refusal holds under the runner's permission mode.
     Only if all three are shown does the runner pass the settings and
     the descriptor record that its sandbox stops the network. Until
     then, Claude Code counts as able to push.
   - Codex: commands already run in its sandbox, which by its
     documentation has no network in `workspace-write`. Not limited to the
     list.
   - opencode: `bash` permission rules on `leverage-build` that allow each
     entry and deny the rest. Limits commands if the rules work as its
     source reads. No network sandbox.
   - Grok Build and Antigravity: no mechanism is known. Their descriptors
     say so, and the list is passed to neither until one is shown.
5. **Nobody but the owner commits; the runner writes a ready to commit
   summary** (FR-218). A build gets no git entry, and the runner runs no
   git program at any point. After a build's run on a criterion or a blocker that ends
   with evidence, the runner leaves the build's changes in the work folder
   and writes a summary for the owner, as the last entry of the run's
   transcript and in the run record, which the task page shows with the
   run. It holds three things:

   - **The files changed**, found by comparing two walks of the work
     folder that the runner makes itself, one before the tool runs and
     one after the tool's whole process group has ended. Each walk records
     every path's kind and mode and a SHA-256 of its bytes (of its target
     path, for a symbolic link), and the summary lists the paths added,
     changed and removed between them. A walk with content hashes is the
     narrowest safe method: it runs no program the repository or the
     build controls, and it misses no edit, where sizes and modification
     times, which a build can set, would. The walk opens each folder and
     file relative to its parent folder's descriptor, from the work folder
     down: a folder with `O_DIRECTORY|O_NOFOLLOW`, a file with
     `O_NONBLOCK|O_NOFOLLOW`, after which it reads the open descriptor
     with `fstat` and reads the bytes only of a regular file. Anything
     else, a file swapped for a named pipe between listing and opening
     among them, is recorded by its kind and never read. It never follows
     a link, never descends into a folder named `.git`, and never crosses
     to another device: a folder whose `st_dev` differs from the work
     folder's is a mount point, recorded by its kind and not entered. It
     runs under a time limit, a depth limit and a limit on paths and
     bytes, which phase 2 sets. It runs on a thread or process of its
     own, which the runner abandons at the time limit, so the limit holds
     even when a system call blocks. When it reaches any limit, the
     summary says the list is incomplete and why. The snapshot's hashes
     stay in the runner's own folder on the Mac; the summary carries
     paths, never file contents. Paths are stored as a structured list,
     not as text, and shown with control characters escaped.
     The list is the walk's, not git's: it includes files the repository
     ignores, such as build output, and a change the owner made in the
     work folder during the run, which the walk cannot tell apart from
     the build's. The summary says both. The owner's own git decides what
     to stage.
   - **The check results**: each of the project's build commands, with
     the exact command line the build ran, its added arguments included,
     and the exit status, or "not shown", and the evidence the build
     submitted for its criteria. Results come only from the tool's
     structured command events in the transcript (a tool call and its
     result), never from the agent's free text. The build's tool runs the
     checks, as decisions 1 to 4 say, and a build can make a check show a
     pass that tested nothing, with an added argument such as `swift test
     --filter NoMatch` or by rewriting the tests. So the summary says
     that the results are what the tool reported, not a run by Leverage,
     and that the build could change what a check runs; the exact command
     line lets the owner see an added argument.
   - **A suggested commit message**: a subject made from the task's
     title, and a body that names the criteria the run gave evidence for
     and the task. The task's title is text a seat may write, so the
     runner strips control characters from the message, the app shows it
     as plain text and copies it for use as a file with `git commit -F`,
     never as a shell argument, and the runner never passes it to a shell
     or a program.

   File names are chosen by the build, and the summary's paths reach
   later runs through the transcript (FR-201) and leave the Mac in Export
   Workspace, so a file name is untrusted text wherever it is shown.

   The runner never pushes, fetches, merges or commits. The owner commits
   with the owner's own git, and pushes or merges through the owner's own
   tools or an outward action the owner approves.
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
- A file outside its work folder read by the runner's walk through a
  symbolic link.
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
whose sandbox does not stop the network, opencode among them, and Claude
Code until the three checks of decision 4 pass, that
code can reach the network and push with the owner's git
credentials, an SSH agent or the Keychain. The guarantee that a build
cannot push holds only where the tool's sandbox stops the network, which
for Codex is its documentation's claim and not verified. The owner
accepts this when adding an entry, and the place where the owner sets the
list says so in plain words.

A build can already write a repository's `.git` folder when it lies inside
the work folder, as it does for an ordinary clone; that is true today and
this ADR does not change it. Hooks or configuration planted there run in
the owner's own later git commands, including the commit the summary
prepares, and the walk does not look inside `.git`. Whether the runner
should report or refuse a run that changed `.git` is left open.

Claude Code's `Bash(<prefix>:*)` rule is said by its documentation to
check each part of a compound command such as `npm test && git push`
separately. That is not verified, and the harness facts check of phase 2
must try it before the Claude Code descriptor records that its tool runs
only the listed commands.

## Alternatives

- **Let the build run `git commit`** (this ADR's first version). Rejected
  after review: git runs hooks, monitors, filters and diff programs the
  build can write, and the git folder grant allowed rewriting branches.
- **The runner commits through git plumbing of its own** (the design
  rounds 1 to 5 reviewed). Withdrawn; see [Open](#open).
- **Find the changed files with git** (`git status` or `git diff`).
  Rejected: a git command run in the repository reads its configuration,
  which a build can write, and can run a filter or monitor it names.
- **Compare sizes and modification times instead of content hashes.**
  Cheaper, but a build can set both, so an edit could go unlisted.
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
  Left for later.
- **Record `can_run_commands: false` for Claude Code.** No security change,
  but Claude logins would build only tasks with no build criterion.
- **One list for the whole workspace.** Simpler, but every project would
  get every other project's commands.

## Consequences

- Builds on Claude Code and opencode can run only the listed programs
  directly, if their rules behave as their documentation or source says;
  what those programs run is not limited, and can reach the network unless
  the tool's sandbox stops it. Claude Code counts as able to push until
  phase 2's three checks of its sandbox settings pass.
- Projects that run their tests through `bundle exec`, `uv run`,
  `xcrun`, `pnpm` or `yarn` list the program those wrappers run instead,
  which may not find the project's dependencies the way the wrapper
  would.
- The check results in the summary are the tool's report, not a run by
  Leverage, and a build can make a check pass that tested nothing.
- On Codex the list adds nothing to what a build can run.
- No build's work is committed by Leverage. The owner reads the summary
  and commits with the owner's own git, so every repository the owner's
  git handles is handled the same way, with its filters, attributes and
  configuration.
- The walk reads every file in the work folder twice per build, which
  costs time on a large folder; its limits keep a run from waiting on it.
- The owner has to set the list per project after turning on the server
  switch. An empty list keeps today's behaviour, apart from the summary
  while the switch is on.
- Reviews stay read-only. Whether a reviewer may run the same list on a
  work snapshot is left open (#424 lists it).
- Phase 2 adds the switch, the events, the owner command, the refusal and
  its program list, the briefing fields, the descriptor fields, the
  runner's per-harness rendering (with Claude Code's sandbox settings if
  their three checks pass), its walks and summary, the run record's summary
  field, and the harness facts check's cases. It also updates
  [DEPLOY.md](../DEPLOY.md#folders-a-tool-may-change).

### Open

- **"And commit" from #59 item 5.** Item 5 asks that builders run the
  checks and commit. This ADR covers the checks and leaves the commit
  open, recorded as
  [question 64](../IMPLEMENTATION.md#questions-for-the-owner). For
  whoever picks it up: if commits come back, they go through the owner's
  own git, behind an explicit owner approval for each run, not through a
  raw-plumbing commit. The reason is the withdrawn design's record. Five
  adversarial rounds each found a new way the runner's raw commit
  diverged from what the owner's git would make: filters and line
  endings, sparse checkout, a partial clone's lazy fetch, a work folder
  that was dirty at the start, case-insensitive path matching, the
  owner's `core.excludesFile`, and nested repositories. The refusals
  added to answer them already excluded ordinary repositories (Git LFS,
  `* text=auto`, any uncommitted change), and the risk that remained was
  exposure of data and secrets, such as a file a filter would have
  encrypted committed in plain text.
- Whether a reviewer may run the same list.
- Whether the runner should report or refuse a run that changed `.git`.
