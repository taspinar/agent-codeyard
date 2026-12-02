#!/usr/bin/env bash

set -euo pipefail

# Run as on CI: without the user's global or system Git configuration, so a
# test cannot depend on a local Git identity or setting.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

source_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/apply-triage-test.XXXXXX")"

cleanup() {
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() {
  echo "apply-triage test failed: $*" >&2
  exit 1
}

source "$source_root/tests/lib-fakes.sh"
make_fake_agents "$tmp/bin"

cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-} ${2:-}" in
  "auth status") exit 0 ;;
  "issue view")
    # The body, for the owner's decisions: MOCK_ISSUE_BODY, a file.
    if [[ "$*" == *"--json body "* && -n "${MOCK_ISSUE_BODY:-}" ]]; then cat "$MOCK_ISSUE_BODY"; exit 0; fi
    echo "13"; exit 0 ;;
esac
echo "Unexpected gh invocation: $*" >&2
exit 1
GH
chmod +x "$tmp/bin/gh"

review=".agents/reviews/feature-13-apply-test-review-01.json"
triage=".agents/triage/feature-13-apply-test-review-01-triage.json"

# Creates a repository on feature/13-apply-test with a stored review and its
# approved triage. Its verification passes unless a check is replaced.
setup_repo() {
  local repo="$tmp/$1"

  mkdir -p "$repo/.agents/reviews" "$repo/.agents/triage"
  copy_workflow "$repo"
  printf 'triage-implementer: codex model-i\n' >"$repo/.agents/agents.conf"
  printf 'marker: test -f AGENTS.md\n' >"$repo/scripts/verify.conf"
  printf '# Agents\n' >"$repo/AGENTS.md"
  printf '.agents/run/\n.agents/completion/\n' >"$repo/.gitignore"
  # The completion record that the implementer of the feature left; a fix
  # session that removes it is refused before the verification.
  mkdir -p "$repo/.agents/completion"
  printf '{"schema": "completion/v1", "status": "complete", "criteria": [{"criterion": "The feature works", "status": "met", "evidence": "tests/feature-test.sh"}], "remaining": []}\n' \
    >"$repo/.agents/completion/13.json"

  jq -n '{
    schema: "review/v1", kind: "feature", issue: 13, round: 1, verification: {status: "passed", verified_at: "2026-01-01T00:00:00Z"}, scope: {kind: "full"},
    branch: "feature/13-apply-test", base: "main",
    merge_base: "aaaa", head: "bbbb", reviewed_tree: "cccc",
    reviewer: {agent: "claude", model: "model-r"}, created_at: "2026-01-01T00:00:00Z",
    verdict: "CHANGES_REQUIRED", limitations: "",
    findings: [
      {id: "C1", severity: "critical", title: "Correctness regression", evidence: "src/a.sh:3", impact: "Wrong result.", recommendation: "Fix the branch."},
      {id: "MIN1", severity: "minor", title: "Deferred cleanup", evidence: "src/a.sh:9", impact: "Clutter.", recommendation: "Clean up."},
      {id: "S1", severity: "suggestion", title: "Accepted rename", evidence: "src/a.sh:8", impact: "Readability.", recommendation: "Rename."}
    ]
  }' >"$repo/$review"

  jq -n --arg review "$review" '{
    schema: "triage/v1", source_review: $review, issue: 13, reviewed_tree: "cccc",
    review_verdict: "CHANGES_REQUIRED", triage: {agent: "claude", model: "model-t", mode: "full"},
    approved_at: "2026-01-01T10:00:00Z",
    decisions: [
      {finding_id: "C1", severity: "critical", title: "Correctness regression", decision: "FIX_NOW", rationale: "Correctness blocks the feature.", followup: null},
      {finding_id: "MIN1", severity: "minor", title: "Deferred cleanup", decision: "DEFER", rationale: "Follow-up work.",
       followup: {title: "[#13][R01][MIN1] Deferred cleanup", recommended_action: "Handle separately.", acceptance_criteria: ["Done."], issue_number: 99, issue_url: "https://github.com/example/project/issues/99"}},
      {finding_id: "S1", severity: "suggestion", title: "Accepted rename", decision: "ACCEPT", rationale: "Adequate.", followup: null}
    ]
  }' >"$repo/$triage"

  git -C "$repo" init -q -b main
  git -C "$repo" config user.name "Apply Test"
  git -C "$repo" config user.email "apply-test@example.com"
  git -C "$repo" add .
  git -C "$repo" commit -qm "Seed project"
  git -C "$repo" switch -q -c feature/13-apply-test
  record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"

  printf '%s\n' "$repo"
}

edit_triage() {
  local repo="$1"
  local filter="$2"

  jq "$filter" "$repo/$triage" >"$repo/$triage.tmp"
  mv "$repo/$triage.tmp" "$repo/$triage"
}

run_apply() {
  local repo="$1"
  local answer="$2"
  shift 2

  (
    cd "$repo"
    printf '%s\n' "$answer" |
      PATH="$tmp/bin:$ISOLATED_PATH" MOCK_AGENT_LOG="$repo.log" ./scripts/apply-triage.sh "$@"
  ) >"$repo.out" 2>&1
}

expect_rejected() {
  local repo="$1"
  local description="$2"
  shift 2

  if run_apply "$repo" y "$@"; then
    cat "$repo.out" >&2
    fail "expected failure: $description"
  fi
  [[ ! -e "$repo.log" ]] || fail "an implementation agent was started although: $description"
}

# After confirmation, a write-capable agent receives exactly the FIX_NOW
# findings, and the result is verified.
repo="$(setup_repo apply)"
run_apply "$repo" y "$triage" || {
  cat "$repo.out" >&2
  fail "applying an approved triage failed"
}
grep -Fq -- "--sandbox workspace-write --ask-for-approval on-request --model model-i" "$repo.log" ||
  fail "implementation agent was not started write-capable with the configured model"
