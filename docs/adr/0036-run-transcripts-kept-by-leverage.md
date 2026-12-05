# 0036. Run transcripts kept by Leverage

Status: Accepted

## Context

When a run stops for a limit or a sign-out, the work moves to another
account, often of another provider ([Handoff](../PRD.md#handoff)). The new
run gets the briefing, the passed criteria and the work reference, and
nothing of what the interrupted run said or did. The owner asked that every
run link its full transcript at pickup, so that a replacement can open what
an earlier run did without asking the interrupted model anything
([Run transcripts](../PRD.md#run-transcripts), FR-199 to FR-204).

A provider's own session cannot serve as that link. The reference runner
starts Claude Code with `--no-session-persistence` and Codex with
`--ephemeral`, so neither keeps a session to open later; where a tool does
keep one, it lives in that credential's settings folder, which the
credential's removal or sign-out takes away, and another provider's tool
cannot read it. Until now the runner kept a tool's output in memory only
and never sent it anywhere.

## Decision

- The server records each run of a seat on a task in `task_runs`: at a
  claim or fresh lease (from `Context#emit`, the one place every event
  passes) and when a run of a seat the app runs starts to continue a task
  (`SeatRuns.issue_token`). A run is identified by its seat and the seat's
  current run, so a retried claim or start finds the same row; every new
  claim starts a new row. `Leverage::TaskRuns` owns the rows. A limit or
  sign-out event marks the run it ended, and any event after which a
  run's seat no longer holds the task ends that run: complete when the
  seat gave the task up itself, truncated when it lost it otherwise.
- The transcript is Leverage's own provider-neutral copy, in
  `task_run_entries`, in the workspace's database on the owner's Mac. The
  reference runner reads each harness's output in that harness's
  translation and sends prompts, agent text, tool calls, tool results and
  notes through `record_transcript` as the run proceeds, before it
  submits or releases the task, and before it ends for a limit or a
  sign-out, while its seat token still works. The
  provider's thread id is kept as metadata only.
- The stable link is a Leverage path, read with the holder's seat token or
  the owner's session and scoped to the task and its workspace. It carries
  no credential and needs nothing from the former account.
- Runs and entries are outside the event log and the replay, like
  `briefing_acknowledgements`; `record_transcript` writes no event.
- The briefing lists earlier runs with their paths; no transcript text
  enters the briefing or a prompt. The reference runner writes earlier
  transcripts to a temporary folder outside the work folder for the tool
  to open if it chooses.

## Alternatives considered

- **Link the provider's own session.** Not kept by the runner's flags,
  gone at sign-out or removal, and unreadable by another provider.
- **Put transcripts in the event log.** Events are append-only and
  replayed; transcripts are large content that Delete content must be
  able to remove.
- **Summarise the interrupted run.** Needs a model call after the
  interruption, which the owner ruled out, and loses detail.
- **Let the model post its own transcript.** Model output is not a record
  of what the tool did; a seat that connects on its own is therefore
  refused `record_transcript` and its runs are shown as unavailable.

## Consequences

- Tool output that the runner reads now leaves the runner: it is stored in
  the workspace's database, backed up with it and removed by Delete
  content. The runner redacts its own seat token and a token run's API key
  from the text before sending it.
- A run stores at most 500 entries of at most 8,000 characters; anything
  cut is marked truncated. What a harness's output does not show (Claude
  Code's JSON answer carries only its final text) is not in the
  transcript.
- A seat that connects on its own gets run records without transcripts.
- The end-to-end secret scan's rule that a recorded provider reply appears
  nowhere outside the stand-ins' folder now allows it in a transcript's
  homes only (`task_run_entries.text`, `task_runs.provider_thread_id`
  and a `provider_thread_id` JSON value), with `secret_scan.py
  --transcripts`. Every other secret is still looked for there.
