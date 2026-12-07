# 0045. What a build may run

Status: Proposed

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, for item 5 of
[#59](https://github.com/yuric/leverage/issues/59) (tracker item N7), in
pull request [#424](https://github.com/yuric/leverage/pull/424), and
revised there after its first adversarial review. It waits for the owner.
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
   build's run that ends with evidence. It records the repository's
   folders (`git rev-parse --absolute-git-dir` and `--git-common-dir`),
   the branch and its commit before the tool runs, and commits nothing if
   any changed. It runs git with `--git-dir` and `--work-tree` given
   explicitly, `-c core.hooksPath=/dev/null`, `-c core.fsmonitor=false`,
   `--no-verify`, and an environment holding only `PATH`, `HOME` set to an
   empty folder of its own, and its fixed author and committer. It writes
   the tree with plumbing commands that apply no filter
   (`hash-object --no-filters`, `update-index`, `write-tree`,
   `commit-tree`) and moves only the recorded branch with `update-ref`
   and its old value, so no clean, smudge, `textconv` or diff program
   runs. It never pushes, fetches or merges. Phase 2 names the exact
   commands in the runner and tests each planted route.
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
  filter, a diff program or included configuration.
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