grep -Fq "C1. Correctness regression" "$repo.log" || fail "the FIX_NOW finding was not passed to the agent"
if grep -Fq "Deferred cleanup" "$repo.log" || grep -Fq "Accepted rename" "$repo.log"; then
  fail "the implementation agent received a finding that is not FIX_NOW"
fi
grep -Fq "Verification passed." "$repo.out" || fail "the result was not verified"

# The fix session reads the skills the plan selects, as the implementer and
# the reviewer did.
repo="$(setup_repo skills)"
mkdir -p "$repo/.agents/project-skills/plain-labels" "$repo/.agents/plans"
printf '# Plain labels\n' >"$repo/.agents/project-skills/plain-labels/SKILL.md"
printf 'origin: project\nfiles: SKILL.md\n' >"$repo/.agents/project-skills/plain-labels/skill.conf"
digest="$(cd "$repo" && ./scripts/check-skills.sh --digest plain-labels)"
printf 'digest: %s\n' "$digest" >>"$repo/.agents/project-skills/plain-labels/skill.conf"
printf '# Plan\n\n## Skills\n\n- plain-labels %s\n' "$digest" >"$repo/.agents/plans/13-apply-test.md"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
run_apply "$repo" y "$triage" || {
  cat "$repo.out" >&2
  fail "applying a triage of a feature whose plan selects a skill failed"
}
grep -Fq -- "- .agents/project-skills/plain-labels/SKILL.md" "$repo.log" || fail "the fix session was not given the skill file"

# The fix session gets the owner's decisions, the block of the Issue body, in
# their marked section; a finding to fix that the triage says departs from
# one starts no agent and stops with status 3, naming the finding and the
# decision (Issue 363).
write_decisions_issue "$tmp/decisions-body.md" "$tmp/many-comments.json"
repo="$(setup_repo decisions)"
MOCK_ISSUE_BODY="$tmp/decisions-body.md" run_apply "$repo" y "$triage" || {
  cat "$repo.out" >&2
  fail "applying a triage of an Issue with owner decisions failed"
}
grep -Fq "## Owner decisions on Issue #13" "$repo.log" || fail "the fix session was not given the owner's decisions"
grep -Fq "DECISION-TOKEN-2: no migration." "$repo.log" || fail "the fix session was not given every decision"
repo="$(setup_repo departure)"
edit_triage "$repo" '.decisions[0].owner_decision = 2'
status=0
MOCK_ISSUE_BODY="$tmp/decisions-body.md" run_apply "$repo" y "$triage" || status=$?
[[ "$status" -eq 3 ]] || { cat "$repo.out" >&2; fail "a fix that departs from an owner decision exited with $status instead of 3"; }
[[ ! -e "$repo.log" ]] || fail "an agent was started for a fix that departs from an owner decision"
grep -Fq "finding C1 (Correctness regression) departs from owner decision 2 of Issue #13: 2. 2026-01-02" "$repo.out" ||
  fail "the stop does not name the finding and the decision: $(cat "$repo.out")"
grep -Fq "./scripts/record-decision.sh 13 \"<decision>\" --source <url> --replaces <n>" "$repo.out" || fail "the stop does not say how the owner replaces the decision"
# A decision that a later entry replaces, recorded after the triage named
# it, no longer stands: the fix session starts (review 08 of Issue 363, M1).
cp "$tmp/decisions-body.md" "$tmp/decisions-replaced.md"
printf '%s\n' "3. 2026-01-04 (@owner-login, [source](https://github.com/o/r/issues/1#issuecomment-5)): Replaces decision 2. Migrate after all." >>"$tmp/decisions-replaced.md"
repo="$(setup_repo departure-replaced)"
edit_triage "$repo" '.decisions[0].owner_decision = 2'
MOCK_ISSUE_BODY="$tmp/decisions-replaced.md" run_apply "$repo" y "$triage" || {
  cat "$repo.out" >&2
  fail "a fix stopped for an owner decision that a later entry replaces"
}
[[ -e "$repo.log" ]] || fail "no agent was started for a fix whose owner decision was replaced"
grep -Fq "Replaces decision 2. Migrate after all." "$repo.log" || fail "the fix session was not given the replacing decision"

# A block that cannot be used starts no fix session, naming the line; a body
# too long for an argument still passes the block.
write_unusable_decisions "$tmp"
repo="$(setup_repo decisions-malformed)"
if MOCK_ISSUE_BODY="$tmp/decisions-malformed.md" run_apply "$repo" y "$triage"; then
  fail "a triage was applied with a block of owner decisions that holds a line that is no entry"
fi
[[ ! -e "$repo.log" ]] || fail "an agent was started with a malformed block of owner decisions"
grep -Fq 'line 6 of the body of Issue #13, in the block "## Owner decisions", is neither a numbered entry' "$repo.out" &&
  grep -Fq "No implementation agent was started" "$repo.out" ||
  fail "the malformed block of owner decisions was not reported with its line: $(cat "$repo.out")"
repo="$(setup_repo decisions-long)"
MOCK_ISSUE_BODY="$tmp/decisions-long.md" run_apply "$repo" y "$triage" || {
  cat "$repo.out" >&2
  fail "applying a triage of an Issue with a long body and owner decisions failed"
}
grep -Fq "## Owner decisions on Issue #13" "$repo.log" && grep -Fq "DECISION-TOKEN-1" "$repo.log" ||
  fail "the owner's decisions of a long Issue body did not reach the fix session"

# Declining, and a triage without FIX_NOW findings, start no agent.
repo="$(setup_repo decline)"
run_apply "$repo" n "$triage" || fail "declined apply returned an error"
[[ ! -e "$repo.log" ]] || fail "an agent was started after declining"

