# Plan: Issue #366, an optional supervisor role with a language model

Step 5 of #361. Owner decision 1: go ahead as described in the Issue, with
its limits and acceptance criteria as written.

## Design

- A role `supervisor` (`scripts/lib/agent.sh`, `AGENT_ROLES`), configured in
  `.agents/agents.conf` as `supervisor: codex gpt-6-luna`: a provider other
  than the implementer's (Claude), since one task judges the implementer's
  work. Without the line the queue calls no language model: the role is
  optional, and a project removes the line to switch it off.
- `scripts/supervise.sh <task>` runs one judgement task with the read-only
  profile (`agent_run read-only`), like `analyze-runs.sh`: the working tree,
  the review and triage artifacts must be unchanged after the session, and
  the result is validated against the rules of its schema, with one retry
  that names the errors. Tasks:
  - `status`: the overview of `status.sh --json` in plain words, kept in
    `.agents/queue/supervisor/status.json` with the hash of the overview it
    read; `status.sh` shows it only while the overview is the same. An
    owner action may only name a feature whose row holds an owner decision,
    and each such feature gets exactly one.
  - `criteria <issue> <comment-id>`: a free-text comment of the owner, a
    member, or a collaborator, read as a correction, becomes proposed
    acceptance criteria, posted as a comment marked
    `<!-- workflow-report: supervisor-proposal -->` on the Issue.
  - `conflicts <issue>`: acceptance criteria that contradict another one, an
    owner decision, or the current code; posted as a note marked
    `<!-- workflow-report: supervisor-note -->` when there is one.
  - `screenshots <issue>`: the changed pairs of before/after screenshots of
    the website (`website/reports/` of the primary checkout and of the
    feature's worktree, or `--before`/`--after`), described on the pull
    request. Refused when the supervisor would use a provider the
    implementer of the feature ran with or is configured with.
- The source rule (`scripts/lib/supervisor.sh`): every proposed criterion
  and every conflict cites sources `{kind, ref, quote}` with kind `issue`,
  `comment`, `decision`, `plan`, or `file`; the script checks each one (the
  quote is in the Issue body, the comment, the plan, or the cited lines of a
  file of the checkout; the decision number exists), and that each side
  has a source of its own: a proposed criterion's passage of the comment
  (`from_comment`) is in the quote of a comment source and the passage it
  builds on (`builds_on`) in the quote of a source of another kind, and the
  criterion shares a word with `from_comment`; a conflict's criterion is in the quote of an
  Issue source, its other side (`other`) in the quote of a source of the
  kind it conflicts with. An item without a source, with one that does not
  check out, or with a side no source holds, is rejected before posting
  and kept in the local record only.
- The limits: `supervise.sh` calls GitHub only through `supervisor_gh`,
  which allows reading and commenting and refuses everything else; it
  never calls `record-decision.sh`, never writes outside
  `.agents/queue/supervisor/`, and starts no run. Its comments carry a
  `workflow-report` marker, so the queue never acts on them and no role gets
  them as the owner's clarification. Each task runs once per input (a key
  of its input).
- `queue.sh run` calls the tasks when the role is configured (and not with
  `--no-supervisor`): `criteria` for a free-text comment on a feature with
  an open pull request that no stop waits for; `conflicts` before a run
  starts (the run starts either way, after the start conditions are read
  again with start_blocked); `screenshots` for a published pull
  request with both screenshot sets; `status` at the end of the pass. Each
  task runs under GNU `timeout --kill-after` (`--supervisor-timeout`,
  `QUEUE_SUPERVISOR_TIMEOUT`, default 600 s); a timeout is a failed task
  (owner review on PR #552).
- `doctor.sh`: the configured role, its read-only profile (not a writing
  role), its files (script, prompt, schemas), and the provider pair with the
  implementer (`AGENT_REVIEW_PAIRS`).

## Steps

1. `lib/agent.sh` role and pair; `agents.conf` line; `doctor.sh` check.
2. Prompt `.agents/prompts/supervisor.md`, four schemas
   `.agents/schemas/supervisor-{status,criteria,conflicts,screenshots}.schema.json`.
3. `scripts/lib/supervisor.sh`, `scripts/supervise.sh`; `status.sh --json`
   and the summary.
4. `queue.sh` integration.
5. Tests: `tests/supervise-test.sh` (tasks, validation, source rule,
   forbidden calls with a fake `gh`, read-only), `tests/queue-watch-test.sh`
   (the calls of the queue), `tests/doctor-test.sh`, `tests/status-test.sh`;
   `scripts/verify-workflow.conf`.
6. Docs: `docs/development.md`, `docs/workflow.md`, `docs/project-map.md`;
   the site (`agent-roles.md`, `technical-reference.md`,
   `website/check-inputs.conf`).
