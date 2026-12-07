# 0045. What a build may run

Status: Proposed

Proposed on 7 December 2026 by the orchestrator under the owner's
delegation, for item 5 of
[#59](https://github.com/yuric/leverage/issues/59) (tracker item N7). It
waits for the owner. It changes what a build's tool may do on the owner's
Mac, so it needs the owner's acceptance and a security review before any
code follows it. Its requirements are FR-216 to FR-218 in the
[PRD](../PRD.md#what-a-build-may-run-functional-requirements). It does not
change [ADR 0033](0033-best-effort-isolation-for-app-run-replies.md): mention
replies and recommendations keep their flags and get no build commands.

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
  commands run, but the sandbox lets it write only inside the work folder,
  and a git worktree's repository folders lie outside it. No real Codex
  build has been run, so whether it can run tests or commit is unverified.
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

## Decision

0. **Everything here is behind a server switch, off by default.** By the
   owner's condition for every #59 proposal (relayed 2026-12-07), build
   commands ship behind a switch in the API's own configuration, named
   like `LEVERAGE_RENAMES_ENABLED` (for example
   `LEVERAGE_BUILD_COMMANDS_ENABLED`, off unless it is `true`). No owner
   command, seat call or app control sets it, and the public app's native
   workspace never sets it. While it is off the API refuses the command
   that sets a list, the project's read reports build commands as not
   offered so the app hides the control, and every briefing carries an
   empty list, so the runner passes no command and no repository folder.
   Nothing the owner sees changes until the owner turns it on (FR-216).
1. **The owner names what a build may run, per project** (FR-216). A
   project, not a task, holds the list, because task text is something a
   seat may write, and a project's tasks share one set of checks. The
   list is in the briefing, so a builder knows what it may run.
2. **Entries are plain commands, checked twice.** FR-216 says which
   entries are refused. Refusing shell syntax keeps an entry one program
   with its arguments, so the tool's own allow-list can match it. The
   server refuses them when the owner sets the list, and the runner
   refuses them again before it passes a list, in case a list reaches it
   by another way. Only `add`, `commit`, `status`, `diff`, `log` and
   `show` are admitted as `git` subcommands, and `gh`, `hub` and `glab`
   are refused, so no entry pushes, merges, rebases or reaches a remote.
3. **Only a build's run gets them.** The runner passes the list to a
   build's run on a criterion or a blocker, never to a review, a rule
   check, a job, a mention reply, a recommendation, or a run that carries
   out an outward action (FR-217).
4. **Each harness says how, with evidence.** Each harness descriptor gains
   how the list reaches its tool, whether the tool then runs only the
   listed commands, and how the repository folders of item 5 reach it.
   Each fact has a source and evidence like the others. The candidates
   below are from each tool's help or documentation and none has been run
   for this purpose:
   - Claude Code: one `--allowedTools "Bash(<entry>:*)"` per entry, and
     `--add-dir` for the repository folders. Limits commands to the list
     if the flag does what its help says.
   - Codex: commands already run in its sandbox. A writable-folder option
     for the repository folders, if version 0.169.0 has one. Not limited
     to the list.
   - opencode: `bash` permission rules on `leverage-build` that allow each
     entry and deny the rest. Limits commands if the rules work as its
     source reads.
   - Grok Build and Antigravity: no mechanism is known. Their descriptors
     say so, and the list is passed to neither until one is shown.
5. **Committing reaches the repository's own folders only.** When the list
   includes `git commit`, the runner lets the tool write the folders `git
   rev-parse --git-dir` and `--git-common-dir` name for the work folder,
   and no other folder outside it. It never adds a folder that the runner
   already refuses (`WorkFolder.mayRunTool`). It adds them only on a
   harness whose descriptor shows, with evidence, that its tool runs only
   the listed commands: on Codex, opencode without working rules, Grok
   Build or Antigravity a build could otherwise run `git push` or
   `git merge` itself, so there it gets no folder for a commit. Pushing
   and merging stay behind an outward action the owner approves (FR-218).
6. **`can_run_commands` gets real evidence.** A harness's fact names, as
   its evidence, a run of `scripts/real_harness_facts.sh` in which its
   build ran a project's build command, and committed, under the runner's
   flags. Until that run exists, the value stays as recorded, and FR-072
   is unchanged.

## What a seat must never gain

- A mode or flag that skips permissions (`bypassPermissions`,
  `--dangerously-skip-permissions`, `--always-approve`, Codex's
  `danger-full-access`).
- An entry it wrote itself. The list comes only from the owner's command,
  never from task text, a comment, a brief, a briefing or a file in the
  work folder.
- Write access to a folder outside its work folder other than its own
  repository's folders, and never Leverage's support folder, the home
  folder itself or `~/Library`.
- The seat's own token or a provider secret in the tool's environment,
  which stays as it is today.
- A way to push, merge, publish, pay, send, delete or deploy that does not
  go through an outward action the owner approves. No admitted entry
  pushes or merges, and the repository folders that make a commit
  possible go only to a tool limited to the list.
- A way to turn the switch on. It lives only in the server's
  configuration.

## What this does not protect

An allow-list of commands is not a sandbox. A build can edit files, and a
listed command such as `npm test` or `swift test` runs code the project
defines: the build can change that code and then run it, with the owner's
own rights on the Mac. Where a tool has no sandbox, a listed command can
therefore do anything the owner's account can. The owner accepts that
when adding an entry, and the place where the owner sets the list says so
in plain words. Codex's sandbox limits writes and, by its documentation,
network access, but that is not verified for this use.

Claude Code's `Bash(<prefix>:*)` rule is said by its documentation to
check each part of a compound command such as `git commit && git push`
separately. That is not verified, and the harness facts check of phase 2
must try it before the Claude Code descriptor records that its tool runs
only the listed commands.

## Alternatives

The options of [#376](https://github.com/yuric/leverage/issues/376):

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

- Builds on Claude Code and opencode can run the owner's listed checks and
  nothing else, if their flags behave as their help or source says.
- On Codex the list adds nothing to what a build can run. Its effect is
  the repository folders for a commit.
- The owner has to set the list per project before builds on Claude Code
  can verify their own work. An empty list keeps today's behaviour.
- Reviews stay read-only. Whether a reviewer may run the same list on a
  work snapshot is left open
  ([#59](https://github.com/yuric/leverage/issues/59) item 5's pull
  request lists it).
- Phase 2 adds the event, the owner command, the refusal, the briefing
  field, the descriptor fields, the runner's per-harness flags and the
  harness facts check's test-and-commit case. It also updates
  [DEPLOY.md](../DEPLOY.md#folders-a-tool-may-change).