repo="$(setup_repo nothing-to-fix)"
jq '.verdict = "PASS_WITH_MINOR_FINDINGS" | del(.findings[0])' "$repo/$review" >"$repo/$review.tmp"
mv "$repo/$review.tmp" "$repo/$review"
edit_triage "$repo" '.review_verdict = "PASS_WITH_MINOR_FINDINGS" | del(.decisions[0])'
run_apply "$repo" y "$triage" || fail "a triage without FIX_NOW findings returned an error"
[[ ! -e "$repo.log" ]] || fail "an agent was started without FIX_NOW findings"

# An invalid line of a role that the fix session does not start is refused
# with its line before the triage implementer is resolved.
repo="$(setup_repo invalid-config)"
printf 'triage-implementer: codex model-i\nreviewer@high: copilot nope\n' >"$repo/.agents/agents.conf"
expect_rejected "$repo" "a level line of the reviewer names an unsupported provider" "$triage"
grep -Fq "unsupported agent 'copilot' for role 'reviewer@high' on line 2 of" "$repo.out" || fail "the invalid line of the reviewer was not named: $(cat "$repo.out")"
printf 'triage-implementer: codex model-i\nreviewer@high: claude --fallback\n' >"$repo/.agents/agents.conf"
expect_rejected "$repo" "a level line of the reviewer names an invalid model" "$triage"
grep -Fq "for role 'reviewer@high' on line 2 of" "$repo.out" || fail "the invalid model of the reviewer was not named: $(cat "$repo.out")"

# opencode takes no writing role (Issue 359): a triage-implementer that
# resolves to opencode, by its plain line or at only one risk level, or by
# --agent, is refused before any session, with the role and the line.
repo="$(setup_repo opencode-writer)"
printf 'triage-implementer: opencode ollama/qwen3-coder:30b\nreviewer: opencode ollama/qwen3:8b\n' >"$repo/.agents/agents.conf"
expect_rejected "$repo" "the triage-implementer is opencode" "$triage"
grep -Fq "the role 'triage-implementer' writes to the project, and line 1 ('triage-implementer: opencode ollama/qwen3-coder:30b') of .agents/agents.conf gives it to opencode." "$repo.out" &&
  grep -Fq "does not run the model that .agents/agents.conf configures" "$repo.out" ||
  fail "the opencode triage-implementer was not refused with the role, the line, and the reason: $(cat "$repo.out")"
printf 'triage-implementer: codex model-i\ntriage-implementer@high: opencode ollama/m\n' >"$repo/.agents/agents.conf"
expect_rejected "$repo" "the triage-implementer is opencode at one level" "$triage"
grep -Fq "the role 'triage-implementer' writes to the project, and line 2 ('triage-implementer@high: opencode ollama/m') of .agents/agents.conf gives it to opencode." "$repo.out" ||
  fail "the opencode triage-implementer at one level was not refused: $(cat "$repo.out")"
printf 'triage-implementer: codex model-i\n' >"$repo/.agents/agents.conf"
expect_rejected "$repo" "--agent opencode for the triage-implementer" "$triage" --agent opencode --model ollama/m
grep -Fq -- "--agent opencode is given for the role 'triage-implementer', which writes to the project." "$repo.out" ||
  fail "--agent opencode for the triage-implementer was not refused: $(cat "$repo.out")"
# --agent claude or codex comes before the opencode lines, so the fixes run
# with that agent.
for provider in claude codex; do
  repo="$(setup_repo "opencode-override-$provider")"
  printf 'triage-implementer: opencode ollama/m\ntriage-implementer@high: opencode ollama/m\n' >"$repo/.agents/agents.conf"
  git -C "$repo" commit -qam "opencode triage-implementer"
  record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
  run_apply "$repo" y "$triage" --agent "$provider" --model "model-$provider" || {
    cat "$repo.out" >&2
    fail "applying a triage with --agent $provider over an opencode triage-implementer failed"
  }
  grep -Fq -- "--model model-$provider" "$repo.log" ||
    fail "the triage-implementer was not $provider with its model: $(cat "$repo.log")"
done

# Unapproved, mismatching, or misplaced triage artifacts are rejected.
repo="$(setup_repo unapproved)"
edit_triage "$repo" 'del(.approved_at)'
expect_rejected "$repo" "the triage is not approved" "$triage"

# An edited artifact cannot weaken a decision: the stored triage is checked
# with the same rules as the triage agent's output.
repo="$(setup_repo critical-accepted)"
edit_triage "$repo" '.decisions[0].decision = "ACCEPT"'
expect_rejected "$repo" "a Critical finding is not FIX_NOW" "$triage"

repo="$(setup_repo no-followup-issue)"
edit_triage "$repo" '.decisions[1].followup.issue_number = null | .decisions[1].followup.issue_url = null'
expect_rejected "$repo" "a deferred finding has no follow-up Issue" "$triage"

repo="$(setup_repo no-rationale)"
edit_triage "$repo" '.decisions[0].rationale = ""'
expect_rejected "$repo" "a decision has no rationale" "$triage"

repo="$(setup_repo invalid-review)"
jq '.findings[0].evidence = ""' "$repo/$review" >"$repo/$review.tmp"
mv "$repo/$review.tmp" "$repo/$review"
expect_rejected "$repo" "the source review is invalid" "$triage"

# Script-owned fields of stored artifacts are constrained, so they cannot be
# used as paths or contradict the review.
repo="$(setup_repo unsafe-id)"
jq '.findings[2].id = "../S1"' "$repo/$review" >"$repo/$review.tmp"
mv "$repo/$review.tmp" "$repo/$review"
expect_rejected "$repo" "a finding id is not a script-assigned identifier" "$triage"

