---
title: "Agent roles and models"
description: "Which tool and model does each job of the workflow: the roles, the default configuration, and how to change it per role, per run and per risk level."
order: 4
---

## The roles in plain words

A role is a job in the workflow, not a person or an account. Four jobs do most of the work:

- **The planner** asks you about a new project and writes its requirements, its design and its list of features. In the configuration these are `project-grill` and `project-planner`; a second agent, the `planning-reviewer`, reviews the plan before you approve it.
- **The builder** implements one feature at a time and writes its tests. In the configuration it is the `implementer`.
- **The reviewer** reads the finished change and reports problems. It cannot edit files, and it must use a model of another family than the builder.
- **The fixer** repairs the review findings that were chosen to be fixed now, and nothing else. In the configuration it is the `triage-implementer`; the `triage` role proposes which findings it gets.

You choose which tool and which model does each job. The template's own choice is the <a href="#shipped-configuration">default configuration</a> below; nothing requires it.

<a id="terms"></a>

## Role, tool, provider and model

Four words, each for one thing:

| Word | What it is | Example |
| --- | --- | --- |
| **Role** | A job in the workflow | `implementer`, `reviewer` |
| **Tool** | The coding agent's command-line tool that does the job; the configuration calls it the agent | Claude Code (`claude`), Codex (`codex`), or opencode (`opencode`) |
| **Provider** | The company whose models the tool uses | Anthropic for Claude Code, OpenAI for Codex; for opencode the backend its model names, such as Ollama in `ollama/qwen3-coder:30b` |
| **Model** | The model the tool runs, by the name the tool knows it by | `opus`, `gpt-6-luna` |

