---
title: "Troubleshooting"
description: "Find the symptom or the message you see: the first fix to try, how you know it worked, where the output is, and what to check next."
order: 9
---

When an agent needs a decision only you can make, it stops and asks instead of guessing. A failing check is repaired and run again a limited number of times; after that, the run stops and says why. A review finding is fixed and the fix is reviewed again, and nothing becomes part of your project until you merge it.

Find what you see below: a symptom, or the words a script printed. A script that stops always prints its reason and, where there is one, the command that continues. Each entry gives:

- **First fix:** the one thing to try first.
- **Recovered when:** what you see when it worked.
- **Output:** where the relevant output is.

The text after those says why it happens and what to check next. Exceptions, such as reviewing a feature whose checks fail, are marked as such: they are not the standard fix.

<a id="if-something-goes-wrong"></a>
<a id="start-and-resume"></a>
<a id="setup-and-agents"></a>

## Starting and resuming

### "… is not installed", or GitHub is not signed in

- **First fix:** run `./scripts/doctor.sh` and do what it names.
- **Recovered when:** `doctor.sh` reports nothing missing.
- **Output:** the terminal output of `doctor.sh`.

It checks the tools, the agents of `.agents/agents.conf`, your Git identity and whether you can push, and prints an install or sign-in command for what is missing.

### An agent does not start, or rejects the model

- **First fix:** check the line of that role in `.agents/agents.conf`, and sign in to the agent's own command-line tool.
- **Recovered when:** the step starts the agent and it begins to work.
- **Output:** the script's output in the terminal; for an unattended session, its log in `.agents/run/` of the feature worktree.

The workflow passes the model name on as you wrote it and never replaces it, so a typo in the model reaches the agent as it is. Which models you can use depends on your account with the provider (<a href="#agent-roles/terms">role, tool, provider and model</a>).

<a id="handles"></a>
<a id="situations-the-workflow-handles"></a>
<a id="stopped-or-interrupted-runs"></a>

### A session or a run was interrupted

- **First fix:** when you work step by step, resume the interrupted step: `./scripts/start-feature.sh <issue> --resume`. When an unattended run was interrupted, run `./scripts/run-feature.sh <issue>` again; it continues where the feature stands.
- **Recovered when:** a new session starts from the handoff note, and the step that was interrupted runs again.
- **Output:** the handoff note, `.agents/handoffs/<issue>.md`, and for an unattended run its log, `.agents/run/<issue>-log`, both in the feature worktree.

To stop a run yourself, stop it like any command in the terminal (Ctrl+C). Nothing is merged, and the work stays in the feature's worktree. Run the same command again and it continues where the feature stands, skipping the steps that are done; if it stopped for a decision of yours, answer it first in the handoff note or on the Issue.

The implementer keeps a handoff note with what is done and what remains, so the work continues without the earlier conversation. An unattended run retries a known transient error once itself, such as a short loss of the network while it reads the Issue; any other failure stops it. <a href="#workflow-and-commands/resume">Resume a feature that stopped</a> has the route.

### "an agent needs a decision; its question is in the handoff note"

- **First fix:** answer the question in `.agents/handoffs/<issue>.md` or in a comment on the Issue, then run the feature again.
- **Recovered when:** the next session implements instead of asking again.
- **Output:** the questions are under "Open questions" in the handoff note.

The implementer asks before it invents an answer to a decision that the Issue, the requirements and the architecture leave open. The next session reads your answer and implements. See <a href="#workflow-and-commands/step-implement">implement the feature</a>.

### "the implementer wrote no completion record", or "the handoff note … lists remaining work"

- **First fix:** resume the feature: `./scripts/start-feature.sh <issue> --resume`, or `run-feature.sh <issue>` again.
- **Recovered when:** the completion record follows its schema and says complete or awaiting evidence, with nothing under `remaining`.
- **Output:** `.agents/completion/<issue>.json` and `.agents/handoffs/<issue>.md` in the feature worktree.

The commit needs a completion record that says complete or awaiting evidence, with an empty `remaining` list. The record is the only source: what the handoff note says under "Remaining" no longer changes the outcome, so the second message comes only from an older version of the workflow. A record that does not follow `.agents/schemas/completion.schema.json` is refused, and the message names the field. A session that ended is not a finished feature. See <a href="#verification-and-review">Verification and completion</a>.