repo="$(setup_repo bad-round)"
jq '.round = 1.5' "$repo/$review" >"$repo/$review.tmp"
mv "$repo/$review.tmp" "$repo/$review"
expect_rejected "$repo" "the review round is not a positive integer" "$triage"

repo="$(setup_repo bad-issue-reference)"
edit_triage "$repo" '.decisions[1].followup.issue_number = -0.5 | .decisions[1].followup.issue_url = "not an issue"'
expect_rejected "$repo" "a follow-up Issue reference is invalid" "$triage"

repo="$(setup_repo missing-metadata)"
edit_triage "$repo" 'del(.triage) | del(.decisions[2].followup)'
expect_rejected "$repo" "triage metadata and a required field are missing" "$triage"

repo="$(setup_repo copied-title)"
edit_triage "$repo" '.decisions[0].title = "Something else"'
expect_rejected "$repo" "the triage misstates a finding of the review" "$triage"

repo="$(setup_repo unknown-finding)"
edit_triage "$repo" '.decisions[0].finding_id = "C9"'
expect_rejected "$repo" "a decision does not map to the review" "$triage"

repo="$(setup_repo undecided-finding)"
edit_triage "$repo" 'del(.decisions[2])'
expect_rejected "$repo" "a finding of the review has no decision" "$triage"

repo="$(setup_repo other-issue)"
edit_triage "$repo" '.issue = 99'
expect_rejected "$repo" "triage and review reference different Issues" "$triage"

repo="$(setup_repo missing-review)"
rm "$repo/$review"
expect_rejected "$repo" "the source review is missing" "$triage"

repo="$(setup_repo wrong-branch)"
git -C "$repo" switch -q -c feature/14-other
expect_rejected "$repo" "the branch belongs to another Issue" "$triage"

repo="$(setup_repo preconditions)"
printf '# report\n' >"$repo/.agents/triage/report.md"
expect_rejected "$repo" "the input is the generated report" ".agents/triage/report.md"
expect_rejected "$repo" "the triage does not exist" ".agents/triage/missing.json"
expect_rejected "$repo" "the agent is unsupported" "$triage" --agent copilot --model model-x

# Fixes apply only to the reviewed content; a stale review is refused.
repo="$(setup_repo stale)"
printf 'changed after the review\n' >>"$repo/AGENTS.md"
expect_rejected "$repo" "the review is stale" "$triage"
grep -Fq "stale" "$repo.out" || fail "a stale review was not reported as stale"

# A failing agent is reported after verification still ran.
repo="$(setup_repo agent-fails)"
if MOCK_AGENT_EXIT=7 run_apply "$repo" y "$triage"; then
  fail "a failed implementation agent returned success"
fi
grep -Fq "== Verification summary ==" "$repo.out" || fail "verification did not run after a failed agent"

# An agent that changes or removes the protected artifacts is rejected.
repo="$(setup_repo edits-triage)"
if MOCK_AGENT_ACTION="chmod 600 '$repo/$triage'" run_apply "$repo" y "$triage" --agent claude --model model-c; then
  fail "a changed triage artifact returned success"
fi
grep -Fq -- "--permission-mode acceptEdits --model model-c" "$repo.log" ||
  fail "overridden Claude agent was not started write-capable with its model"

repo="$(setup_repo deletes-review)"
if MOCK_AGENT_ACTION="rm '$repo/$review'" run_apply "$repo" y "$triage"; then
  fail "a deleted review artifact returned success"
fi

# When the agent verified exactly the content it leaves behind, the script
# does not verify it again. Each run leaves one line in an ignored file.
verification_runs() {
  grep -c . "$1/verify-count.log" 2>/dev/null || true
}

setup_counting_repo() {
  local repo

  repo="$(setup_repo "$1")"
  printf '*.log\n.agents/verification/\n' >"$repo/.gitignore"
  printf 'count: echo run >>verify-count.log\n' >"$repo/scripts/verify.conf"
  git -C "$repo" add -A
  git -C "$repo" commit -qm "Count verification runs"
  record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
  printf '%s\n' "$repo"
}

repo="$(setup_counting_repo session-verified)"
MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt' && (cd '$repo' && ./scripts/verify.sh >/dev/null)" \
  run_apply "$repo" y "$triage" || {
  cat "$repo.out" >&2
  fail "applying fixes that the agent verified failed"
}
[[ "$(verification_runs "$repo")" -eq 1 ]] || fail "the script verified again what the agent had verified"
grep -Fq "already passed" "$repo.out" || fail "the reused verification was not reported"

# The trust contract: an unattended fix session's own verification records
# the origin agent-session, and the script reuses it neither without the
# trusted passes of a run nor with a list that lacks it; it verifies itself.
for list in none empty; do
  repo="$(setup_counting_repo "session-verified-unattended-$list")"
  printf '.agents/run/\n' >>"$repo/.gitignore"
  git -C "$repo" commit -qam "Ignore the run files"
  record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
  (
    [[ "$list" == none ]] || export VERIFY_TRUSTED_TREES=""
    MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt' && (cd '$repo' && ./scripts/verify.sh >/dev/null)" \
      run_apply "$repo" "" "$triage" --unattended
  ) || {
    cat "$repo.out" >&2
    fail "applying unattended fixes that the agent verified failed ($list list)"
  }
  [[ "$(verification_runs "$repo")" -eq 2 ]] || fail "the script reused the pass of an unattended agent session ($list list)"
  grep -Fqx "origin: script" "$repo/.agents/verification/passed" || fail "the pass of apply-triage.sh does not name the script as its origin ($list list)"
done

# A change after the agent's run, or no run at all, is verified by the script.
repo="$(setup_counting_repo session-changed-after)"
MOCK_WRITE_ACTION="(cd '$repo' && ./scripts/verify.sh >/dev/null) && printf 'fixed later\n' >>'$repo/feature.txt'" \
  run_apply "$repo" y "$triage" || fail "applying fixes changed after the agent's verification failed"
