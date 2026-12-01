# Plan: Issue #357, opencode as a third agent, for read-only roles (opencode 1 of 4)

Written by the implementer from the Issue and the owner's step-0 comment of
2026-12-01; it records the spike and the choices this pull request rests on.

## Step 0: the spike's findings

The owner ran two spikes on macOS 15.7.7 (x86_64) with **opencode v2.4.3** and
the model `ollama/qwen3:8b`, and posted the commands with their output on the
Issue (comments of 2026-12-01 09:59 and 10:13); the owner's summary of
11:03 settles them as the facts of step 0. Every command ran in a scratch
project (`cd <tmp>/project`).

| What | Command that showed it | Finding |
| --- | --- | --- |
| Flags | `opencode run --help` | `opencode run [flags] [<message...>]` with `--model provider/model`, `--agent <name>`, `--format default\|json`, `--auto`, `--archived`, `--standalone`. |
| Working directory | `opencode run --model … --dir <project> …` | `Unrecognized flag: --dir`, exit 1: there is no directory option; the session works in the current directory. |
| Plain answer | `opencode run --model ollama/qwen3:8b "Reply with exactly the word OK …"` | stdout `OK`, exit 0. |
| Prompt on stdin | `opencode run --model ollama/qwen3:8b` with the prompt on stdin | stdout `OK`, exit 0. |
| Output format | `opencode run --model ollama/qwen3:8b --format json …` | One JSON event per line: `step_start`; `tool_use` (`part.tool`, `part.state.status`, `.input`, `.output`); `text` (`part.text`, the answer); `step_finish` (`part.reason` `tool-calls` or `stop`, `part.tokens` `{input, output, reasoning, cache{read, write}}`, `part.cost`). |
| Errors | `opencode run --model nosuchprovider/nosuchmodel "Reply with OK."` | Exit 1, stderr `Error: Model unavailable: nosuchprovider/nosuchmodel` (with terminal colours). |
| Permission ask | `opencode run --model … "Run the shell command: touch asked.txt …"` without a deny | stderr `permission requested: shell (…); auto-rejecting` and `This non-interactive run cannot ask the user for permission, so the request was rejected.`; **exit 0**. |
| Configuration | `.opencode/opencode.json`, and `env OPENCODE_CONFIG=<file outside the project> opencode run …` | Both honoured. Format V2: `permissions`, an ordered array of `{action, resource, effect}`, the last match wins. |
| Deny | `--auto --format json`, "use your file editing / shell tool …", with and without `edit` / `shell` denied | Without the deny the files were created (`write`, `shell` completed); with it the model made no `write` / `shell` call. `--auto` does not override a deny. |
| Fallback tools | the same with `edit`, `shell`, `webfetch`, `websearch` denied | The model turned to `execute` (a JavaScript runtime without `fs` that exposes opencode's tools) and `subagent` (a background session with its own permissions). Neither created a file in the spike. |
| State | `git status --short --ignored` after the runs | Empty: opencode leaves nothing in the project; its state is under `~/.local/share/opencode`. |
| Version | `opencode --version` | v2.4.3: the minimum Codeyard accepts. |

### Not settled (the owner confirms before the merge)

- Whether the deny-all allowlist below also blocks `execute` and `subagent` on
  the real CLI. The fake-based tests cover the configuration Codeyard writes.
  `tests/agent-sandbox-test.sh` now has an opencode part that runs one real
  read-only session, asks it to write a file with any tool, and fails when
  the scratch repository changed or a tool other than read, glob, or grep
  completed: run it on the Mac with
  `AGENT_SANDBOX_TEST_OPENCODE_MODEL=ollama/qwen3:8b ./tests/agent-sandbox-test.sh`.
- The JSON shape of an `error` event: only stderr was seen. The session
  counts any event of the type `error` as a failure and shows its message
  from the likely fields, or the whole event.
- The output of `opencode --version`: the spike recorded `opencode v2.4.3`;
  Codeyard reads the first `<major>.<minor>.<patch>` in it.
- Whether a project's own `.opencode/` or `opencode.json` takes precedence
  over `OPENCODE_CONFIG`, and whether the user's global configuration merges
  in. Codeyard therefore refuses a read-only opencode session in a work
  directory that has its own opencode configuration (a change under review
  could allow there what the session's file denies); the user's global
  configuration is not isolated, because it may hold the backend's provider
  settings (Ollama). The worktree check after the session stays the
  enforcement of last resort.

## Design

- `agent_check_pair` accepts `opencode`; its model must be
  `<provider>/<model>`.
- `agent_validate` and `doctor.sh`: the `opencode` command, its version, and
  the minimum `AGENT_OPENCODE_MIN_VERSION=2.4.3`. `doctor.sh` checks opencode
  only for a project that configures it.
- `agent_run_session`: opencode with the profile `write` or `unattended`
  stops with "agent 'opencode' cannot enforce permission profile …" before
  anything is announced or started (Issue 3 adds write).
- `agent_opencode_read_only`: writes `AGENT_OPENCODE_READ_ONLY_CONFIG` (deny
  `*`, then allow `read`, `glob`, `grep`, as the owner's comment gives it) to
  a temporary file outside the worktree, passes it with `OPENCODE_CONFIG`,
  and runs `opencode run --model <model> --format json` in the worktree with
  the prompt, the context, and, with a schema, the instruction to answer with
  one JSON object that validates against it, all on stdin (the form the spike
  confirmed). The answer is the `part.text` of the last `text` event, without
  a code fence around it; the caller's validation and retry are unchanged.
  Failed, whatever the exit status: another exit status, an auto-rejected
  permission, an `error` event, a `tool_use` with the status `error`, or no
  `text` event.
- No opencode agent is defined and `--agent` is not passed: the spike
  confirmed the top-level `permissions` only, which apply to every agent of
  the session, its subagents included.
- `records_usage`: `source: "opencode-events"`, the tokens of the
  `step_finish` events added up; none recorded without them.
- `.agents/agents.conf`: a comment with an opencode example; the shipped
  roles are unchanged.

## Out of scope

Reviewer independence across models (#358), the write profile (Issue 3),
documentation and website (Issue 4).
