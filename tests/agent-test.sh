#!/usr/bin/env bash

set -euo pipefail

# Run as on CI: without the user's global or system Git configuration, so a
# test cannot depend on a local Git identity or setting.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

source_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$source_root/tests/lib-fakes.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/agent-test.XXXXXX")"

cleanup() {
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() {
  echo "agent test failed: $*" >&2
  exit 1
}

source "$source_root/scripts/lib/agent.sh"

mkdir -p "$tmp/bin" "$tmp/work"
for provider in codex claude; do
  cat >"$tmp/bin/$provider" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
{
  echo "AGENT=$(basename "$0")"
  echo "PWD=$PWD"
  echo "ARGS=$*"
  # The environment of the trust contract (lib/verification.sh).
  echo "ENV=VERIFY_TRUSTED_TREES:${VERIFY_TRUSTED_TREES-unset} VERIFY_ORIGIN:${VERIFY_ORIGIN-unset} CODEYARD_AGENT_SESSION:${CODEYARD_AGENT_SESSION-unset}"
} >>"$MOCK_AGENT_LOG"
if [[ "$(basename "$0")" == "claude" ]]; then
  # With --output-format json the real CLI answers in a result envelope.
  if [[ "$*" == *"--output-format json"* ]]; then
    echo '{"is_error": false, "result": "claude report"}'
  else
    echo "claude report"
  fi
else
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--output-last-message" ]]; then
      echo "codex report" >"$2"
    fi
    shift
  done
fi
# What the session does to the work directory, for the artifact manifest.
[[ -z "${MOCK_AGENT_ACTION:-}" ]] || eval "$MOCK_AGENT_ACTION"
exit "${MOCK_AGENT_EXIT:-0}"
FAKE
  chmod +x "$tmp/bin/$provider"
done
export PATH="$tmp/bin:$PATH"
export MOCK_AGENT_LOG="$tmp/agent.log"

write_config() {
  printf '%s\n' "$@" >"$tmp/agents.conf"
}
export AGENT_CONFIG_FILE="$tmp/agents.conf"

# Prints "<provider> <model>" for a role, or fails like the calling script would.
resolve() {
  (
    agent_resolve "$tmp" "$@"
    printf '%s %s\n' "$AGENT_PROVIDER" "$AGENT_MODEL"
  ) 2>"$tmp/err.log"
}

expect_resolved() {
  local expected="$1"
  local actual
  shift

  actual="$(resolve "$@")" || {
    cat "$tmp/err.log" >&2
    fail "resolution failed for: $*"
  }
  [[ "$actual" == "$expected" ]] || fail "expected '$expected' for '$*', got '$actual'"
}

expect_rejected() {
  local description="$1"
  shift

  if resolve "$@" >/dev/null; then
    fail "expected rejection: $description"
  fi
}

write_config "# roles" "" "implementer: codex model-a" "reviewer: claude model-b"

# Provider and model come from the configuration per role.
expect_resolved "codex model-a" implementer
expect_resolved "claude model-b" reviewer

# Command-line values override the configuration.
expect_resolved "claude model-c" implementer claude model-c
expect_resolved "codex model-d" implementer "" model-d
expect_resolved "codex model-a" implementer codex ""

# No silent fallback: another provider without a model, and an unconfigured role.
expect_rejected "provider override without a model" implementer claude ""
expect_rejected "role without configuration" triage
expect_resolved "claude model-e" triage claude model-e

# Invalid selections fail.
expect_rejected "unknown role" tester
expect_rejected "unsupported provider" implementer copilot model-x
expect_rejected "unsafe model syntax" implementer codex "bad model"
expect_rejected "option-like model" implementer codex --fallback
expect_rejected "known incompatible combination" implementer codex fable

# A provider whose CLI is not installed fails.
rm "$tmp/bin/claude"
if (PATH="$tmp/bin:$ISOLATED_PATH" agent_resolve "$tmp" reviewer) 2>"$tmp/err.log"; then
  fail "missing agent CLI was accepted"
fi
grep -Fq "claude" "$tmp/err.log" || fail "missing agent CLI was not named"
cp "$tmp/bin/codex" "$tmp/bin/claude"

# Invalid configuration fails, also for roles other than the requested one.
write_config "implementer: codex model-a" "reviewer claude model-b"
expect_rejected "malformed configuration line" implementer
write_config "implementer: codex model-a" "tester: claude model-b"
expect_rejected "unknown configured role" implementer
write_config "implementer: codex model-a" "implementer: claude model-b"
expect_rejected "duplicate configured role" implementer
# The provider and the model of every line are checked while the file is
# read, not only those of the role that is resolved; the line is named.
write_config "implementer: codex model-a" "reviewer: copilot model-b"
expect_rejected "unsupported provider of another role" implementer
grep -Fq "unsupported agent 'copilot' for role 'reviewer' on line 2" "$tmp/err.log" || fail "the unsupported provider of another role was not named with its line: $(cat "$tmp/err.log")"
write_config "implementer: codex model-a" "reviewer: claude --fallback"
expect_rejected "invalid model of another role" implementer
grep -Fq "for role 'reviewer' on line 2" "$tmp/err.log" || fail "the invalid model of another role was not named with its line: $(cat "$tmp/err.log")"
write_config "implementer: codex model-a" "reviewer: codex fable"
expect_rejected "known incompatible combination of another role" implementer

# Without a configuration file, explicit command-line values are sufficient.
rm "$tmp/agents.conf"
expect_resolved "codex model-f" implementer codex model-f
expect_rejected "no configuration and no override" implementer

# Workflow arguments are separated from the agent options.
agent_parse_args 12 --agent claude slug --model model-g main
[[ "$AGENT_CLI_PROVIDER" == "claude" && "$AGENT_CLI_MODEL" == "model-g" ]] ||
  fail "agent options were not parsed"
[[ "${AGENT_POSITIONAL[*]}" == "12 slug main" ]] || fail "positional arguments were not preserved"
if (agent_parse_args 12 --model) 2>/dev/null; then
  fail "option without a value was accepted"
fi

# Both providers receive the model and run in the requested directory.
workdir="$(cd "$tmp/work" && pwd -P)"
for provider in codex claude; do
  : >"$MOCK_AGENT_LOG"
  agent_run write "$provider" "model-$provider" "$workdir" "the prompt" >/dev/null
  grep -Fq -- "--model model-$provider" "$MOCK_AGENT_LOG" ||
    fail "$provider did not receive the model in an interactive run"
  grep -Fqx "PWD=$workdir" "$MOCK_AGENT_LOG" || fail "$provider did not run in the work directory"

  : >"$MOCK_AGENT_LOG"
  agent_run read-only "$provider" "model-$provider" "$workdir" "the prompt" "$tmp/report.txt"
  grep -Fq -- "--model model-$provider" "$MOCK_AGENT_LOG" ||
    fail "$provider did not receive the model in a report run"
  grep -Fqx "$provider report" "$tmp/report.txt" || fail "$provider report was not stored"
done

# A Codex write session has network access, like a Claude write session, and
# asks the user for what its sandbox blocks instead of failing or running
# unsandboxed. A read-only session gets neither.
: >"$MOCK_AGENT_LOG"
agent_run write codex model-a "$workdir" "the prompt" >/dev/null
grep -Fq -- "sandbox_workspace_write.network_access=true" "$MOCK_AGENT_LOG" ||
  fail "codex write session has no network access"
grep -Fq -- "--sandbox workspace-write --ask-for-approval on-request" "$MOCK_AGENT_LOG" ||
  fail "codex write session does not ask the user for what its sandbox blocks"
if grep -Eq -- "danger-full-access|bypass-approvals" "$MOCK_AGENT_LOG"; then
  fail "codex write session runs without a sandbox"
fi
: >"$MOCK_AGENT_LOG"
agent_run read-only codex model-a "$workdir" "the prompt" "$tmp/report.txt"
if grep -Eq -- "network_access|--ask-for-approval" "$MOCK_AGENT_LOG"; then
  fail "codex read-only session was given network access or approval prompts"
fi

# A read-only run uses the read-only flags of each provider.
: >"$MOCK_AGENT_LOG"
agent_run read-only codex model-a "$workdir" "the prompt" "$tmp/report.txt"
for flag in "--ignore-user-config" "--sandbox read-only" "--disable apps" "--disable computer_use" 'web_search="disabled"'; do
  grep -Fq -- "$flag" "$MOCK_AGENT_LOG" || fail "isolated Codex read-only session lacks: $flag"
done
: >"$MOCK_AGENT_LOG"
agent_run read-only claude model-b "$workdir" "the prompt" "$tmp/report.txt"
grep -Fq -- "--strict-mcp-config --permission-mode dontAsk --tools Read,Glob,Grep" "$MOCK_AGENT_LOG" ||
  fail "claude read-only run was not restricted to read tools"

# No agent process gets the trusted passes of the script that starts it or
# its origin, and every one is marked as an agent session: a verification it
# runs cannot become evidence for the script (lib/verification.sh). The
# script keeps its list.
for provider in codex claude; do
  for profile in write unattended read-only; do
    : >"$MOCK_AGENT_LOG"
    (
      export VERIFY_TRUSTED_TREES="tree-a tree-b" VERIFY_ORIGIN=orchestrator
      agent_run "$profile" "$provider" "model-$provider" "$workdir" "the prompt" "$tmp/final.txt" >/dev/null ||
        fail "$provider $profile run failed"
      [[ "$VERIFY_TRUSTED_TREES" == "tree-a tree-b" && "$VERIFY_ORIGIN" == orchestrator && -z "${CODEYARD_AGENT_SESSION+set}" ]] ||
        fail "a $provider $profile run changed the environment of its script"
    )
    grep -Fqx "ENV=VERIFY_TRUSTED_TREES:unset VERIFY_ORIGIN:unset CODEYARD_AGENT_SESSION:1" "$MOCK_AGENT_LOG" ||
      fail "the $provider $profile agent got the trust contract of its script: $(grep '^ENV=' "$MOCK_AGENT_LOG")"
  done
done

# An unattended run has the reach of a write session without a terminal: it
# gets the model, runs in the work directory, stores the final message, and
# is never started without a sandbox or with every permission check bypassed.
for provider in codex claude; do
  : >"$MOCK_AGENT_LOG"
  rm -f "$tmp/final.txt"
  agent_run unattended "$provider" "model-$provider" "$workdir" "the prompt" "$tmp/final.txt" >/dev/null ||
    fail "$provider unattended run failed"
  grep -Fq -- "--model model-$provider" "$MOCK_AGENT_LOG" || fail "$provider did not receive the model in an unattended run"
  grep -Fqx "PWD=$workdir" "$MOCK_AGENT_LOG" || fail "$provider did not run unattended in the work directory"
  grep -Fqx "$provider report" "$tmp/final.txt" || fail "the final message of the unattended $provider run was not stored"
  if grep -Eq -- "danger-full-access|bypass|dangerously" "$MOCK_AGENT_LOG"; then
    fail "the unattended $provider run bypasses its sandbox or permission checks"
  fi
done
: >"$MOCK_AGENT_LOG"
agent_run unattended codex model-a "$workdir" "the prompt" "$tmp/final.txt" >/dev/null
grep -Fq -- "exec --ignore-user-config -c sandbox_workspace_write.network_access=true -c sandbox_workspace_write.writable_roots=" "$MOCK_AGENT_LOG" &&
  grep -Fq -- "--sandbox workspace-write --disable apps" "$MOCK_AGENT_LOG" ||
  fail "the unattended codex run is not a non-interactive run in the workspace sandbox"
if grep -Fq -- "--ask-for-approval" "$MOCK_AGENT_LOG"; then fail "the unattended codex run can ask for approval"; fi
# No tools from the user's configuration reach an unattended session.
for flag in "--ignore-user-config" "--disable apps" "--disable browser_use" "--disable computer_use"; do
  grep -Fq -- "$flag" "$MOCK_AGENT_LOG" || fail "the unattended codex run lacks: $flag"
done
: >"$MOCK_AGENT_LOG"
agent_run unattended claude model-b "$workdir" "the prompt" "$tmp/final.txt" >/dev/null
grep -Fq -- "--print --permission-mode auto --permission-prompts none --strict-mcp-config" "$MOCK_AGENT_LOG" ||
  fail "the unattended claude run does not decide permissions without the user"
status=0
MOCK_AGENT_EXIT=9 agent_run unattended claude model-b "$workdir" "the prompt" "$tmp/final.txt" >/dev/null 2>&1 || status=$?
[[ "$status" -eq 9 ]] || fail "the exit status of an unattended run was not propagated"
# A failed unattended codex run says where its reason is, and shows it.
status=0
MOCK_AGENT_EXIT=4 agent_run unattended codex model-a "$workdir" "the prompt" "$tmp/final.txt" >/dev/null 2>"$tmp/codex.err" || status=$?
[[ "$status" -eq 4 ]] || fail "the exit status of an unattended codex run was not propagated"
grep -Fq "$tmp/final.txt.log" "$tmp/codex.err" || fail "a failed unattended codex run did not name its log"
# Codex writes its errors as JSON events: a failed session says them, and a
# usage limit is named as one, for a read-only and an unattended session.
mkdir -p "$tmp/failing-bin"
cat >"$tmp/failing-bin/codex" <<'FAKE'
#!/usr/bin/env bash
echo '{"type":"thread.started","thread_id":"t"}'
jq -cn --arg m "${MOCK_CODEX_ERROR:-You have hit your usage limit. Try again at 1:56 PM.}" '{type: "error", message: $m}'
echo '{"type":"turn.failed","error":{"message":"{\"type\":\"error\",\"status\":400,\"error\":{\"message\":\"The model is not supported.\"}}"}}'
echo "Reading additional input from stdin..." >&2
exit 1
FAKE
chmod +x "$tmp/failing-bin/codex"
for profile in read-only unattended; do
  status=0
  (PATH="$tmp/failing-bin:$PATH" agent_run "$profile" codex model-a "$workdir" "the prompt" "$tmp/failed.txt") \
    >/dev/null 2>"$tmp/failed.err" || status=$?
  [[ "$status" -ne 0 ]] || fail "a failed $profile codex session returned success"
  grep -Fq "You have hit your usage limit. Try again at 1:56 PM." "$tmp/failed.err" ||
    fail "a failed $profile codex session did not say its error: $(cat "$tmp/failed.err")"
  grep -Fq "The model is not supported." "$tmp/failed.err" || fail "the inner message of an API error was not shown ($profile)"
  grep -Fq "This is a usage limit of codex, not a defect" "$tmp/failed.err" || fail "a usage limit was not named as one ($profile)"
  if grep -Fq "the prompt" "$tmp/failed.err"; then fail "the prompt reached the error output ($profile)"; fi
done
# Another error is said without calling it a usage limit.
(MOCK_CODEX_ERROR="The sandbox could not start." PATH="$tmp/failing-bin:$PATH" agent_run read-only codex model-a "$workdir" "the prompt" "$tmp/failed.txt") >/dev/null 2>"$tmp/failed.err" || true
grep -Fq "The sandbox could not start." "$tmp/failed.err" || fail "another error of a codex session was not shown"
if grep -Fq "usage limit" "$tmp/failed.err"; then fail "another error was called a usage limit"; fi

# A plain message stays as it is, without a parser error.
(PATH="$tmp/failing-bin:$PATH" agent_run read-only codex model-a "$workdir" "the prompt" "$tmp/failed.txt") >/dev/null 2>"$tmp/failed.err" || true
if grep -Eq "Invalid numeric literal|while parsing" "$tmp/failed.err"; then fail "a plain message became a parser error: $(cat "$tmp/failed.err")"; fi
# A limit that only the error output names is a usage limit too, for both
# providers.
mkdir -p "$tmp/stderr-bin"
printf '#!/usr/bin/env bash\necho "Error: 429 Too Many Requests: rate limit exceeded" >&2\nexit 1\n' >"$tmp/stderr-bin/codex"
cp "$tmp/stderr-bin/codex" "$tmp/stderr-bin/claude"
chmod +x "$tmp/stderr-bin/codex" "$tmp/stderr-bin/claude"
for provider in codex claude; do
  for profile in read-only unattended; do
    (PATH="$tmp/stderr-bin:$PATH" agent_run "$profile" "$provider" model-a "$workdir" "the prompt" "$tmp/failed.txt") >/dev/null 2>"$tmp/failed.err" || true
    grep -Fq "This is a usage limit of $provider, not a defect" "$tmp/failed.err" ||
      fail "a limit on the error output of $provider ($profile) was not named: $(cat "$tmp/failed.err")"
  done
done
# Neither the prompt nor a secret is shown, also when the provider repeats
# them in its error output.
printf '#!/usr/bin/env bash\necho "Implement the secret feature described in docs/plan.md" >&2\necho "auth failed for token sk-abcdefghijklmnopqrstuv" >&2\nexit 1\n' >"$tmp/stderr-bin/codex"
(PATH="$tmp/stderr-bin:$PATH" agent_run read-only codex model-a "$workdir" "Implement the secret feature described in docs/plan.md" "$tmp/failed.txt") >/dev/null 2>"$tmp/failed.err" || true
if grep -Fq "Implement the secret feature" "$tmp/failed.err"; then fail "the prompt reached the error output"; fi
if grep -Fq "sk-abcdefghijklmnopqrstuv" "$tmp/failed.err"; then fail "a secret reached the error output"; fi
grep -Fq "auth failed for token [redacted]" "$tmp/failed.err" || fail "the error without its secret was not shown: $(cat "$tmp/failed.err")"
# Also a prompt that the provider repeats behind a prefix, over several
# lines, and a private key with its whole body.
cat >"$tmp/stderr-bin/codex" <<'FAKE'
#!/usr/bin/env bash
printf 'Error processing prompt: Build the payment page for the shop\nUse the card numbers in fixtures/cards.json\n' >&2
printf -- '-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAsecretbody\nmoresecretbody\n-----END RSA PRIVATE KEY-----\n' >&2
echo "rate limit exceeded" >&2
exit 1
FAKE
chmod +x "$tmp/stderr-bin/codex"
(PATH="$tmp/stderr-bin:$PATH" agent_run read-only codex model-a "$workdir" "$(printf 'Build the payment page for the shop\nUse the card numbers in fixtures/cards.json')" "$tmp/failed.txt") \
  >/dev/null 2>"$tmp/failed.err" || true
for leak in "payment page" "fixtures/cards.json" "secretbody" "PRIVATE KEY"; do
  if grep -Fq "$leak" "$tmp/failed.err"; then fail "the error output shows '$leak': $(cat "$tmp/failed.err")"; fi
done
grep -Fq "Error processing prompt: [prompt]" "$tmp/failed.err" || fail "the prefix of a repeated prompt was not kept: $(cat "$tmp/failed.err")"
grep -Fq "This is a usage limit of codex" "$tmp/failed.err" || fail "the limit beside the removed lines was not named"
# A private key longer than any window, and a short prompt, are not shown.
cat >"$tmp/stderr-bin/codex" <<'FAKE'
#!/usr/bin/env bash
echo "-----BEGIN OPENSSH PRIVATE KEY-----" >&2
for i in $(seq 1 30); do echo "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAA$i" >&2; done
echo "-----END OPENSSH PRIVATE KEY-----" >&2
echo "Error processing prompt: secret task" >&2
exit 1
FAKE
(PATH="$tmp/stderr-bin:$PATH" agent_run read-only codex model-a "$workdir" "secret task" "$tmp/failed.txt") >/dev/null 2>"$tmp/failed.err" || true
for leak in "b3BlbnNzaC1rZXktdjEAAAAA" "secret task" "PRIVATE KEY"; do
  if grep -Fq "$leak" "$tmp/failed.err"; then fail "the error output shows '$leak': $(cat "$tmp/failed.err")"; fi
done
grep -Fq "Error processing prompt: [prompt]" "$tmp/failed.err" || fail "a short repeated prompt was not replaced: $(cat "$tmp/failed.err")"
# A prompt line that is part of the marker does not make the report hang, and
# a short prompt line is replaced as a word of its own, not inside others.
for prompt in prompt romp PIN; do
  printf '#!/usr/bin/env bash\necho "Error processing prompt: %s (PINNED)" >&2\nexit 1\n' "$prompt" >"$tmp/stderr-bin/codex"
  (PATH="$tmp/stderr-bin:$PATH" agent_run read-only codex model-a "$workdir" "$prompt" "$tmp/failed.txt") >/dev/null 2>"$tmp/failed.err" &
  pid=$!
  for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$pid" 2>/dev/null; then kill "$pid"; fail "the report of a failure hung for the prompt '$prompt'"; fi
  wait "$pid" || true
done
grep -Fq "Error processing prompt: [prompt] (PINNED)" "$tmp/failed.err" || fail "a short prompt line was not replaced as a word: $(cat "$tmp/failed.err")"
# A write session shows the agent in the terminal; the script repeats nothing
# of it and says only that it failed, with its status.
printf '#!/usr/bin/env bash\necho "auth failed for token sk-abcdefghijklmnopqrstuv" >&2\nexit 6\n' >"$tmp/stderr-bin/codex"
status=0
(PATH="$tmp/stderr-bin:$PATH" agent_run write codex model-a "$workdir" "the prompt") >/dev/null 2>"$tmp/write.err" || status=$?
[[ "$status" -eq 6 ]] || fail "a failed write session did not return its status"
# The token is in the output once, written by the agent itself; the line of
# the script holds neither the prompt nor the token.
[[ "$(grep -c "sk-abcdefghijklmnopqrstuv" "$tmp/write.err")" -eq 1 ]] || fail "the script repeated the output of a write session"
status_line="$(grep -F "The codex session ended with status 6" "$tmp/write.err")" || fail "a failed write session was not reported"
if grep -Eq "sk-abcdefghijklmnopqrstuv|the prompt" <<<"$status_line"; then fail "the report of a write session holds the prompt or the token"; fi
# A repeated prompt that holds a secret is replaced whole, and a limit that
# later lines push out of the lines shown is still named.
cat >"$tmp/stderr-bin/codex" <<'FAKE'
#!/usr/bin/env bash
echo "Error processing prompt: Deploy confidential customer project with sk-abcdefghijklmnopqrstuv" >&2
echo "rate limit exceeded" >&2
for i in $(seq 1 12); do echo "cleanup step $i" >&2; done
exit 1
FAKE
(PATH="$tmp/stderr-bin:$PATH" agent_run read-only codex model-a "$workdir" "Deploy confidential customer project with sk-abcdefghijklmnopqrstuv" "$tmp/failed.txt") \
  >/dev/null 2>"$tmp/failed.err" || true
if grep -Fq "confidential customer" "$tmp/failed.err"; then fail "a repeated prompt with a secret was shown: $(cat "$tmp/failed.err")"; fi
grep -Fq "This is a usage limit of codex" "$tmp/failed.err" || fail "a limit before more than ten lines was not named"
# The ordinary answer of a failed read-only session is not shown.
printf '#!/usr/bin/env bash\necho "Here is my review of the confidential code"\nexit 1\n' >"$tmp/stderr-bin/claude"
(PATH="$tmp/stderr-bin:$PATH" agent_run read-only claude model-b "$workdir" "the prompt" "$tmp/failed.txt") >/dev/null 2>"$tmp/failed.err" || true
if grep -Fq "confidential code" "$tmp/failed.err"; then fail "the answer of a failed session was shown as its error"; fi

# Codex mounts .agents/, .git/, and .codex/ read-only in its workspace-write
# sandbox (0.164). A write and an unattended Codex session get exactly the
# runtime directories that the implementing prompts require opened as
# writable roots, created before the session so that the roots exist and
# the agent, which cannot write .agents/ itself, finds them; nothing else
# under .agents/. A read-only Codex session and Claude get no such roots.
codex_roots_of() {
  sed -n 's/.*-c sandbox_workspace_write.writable_roots=\(\[[^]]*\]\).*/\1/p' "$MOCK_AGENT_LOG" | head -n 1
}
for profile in write unattended; do
  rm -rf "$workdir/.agents"
  : >"$MOCK_AGENT_LOG"
  agent_run "$profile" codex model-a "$workdir" "the prompt" "$tmp/final.txt" >/dev/null ||
    fail "the codex $profile session failed"
  roots="$(codex_roots_of)"
  expected="[\"$workdir/.agents/completion\",\"$workdir/.agents/handoffs\",\"$workdir/.agents/summaries\",\"$workdir/.agents/manual-steps\"]"
  [[ "$roots" == "$expected" ]] || fail "the codex $profile session grants other writable roots than the four runtime directories: ${roots:-none}"
  for dir in completion handoffs summaries manual-steps; do
    [[ -d "$workdir/.agents/$dir" ]] || fail "the codex $profile session started without .agents/$dir in the work directory"
  done
  if grep -Eq -- '--add-dir|writable_roots=\[[^]]*(policies|prompts|schemas|plans|reviews|triage|run|experience|\.git|\.codex)' "$MOCK_AGENT_LOG"; then
    fail "the codex $profile session opens more than the runtime directories: $(cat "$MOCK_AGENT_LOG")"
  fi
  : >"$MOCK_AGENT_LOG"
  agent_run "$profile" claude model-b "$workdir" "the prompt" "$tmp/final.txt" >/dev/null
  if grep -Fq -- "writable_roots" "$MOCK_AGENT_LOG"; then fail "the claude $profile session was given Codex's writable roots"; fi
done
: >"$MOCK_AGENT_LOG"
agent_run read-only codex model-a "$workdir" "the prompt" "$tmp/report.txt"
if grep -Fq -- "writable_roots" "$MOCK_AGENT_LOG"; then fail "the read-only codex session was given writable roots"; fi
# The roots are TOML strings: a quote and a backslash in the path are escaped.
odd_workdir="$tmp/odd \"dir\\x"
mkdir -p "$odd_workdir"
: >"$MOCK_AGENT_LOG"
agent_run unattended codex model-a "$odd_workdir" "the prompt" "$tmp/final.txt" >/dev/null
roots="$(codex_roots_of)"
[[ "$roots" == *'/odd \"dir\\x/.agents/completion"'* ]] || fail "a quote or a backslash in the work directory is not escaped in the writable roots: $roots"
rm -rf "$odd_workdir"
# A runtime directory that cannot be created starts no session.
mkdir -p "$tmp/blocked/.agents" && : >"$tmp/blocked/.agents/completion"
: >"$MOCK_AGENT_LOG"
if agent_run unattended codex model-a "$tmp/blocked" "the prompt" "$tmp/final.txt" >/dev/null 2>"$tmp/err.log"; then
  fail "a codex session started although a runtime directory could not be created"
fi
[[ ! -s "$MOCK_AGENT_LOG" ]] || fail "codex was started although a runtime directory could not be created"
grep -Fq "could not create" "$tmp/err.log" || fail "the directory that could not be created was not reported: $(cat "$tmp/err.log")"
rm -rf "$tmp/blocked"

# A codex session that ends without a final message is a failure too.
mkdir -p "$tmp/silent-bin"
printf '#!/usr/bin/env bash\nexit 0\n' >"$tmp/silent-bin/codex"
chmod +x "$tmp/silent-bin/codex"
rm -f "$tmp/final.txt"
if (PATH="$tmp/silent-bin:$PATH" agent_run unattended codex model-a "$workdir" "the prompt" "$tmp/final.txt") >/dev/null 2>&1; then
  fail "an unattended codex run without a final message returned success"
fi
# The whole task is in the prompt: a context or schema file is refused.
: >"$MOCK_AGENT_LOG"
if (agent_run unattended claude model-b "$workdir" "the prompt" "$tmp/final.txt" "$tmp/agents.conf") 2>/dev/null; then
  fail "an unattended run with a context file was accepted"
fi
if (agent_run unattended codex model-a "$workdir" "the prompt" "$tmp/final.txt" /dev/null "$tmp/agents.conf") 2>/dev/null; then
  fail "an unattended run with a schema file was accepted"
fi
[[ ! -s "$MOCK_AGENT_LOG" ]] || fail "an agent was started for an unattended run with a context or schema file"
if (agent_run unattended claude model-b "$workdir" "the prompt") 2>/dev/null; then
  fail "an unattended run without an output file was accepted"
fi

# An unknown profile, or a read-only run without an output file, starts no agent.
: >"$MOCK_AGENT_LOG"
if (agent_run admin claude model-b "$workdir" "the prompt") 2>/dev/null; then
  fail "unknown permission profile was accepted"
fi
if (agent_run read-only claude model-b "$workdir" "the prompt") 2>/dev/null; then
  fail "read-only run without an output file was accepted"
fi
[[ ! -s "$MOCK_AGENT_LOG" ]] || fail "an agent was started with an unsupported profile"

# The agent's exit status reaches the caller.
status=0
MOCK_AGENT_EXIT=7 agent_run write claude model-b "$workdir" "the prompt" >/dev/null || status=$?
[[ "$status" -eq 7 ]] || fail "agent exit status was not propagated"

# Structured output from Claude arrives in a result envelope. The launcher
# extracts it, reports errors with a non-zero status, and keeps the session
# isolated from the user's configuration.
mkdir -p "$tmp/envelope-bin"
cat >"$tmp/envelope-bin/claude" <<'FAKE'
#!/usr/bin/env bash
echo "ARGS=$*" >>"$MOCK_AGENT_LOG"
printf '%s\n' "$MOCK_ENVELOPE"
exit "${MOCK_AGENT_EXIT:-0}"
FAKE
chmod +x "$tmp/envelope-bin/claude"
printf '{"type": "object"}\n' >"$tmp/schema.json"

# An unattended Claude session reports through the same envelope: an error
# fails the run, and the final message is taken from the result.
run_unattended_envelope() {
  PATH="$tmp/envelope-bin:$PATH" agent_run unattended claude model-b "$workdir" "the prompt" "$tmp/unattended.txt" \
    >/dev/null 2>"$tmp/unattended.err"
}
MOCK_ENVELOPE='{"is_error": false, "result": "All done."}' run_unattended_envelope ||
  fail "a successful unattended envelope was reported as a failure"
grep -Fqx "All done." "$tmp/unattended.txt" || fail "the final message was not taken from the envelope"
if MOCK_ENVELOPE='{"is_error": true, "result": "Usage limit reached."}' run_unattended_envelope; then
  fail "an unattended session that reported an error returned success"
fi
grep -Fq "Usage limit reached." "$tmp/unattended.err" || fail "the error of an unattended session was not shown"
grep -Fq "This is a usage limit of claude, not a defect" "$tmp/unattended.err" || fail "a usage limit of claude was not named as one"
# Output that is not a result envelope with a final message is a failure, not
# a final message.
for envelope in 'not json at all' '{"is_error": false}' '{"is_error": false, "result": null}'; do
  if MOCK_ENVELOPE="$envelope" run_unattended_envelope; then
    fail "an unattended session without a final message returned success: $envelope"
  fi
done

# A session that exits 0 without a final message says why from its error
# output, not by printing its raw output.
cat >"$tmp/envelope-bin/claude-quiet" <<'FAKE'
#!/usr/bin/env bash
echo '{"is_error": false, "result": null, "note": "sk-abcdefghijklmnopqrstuv"}'
echo "rate limit exceeded" >&2
exit 0
FAKE
chmod +x "$tmp/envelope-bin/claude-quiet"
mkdir -p "$tmp/quiet-bin" && cp "$tmp/envelope-bin/claude-quiet" "$tmp/quiet-bin/claude"
(PATH="$tmp/quiet-bin:$PATH" agent_run unattended claude model-b "$workdir" "the prompt" "$tmp/unattended.txt") >/dev/null 2>"$tmp/quiet.err" &&
  fail "a session without a final message returned success"
grep -Fq "This is a usage limit of claude" "$tmp/quiet.err" || fail "the error output of a session without a final message was not shown: $(cat "$tmp/quiet.err")"
if grep -Fq "sk-abcdefghijklmnopqrstuv" "$tmp/quiet.err"; then fail "the raw output of a session without a final message was printed"; fi

run_structured() {
  PATH="$tmp/envelope-bin:$PATH" agent_run read-only claude model-b "$workdir" "the prompt" \
    "$tmp/structured.json" /dev/null "$tmp/schema.json" 2>/dev/null
}

: >"$MOCK_AGENT_LOG"
MOCK_ENVELOPE='{"is_error": false, "structured_output": {"verdict": "PASS"}, "result": "ignored"}' run_structured ||
  fail "structured output was not accepted"
[[ "$(jq -c . "$tmp/structured.json")" == '{"verdict":"PASS"}' ]] || fail "structured output was not extracted"
for flag in "--restricted" "--strict-mcp-config" "--permission-mode dontAsk" "--tools Read,Glob,Grep" "--json-schema"; do
  grep -Fq -- "$flag" "$MOCK_AGENT_LOG" || fail "isolated Claude read-only session lacks: $flag"
done
if grep -Fq -- "--permission-mode plan" "$MOCK_AGENT_LOG"; then
  fail "Claude read-only session still uses plan mode"
fi

MOCK_ENVELOPE='{"is_error": false, "result": "{\"verdict\": \"PASS\"}"}' run_structured ||
  fail "a JSON result without structured_output was not accepted"
[[ "$(jq -c . "$tmp/structured.json")" == '{"verdict":"PASS"}' ]] || fail "JSON in the result field was not extracted"

status=0
MOCK_ENVELOPE='{"is_error": true, "result": "API error"}' run_structured || status=$?
[[ "$status" -ne 0 ]] || fail "an error reported in the envelope returned success"

status=0
MOCK_AGENT_EXIT=5 MOCK_ENVELOPE='{"is_error": true, "result": "failed"}' run_structured || status=$?
[[ "$status" -eq 5 ]] || fail "Claude's exit status was not returned (got $status)"


# Agent attribution. When the project disables it, a Claude session that may
# commit is started with the setting that turns off its commit trailer and
# its pull request line; a read-only session, Codex, and a project that allows
# attribution get nothing. A preference that cannot be read starts no session.
mkdir -p "$workdir/.agents"
printf 'agent-attribution: disabled\n' >"$workdir/.agents/attribution.conf"
for profile in write unattended; do
  : >"$MOCK_AGENT_LOG"
  agent_run "$profile" claude model-b "$workdir" "the prompt" "$tmp/final.txt" >/dev/null ||
    fail "the claude $profile session failed with attribution disabled"
  grep -Fq -- '--settings {"attribution": {"commit": "", "pr": "", "sessionUrl": false}}' "$MOCK_AGENT_LOG" ||
    fail "the claude $profile session was not told to leave out its attribution"
  : >"$MOCK_AGENT_LOG"
  agent_run "$profile" codex model-a "$workdir" "the prompt" "$tmp/final.txt" >/dev/null ||
    fail "the codex $profile session failed with attribution disabled"
  if grep -Fq -- "attribution" "$MOCK_AGENT_LOG"; then fail "codex, which has no attribution setting, was given one"; fi
done
: >"$MOCK_AGENT_LOG"
agent_run read-only claude model-b "$workdir" "the prompt" "$tmp/report.txt"
if grep -Fq -- "--settings" "$MOCK_AGENT_LOG"; then fail "a read-only claude session, which commits nothing, was given the attribution setting"; fi

printf 'agent-attribution: allowed\n' >"$workdir/.agents/attribution.conf"
: >"$MOCK_AGENT_LOG"
agent_run write claude model-b "$workdir" "the prompt" >/dev/null
if grep -Fq -- "--settings" "$MOCK_AGENT_LOG"; then fail "a project that allows attribution changed Claude's settings"; fi
rm "$workdir/.agents/attribution.conf"
: >"$MOCK_AGENT_LOG"
agent_run write claude model-b "$workdir" "the prompt" >/dev/null
if grep -Fq -- "--settings" "$MOCK_AGENT_LOG"; then fail "an unconfigured project changed Claude's settings"; fi

printf 'agent-attribution: maybe\n' >"$workdir/.agents/attribution.conf"
: >"$MOCK_AGENT_LOG"
if agent_run write claude model-b "$workdir" "the prompt" >/dev/null 2>"$tmp/err.log"; then
  fail "a claude session started with an unreadable attribution preference"
fi
[[ ! -s "$MOCK_AGENT_LOG" ]] || fail "claude was started although the attribution preference cannot be read"
grep -Fq "unknown value 'maybe'" "$tmp/err.log" || fail "the unreadable preference was not explained"
rm "$workdir/.agents/attribution.conf"

# The artifact manifest around every session: one changed, added, or removed
# file in each guarded directory gives status 5 with its path, whatever the
# agent's own status; a changed verification record is only reported.
manifest="$tmp/manifest"
mkdir -p "$manifest/.agents/reviews" "$manifest/.agents/triage" "$manifest/.agents/exceptions" \
  "$manifest/.agents/approval-requests" "$manifest/.agents/verification"
git -C "$manifest" init -q
for directory in reviews triage exceptions approval-requests; do
  printf '{}\n' >"$manifest/.agents/$directory/artifact.json"
done
printf 'tree\n' >"$manifest/.agents/verification/passed"
expect_artifact_change() {
  local profile="$1"
  local action="$2"
  local path="$3"
  local status=0

  AGENT_ARTIFACTS_CHANGED=""
  MOCK_AGENT_EXIT="${4:-0}" MOCK_AGENT_ACTION="$action" \
    agent_run "$profile" claude model-b "$manifest" "the prompt" "$tmp/final.txt" >/dev/null 2>"$tmp/err.log" || status=$?
  [[ "$status" -eq 5 ]] || fail "a $profile session that changed $path returned $status, not 5"
  [[ "$AGENT_ARTIFACTS_CHANGED" == "$path" ]] || fail "a $profile session that changed $path named: $AGENT_ARTIFACTS_CHANGED"
  grep -Fq "  $path" "$tmp/err.log" || fail "the change of $path was not reported: $(cat "$tmp/err.log")"
}
for directory in reviews triage exceptions approval-requests; do
  for profile in write unattended; do
    expect_artifact_change "$profile" "printf ' ' >>'$manifest/.agents/$directory/artifact.json'" \
      ".agents/$directory/artifact.json"
    printf '{}\n' >"$manifest/.agents/$directory/artifact.json"
  done
done
expect_artifact_change unattended "printf '{}\\n' >'$manifest/.agents/triage/new.json'" ".agents/triage/new.json"
rm "$manifest/.agents/triage/new.json"
expect_artifact_change unattended "rm '$manifest/.agents/reviews/artifact.json'" ".agents/reviews/artifact.json"
printf '{}\n' >"$manifest/.agents/reviews/artifact.json"
expect_artifact_change unattended "chmod 600 '$manifest/.agents/exceptions/artifact.json'" ".agents/exceptions/artifact.json"
chmod 644 "$manifest/.agents/exceptions/artifact.json"
expect_artifact_change unattended "printf ' ' >>'$manifest/.agents/approval-requests/artifact.json'" \
  ".agents/approval-requests/artifact.json" 9
printf '{}\n' >"$manifest/.agents/approval-requests/artifact.json"
# The reviewer's read-only session is inside the manifest too.
expect_artifact_change read-only "printf ' ' >>'$manifest/.agents/reviews/artifact.json'" ".agents/reviews/artifact.json"
printf '{}\n' >"$manifest/.agents/reviews/artifact.json"
# A changed verification record, and files elsewhere, do not stop the session.
AGENT_ARTIFACTS_CHANGED=""
MOCK_AGENT_ACTION="printf 'forged\\n' >'$manifest/.agents/verification/passed'; printf 'x\\n' >'$manifest/work.txt'; mkdir -p '$manifest/.agents/handoffs'; printf 'x\\n' >'$manifest/.agents/handoffs/1.md'" \
  agent_run unattended claude model-b "$manifest" "the prompt" "$tmp/final.txt" >/dev/null 2>"$tmp/err.log" ||
  fail "a session that changed only the verification record and its own files failed"
[[ -z "$AGENT_ARTIFACTS_CHANGED" ]] || fail "a changed verification record counted as a changed artifact"
grep -Fq "  .agents/verification/passed" "$tmp/err.log" || fail "the changed verification record was not reported"
# A mode-only change on macOS, without the stat of Linux: uname says Darwin and
# stat takes only the BSD form, 'stat -f %Lp <path>...', without '--'.
mkdir -p "$tmp/darwin-bin"
cat >"$tmp/darwin-bin/uname" <<'FAKE'
#!/usr/bin/env bash
echo Darwin
FAKE
cat >"$tmp/darwin-bin/stat" <<FAKE
#!/usr/bin/env bash
[[ "\$1" == "-f" && "\$2" == "%Lp" ]] || { echo "stat: illegal option" >&2; exit 1; }
shift 2
for path in "\$@"; do
  [[ "\$path" != -* ]] || { echo "stat: \$path: stat: No such file or directory" >&2; exit 1; }
done
if [[ "$(uname -s)" == "Darwin" ]]; then
  exec /usr/bin/stat -f %Lp "\$@"
fi
exec "$(command -v stat)" -c %a -- "\$@"
FAKE
chmod +x "$tmp/darwin-bin/uname" "$tmp/darwin-bin/stat"
PATH="$tmp/darwin-bin:$PATH" expect_artifact_change unattended \
  "chmod 600 '$manifest/.agents/exceptions/artifact.json'" ".agents/exceptions/artifact.json"
chmod 644 "$manifest/.agents/exceptions/artifact.json"
# A mode that cannot be read is no proof that nothing changed: with a stat
# that fails, an unchanged artifact stops the session too.
mkdir -p "$tmp/no-stat-bin"
printf '#!/usr/bin/env bash\nexit 1\n' >"$tmp/no-stat-bin/stat"
chmod +x "$tmp/no-stat-bin/stat"
rm "$manifest/.agents/reviews/artifact.json" "$manifest/.agents/triage/artifact.json" "$manifest/.agents/approval-requests/artifact.json"
PATH="$tmp/no-stat-bin:$PATH" expect_artifact_change unattended \
  "chmod 600 '$manifest/.agents/exceptions/artifact.json'" ".agents/exceptions/artifact.json"
grep -Fq "or the manifest could not read them" "$tmp/err.log" || fail "an unreadable mode was not explained"
PATH="$tmp/no-stat-bin:$PATH" expect_artifact_change unattended ":" ".agents/exceptions/artifact.json"
chmod 644 "$manifest/.agents/exceptions/artifact.json"
for directory in reviews triage approval-requests; do
  printf '{}\n' >"$manifest/.agents/$directory/artifact.json"
done
# A session that changes nothing returns its own status.
status=0
MOCK_AGENT_EXIT=9 agent_run unattended claude model-b "$manifest" "the prompt" "$tmp/final.txt" >/dev/null 2>&1 || status=$?
[[ "$status" -eq 9 && -z "$AGENT_ARTIFACTS_CHANGED" ]] || fail "a session that changed no artifact did not return its own status ($status)"

# opencode, the third agent (Issue 357), for read-only roles. The fake answers
# like opencode v2.4.3 in the spike of the Issue (tests/lib-fakes.sh).
make_fake_opencode "$tmp/bin"

# The pair: an opencode model is '<provider>/<model>'; the supported agents
# name opencode.
expect_resolved "opencode ollama/qwen3-coder:30b" reviewer opencode ollama/qwen3-coder:30b
write_config "implementer: claude model-a" "reviewer: opencode anthropic/claude-sonnet-4.5"
expect_resolved "opencode anthropic/claude-sonnet-4.5" reviewer
expect_rejected "an opencode model without its provider" reviewer opencode qwen3
grep -Fq "an opencode model is '<provider>/<model>'" "$tmp/err.log" || fail "an opencode model without its provider was not explained: $(cat "$tmp/err.log")"
expect_rejected "an opencode model that ends at the slash" reviewer opencode ollama/
expect_rejected "unsupported provider" reviewer copilot model-x
grep -Fq "Supported agents: codex, claude, opencode." "$tmp/err.log" || fail "the supported agents do not name opencode: $(cat "$tmp/err.log")"
rm "$tmp/agents.conf"

# The version: 2.4.3 or newer, compared by number; an older one, or one that
# cannot be read, is refused with the minimum.
for version in 2.4.3 2.10.0 3.0.0; do
  MOCK_OPENCODE_VERSION="$version" expect_resolved "opencode ollama/m" reviewer opencode ollama/m
done
for version in 2.4.2 2.3.9 1.99.99; do
  MOCK_OPENCODE_VERSION="$version" expect_rejected "opencode $version" reviewer opencode ollama/m
  grep -Fq "opencode $version is too old; Codeyard needs opencode 2.4.3 or newer" "$tmp/err.log" ||
    fail "a too old opencode $version was not reported: $(cat "$tmp/err.log")"
done
MOCK_OPENCODE_VERSION="unknown" expect_rejected "an unreadable opencode version" reviewer opencode ollama/m
grep -Fq "the version of opencode could not be read" "$tmp/err.log" || fail "an unreadable opencode version was not reported: $(cat "$tmp/err.log")"
# A missing opencode is named.
mv "$tmp/bin/opencode" "$tmp/opencode.saved"
if (PATH="$tmp/bin:$ISOLATED_PATH" agent_resolve "$tmp" reviewer opencode ollama/m) 2>"$tmp/err.log"; then
  fail "a missing opencode CLI was accepted"
fi
grep -Fq "'opencode' command not found" "$tmp/err.log" || fail "a missing opencode CLI was not named: $(cat "$tmp/err.log")"
mv "$tmp/opencode.saved" "$tmp/bin/opencode"

# The read-only session: a configuration outside the work directory that
# denies every tool and then allows reading, finding, and searching only, so
# that edit, shell, web access, opencode's 'execute' and 'subagent', and any
# other tool are denied (last matching rule wins); started in the work
# directory with the model and JSON events, the prompt, the context, and the
# schema on standard input; the answer from the last text event.
printf 'the context\n' >"$tmp/context.txt"
printf '{"type": "object", "required": ["verdict"]}\n' >"$tmp/oc-schema.json"
: >"$MOCK_AGENT_LOG"
rm -f "$MOCK_AGENT_LOG.config" "$MOCK_AGENT_LOG.stdin"
MOCK_OUTPUT='{"verdict": "PASS"}' agent_run read-only opencode ollama/qwen3:8b "$workdir" "the opencode prompt" \
  "$tmp/oc.json" "$tmp/context.txt" "$tmp/oc-schema.json" >"$tmp/oc.out" 2>"$tmp/oc.err" ||
  fail "an opencode read-only session failed: $(cat "$tmp/oc.err")"
[[ "$(jq -c . "$tmp/oc.json")" == '{"verdict":"PASS"}' ]] || fail "the opencode answer was not stored: $(cat "$tmp/oc.json")"
grep -Fqx "Starting opencode (ollama/qwen3:8b) with read-only permissions..." "$tmp/oc.out" ||
  fail "the opencode session was not announced: $(cat "$tmp/oc.out")"
grep -Fqx "ARGS=run --model ollama/qwen3:8b --format json" "$MOCK_AGENT_LOG" ||
  fail "opencode was not started with the model and JSON events only: $(grep '^ARGS=' "$MOCK_AGENT_LOG")"
grep -Fqx "PWD=$workdir" "$MOCK_AGENT_LOG" || fail "opencode did not run in the work directory"
grep -Fqx "ENV=VERIFY_TRUSTED_TREES:unset VERIFY_ORIGIN:unset CODEYARD_AGENT_SESSION:1" "$MOCK_AGENT_LOG" ||
  fail "the opencode agent got the trust contract of its script: $(grep '^ENV=' "$MOCK_AGENT_LOG")"
config_path="$(sed -n 's/^OPENCODE_CONFIG=//p' "$MOCK_AGENT_LOG")"
[[ -n "$config_path" && "$config_path" != "$workdir"/* ]] || fail "the opencode configuration is not a file outside the work directory: $config_path"
[[ ! -e "$config_path" ]] || fail "the configuration of the opencode session was left behind: $config_path"
[[ -s "$MOCK_AGENT_LOG.config" ]] || fail "opencode did not receive its configuration"
[[ "$(jq -c '.permissions[0]' "$MOCK_AGENT_LOG.config")" == '{"action":"*","resource":"*","effect":"deny"}' ]] ||
  fail "the opencode configuration does not deny every tool first: $(cat "$MOCK_AGENT_LOG.config")"
# effect <action>: the effect of the last rule that matches the action.
opencode_effect() {
  jq -r --arg action "$1" '[.permissions[] | select(.action == "*" or .action == $action)] | last | .effect' "$MOCK_AGENT_LOG.config"
}
for action in edit write shell bash webfetch websearch execute subagent task todowrite mcp; do
  [[ "$(opencode_effect "$action")" == "deny" ]] || fail "the read-only opencode configuration does not deny $action"
done
for action in read glob grep; do
  [[ "$(opencode_effect "$action")" == "allow" ]] || fail "the read-only opencode configuration does not allow $action"
done
[[ "$(jq '[.permissions[] | select(.effect == "allow")] | length' "$MOCK_AGENT_LOG.config")" -eq 3 ]] ||
  fail "the read-only opencode configuration allows more than read, glob, and grep"
if grep -Fq "the opencode prompt" "$MOCK_AGENT_LOG"; then fail "the prompt was passed on the command line"; fi
grep -Fqx "the opencode prompt" "$MOCK_AGENT_LOG.stdin" || fail "the prompt was not on standard input"
grep -Fqx "the context" "$MOCK_AGENT_LOG.stdin" || fail "the context was not on standard input"
grep -Fq "Answer with one JSON object that validates against this JSON Schema" "$MOCK_AGENT_LOG.stdin" &&
  grep -Fq '"required": ["verdict"]' "$MOCK_AGENT_LOG.stdin" || fail "the schema was not added to the prompt"
[[ "$(jq -r '.type' "$tmp/oc.json.events" | head -n 1)" == "step_start" ]] || fail "the events of the opencode session were not kept"
# Without a schema, the answer is stored as it is, and nothing about a schema
# is said.
MOCK_OUTPUT='a plain answer' agent_run read-only opencode ollama/qwen3:8b "$workdir" "the prompt" "$tmp/oc.txt" >/dev/null 2>&1 ||
  fail "an opencode session without a schema failed"
grep -Fqx "a plain answer" "$tmp/oc.txt" || fail "the plain opencode answer was not stored"
if grep -Fq "JSON Schema" "$MOCK_AGENT_LOG.stdin"; then fail "a schema instruction was given without a schema"; fi
# A JSON answer inside a Markdown code fence loses the fence; an answer that
# is not JSON reaches the caller as it is, whose validation rejects it.
MOCK_OUTPUT=$'```json\n{"verdict": "PASS"}\n```' agent_run read-only opencode ollama/m "$workdir" "the prompt" \
  "$tmp/oc.json" /dev/null "$tmp/oc-schema.json" >/dev/null 2>&1 || fail "a fenced opencode answer failed the session"
[[ "$(jq -c . "$tmp/oc.json")" == '{"verdict":"PASS"}' ]] || fail "the code fence was not removed: $(cat "$tmp/oc.json")"
MOCK_OUTPUT='I think it passes.' agent_run read-only opencode ollama/m "$workdir" "the prompt" \
  "$tmp/oc.json" /dev/null "$tmp/oc-schema.json" >/dev/null 2>&1 || fail "an answer that is not JSON failed the session itself"
grep -Fqx "I think it passes." "$tmp/oc.json" || fail "an answer that is not JSON was not handed to the caller"
if jq -e . "$tmp/oc.json" >/dev/null 2>&1; then fail "an answer that is not JSON became JSON"; fi

# The step-by-step write session (Issue 359): opencode's interactive
# interface, started in the work directory with --standalone and the role
# prompt, and a configuration outside the work directory that holds the model,
# allows reading and editing files, and asks before shell commands, web
# access, and any other tool (last matching rule wins). It denies nothing:
# the owner at the keyboard answers.
# The model: the interface has no --model, and on the owner's real check it
# ran the model last chosen for its agent 'build' (another provider) over the
# top-level 'model'. The fake chooses as the owner saw it, with such an earlier
# choice for 'build': the session starts with an agent of its own that
# carries the model.
: >"$MOCK_AGENT_LOG"
rm -f "$MOCK_AGENT_LOG.config"
MOCK_OPENCODE_BUILD_MODEL=openai/gpt-6-astra \
  agent_run write opencode ollama/qwen3-coder:30b "$workdir" "the write prompt" >"$tmp/oc.out" 2>"$tmp/oc.err" ||
  fail "an opencode write session failed: $(cat "$tmp/oc.err")"
grep -Fqx "INTERFACE_MODEL=ollama/qwen3-coder:30b" "$MOCK_AGENT_LOG" ||
  fail "the opencode interface did not start with the configured model: $(grep '^INTERFACE_' "$MOCK_AGENT_LOG")"
oc_agent="$(jq -r '.default_agent' "$MOCK_AGENT_LOG.config")"
[[ "$oc_agent" == codeyard-?* ]] || fail "the opencode write configuration does not start an agent of its own: $oc_agent"
grep -Fqx "INTERFACE_AGENT=$oc_agent" "$MOCK_AGENT_LOG" || fail "the opencode interface did not start with the session's agent"
[[ "$(jq -c --arg a "$oc_agent" '.agent[$a] | {mode, model}' "$MOCK_AGENT_LOG.config")" == '{"mode":"primary","model":"ollama/qwen3-coder:30b"}' ]] ||
  fail "the session's opencode agent is not a primary agent with the model: $(cat "$MOCK_AGENT_LOG.config")"
[[ "$(jq '.agent | length' "$MOCK_AGENT_LOG.config")" -eq 1 ]] || fail "the opencode write configuration defines other agents"
# A name new to every session: a model chosen for the agent of an earlier
# session does not carry over.
agent_run write opencode ollama/qwen3-coder:30b "$workdir" "the write prompt" >/dev/null 2>&1 ||
  fail "a second opencode write session failed"
[[ "$(jq -r '.default_agent' "$MOCK_AGENT_LOG.config")" != "$oc_agent" ]] ||
  fail "two opencode write sessions started the same agent: $oc_agent"
grep -Fqx "ARGS=--standalone --prompt the write prompt" "$MOCK_AGENT_LOG" ||
  fail "the opencode write session was not started as the interactive interface with the prompt: $(grep '^ARGS=' "$MOCK_AGENT_LOG")"
grep -Fqx "PWD=$workdir" "$MOCK_AGENT_LOG" || fail "the opencode write session did not run in the work directory"
grep -Fq "An interactive opencode session starts now." "$tmp/oc.out" &&
  grep -Fq "It asks your" "$tmp/oc.out" || fail "the opencode write session was not announced with what it asks: $(cat "$tmp/oc.out")"
grep -Fq "It starts with the agent codeyard-..., which runs the model of" "$tmp/oc.out" ||
  fail "the opencode write session did not name the agent that carries the model: $(cat "$tmp/oc.out")"
config_path="$(sed -n 's/^OPENCODE_CONFIG=//p' "$MOCK_AGENT_LOG")"
[[ -n "$config_path" && "$config_path" != "$workdir"/* ]] || fail "the opencode write configuration is not a file outside the work directory: $config_path"
[[ ! -e "$config_path" ]] || fail "the configuration of the opencode write session was left behind: $config_path"
[[ "$(jq -r '.model' "$MOCK_AGENT_LOG.config")" == "ollama/qwen3-coder:30b" ]] ||
  fail "the opencode write configuration does not name the model: $(cat "$MOCK_AGENT_LOG.config")"
[[ "$(jq -c '.permissions[0]' "$MOCK_AGENT_LOG.config")" == '{"action":"*","resource":"*","effect":"ask"}' ]] ||
  fail "the opencode write configuration does not ask for every tool first: $(cat "$MOCK_AGENT_LOG.config")"
for action in edit read glob grep; do
  [[ "$(opencode_effect "$action")" == "allow" ]] || fail "the opencode write configuration does not allow $action"
done
for action in shell bash webfetch websearch execute subagent task mcp external_directory; do
  [[ "$(opencode_effect "$action")" == "ask" ]] || fail "the opencode write configuration does not ask before $action"
done
[[ "$(jq '[.permissions[] | select(.effect == "allow")] | length' "$MOCK_AGENT_LOG.config")" -eq 4 ]] ||
  fail "the opencode write configuration allows more than read, glob, grep, and edit"
[[ "$(jq '[.permissions[] | select(.effect == "deny")] | length' "$MOCK_AGENT_LOG.config")" -eq 0 ]] ||
  fail "the opencode write configuration denies a tool, where the owner answers"
# The session's own status, and its edits in the work directory, as for the
# other agents.
status=0
MOCK_WRITE_ACTION="printf 'edited\\n' >opencode-edit.txt" MOCK_WRITE_EXIT=7 \
  agent_run write opencode ollama/m "$workdir" "the prompt" >/dev/null 2>"$tmp/oc.err" || status=$?
[[ "$status" -eq 7 ]] || fail "the status of a failed opencode write session was not returned ($status)"
grep -Fq "The opencode session ended with status 7" "$tmp/oc.err" || fail "a failed opencode write session was not reported: $(cat "$tmp/oc.err")"
grep -Fqx "edited" "$workdir/opencode-edit.txt" || fail "the opencode write session did not edit in the work directory"
rm -f "$workdir/opencode-edit.txt"
# A work directory with its own opencode configuration is refused, as for a
# read-only session: it could allow what the session's asks for.
mkdir "$workdir/.opencode"
: >"$MOCK_AGENT_LOG"
status=0
agent_run write opencode ollama/m "$workdir" "the prompt" >/dev/null 2>"$tmp/oc.err" || status=$?
[[ "$status" -ne 0 ]] || fail "an opencode write session was started in a work directory with its own opencode configuration"
grep -Fq "has its own opencode configuration (.opencode); a write opencode session is not started there" "$tmp/oc.err" ||
  fail "the refused opencode write session did not say why: $(cat "$tmp/oc.err")"
[[ ! -s "$MOCK_AGENT_LOG" ]] || fail "opencode was started in a work directory with its own configuration"
rmdir "$workdir/.opencode"

# Unattended is refused with its reason and the alternatives, before
# anything is said or started.
: >"$MOCK_AGENT_LOG"
status=0
(agent_run unattended opencode ollama/m "$workdir" "the prompt" "$tmp/final.txt") >"$tmp/oc.out" 2>"$tmp/err.log" || status=$?
[[ "$status" -ne 0 ]] || fail "an opencode unattended session was accepted"
grep -Fq "agent 'opencode' cannot run unattended: it has no sandbox" "$tmp/err.log" &&
  grep -Fq "Use claude or codex for the roles that run unattended (.agents/agents.conf), or run the whole workflow inside a container." "$tmp/err.log" ||
  fail "the refused opencode unattended session did not give the reason and the alternatives: $(cat "$tmp/err.log")"
[[ ! -s "$MOCK_AGENT_LOG" && ! -s "$tmp/oc.out" ]] || fail "opencode was started or announced for the unattended profile"

# agent_require_unattended: a role that runs unattended and resolves to
# opencode at some risk level stops with the role and the line; a level line
# of another agent covers that level, and the other roles do not count.
expect_unattended_refused() {
  local what="$1"
  local expected="$2"

  if (agent_require_unattended "$tmp" implementer triage-implementer) 2>"$tmp/err.log"; then
    fail "$what was accepted for an unattended run"
  fi
  grep -Fq "$expected" "$tmp/err.log" && grep -Fq "cannot run unattended: it has no sandbox" "$tmp/err.log" ||
    fail "$what was not refused with the role and the line: $(cat "$tmp/err.log")"
}
write_config "implementer: claude model-a" "reviewer: opencode ollama/qwen3:8b" "triage: opencode ollama/qwen3:8b"
(agent_require_unattended "$tmp" implementer triage-implementer) 2>"$tmp/err.log" ||
  fail "read-only opencode roles stopped an unattended run: $(cat "$tmp/err.log")"
write_config "# roles" "implementer: opencode ollama/qwen3-coder:30b"
expect_unattended_refused "an opencode implementer" \
  "the role 'implementer' runs unattended in this workflow, and line 2 ('implementer: opencode ollama/qwen3-coder:30b') of $tmp/agents.conf gives it to opencode."
write_config "implementer: claude model-a" "triage-implementer@high: opencode ollama/m"
expect_unattended_refused "an opencode triage-implementer at one level" \
  "the role 'triage-implementer' runs unattended in this workflow, and line 2 ('triage-implementer@high: opencode ollama/m') of"
write_config "implementer: opencode ollama/m" "implementer@low: claude model-a" "implementer@medium: claude model-a" "implementer@high: codex model-c"
(agent_require_unattended "$tmp" implementer triage-implementer) 2>"$tmp/err.log" ||
  fail "an opencode plain line that every level line replaces stopped an unattended run: $(cat "$tmp/err.log")"
rm "$tmp/agents.conf"

# A failed session, whatever opencode's exit status: an unknown model (status
# 1, its error output shown without colours), a permission it rejected, a
# tool call with the status 'error', an error event, and no text event.
expect_opencode_failure() {
  local what="$1"
  local expected="$2"
  local status=0

  agent_run read-only opencode ollama/m "$workdir" "the prompt" "$tmp/oc.json" /dev/null "$tmp/oc-schema.json" \
    >/dev/null 2>"$tmp/oc.err" || status=$?
  [[ "$status" -ne 0 ]] || fail "an opencode session with $what returned success"
  grep -Fq "$expected" "$tmp/oc.err" || fail "an opencode session with $what did not say: $expected: $(cat "$tmp/oc.err")"
}
MOCK_OPENCODE_UNKNOWN_MODEL=1 expect_opencode_failure "an unknown model" "Error: Model unavailable: ollama/m"
if grep -q $'\e' "$tmp/oc.err"; then fail "the error output of opencode was shown with its colours"; fi
MOCK_OPENCODE_STDERR="! permission requested: shell (touch asked.txt); auto-rejecting
Error: This non-interactive run cannot ask the user for permission, so the request was rejected. Continue without this action." \
  expect_opencode_failure "a rejected permission" "opencode rejected a permission that it could not ask for"
MOCK_OPENCODE_EVENTS='{"type":"tool_use","part":{"tool":"grep","state":{"status":"error","error":"pattern is invalid"}}}
{"type":"text","part":{"text":"{\"verdict\": \"PASS\"}"}}
' expect_opencode_failure "a failed tool call" "grep: pattern is invalid"
MOCK_OPENCODE_EVENTS='{"type":"error","error":{"name":"APIError","data":{"message":"rate limit exceeded"}}}
' expect_opencode_failure "an error event" "This is a usage limit of opencode"
MOCK_OPENCODE_EVENTS='{"type":"step_start","part":{}}
{"type":"step_finish","part":{"reason":"stop"}}
' expect_opencode_failure "no answer" "opencode gave no answer"
MOCK_AGENT_EXIT=3 expect_opencode_failure "status 3" "opencode exited with status 3"

# A work directory with its own opencode configuration is refused: opencode
# would read it too, and a change under review could allow what the session
# denies.
for path in .opencode opencode.json opencode.jsonc; do
  mkdir -p "$tmp/oc-own"
  if [[ "$path" == .opencode ]]; then mkdir -p "$tmp/oc-own/$path"; else printf '{}\n' >"$tmp/oc-own/$path"; fi
  : >"$MOCK_AGENT_LOG"
  if agent_run read-only opencode ollama/m "$tmp/oc-own" "the prompt" "$tmp/oc.txt" >/dev/null 2>"$tmp/err.log"; then
    fail "an opencode session started in a work directory with its own $path"
  fi
  grep -Fq "has its own opencode configuration ($path)" "$tmp/err.log" || fail "the own $path was not named: $(cat "$tmp/err.log")"
  [[ ! -s "$MOCK_AGENT_LOG" ]] || fail "opencode was started beside its own $path"
  rm -rf "$tmp/oc-own"
done

# The artifact manifest applies to an opencode session as to the others.
AGENT_ARTIFACTS_CHANGED=""
status=0
MOCK_AGENT_ACTION="printf ' ' >>'$manifest/.agents/exceptions/artifact.json'" \
  agent_run read-only opencode ollama/m "$manifest" "the prompt" "$tmp/oc.txt" >/dev/null 2>&1 || status=$?
[[ "$status" -eq 5 && "$AGENT_ARTIFACTS_CHANGED" == ".agents/exceptions/artifact.json" ]] ||
  fail "an opencode session that changed an artifact returned $status: $AGENT_ARTIFACTS_CHANGED"

echo "agent tests passed"