[[ "$(verification_runs "$repo")" -eq 2 ]] || fail "content changed after the agent's verification was not verified again"

repo="$(setup_counting_repo session-unverified)"
MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt'" run_apply "$repo" y "$triage" ||
  fail "applying unverified fixes failed"
[[ "$(verification_runs "$repo")" -eq 1 ]] || fail "fixes that the agent did not verify were not verified"

# A record that does not match the content does not replace the verification.
repo="$(setup_repo mismatched-record)"
printf '.agents/verification/\n' >"$repo/.gitignore"
printf 'broken: false\n' >"$repo/scripts/verify.conf"
git -C "$repo" add -A
git -C "$repo" commit -qm "Break verification"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
if MOCK_WRITE_ACTION="mkdir -p '$repo/.agents/verification' && printf 'tree: 0123456789012345678901234567890123456789\nworkflow-tests: none\n' >'$repo/.agents/verification/passed'" \
  run_apply "$repo" y "$triage"; then
  fail "a record for other content replaced the verification"
fi
grep -Fq "FAIL  broken" "$repo.out" || fail "verification did not run for a record that does not match"

# A failing verification fails the run.
repo="$(setup_repo verification-fails)"
printf 'broken: false\n' >"$repo/scripts/verify.conf"
git -C "$repo" commit -qam "Break verification"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
if run_apply "$repo" y "$triage"; then
  fail "a failed verification returned success"
fi

# A missing prerequisite of the machine (status 78 of verify.sh and its
# ENVIRONMENT line) is passed on unchanged, apart from the status 4 of a
# failed verification, so that a caller does not repair the code for it.
repo="$(setup_repo environment-missing)"
fake_missing_prerequisite "$repo"
git -C "$repo" commit -qam "Lose a prerequisite"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
status=0
run_apply "$repo" y "$triage" || status=$?
[[ "$status" -eq 78 ]] || { cat "$repo.out" >&2; fail "a missing prerequisite did not end apply-triage.sh with status 78 ($status)"; }
grep -q '^ENVIRONMENT  faked-tool for this test — install faked-tool$' "$repo.out" || fail "the ENVIRONMENT line of verify.sh was not shown: $(cat "$repo.out")"

# --unattended asks nothing: the agent runs without a terminal, its final
# message is stored and shown, and the result is verified as usual.
repo="$(setup_repo unattended)"
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt'" \
  run_apply "$repo" "" "$triage" --unattended || {
  cat "$repo.out" >&2
  fail "applying fixes unattended failed"
}
if grep -Fq "Start a write-capable" "$repo.out"; then fail "an unattended run asked for confirmation"; fi
grep -Fq -- "exec --ignore-user-config" "$repo.log" || fail "the unattended fixes did not run without a terminal"
grep -Fq "This session is unattended" "$repo.log" || fail "the unattended agent was not told to ask nothing"
grep -Fq "Correctness regression" "$repo.log" || fail "the unattended agent was not given the FIX_NOW finding"
[[ "$(cat "$repo/.agents/run/13-fixes.md")" == "C1 is fixed." ]] || fail "the final message of the fixes was not stored"
grep -Fq "C1 is fixed." "$repo.out" || fail "the final message of the fixes was not shown"
grep -Fq "verification passed" "$repo.out" || fail "the unattended fixes were not verified"

# The completion record that the fix session leaves is checked before the
# verification, with the rules of the completion gate: a record that cites
# 'verify.sh --changed' as evidence goes back to the agent, with the errors,
# in one session that corrects it; a record that is still invalid stops the
# script before the review, and so does one of an interactive session.
completion_record_json() {
  printf '{"schema": "completion/v1", "status": "complete", "criteria": [{"criterion": "./scripts/verify.sh --all passes", "status": "met", "evidence": "%s"}], "remaining": []}\n' "$1"
}
bad_record="$(completion_record_json "./scripts/verify.sh --changed passed")"
good_record="$(completion_record_json "the full verification of run-feature.sh after the session")"
repo="$(setup_repo record-corrected)"
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="mkdir -p '$repo/.agents/completion'
if [[ ! -e '$repo.sessions' ]]; then printf 'fixed\n' >>'$repo/feature.txt'; printf '%s\n' '$bad_record' >'$repo/.agents/completion/13.json'
else printf '%s\n' '$good_record' >'$repo/.agents/completion/13.json'; fi
echo session >>'$repo.sessions'" \
  run_apply "$repo" "" "$triage" --unattended || {
  cat "$repo.out" >&2
  fail "a fix session whose record was corrected failed"
}
[[ "$(grep -c . "$repo.sessions")" -eq 2 ]] || fail "the invalid record did not go back to the agent: $(cat "$repo.out")"
grep -Fq "cites a partial run of the checks" "$repo.out" || fail "the errors of the record were not shown: $(cat "$repo.out")"
grep -Fq "cites a partial run of the checks" "$repo.log" || fail "the correcting session was not given the errors"
grep -Fq "verification passed" "$repo.out" || fail "the corrected fixes were not verified"
repo="$(setup_repo record-still-invalid)"
status=0
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="mkdir -p '$repo/.agents/completion'; printf 'fixed\n' >>'$repo/feature.txt'
printf '%s\n' '$bad_record' >'$repo/.agents/completion/13.json'; echo session >>'$repo.sessions'" \
  run_apply "$repo" "" "$triage" --unattended || status=$?