**Exception:** to commit unfinished work on purpose, `finish-feature.sh` takes `--partial`; the pull request is then a draft that leaves the Issue open.

### "This is a usage limit of …, not a defect"

- **First fix:** run the same step again after the time the provider names.
- **Recovered when:** the step runs past the point where it stopped.
- **Output:** the provider's own message, which the script shows; an unattended run also writes it into its log, `.agents/run/<issue>-log`.

The provider refused the session because a usage or rate limit is reached. An unattended run retries the step up to three times, with a growing wait, and writes the limit into its log.

### "could not read the comments of Issue #…"

- **First fix:** check that GitHub is reachable and `gh` is signed in, then run the step again.
- **Recovered when:** the implementer starts.
- **Output:** the script's output in the terminal.

The implementer does not start without your comments on the Issue, since it would work without your clarifications. An Issue that does not exist, or a refusal, stops at once with its reason.

## Checks and reviews

### A check fails

- **First fix:** read the output that `./scripts/verify.sh` prints for the failing check, and repair that check.
- **Recovered when:** `./scripts/verify.sh` passes.
- **Output:** the output of `verify.sh`; in an unattended run also `.agents/run/<issue>-verify.log` in the feature worktree.

A feature cannot be reviewed or committed until the checks pass. An unattended run repairs a failed verification itself, at most three times, before it stops. When the base branch moved since the feature started and merges cleanly, it first merges the base and verifies again, without a repair session; see <a href="#the-base-branch-moved-after-the-feature-was-finished">the base branch moved</a>.

**Exception:** to have the feature reviewed anyway, `review-feature.sh <issue> --unverified "<reason>"` records the reason; it is an exception, not a pass, and the commit still needs every check.

### "ENVIRONMENT  … — <install command>"

- **First fix:** install what the line names, with the command after the dash, then run the same command again.
- **Recovered when:** the command runs its checks instead of printing `ENVIRONMENT`.
- **Output:** one `ENVIRONMENT` line per missing prerequisite in the output of `verify.sh` or of the script that stopped; the exit status is 78.

A prerequisite of the machine is missing: Bash 4 or newer, Git, or `jq` 1.6 or newer for every run, or, only when a workflow self-test is going to run, GNU `sed`, GNU `timeout` and `date`. Nothing was checked and nothing is wrong with your code: an unattended run stops at once instead of retrying or starting a repair. `./scripts/doctor.sh` lists every prerequisite with its install command.

### "BUSY  the slot for heavy verification of this machine is held by …"

- **First fix:** update the workflow from the template; `verify.sh` no longer takes the slot and never prints `BUSY`.
- **Recovered when:** the command runs its checks instead of printing `BUSY`.
- **Output:** the `BUSY` line of an older `verify.sh` names the holder's run, PID and worktree; the exit status is 75.

An older version of the workflow had a machine-wide slot for the checks that a project marked `heavy:`, and a run that found it held stopped with this line. The slot is removed: a `heavy:` line is now an error of the configuration that names it. Remove the line. A machine that runs several features at once keeps its `parallel:` value: lowering it made no batch of runs end sooner.

See <a href="#verification-and-review/heavy-checks-on-a-shared-machine">heavy checks on a shared machine</a>.

### "the reviewer would use …, the provider the implementer ran with"

- **First fix:** give the `reviewer` role a model of another family in `.agents/agents.conf`, or pass `--agent` and `--model` to `review-feature.sh`. For a model the workflow does not know, declare its family on its line: `family=<name>`.
- **Recovered when:** the review starts.
- **Output:** the output of `review-feature.sh`.

The reviewer must use a model of another family than the implementer, at every risk level: an opencode model of Anthropic is the same family as Claude Code. The message reads "the reviewer would use … of the model family …, the family the implementer ran with", or "the reviewer and the implementer would both use the model family …". See <a href="#agent-roles/roles">Agent roles and models</a>.

### "the latest review (…) is stale: the code changed after it"

- **First fix:** run `./scripts/review-feature.sh <issue>` again.
- **Recovered when:** `finish-feature.sh` accepts the review.
- **Output:** the output of `finish-feature.sh`; the reviews are in `.agents/reviews/` of the feature worktree.

A review belongs to the exact content it reviewed. New commits on the base branch alone do not make it stale; a change of the feature does. See <a href="#verification-and-review/verification">project checks and workflow checks</a>.

### "the latest review (round …) covers only the changes since round …"

