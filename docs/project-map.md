# Project map

What each part of the template is for. The workflow that connects them is in
`docs/workflow.md`.

## Where each topic is described

One place is authoritative for each topic; the others summarize it and link
to it. When a script changes, change the authoritative place, and check the
summaries. The files in the repository describe the version a project has;
the website describes the current template.

| Topic | Authoritative | Summarized in |
|---|---|---|
| What the template is, in short | `README.md` | The introduction of the website |
| GitHub settings: rulesets, required checks, code owners, permissions | `docs/repository-setup.md` | "Quick Start" and "Configuration" in the Technical Documentation of the website |
| Commands, options, and how to resume or recover | `docs/development.md` and the usage text of each script | Selected commands on the website and in the README |
| Steps, artifacts, approvals, and what stops a step | `docs/workflow.md` | "Workflow & Commands" in the Technical Documentation of the website, with the workflow map |
| Principles: where state lives, roadmap versus Issues, plans versus Issues | "Principles" in `docs/workflow.md` | `AGENTS.md`, briefly |
| What makes a check or a review worth having | `docs/evaluation.md` | "Configuration" in the Technical Documentation of the website |
| What each file is for | This file | "Technical Reference" in the Technical Documentation of the website |
| A complete run | `docs/example.md` | Linked, not repeated |
| Rules and boundaries for agents | `AGENTS.md`, `.agents/policies/`, `.agents/prompts/` | Never replaced by a page of the website |
| Reporting a security problem | `SECURITY.md` | Linked from the website |
| Research, history, and proposals | The website (`website/`) | Not repeated in `docs/` |
| Requirements, architecture, roadmap, and decisions of a project | The project's own `docs/` | The website explains only how they come about |

## Rules and configuration

| Path | Purpose |
|---|---|
| `AGENTS.md` | Durable working rules for every agent: source precedence, Definition of Done, boundaries, branch policy |
| `.agents/agents.conf` | Provider and model per workflow role, and per risk level of a feature for its roles |
| `.agents/attribution.conf` | Whether commits and pull requests may name an agent as a co-author or as the tool that generated them: `allowed` (the previous behaviour) or `disabled` (the shipped default), which the instructions, the Claude sessions the scripts start, and a check in `finish-feature.sh` and `publish-feature.sh` follow |
| `.agents/template.conf` | Where the workflow comes from, which files belong to it, and the template version the project has |
| `.agents/policies/` | Risk-based autonomy, execution limits, recovery, conflict resolution, and tool permissions |
| `.agents/policies/guardrails.conf` | The paths of the project that the merge approval gate protects or names to the reviewer |
| `.agents/policies/risk.conf` | The risk policy: the path classes `low`, `medium`, `high`, the `default`, the test files, the shared test fixtures (`test-fixtures`), and the manifests, from which the risk level of a feature is computed, and per level what the review rounds require (`verification: full` or `groups ...`, `review: full`, `delta`, or `none` for `low`), and the workflow profile (`profile: light` or `standard`) whose preset supplies the lines the file does not write |
| `.agents/policy-overrides/` | Optional, the project's own: the file `risk.conf` with its choices of the risk policy (a profile, classes, a default, requirements) in the format of `risk.conf`, without editing the template's file. A single value replaces the line of `risk.conf`, a path class adds to it. Not in the `paths:` of `.agents/template.conf`, so a sync never touches it; any change under `.agents/policy-overrides/` is `high` and protected by the merge approval gate |
| `.agents/project-skills/` | Optional: the skills the project keeps, one directory per skill with its guidance files and `skill.conf` (origin, source, immutable revision, license, upstream or adapted, the files read, their digest). Only a plan that selects a skill makes an agent read it. The project's own; the template ships none and a sync never adds one |
| `scripts/verify.conf` | The required verification checks of the project |
| `scripts/verify-workflow.conf` | The self-tests of the workflow scripts and the workflow files they guard |
| `.github/` | CI workflow, Issue templates, PR template, and code owners |
| `CONTRIBUTING.md`, `SECURITY.md` | How to contribute and how to handle security-sensitive findings |

## Project documents