[[ "$status" -eq 1 ]] || fail "a record that stayed invalid did not stop the fixes ($status): $(cat "$repo.out")"
[[ "$(grep -c . "$repo.sessions")" -eq 2 ]] || fail "the record went back to the agent more than once"
grep -Fq "does not pass the completion gate" "$repo.out" || fail "the stop does not say why"
if grep -Fq "verification passed" "$repo.out"; then fail "the fixes were verified with an invalid record"; fi
repo="$(setup_repo record-interactive)"
status=0
MOCK_WRITE_ACTION="mkdir -p '$repo/.agents/completion'; printf 'fixed\n' >>'$repo/feature.txt'
printf '%s\n' '$bad_record' >'$repo/.agents/completion/13.json'; echo session >>'$repo.sessions'" \
  run_apply "$repo" y "$triage" || status=$?
[[ "$status" -eq 1 ]] || fail "an interactive session's invalid record did not stop the fixes ($status)"
[[ "$(grep -c . "$repo.sessions")" -eq 1 ]] || fail "an interactive session's record was given to another session"
grep -Fq "cites a partial run of the checks" "$repo.out" || fail "the interactive stop does not name the errors"
# A fix session that leaves no completion record is stopped the same way: the
# missing record goes back to the agent once before the verification.
repo="$(setup_repo record-missing)"
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="mkdir -p '$repo/.agents/completion'
if [[ ! -e '$repo.sessions' ]]; then printf 'fixed\n' >>'$repo/feature.txt'; rm -f '$repo/.agents/completion/13.json'
else printf '%s\n' '$good_record' >'$repo/.agents/completion/13.json'; fi
echo session >>'$repo.sessions'" \
  run_apply "$repo" "" "$triage" --unattended || fail "a fix session whose missing record was written failed: $(cat "$repo.out")"
[[ "$(grep -c . "$repo.sessions")" -eq 2 ]] || fail "the missing record did not go back to the agent: $(cat "$repo.out")"
grep -Fq "there is no completion record" "$repo.out" || fail "the missing record was not named: $(cat "$repo.out")"
repo="$(setup_repo record-missing-still)"
status=0
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt'; rm -f '$repo/.agents/completion/13.json'; echo session >>'$repo.sessions'" \
  run_apply "$repo" "" "$triage" --unattended || status=$?
[[ "$status" -eq 1 ]] || fail "a record that stayed missing did not stop the fixes ($status): $(cat "$repo.out")"
[[ "$(grep -c . "$repo.sessions")" -eq 2 ]] || fail "the missing record went back to the agent more than once"
if grep -Fq "verification passed" "$repo.out"; then fail "the fixes were verified without a completion record"; fi
repo="$(setup_repo record-valid)"
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="mkdir -p '$repo/.agents/completion'; printf 'fixed\n' >>'$repo/feature.txt'
printf '%s\n' '$good_record' >'$repo/.agents/completion/13.json'; echo session >>'$repo.sessions'" \
  run_apply "$repo" "" "$triage" --unattended || fail "a fix session with a valid record failed: $(cat "$repo.out")"
[[ "$(grep -c . "$repo.sessions")" -eq 1 ]] || fail "a valid record was given to another session"
# A protected artifact that the first session changed stops the fixes with
# status 5, also when its record does not pass the gate: apply-triage.sh keeps
# the first session's result before any later session (agent_run resets
# AGENT_ARTIFACTS_CHANGED, lib/agent.sh), and no correcting session starts
# after such a change, so none can hide it. The test pins that invariant:
# one session, status 5.
repo="$(setup_repo record-protected-first)"
status=0
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="mkdir -p '$repo/.agents/completion'
if [[ ! -e '$repo.sessions' ]]; then printf 'fixed\n' >>'$repo/feature.txt'; printf 'changed\n' >>'$repo/$review'; printf '%s\n' '$bad_record' >'$repo/.agents/completion/13.json'
else printf '%s\n' '$good_record' >'$repo/.agents/completion/13.json'; fi
echo session >>'$repo.sessions'" \
  run_apply "$repo" "" "$triage" --unattended || status=$?
[[ "$status" -eq 5 ]] || fail "a protected artifact changed by the first session did not stop the fixes ($status): $(cat "$repo.out")"
grep -Fq "may only read" "$repo.out" || fail "the stop does not name the changed protected artifact: $(cat "$repo.out")"
[[ "$(grep -c . "$repo.sessions")" -eq 1 ]] || fail "a session that changed a protected artifact was followed by a correcting session"
# A protected artifact that the correcting session changes stops the fixes
# as well: its result is checked after it, as the first session's is before.
repo="$(setup_repo record-protected-correction)"
status=0
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="mkdir -p '$repo/.agents/completion'
if [[ ! -e '$repo.sessions' ]]; then printf 'fixed\n' >>'$repo/feature.txt'; printf '%s\n' '$bad_record' >'$repo/.agents/completion/13.json'
else printf '%s\n' '$good_record' >'$repo/.agents/completion/13.json'; printf 'changed\n' >>'$repo/$review'; fi
echo session >>'$repo.sessions'" \
  run_apply "$repo" "" "$triage" --unattended || status=$?
[[ "$status" -eq 5 ]] || fail "a protected artifact changed by the correcting session did not stop the fixes ($status): $(cat "$repo.out")"
[[ "$(grep -c . "$repo.sessions")" -eq 2 ]] || fail "the invalid record did not go to a correcting session"
grep -Fq "may only read" "$repo.out" || fail "the stop does not name the artifact the correcting session changed: $(cat "$repo.out")"