- **First fix:** run `./scripts/review-feature.sh <issue>` without `--changes`.
- **Recovered when:** `finish-feature.sh` accepts the review.
- **Output:** the output of `finish-feature.sh`.

A feature is committed only on a review of the complete feature.

### A review has findings

- **First fix:** run `./scripts/triage-review.sh <review>` and decide on each finding.
- **Recovered when:** the triage is published on the Issue, and the findings decided as fix now are fixed and reviewed again.
- **Output:** the review report next to its JSON in `.agents/reviews/` of the feature worktree; the decisions in `.agents/triage/` and on the Issue.

Each finding gets one recorded decision: fix it now (`FIX_NOW`), defer it to a follow-up Issue (`DEFER`), or accept it with a reason (`ACCEPT`). Critical and major findings are fixed by default. See <a href="#workflow-and-commands/step-triage">decide on the findings</a>.

**Exception:** if you judge a critical or major finding wrong, or accept its risk, you can <a href="#workflow-and-commands/owner-exception">record an exception</a> for it.

### "the triage of round … was not published on Issue #…"

- **First fix:** run `./scripts/triage-review.sh --publish <triage-json>` with the triage the message names.
- **Recovered when:** `finish-feature.sh` accepts the triage.
- **Output:** the output of `finish-feature.sh` or `run-feature.sh`; the comments on the Issue.

A triage counts as published when the workflow's comment on the Issue names the stored triage by its SHA-256, in every part of the report, and was written by the GitHub account that `gh` is signed in to, the account the workflow posts through; a matching comment of any other account does not count, a member's or a collaborator's neither. A triage published through another account is published again with `./scripts/triage-review.sh --publish` from the account that commits. The comment is the only record: a triage edited after its publication is published again. When the comments or the signed-in account cannot be read, for example without network access, the commit waits until they can. A triage of an earlier version that still holds `published_at` is refused: remove the field and publish it again.

### "the implementer refuted every finding left to fix in round …"

- **First fix:** read each finding the run names, with the implementer's evidence in the completion record. When you agree that a critical or major finding does not hold, run the `./scripts/record-exception.sh` command the run printed for it. For a minor finding, give your own triage that accepts it. When the reviewer is right, write your instruction into the handoff note and run `./scripts/start-feature.sh <issue> --resume`.
- **Recovered when:** `./scripts/run-feature.sh <issue>` goes on to the commit, or reviews the fix.
- **Output:** the output of `run-feature.sh` and `.agents/run/<issue>-log`; the evidence in `checks` of `.agents/completion/<issue>.json`.

An unattended run stops with status 3 when the implementer showed, with a reproduction, that every finding left to fix does not hold and changed no code for it, and a later review still reports it under the same title. No agent may accept a critical or major finding, so another fix session would only refute it again. Your decision lets the same command continue. A finding that names a refuted one as its predecessor but has another title is a new finding: it gets a fix session, not this stop.

### "5 review rounds are used, …"

- **First fix:** when another round or two is worth it, run the command the stop proposes, `./scripts/run-feature.sh <issue> --rounds <m>`, at a terminal. At the ceiling of 20 rounds the stop proposes no `--rounds` and says that the ceiling is reached; continue by hand there. Otherwise record an exception for a blocking finding you disagree with, or continue by hand with the scripts the stop names.
- **Recovered when:** the run ends on a review of the complete feature and opens the pull request.
- **Output:** the output of `run-feature.sh` and `.agents/run/<issue>-log`; the run record notes the raised limit.

`--rounds` is your decision only: an agent session and a run without a terminal on standard input are refused.

## Planning

### "the planning has not been approved", or "a planning document changed after the planning was approved"

- **First fix:** for a new plan, approve it with `./scripts/finish-planning.sh` in its planning worktree and merge it; for a plan you changed, go through <a href="#workflow-and-commands/step-change">the change process</a>.
- **Recovered when:** `create-feature-issue.sh` creates the Issue.
- **Output:** the output of `create-feature-issue.sh`.

`create-feature-issue.sh` creates no Issue from a plan whose approval is missing or stale. You do not edit an approved plan by hand: a change request goes through the review and your approval again.

### "the latest planning review (…) is stale"

- **First fix:** run `./scripts/review-planning.sh` again.
- **Recovered when:** `finish-planning.sh` accepts the review.
- **Output:** the output of `finish-planning.sh`.

A planning document changed after the review.

## Commit and publish

### "… must run on feature/<issue>-*. Current branch: …"