| Path | Purpose | Written by |
|---|---|---|
| `README.md` | What the project is and how to start | You |
| `docs/PROJECT_DESCRIPTION.md` | Your original project idea, unchanged | `start-planning.sh --description` |
| `docs/changes/` | One change request per later change to the approved planning, unchanged | `start-planning.sh <name> --change` |
| `docs/PROJECT_REQUIREMENTS.md` | The requirements you approved | Project Grill, approved by you |
| `docs/architecture.md` | The current system design | Project planner |
| `docs/roadmap.md` | Roadmap features with stable IDs (F01, F02, …) | Project planner |
| `docs/decisions/` | Architecture decision records | Project planner |
| `docs/PLANNING_APPROVAL.md` | Your approval of the reviewed planning, with its fingerprint | `finish-planning.sh` |
| `docs/repository-setup.md` | GitHub settings for a new repository | You |
| `docs/development.md` | Every command and its behaviour | Template |
| `docs/examples/parallel-ci.yml` | An example of an optional parallel CI: independent group jobs, a consumer that needs its producer, one aggregate required check `verify`, and a deployment after it; explained in `docs/development.md`, "A parallel CI" | Template |
| `docs/workflow.md` | The workflow in flow, artifact, reference, and principles views | Template |
| `docs/growth-lessons.md` | A day-one checklist and ten lessons, with their evidence, for keeping the workflow cheap as a project grows, learned in one month of a real project | Template |
| `docs/example.md` | A complete run with a sample project | Template |
| `docs/evaluation.md` | Review criteria, finding severities, and the testing principle | Template |
| `docs/deployment.md`, `docs/operations.md` | Deployment and operations of the project | You |

## Workflow scripts