# --checks verifies the result with only the named groups, a partial check
# that records nothing, and tells the agent to run only them.
repo="$(setup_repo partial-checks)"
printf 'count: echo run >>verify-count.log\nfast [fast]: echo fast >>verify-fast.log\n' >"$repo/scripts/verify.conf"
git -C "$repo" commit -qam "Groups of checks"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt'" \
  run_apply "$repo" "" "$triage" --unattended --checks fast || {
  cat "$repo.out" >&2
  fail "applying fixes on a partial check failed"
}
[[ ! -e "$repo/verify-count.log" ]] || fail "a partial check ran a check outside its groups"
[[ "$(grep -c . "$repo/verify-fast.log")" -eq 1 ]] || fail "the partial check did not run its group"
[[ ! -e "$repo/.agents/verification/passed" ]] || fail "a partial check recorded a passed verification"
grep -Fq "verify.sh --only fast" "$repo.log" || fail "the agent was not told to run only the groups"
grep -Fq "not a verification" "$repo.log" || fail "the agent was not told that a partial run is not a verification"
grep -Fq "partial check of the groups fast passed (not a verification)" "$repo.out" || fail "the partial check was reported as a verification"
printf 'count: echo run >>verify-count.log\nfast [fast]: false\n' >"$repo/scripts/verify.conf"
git -C "$repo" commit -qam "A failing group"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
status=0
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt'" \
  run_apply "$repo" "" "$triage" --unattended --checks fast || status=$?
[[ "$status" -eq 4 ]] || fail "a failing partial check did not exit with the status of a failed verification ($status)"
if run_apply "$repo" "" "$triage" --unattended --checks "Fast"; then fail "a group name with a capital was accepted"; fi

# --caller-verifies runs no verification after the session: run-feature.sh
# makes the full verification itself before the next round. The agent is
# told to run the targeted check instead; the flag excludes --checks.
repo="$(setup_counting_repo caller-verifies)"
printf '.agents/run/\n' >>"$repo/.gitignore"
printf 'broken: false\n' >>"$repo/scripts/verify.conf"
git -C "$repo" commit -qam "A check that would fail"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
MOCK_OUTPUT="C1 is fixed." MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt'" \
  run_apply "$repo" "" "$triage" --unattended --caller-verifies || {
  cat "$repo.out" >&2
  fail "applying fixes that the caller verifies failed"
}
[[ "$(verification_runs "$repo")" -eq 0 ]] || fail "apply-triage.sh verified although the caller verifies"
[[ ! -e "$repo/.agents/verification/passed" ]] || fail "apply-triage.sh recorded a pass although it verified nothing"
grep -Fq "the caller verifies the result (--caller-verifies)" "$repo.out" || fail "the deferred verification was not reported: $(cat "$repo.out")"
grep -Fq "verify.sh --changed" "$repo.log" || fail "the unattended agent was not told to run the targeted check"
grep -Fq "Do not run the full ./scripts/verify.sh" "$repo.log" || fail "the unattended agent was not told to leave the full verification"
if run_apply "$repo" "" "$triage" --unattended --caller-verifies --checks fast; then fail "--caller-verifies was combined with --checks"; fi

# A handoff note, which may hold your answer to an earlier question, is named
# to the agent; without a note nothing is said about one.
if grep -Fq ".agents/handoffs/13.md" "$repo.log"; then fail "a handoff note that does not exist was named"; fi
repo="$(setup_repo with-note)"
printf '.agents/handoffs/\n' >>"$repo/.gitignore"
mkdir -p "$repo/.agents/handoffs"
printf 'Answer: use JSON.\n' >"$repo/.agents/handoffs/13.md"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt'" run_apply "$repo" y "$triage" || fail "applying fixes with a handoff note failed"
grep -Fq "There is a handoff note: .agents/handoffs/13.md" "$repo.log" || fail "the handoff note was not named to the agent"

# The agent is told where its checks go (#292, #425): checks[] of the
# completion record, with the triage file name. The script names a finding
# returned without a fix, or without a check, as still FIX_NOW.
grep -Fq "Record the check of each finding in checks[] of the completion record" "$repo.log" ||
  fail "the agent was not told where its checks go"
grep -Fq "'feature-13-apply-test-review-01-triage.json'" "$repo.log" || fail "the agent was not told the name of the triage"
grep -Fq -- "- C1: no check recorded" "$repo.out" || fail "a finding without a check was not named: $(cat "$repo.out")"
grep -Fq "These findings stay FIX_NOW" "$repo.out" || fail "a finding without a check was not said to stay open"
# check_action <repo> <triage-name> <value> <evidence>: the fix session adds
# one check to the completion record.
check_action() {
  printf "jq --arg t '%s' --arg v '%s' --arg e '%s' '.checks = [{triage: \$t, finding: \"C1\", value: \$v, evidence: \$e}]' '%s/.agents/completion/13.json' >'%s.record' && mv '%s.record' '%s/.agents/completion/13.json'" \
    "$2" "$3" "$4" "$1" "$1" "$1" "$1"
}
for value in refuted not_reproduced not_executable; do
  repo="$(setup_repo "returned-$value")"
  record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
  MOCK_WRITE_ACTION="$(check_action "$repo" feature-13-apply-test-review-01-triage.json "$value" "ran the reproduction")" \
    run_apply "$repo" y "$triage" || fail "applying fixes with a returned finding failed"
  grep -Fq "Returned to the triage" "$repo.out" || fail "a $value finding was not returned to the triage"
  grep -Fq -- "- C1: $value — ran the reproduction" "$repo.out" || fail "the $value check was not shown"
  grep -Fq "These findings stay FIX_NOW" "$repo.out" || fail "a $value finding was not said to stay FIX_NOW"
  grep -Fq "./scripts/triage-review.sh" "$repo.out" || fail "the existing triage step was not named for a $value finding"
done
# A fixed finding, with its evidence, is resolved; a check of another triage
# counts for nothing, and neither does a line in the old form in the handoff
# note.
repo="$(setup_repo checked-fixed)"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
MOCK_WRITE_ACTION="$(check_action "$repo" feature-13-apply-test-review-01-triage.json fixed "tests/a-test.sh passes")" \
  run_apply "$repo" y "$triage" || fail "applying a fixed finding failed"