- **First fix:** go to the worktree of the feature, whose path `start-feature.sh` printed, and run the script there.
- **Recovered when:** the script runs.
- **Output:** the script's output; `git worktree list` shows every worktree with its branch.

### The base branch moved after the feature was finished

- **First fix:** run `./scripts/update-feature.sh <issue>` in the feature worktree.
- **Recovered when:** the script verifies the merged branch, pushes it, and updates the pull request.
- **Output:** the output of `update-feature.sh`.

Update the branch when the pull request shows a conflict or is behind its base, or when a check fails on something that a later merge into the base repaired. The script fetches the base, merges it, verifies what the merge can have changed, and publishes again. With nothing merged and the content still that of the finish commit, which records its pass, no check runs; otherwise the project checks run, and the workflow self-tests when the feature or the merge changed a workflow file. It reuses no recorded pass, which an agent session may have written. Nothing is pushed when a step fails, and running it again continues where it stopped. GitHub's "Re-run" of a failed check does not help here: it runs the check again on the same merge with the old base.

The pull request is still described by the commit of the finished feature and still closes the Issue. So does a commit after the merge that fixes only what the merge brought in, without touching the files of the feature, a protected path, or a feature that needs the owner's approval. When the feature needs your approval, the pull request still says that the approval was decided for the finish commit and names its content: a merge of the base changes nothing of what was reviewed, so no new approval request is made, and you approve the pull request as before. Your exceptions to blocking review findings stay valid through the merge, since they are judged against the finished feature. Once the base was merged in, a later review has to cover the complete feature, not only the recent changes.

Any other commit after the finish needs a new finish first; the pull request names that commit and what to do. For a feature with your exceptions, such a commit makes publishing stop instead and name it, since the exceptions may no longer fit what changed; a merge of the base alone leaves them valid.

### "Merging origin/… conflicts with the feature in: …"

- **First fix:** merge by hand and resolve the files it names: `git merge origin/main` (or `origin/<base>`), fix the conflicts, `git add` them and `git commit --no-edit`, then run `./scripts/update-feature.sh <issue>` again.
- **Recovered when:** `update-feature.sh` reports the branch as up to date and publishes.
- **Output:** the output of `update-feature.sh`.

The script stops before it changes anything, so the branch is as it was. In an unattended run the same stop reads "merging origin/… conflicts with the feature in: …": the run had found that the base moved while the verification failed. Its work is not committed yet, so the commands it prints first put that work aside with `git stash push --include-untracked`, and take it back with `git stash pop` after the merge. Then run `./scripts/run-feature.sh <issue>` again.

A run whose base merges cleanly handles it itself: it merges the base, notes `base merged` in its log, and verifies again. Only a check that still fails goes to the implementer.

### "Left behind by a merge of the base"

- **First fix:** check the paths it lists, and remove each with the command next to it, such as `rm -rf -- old-site/`.
- **Recovered when:** the script runs past the check; `git status` no longer lists the paths.
- **Output:** the output of `update-feature.sh`, `publish-feature.sh`, or `run-feature.sh`.

Git ignored these files on the feature branch, for example the build directory of a site that the base renamed, and the merged base no longer ignores them. They are not work of the feature, so they are not taken for uncommitted changes, and nothing deletes them for you. `publish-feature.sh` reports them and publishes; `update-feature.sh` and an unattended run stop until they are gone, since the verification would count them as content of the feature.

### "… would write over … untracked files …"

- **First fix:** check the paths it names, then move each out of the worktree, or remove it once you know it is not needed, and run the command again.
- **Recovered when:** the merge goes through, and the base's version of each path is in the worktree.
- **Output:** the output of `update-feature.sh` or `run-feature.sh`.

The base adds a file at a path where your worktree has an untracked one, often one that Git ignores, such as a cache or a build output. Git would replace an ignored file during the merge without asking, so the script stops before it merges and leaves the file as it is.

### "The index holds staged changes"

- **First fix:** look at them with `git diff --cached`. Unstage them with `git restore --staged <path>` when the file on disk holds what you want, or commit them, then run the command again.
- **Recovered when:** `git diff --cached` shows nothing and the merge goes through.
- **Output:** the output of `update-feature.sh` or `run-feature.sh`.

Git refuses to merge while changes are staged, and unstaging them for you could lose a staged version that differs from the file on disk. The script stops before the merge and leaves the index as it is.