One line of [`.agents/agents.conf`](https://github.com/taspinar/agent-codeyard/blob/main/.agents/agents.conf) names all of them for one role: the role, then the tool, then the model. The provider follows from the tool, and an independent review means a model of another family than the one that implemented:

```
implementer: claude opus
reviewer: codex gpt-6-luna
```

The supported tools are Claude Code, Codex, and opencode. opencode takes only the read-only roles for now (`reviewer`, `planning-reviewer`, `triage`, `analyst`, `assessor`, `supervisor`): its interactive interface, which a writing role would need, does not run the model that `.agents/agents.conf` names, so your project could go to a provider the configuration does not name. A writing role given to opencode is therefore refused before any session: `run-feature.sh`, `start-feature.sh`, and `apply-triage.sh` stop before they create a worktree or start a session, and name the role and the line of `.agents/agents.conf`; `./scripts/doctor.sh` reports such a line as an error (<a href="#configuration/profiles">what an agent is allowed to do</a>). Which models you can use depends on your account with that provider; the workflow passes the model name on as you wrote it and never replaces it with another one, and an unknown tool is an error. `./scripts/doctor.sh` checks that each configured tool is installed.

<a id="roles"></a>

## Agent roles and models

| Role | What it does |
| --- | --- |
| `project-grill` | Asks you questions about a new project and writes the requirements |
| `project-planner` | Writes the architecture, the roadmap, and the decision records |
| `planning-reviewer` | Reviews the plan, read-only |
| `implementer` | Implements a feature and writes its tests |
| `reviewer` | Reviews a feature, read-only |
| `triage` | Proposes what to do with each review finding |
| `triage-implementer` | Fixes the findings that were selected |
| `analyst` | Compares the runs of several features and proposes improvements, read-only (<a href="#technical-reference/learning">learning from your runs</a>) |
| `assessor` | Writes the report and the proposal of an assessment of an existing repository, read-only (`assess-repository.sh`) |
| `supervisor` | Optional: judgement tasks across features for the queue, read-only, comments only (<a href="#agent-roles/supervisor">the supervisor</a>) |

The reviewer must use a model of a different **model family** than the implementer, at every risk level: that is what makes the review independent. The family is the vendor that trained the model, whatever tool runs it: `claude` is Anthropic, `codex` is OpenAI, and an opencode model such as `ollama/qwen3-coder:30b` is Qwen. So an opencode reviewer with an Anthropic model is no second opinion on Claude Code. `review-feature.sh` refuses to start a reviewer of a family the implementer of the feature ran with, `review-planning.sh` a planning reviewer of a family that `project-grill` or `project-planner` ran with, `start-planning.sh` a Draft reviewer of the family of `project-grill` (its `--agent` and `--model` choose the writing roles only, never the Draft reviewer), and `doctor.sh` warns when a reviewing role and the role it reviews resolve to the same family. Two models the workflow does not know count as one family; a line can name the family of its model with a third field, `reviewer: opencode ollama/house-coder:14b family=acme`. The full table is in the development guide, "Model family".

<a id="three-agents"></a>

## Three agents, three permission profiles

Each step starts its tool with one of three <a href="#configuration/profiles">permission profiles</a>. Not every tool runs every profile:

| Profile | Claude Code | Codex | opencode |
| --- | --- | --- | --- |
| **read-only**: reviews, triage, planning review, analysis | Yes | Yes | Yes |
| **write**: implementing and fixing in your terminal | Yes | Yes | No: its interactive interface does not run the model that `.agents/agents.conf` names ([Issue 562](https://github.com/taspinar/agent-codeyard/issues/562) is write support) |
| **unattended**: the writing steps of `run-feature.sh` | Yes | Yes | No: the reason of write, and it has no sandbox for a session nobody watches |

So opencode is a third tool for the read-only roles: `reviewer`, `planning-reviewer`, `triage`, `analyst`, `assessor`, and `supervisor`. The `implementer` and the `triage-implementer` stay with Claude Code or Codex, and every unattended run needs one of them.

<a id="choosing"></a>

## Choosing a model for a role

- **The builder and the fixer** do the hardest work: give them the strongest model you can use, and a stronger one for a high-risk feature (<a href="#risk-levels">models per risk level</a>).
- **The reviewer** needs a model of another family than the builder's, and one strong enough to find what the builder missed: a weak reviewer reports little, which looks like a clean review.
- **The triage, the analyst, the assessor, and the supervisor** only read and propose; you, or `run-feature.sh` for the triage, decide. They are the place to try a new tool or model first.

Read what a new model produces for a few features before you give it a more demanding role. Codeyard makes no claim about how good a particular model is at a role; `report-runs.sh` shows the calls, the time, and the review rounds per model in your own project.

## Local models

opencode can use a model that runs on your own machine through [Ollama](https://ollama.com), for the read-only roles:

```text
triage: opencode ollama/qwen3-coder:30b
```

**Configured is not guaranteed.** The line names the backend Codeyard asks opencode to use. Codeyard does not guarantee that nothing leaves your machine: opencode's own configuration and defaults decide where the `ollama` backend points (by default a local Ollama, unless your opencode configuration names another host) and what else opencode does. Codeyard restricts the session's tools; it does not check where its requests go. When the code must stay on the machine, check your opencode and Ollama configuration yourself.

**Ollama settings.** Set the context length to at least 64k tokens: Ollama's default is 4k to 32k depending on your GPU, and its documentation says coding tools "should be set to at least 64000 tokens" ([Ollama, Context length](https://docs.ollama.com/context-length)) and that "OpenCode requires a context length of 64k or higher" ([Ollama, OpenCode](https://docs.ollama.com/integrations/opencode)). Use the setting in the Ollama app or `OLLAMA_CONTEXT_LENGTH=64000 ollama serve`; a longer context needs more memory.

**Hardware.** Start with a model of 20 to 30 billion parameters: `qwen3-coder:30b` is a 19 GB download ([Ollama library](https://ollama.com/library/qwen3-coder)), and Ollama says `gpt-oss:20b` runs "on systems with as little as 16GB memory" ([Ollama library](https://ollama.com/library/gpt-oss)). With a 64k context next to it, plan for a Mac with 32 GB of unified memory or a GPU with 24 GB. A server without a GPU is too slow for a review of a feature; that is our guidance, not a measurement.

**Which roles first.** Start with the triage, whose proposals are approved before anything happens, and the analyst. Then the reviewer of low-risk features, with a line such as `reviewer@low: opencode ollama/qwen3-coder:30b`, while a cloud model reviews the higher levels. A local model takes no writing role, and runs nothing unattended: those need Claude Code or Codex. A local model also has no per-use cost, only your hardware and its power.

<a id="default-configuration"></a>

## Shipped configuration

This is the default configuration of the template, and the one the other pages of this site refer to. Set the tools, models and levels your project wants.

| Role | Low and medium risk | High risk |
| --- | --- | --- |
| `implementer`, `triage-implementer` | Claude Code, `opus` | Claude Code, `fable` |
| `reviewer` | Codex, `gpt-6-luna` | The same |
| `triage` | Claude Code, `sonnet` | The same |
| `project-grill`, `project-planner` | Claude Code, `fable` | |
| `planning-reviewer` | Codex, `gpt-6-astra` | |
| `analyst`, `assessor` | Claude Code, `fable` | |
| `supervisor` | Codex, `gpt-6-luna` | |

The active lines of [.agents/agents.conf](https://github.com/taspinar/agent-codeyard/blob/main/.agents/agents.conf):

```text
project-grill: claude fable
project-planner: claude fable
planning-reviewer: codex gpt-6-astra
implementer: claude opus
implementer@high: claude fable
reviewer: codex gpt-6-luna
triage: claude sonnet
triage-implementer: claude opus
triage-implementer@high: claude fable
analyst: claude fable
assessor: claude fable
supervisor: codex gpt-6-luna
```

Why a stronger model at high risk: the template chose it for the features that change the workflow and its gate, after a few of its own runs. That is the experience of one repository, not a measured result for every project. Codex stays supported as implementer for a project that configures it.

<a id="supervisor"></a>

## The supervisor

The supervisor is an optional role for the queue of features: a language model that `queue.sh run` asks for four judgements the rules cannot make. It writes the overview of `status.sh` in plain words, which `status.sh` shows below its rows while they are still the ones it described. It reads a comment of yours on a feature with an open pull request that is neither a command nor an answer, and when the comment asks for a change, it proposes acceptance criteria on the Issue. Before a run starts, it looks for acceptance criteria that contradict each other, one of your decisions, or the current code. And it describes what changed on the screenshots of the site between the base and a pull request.

Its limits are kept by the scripts, not by the model:

- **It proposes, you decide.** It may only read and comment. It never merges, never records a decision of yours, never starts or resumes a run, and never lowers a check or a limit; `supervise.sh` refuses any other call to GitHub before it is made. Its comments are marked as the supervisor's proposal or note, so no agent takes them as your words and the queue does not act on them. A proposed criterion becomes one only when you add it to the Issue or comment `codeyard: fix`.
- **Every proposal names its source.** A proposed criterion or conflict cites the Issue, your comment, a recorded decision, the plan, or lines of a file, with a quote. The script checks each quote where the source says it is, and rejects an item without one before anything is posted.
- **Checked results.** Each task has a schema for its result, checked as a review is. The session is read-only, and one that changed a file is discarded.
- **It does not hold up the queue.** Each task runs under a time limit (600 seconds unless `--supervisor-timeout` or `QUEUE_SUPERVISOR_TIMEOUT` says otherwise); a task that times out is a failed task, which the pass names in one line before it carries on. What it says before a run starts never decides the start: right after it, the queue reads again whether it is stopped, the worktree is free, the disk has room, and fewer runs than `--max-parallel` are running.
- **Independent where it judges.** It does not judge its own proposals, and it describes the implementer's work only with another tool than the implementer's, which is why the shipped line gives it to Codex.

Without the line `supervisor:` in `.agents/agents.conf` the queue calls no language model, and `--no-supervisor` leaves it out for one pass. `doctor.sh` checks the role, its files, and that its tool differs from the implementer's.

## Further configuration

<a id="overrides"></a>

### One run with another tool or model

`--agent` and `--model` on a workflow script override the tool and the model of its role for that run, such as `--agent codex --model gpt-6-luna`.

<a id="risk-levels"></a>

### Models per risk level

A role of a feature (`implementer`, `reviewer`, `triage`, `triage-implementer`) can also have a line per <a href="#risk-policy/risk">risk level</a> of the feature, such as `implementer@high: claude fable` next to `implementer: claude opus`. A script that starts the role takes `--agent` and `--model` first, then the line of the level the feature has at that moment, then the plain line; a later session of a feature never runs at a weaker level than an earlier one did. Without a level line the plain line applies. `doctor.sh` validates the lines, and `report-runs.sh` shows the calls per level and model.

<a id="skills"></a>

### Project skills

A skill is guidance for an agent, such as a design method or a writing rule. The template bundles none, and a project without skills has nothing to install or set up. A project that wants one keeps it in its repository, in `.agents/project-skills/<name>/`, with a `skill.conf` that says where it comes from: the source, the exact commit, the licence, whether it is the upstream text or an adapted one and what changed, and a checksum of its files.

The plan of a feature selects the skills the work needs, each pinned by that checksum. The builder, the reviewer, and the fixer are then given the same files by path, whatever their tool would discover by itself, so Claude and Codex read the same guidance. A skill that does not exist, or whose files no longer match the selected checksum, stops the step with a message that says which.

A skill is the lowest source of guidance: the Issue, the decision records, `AGENTS.md`, and the plan come first. It cannot waive your approval, widen an agent's permissions, or count as evidence that a feature is done; a test or a check does that. Nothing in a skill is installed, downloaded, or run. A new version of a skill is an ordinary reviewed change, and a change to an existing skill makes the feature high risk, as a change to an agent's instructions does. `./scripts/check-skills.sh` checks the metadata in the verification. The [development guide](https://github.com/taspinar/agent-codeyard/blob/main/docs/development.md) has the format and a worked example.