| Script | Purpose |
|---|---|
| `scripts/doctor.sh` | Checks the local prerequisites: the tools, the agent configuration, the Git commit identity, reports the attribution preference and whether the clients can be made to follow it, and warns while a project still has approval requests or plans of the template's own Issues |
| `scripts/check-docs.sh` | Checks that the tracked Markdown files name files that exist: relative links, and paths in backticks into a tracked directory. `--later` names paths that come later. The template runs it in its verification; a project can add it to `scripts/verify.conf` |
| `scripts/check-ci-groups.sh` | For a parallel CI, such as the template's `.github/workflows/ci.yml`: checks the declarations of the mapping, never the commands: that every group of `verify.sh --groups` is declared by exactly one job `group-<group>` of a workflow file, as `env: VERIFY_GROUP: <group>` (`--workflow`), that every test file is in exactly one partition and every partition is declared by exactly one check, as `partition <file>` (`--tests` with `--partition`), and, in the aggregate job, that every job it needs succeeded (`--results`, with `--may-skip` for a modeled skip, and `--scope <job>` for the group jobs that the job `scope` did not start). A CI of one job needs none of it |
| `scripts/verify.sh` | Runs the checks in `scripts/verify.conf`, and the workflow self-tests when a workflow file changed or with `--all`; records a pass and skips a repeated run with `--reuse`; used by humans, agents, and CI. `--only <group>` runs the checks of named groups for a CI with parallel jobs, and `--changed` the project checks and the self-tests of the files changed since the base, the targeted check of an agent session; such a partial run records nothing. Within a run that keeps trusted passes, the self-tests run when a workflow file differs from its last trusted pass. A check declared as a budget (`<name> [<group>] budget: <command>`) is a measurement: over its target it is `BUDGET`, with its output, not `FAIL`, and the verification still passes. Times every check and records the durations; `budget-seconds: <n>` in either file is a target for the duration of its checks, shown as `BUDGET` with the slowest checks when exceeded. A line `heavy:` is refused as an error of the configuration (Issue 521). `parallel: <n>` in `scripts/verify.conf` (or `VERIFY_PARALLEL` for one run) runs up to `<n>` checks of both files at a time, the output of each as one block when it ends, with the result of a run one at a time. A check may declare the partition of a split test suite it runs (`<name> [<group>] partition <file>: <command>`); `--partitions` lists the declarations. A self-test marked `framework` (`<name> [<group>] framework: <command>` in `scripts/verify-workflow.conf`) runs only in the template: in a repository whose origin is positively not the template it is `SKIP` with the reason and recorded as `framework-checks: skipped`; `--framework-checks` runs it anywhere, also when no workflow file changed (the other self-tests then stay skipped). In an adopted project, `--baseline` records once how each check ended before any change, in `.agents/verification-baseline`; later a check that failed then and fails now is `KNOWN`, a pre-existing failure that still fails the verification, apart from a regression, and `accepted-failure: <check> <reason>` in `scripts/verify.conf`, the owner's exception, shows it as `ACCEPTED` instead. A scoped exception, `accepted-failure: <check> changed-files exit <statuses> <command>` or `accepted-failure: <check> recorded exit <statuses>` with the list `.agents/accepted-failures/<check>`, accepts only the failures of files unchanged since the feature's base, of a check that ended with a status it declares, shown as `SCOPED`, and reports a recorded failure that no longer occurs as `FIXED`. |
| `scripts/start-planning.sh` | Project Grill, requirements approval, and project planning in a planning worktree; the first planning of a project removes the approval requests and plans it inherited from the template |
| `scripts/review-planning.sh` | Independent, read-only review of the planning documents |
| `scripts/revise-planning.sh` | The triage of a planning review (`triage-review.sh`), then the planner's revision for its `FIX_NOW` findings |
| `scripts/finish-planning.sh` | Checks and records your approval of the planning; `--check` tests it; `--resolve` records your decision on an escalated minor finding, at a terminal, as the owner's exception record with `kind: planning` |
| `scripts/create-feature-issue.sh` | Creates the Issue of one roadmap feature |
| `scripts/start-feature.sh` | Creates the feature worktree and starts the implementer |
| `scripts/review-feature.sh` | Independent, read-only review of the complete feature diff, or with `--changes` of what changed since the previous round |
| `scripts/triage-review.sh` | Classifies review findings, creates follow-up Issues, and publishes the reports on the Issue; for a planning review (`kind: planning`), the planning triage that `revise-planning.sh` starts, with `ESCALATE` and `AMEND` and without Issues; with `--decisions`, the owner's own decisions, where accepting or deferring a critical or major finding writes the owner's exception record |
| `scripts/apply-triage.sh` | Lets an implementer resolve only the `FIX_NOW` findings; refuses one that departs from a recorded owner decision (status 3) |
| `scripts/record-exception.sh` | Records the owner's exception to one critical or major finding of the latest review (not applicable, or risk accepted), confirmed at a terminal, stored exactly as shown, and published on the Issue |
| `scripts/finish-feature.sh` | Checks the feature, including the completion gate and a review of the complete feature, and creates the commit; prints the content tree next to the commit SHA, and writes the approval request when only the owner may merge; `--partial` commits unfinished work as your choice |
| `scripts/run-feature.sh` | Runs a feature from `start-feature.sh` to `publish-feature.sh` without questions: resumes the implementer until the completion gate passes, then at most five review rounds, the last of the complete feature; never merges and never removes a worktree |
| `scripts/update-feature.sh` | Brings a finished feature up to date with its base: merges the base (stops on a conflict with the files named), verifies what the merge can have changed, and publishes again; reports untracked paths that the merge left behind with their removal command |
| `scripts/record-decision.sh` | Records a decision of the owner as a numbered entry of the block `## Owner decisions` at the end of the Issue body, which every role of the feature reads; refuses a caller without write access |
| `scripts/record-post-merge.sh` | After the merge, records the evidence of a pending `post_merge` criterion as an Issue comment and closes the Issue when none is left |
| `scripts/publish-feature.sh` | Pushes the feature branch and opens its pull request, which closes the Issue only for a complete feature (or one whose only pending evidence is before the merge) and is a draft for incomplete work; names the content tree of the finish commit next to its SHA and displays the approval request; with `--wait` stays until CI finishes; shows the run figures (session time, full verifications, lead time) in the description; with `--summary` posts the totals of the run records on the Issue; never merges |
| `scripts/status.sh` | One overview of every feature with a worktree or an open pull request: phase, exit status, verification, pull request, and the owner decision needed; `--markdown` for a comment, `--changes` for what changed, passed to the hook of `.agents/notify.conf`, `--json` for the supervisor; shows the supervisor's summary while it matches the rows |
| `scripts/queue.sh` | Runs the features of `.agents/queue.conf` with their `after-merge` dependencies, up to `--max-parallel` at a time and above a free-space limit; cleans up after a merge and updates conflicting pull requests; calls the optional supervisor (`--no-supervisor` leaves it out); `stop`, `resume`, `reset` |
| `scripts/supervise.sh` | One judgement task of the optional supervisor, a read-only language model: the status in plain words, proposed criteria from a correction in free text, conflicting criteria, what changed on the screenshots of the site; posts only comments marked as its proposals, rejects every item without a source that checks out, and never merges, records a decision, or starts a run |
| `scripts/show-experience.sh` | Shows the experience records of a feature, with an invalid record marked as such |
| `scripts/analyze-runs.sh` | Analyses several feature runs with a read-only agent and proposes improvements, each with its place; changes nothing |
| `scripts/report-runs.sh` | Reports on the run records of features and planning cycles, in Markdown or JSON, without the network |
| `scripts/check-guardrails.sh` | The merge approval gate: reports which changes of a feature need the owner's approval, by the rules of its base; recomputes the content tree of the commit with the exclusion list of the base and refuses an approval request that names another one or has a field its schema does not name |
| `scripts/gate-pull-request.sh` | The decision of the merge approval gate for a pull request, as the check `guardrails` shows it in CI: success, `action_required` ("Owner approval required") for a protected change or an accepted approval request (a protected change without a request, such as a project's setup, says so), or failure for a refused request or when the gate could not run |
| `scripts/check-risk.sh` | The risk level of a feature, `low`, `medium`, or `high`, with every reason and what the level requires of the review rounds, by the risk policy of its base; exits 0, 1, or 2 for the level |
| `scripts/check-review.sh` | Reports whether a review still matches what it covers |
| `scripts/check-skills.sh` | Checks the metadata of the project skills, the skills a plan selects (`--issue`, which prints their files), and prints the digest of a skill (`--digest`); reads and hashes files only. A project without skills passes |
| `scripts/cleanup-worktree.sh` | Removes a merged worktree and its branch and fast-forwards its base |
| `scripts/sync-template.sh` | Takes over the template's changes since the version the project has, by default up to the latest release, and records `commit:` and `version:`; never commits |
| `scripts/release.sh` | The template's own, not in a project: tags `main` as `v<version>` and creates its GitHub Release, when `main` is clean and up to date, its CI passed, and the version is higher than the last |
| `scripts/assess-repository.sh` | Assesses an existing repository for an adoption, read-only: the facts, a report of a read-only agent, and a proposal; runs none of its code and changes nothing in it |
| `scripts/adopt-repository.sh` | Applies the proposal of an assessment to the existing repository, additively, as one commit on its branch `adopt/agent-codeyard`; never overwrites a file, stops on uncommitted work and unresolved collisions, safe to repeat; `--publish` opens a pull request. Writes `scripts/verify.conf` from the project's own commands and, where the project has none, the planning documents as a minimal baseline marked *observed, not approved*; writes no ADR |
| `scripts/worktree-setup.sh` | Optional, written by the project: prepares a new feature worktree before the agent starts, for example by copying a dependency cache |

## Script libraries

| Path | Purpose |
|---|---|
| `scripts/lib/bootstrap.sh` | The Bash floor, in POSIX sh: the first line of every script of `scripts/` reads it, and below Bash 4 the script stops before it sources a library, with status 78 and an `ENVIRONMENT` line with the install command |
| `scripts/lib/environment.sh` | The prerequisites of the machine: the preflight of `verify.sh` (general, and the workflow self-tests only when one is going to run), its status 78 and `ENVIRONMENT` lines, which `doctor.sh` reports read-only, and the isolated test toolchain that `tests/lib-fakes.sh` builds for the self-tests |
| `scripts/lib/agent.sh` | Role configuration, `--agent`/`--model` overrides, and starting agents with the `write`, `unattended`, or `read-only` profile; for Codex, the runtime directories under `.agents/` that a write session may write (`AGENT_CODEX_WRITABLE_DIRS`), opened as writable roots of its sandbox and created before the session; `tests/agent-sandbox-test.sh` checks that with the real Codex CLI, run by hand |
| `scripts/lib/attribution.sh` | The attribution preference of `.agents/attribution.conf`, and the check of commits and texts for agent `Co-authored-by` trailers and generated attribution text |
| `scripts/lib/review-data.sh` | Validation and rendering of review and triage JSON, of a feature or a planning triage; the decisions of the earlier rounds of a feature, against which the predecessor of a finding (`previous`) is checked |
| `scripts/lib/review-run.sh` | Running a read-only agent with one retry, and storing a review |
| `scripts/lib/base.sh` | The base branch of a feature: the base `start-feature.sh` recorded for the branch, else the default of the project (`base:` in `.agents/template.conf`), else `main` |
| `scripts/lib/github.sh` | Questions about the repository on GitHub, such as whether a branch requires a status check |
| `scripts/lib/issue-comments.sh` | The comments of a feature Issue that are passed on to the implementer, the reviewer, and the triage agent: those of the owner, members, and collaborators, without the workflow's own reports, bounded in size; and the block `## Owner decisions` of the Issue body, which every role gets before the comments |
| `scripts/lib/fingerprint.sh` | Content fingerprints of a working tree, a commit, or a set of files, with the one fixed list of what is left out: the metadata the workflow writes about the content and the approval requests; a feature review's fingerprint also covers the completion record and the handoff note of its Issue |
| `scripts/lib/verification.sh` | The record of the last passed verification of a working tree, the durations of its checks, and the results of its budget checks, with their report for the summary of `verify.sh` |
| `scripts/lib/records.sh` | The run records: duration and token usage per run, step, and agent call, and the copy per feature or planning |
| `scripts/lib/experience.sh` | The experience record of a feature run: what a script derives from the run |
| `scripts/lib/report.jq` | The report of `report-runs.sh`: totals, comparisons, and the summary for GitHub, from numeric fields only |
| `scripts/lib/completion.sh` | The completion gate: validation of the implementer's completion record against its schema and the rules across its fields, the checks of findings it holds, and the decision the scripts act on |
| `scripts/lib/exceptions.sh` | The owner's exceptions to blocking findings: where a record is stored, its SHA-256, its validation against its schema and its binding to the latest, current review, the lines of the commit message, and the records published on the Issue |
| `scripts/lib/guardrails.sh` | The merge approval gate: the protected and sensitive paths on the diff, by the rules of the base, the decision with the reviewer's classification, the approval requests (writing, validation against their schema, display), and the finish commit of a branch that merged its base afterwards |
| `scripts/lib/risk.sh` | The risk level of a feature: the path classes of `.agents/policies/risk.conf` on the diff, the fixed escalations, and what the agents recorded, of which the highest counts; and what a level requires of the review rounds, by the same policy; the presets of the workflow profiles `light` and `standard` |
| `scripts/lib/skills.sh` | The project skills: their metadata, the digest of their files, the selection in a plan, and the paragraph of the prompt that `start-feature.sh`, `review-feature.sh`, and `apply-triage.sh` give every role of the feature |
| `scripts/lib/scope.sh` | File-scope enforcement for write sessions: a snapshot of the worktree before and after, which leaves out the directories Git ignores as a whole |
| `scripts/lib/planning.sh` | The lists of planning documents (the scope, its product and feature parts, the baseline, the planner's documents), which every other script sources, the planning approval check, the result rules of the Draft requirements review, and the amendments of the requirements (decision `AMEND`) |
| `scripts/lib/template-repository.sh` | Whether the repository is the template: the one predicate with which `verify.sh` skips the framework-only self-tests outside the template and the job `scope` of `ci.yml` tells the template from a project; a doubt is never a project |
| `scripts/lib/supervisor.sh` | The limits of the supervisor: the GitHub calls it may make (reading and commenting only), the source rule for its proposed criteria and conflicts, the rules of each task's result, and the text of the model made safe to post |
| `scripts/lib/inherited.sh` | The approval requests and plans of the template's own Issues that a project inherited with "Use this template", and whether the repository is a project |

## Agent contracts and schemas

| Path | Used by |
|---|---|
| `.agents/prompts/project-grill.md` | Project Grill in `start-planning.sh` |
| `.agents/prompts/project-planner.md` | The project planner in `start-planning.sh` |
| `.agents/prompts/requirements-reviewer.md` | The review of the Draft requirements in `start-planning.sh`, before the owner approves them |
| `.agents/prompts/planning-reviewer.md` | `review-planning.sh` |
| `.agents/prompts/planning-reviser.md` | `revise-planning.sh` (the revision; its triage follows `triage-reviewer.md`) |
| `.agents/prompts/implementer.md` | `start-feature.sh` |
| `.agents/prompts/reviewer.md` | `review-feature.sh` |
| `.agents/prompts/triage-reviewer.md` | `triage-review.sh`, for a feature or a planning review |
| `.agents/prompts/triage-implementer.md` | `apply-triage.sh` |
| `.agents/prompts/analyst.md` | `analyze-runs.sh` |
| `.agents/prompts/assessor.md` | `assess-repository.sh` |
| `.agents/prompts/supervisor.md` | `supervise.sh` |
| `.agents/schemas/requirements-review.schema.json` | Results of the Draft requirements review: findings with a proposed wording |
| `.agents/schemas/review.schema.json` | Results of planning reviews |
| `.agents/schemas/feature-review.schema.json` | Results of feature reviews: the same, with the reviewer's classification of the impact on the architecture |
| `.agents/schemas/triage.schema.json` | Triage decisions, of a feature or a planning review |
| `.agents/schemas/analysis.schema.json` | The result of an analysis of runs |
| `.agents/schemas/assessment.schema.json` | The assessor's report and proposal for an assessment of a repository |
| `.agents/schemas/supervisor-status.schema.json`, `supervisor-criteria.schema.json`, `supervisor-conflicts.schema.json`, `supervisor-screenshots.schema.json` | The result of each task of the supervisor; proposed criteria and conflicts cite their sources |
| `.agents/schemas/approval-request.schema.json` | An approval request: references and an explanation only; `check-guardrails.sh` refuses a request with any other field |
| `.agents/schemas/completion.schema.json` | The implementer's completion record: the status, the criteria with their evidence, the remaining work, and the checks of findings to fix; the only source of remaining work for the completion gate |
| `.agents/schemas/exception.schema.json` | The owner's exception to one blocking review finding, bound to the review by its SHA-256 and reviewed tree |

## Working directories

| Path | Contents | Committed |
|---|---|---|
| `.agents/reviews/` | Review results (JSON and generated reports) | No |
| `.agents/triage/` | Approved triage results (JSON and generated reports) | No |
| `.agents/exceptions/` | The owner's exceptions to review findings, one per finding: to a critical or major finding of a feature (`record-exception.sh`, or `triage-review.sh --decisions` when it accepts or defers one), listed with their SHA-256 in the commit message and published on the Issue; and, with `kind: planning`, to an escalated minor finding of a planning (`finish-planning.sh --resolve`). Valid only for the latest, current review | No |
| `.agents/verification/` | The record of the last passed verification, the durations of its checks, and the results of its budget checks, written by `verify.sh` | No |
| `.agents/manual-steps/` | Per Issue, the steps a feature needs from you, written by the implementer; copied into the commit message and the pull request | No |
| `.agents/summaries/` | Per Issue, the implementer's summary of the changes; becomes the list of changes in the commit message | No |
| `.agents/completion/` | Per Issue, the implementer's completion record: `complete`, `partial`, or `blocked`, with evidence per acceptance criterion. The gate before the commit and before a pull request that closes the Issue | No |
| `.agents/run/` | The final messages, and for Codex the session logs, of agents that ran with `--unattended`; the mark of `run-feature.sh` that the implementation was completed, its log of interruptions (`<issue>-log`), and the output of a failed verification; in the main checkout also the run records, one file per run (`records/`): how long every step took and how many tokens its agents used. Never part of a content fingerprint | No |
| `.agents/plans/` | Optional feature plans; part of the content fingerprint, since a plan can change what a feature has to do | Yes |
| `.agents/approval-requests/` | Per Issue, what the owner is asked to approve and why, written by `finish-feature.sh` when only the owner may merge: references and an explanation, never part of the content fingerprint, never an instruction, grants nothing | Yes |
| `.agents/verification-baseline` | In an adopted project, how each check of `scripts/verify.conf` ended in its first run, before any change (`verify.sh --baseline`); a change needs the owner's approval | Yes |
| `.agents/assessments/` | The assessments of `assess-repository.sh`: per repository and run its facts, report, and proposal | No |
| `.agents/handoffs/` | Per Issue, the implementer's continuation note for a session that resumes the work (`start-feature.sh <issue> --resume`) | No |
| `.agents/lessons/` | Recurring agent failures and the rules learned from them | Yes |
| `tests/` | Integration tests of the workflow scripts, run by `verify.sh` when a workflow file changed, and always in CI | Yes |

A Codex session with write access (the `write` and the `unattended` profile)
may write only `.agents/completion/`, `.agents/handoffs/`,
`.agents/summaries/`, and `.agents/manual-steps/` of these: Codex 0.164 and later mount `.agents/` read-only in the sandbox, and
`scripts/lib/agent.sh` opens exactly the directories that the implementer and
the triage-implementer have to write, all ignored by Git. The policies, the
prompts, the schemas, the plans, the reviews, the triage, `.agents/run/`,
`.agents/verification/`, `.git/`, and `.codex/` stay read-only for the
agent. See "Codex and `.agents/`" in `docs/development.md`.
| `website/` | The documentation site of the template, published on GitHub Pages: an Astro project with static output. `site.config.ts` holds the name, the repository and the address, with the site URL and base path from `SITE_URL` and `BASE_PATH`; `src/` holds the pages, the layout and components, the style sheet with the design tokens, and the Markdown content of the documentation, which `src/pages/docs/index.astro` puts on one page, `/docs/`, in the sections of `src/lib/docs.ts`, with `src/lib/redirects.ts` as the table of the old addresses and their redirect pages; `public/` the self-hosted fonts and their licence; `design/` the approved design, a reference that is not built; `integrations/search.mjs` builds the static search index from rendered page content (one entry per topic of `/docs/`); `content-migration.md` maps the migrated content and corrections; `.nvmrc` the Node version; `.codeyard-site` the marker by which the `website:` check of `scripts/verify.conf` and the website steps of `ci.yml` recognise the template's site, so that a project's own `website/` is skipped; `check.sh`, which runs the unit tests of the site's scripts (`src/**/*.test.ts`), checks that the style sheet sets every colour, font and spacing value by a design token, builds the site under the project path and under the root and checks the output: its links (repository links must name `main`), the repository files and scripts it names (including qualified script paths), and its metadata. With `--build`, it also runs `search-test.mjs` to test search and navigation, walk the table of old addresses, check that no heading or code block of the docs was lost, and compare documented configuration examples with the shipped `agents.conf` and `risk.conf`; `check-test.sh`, the test of `check.sh`. The build check first starts Playwright Chromium with `browser-ready.mjs`, installs it only when it is missing, and reports missing system libraries with the command that installs them (`check.sh --browser` runs only this step); it then runs `browser-check.mjs`: under the project path axe accessibility and keyboard checks in both themes, responsive screenshots over parallel browser contexts, and per-page JavaScript and page-weight reports in `reports/`; under the root only the checks that depend on the base path (every page's requests and links, the routing of `/docs/`, the redirect pages and search); `validation.md` explains the checks and visual review. A feature that changes behavior the site describes updates it in the same pull request, as the Definition of Done in `AGENTS.md` asks; a project without the site skips this. The template's own; not synced to a project | Delete in a project |
| `.github/workflows/pages.yml` | Builds `website/` with Node and `npm ci`, checks it, and publishes the output and nothing else, only in a repository that sets the variable `PUBLISH_DOCUMENTATION` to `true`. The template's own; not synced to a project | Delete in a project |