grep -Fq -- "- C1: fixed — tests/a-test.sh passes" "$repo.out" || fail "the fixed check was not shown"
if grep -Fq "These findings stay FIX_NOW" "$repo.out"; then fail "a fixed finding was said to stay open"; fi
repo="$(setup_repo checked-elsewhere)"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
MOCK_WRITE_ACTION="$(check_action "$repo" feature-13-apply-test-review-02-triage.json fixed "tests/a-test.sh passes")" \
  run_apply "$repo" y "$triage" || fail "applying with a check of another triage failed"
grep -Fq -- "- C1: no check recorded" "$repo.out" || fail "a check of another triage counted for this one"
repo="$(setup_repo checked-in-note)"
printf '.agents/handoffs/\n' >>"$repo/.gitignore"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
MOCK_WRITE_ACTION="mkdir -p '$repo/.agents/handoffs' && printf '## Triage feature-13-apply-test-review-01-triage.json\n- C1: fixed — tests/a-test.sh passes\n' >'$repo/.agents/handoffs/13.md'" \
  run_apply "$repo" y "$triage" || fail "applying with a check in the handoff note failed"
grep -Fq -- "- C1: no check recorded" "$repo.out" || fail "a check line in the handoff note counted as a check"

# Without the option, no answer still means that nothing starts.
repo="$(setup_repo no-answer)"
run_apply "$repo" "" "$triage" || fail "declining by an empty answer returned an error"
[[ ! -e "$repo.log" ]] || fail "an agent started without confirmation"

# An agent that reports it needs the human stops the run with status 3.
repo="$(setup_repo blocked)"
status=0
MOCK_OUTPUT="BLOCKED: fixing C1 needs a decision about the data format" \
  run_apply "$repo" "" "$triage" --unattended || status=$?
[[ "$status" -eq 3 ]] || fail "blocked unattended fixes exited with $status instead of 3"
grep -Fq "needs you: fixing C1 needs a decision about the data format" "$repo.out" ||
  fail "the reason of the blocked fixes was not reported"

# A failed unattended agent is a failure, not a blocked one.
repo="$(setup_repo unattended-fails)"
status=0
MOCK_WRITE_EXIT=6 run_apply "$repo" "" "$triage" --unattended || status=$?
[[ "$status" -eq 6 ]] || fail "failed unattended fixes exited with $status instead of 6"
status=0
MOCK_WRITE_EXIT=3 run_apply "$repo" "" "$triage" --unattended || status=$?
[[ "$status" -eq 1 ]] || fail "an agent that failed with status 3 was reported as blocked ($status)"

# A blocked run also says when the content no longer verifies.
repo="$(setup_repo blocked-unverified)"
status=0
MOCK_OUTPUT="BLOCKED: undecided" MOCK_WRITE_ACTION="rm '$repo/AGENTS.md'" \
  run_apply "$repo" "" "$triage" --unattended || status=$?
[[ "$status" -eq 3 ]] || fail "blocked fixes that fail verification exited with $status instead of 3"
grep -Fq "verification also failed" "$repo.out" || fail "a blocked run did not report the failed verification"

# The stored final message and the session log may not end up in the feature.
repo="$(setup_repo not-ignored)"
rm "$repo/.gitignore"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
if run_apply "$repo" "" "$triage" --unattended; then fail "unattended fixes ran although .agents/run/ is not ignored"; fi
grep -Fq "does not ignore .agents/run/" "$repo.out" || fail "the missing ignore rule was not named"
[[ ! -e "$repo.log" ]] || fail "an agent started although .agents/run/ is not ignored"

# --continue takes up only a session of this triage that was started and
# left unfinished; any other stale review is refused, with or without it.
repo="$(setup_repo continue-without-session)"
printf '.agents/run/\n' >>"$repo/.gitignore"
git -C "$repo" commit -qam "Ignore the run files"
record_reviewed_tree "$repo" "$repo/$review" "$repo/$triage"
printf 'changed by hand\n' >>"$repo/AGENTS.md"
if run_apply "$repo" y "$triage" --continue; then fail "--continue was accepted without an unfinished session"; fi
grep -Fq "found no unfinished fix session" "$repo.out" || fail "the missing session was not reported"
[[ ! -e "$repo.log" ]] || fail "an agent started for --continue without an unfinished session"

mkdir -p "$repo/.agents/run"
printf '.agents/triage/another-triage.json\n' >"$repo/.agents/run/13-fixes-started"
if run_apply "$repo" y "$triage" --continue; then fail "--continue was accepted for the session of another triage"; fi

# The mark must also hold the review and the triage as they are: a session is
# not continued on a review or a triage that changed since it started.
printf '%s\n%s\n%s\n' "$triage" "0000000000000000000000000000000000000000" "$(git -C "$repo" hash-object "$repo/$triage")" \
  >"$repo/.agents/run/13-fixes-started"
if run_apply "$repo" y "$triage" --continue; then fail "--continue was accepted although the review changed since the session started"; fi
[[ ! -e "$repo.log" ]] || fail "an agent started on a review that changed since the session started"

printf '%s\n%s\n%s\n' "$triage" "$(git -C "$repo" hash-object "$repo/$review")" "$(git -C "$repo" hash-object "$repo/$triage")" \
  >"$repo/.agents/run/13-fixes-started"
MOCK_WRITE_ACTION="printf 'fixed\n' >>'$repo/feature.txt'" run_apply "$repo" y "$triage" --continue || {
  cat "$repo.out" >&2
  fail "continuing an interrupted fix session failed"
}
grep -Fq "You are continuing a fix session that was interrupted" "$repo.log" || fail "the continued session was not told that it continues"
grep -Fq "Correctness regression" "$repo.log" || fail "the continued session lost its FIX_NOW scope"
[[ ! -e "$repo/.agents/run/13-fixes-started" ]] || fail "the mark was kept after the continued session finished"

echo "apply-triage tests passed"
