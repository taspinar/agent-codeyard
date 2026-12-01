#!/usr/bin/env bash

set -euo pipefail

# Run as on CI: without the user's global or system Git configuration, so a
# test cannot depend on a local Git identity or setting.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

source_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/review-feature-test.XXXXXX")"

cleanup() {
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() {
  echo "review-feature test failed: $*" >&2
  exit 1
}

mkdir -p "$tmp/bin"

cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-} ${2:-}" == "auth status" ]]; then
  exit "${MOCK_GH_AUTH_EXIT:-0}"
fi
# The body, for the owner's decisions: MOCK_ISSUE_BODY, a file, or the body
# of the Issue below.
if [[ "${1:-} ${2:-}" == "issue view" && "$*" == *"--json body "* ]]; then
  if [[ -n "${MOCK_ISSUE_BODY:-}" ]]; then cat "$MOCK_ISSUE_BODY"; else printf 'The marker file must exist.\n'; fi
  exit 0
fi
if [[ "${1:-} ${2:-}" == "issue view" ]]; then
  # The trusted passes this child of review-feature.sh was given.
  [[ -z "${MOCK_GH_ENV:-}" ]] || printf 'VERIFY_TRUSTED_TREES=%s\n' "${VERIFY_TRUSTED_TREES-unset}" >>"$MOCK_GH_ENV"
  printf 'Title: Test feature\n\nThe marker file must exist.\n'
  exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == repos/*/comments ]]; then
  exec "$(dirname "$0")/gh-comments" "$@"
fi
echo "Unexpected gh invocation: $*" >&2
exit 1
GH

source "$source_root/tests/lib-fakes.sh"
make_fake_agents "$tmp/bin"
chmod +x "$tmp/bin/gh"

finding() {
  printf '{"severity": "%s", "title": "%s", "evidence": "marker.txt:1", "impact": "The marker is never read.", "recommendation": "Read the marker."}' "$1" "$2"
}
valid_result="{\"architecture_impact\": {\"level\": \"minor\", \"rationale\": \"Stays within the accepted architecture.\", \"checked_against\": []}, \"verdict\": \"CHANGES_REQUIRED\", \"limitations\": \"Tests were not run.\", \"findings\": [$(finding minor "Marker name is vague"), $(finding major "Marker content is unchecked")]}"
# A verdict that does not follow from the findings.
inconsistent_result="{\"architecture_impact\": {\"level\": \"minor\", \"rationale\": \"Stays within the accepted architecture.\", \"checked_against\": []}, \"verdict\": \"CHANGES_REQUIRED\", \"limitations\": \"\", \"findings\": [$(finding minor "Marker name is vague")]}"
export MOCK_OUTPUT="$valid_result"

# Creates a repository on feature/7-marker with one committed, one modified,
# and one untracked file relative to main.
setup_repo() {
  local repo="$tmp/$1"

  mkdir -p "$repo"
  copy_workflow "$repo"
  printf 'reviewer: claude model-r\n' >"$repo/.agents/agents.conf"
  printf 'base content\n' >"$repo/feature.txt"
  mkdir -p "$repo/docs"
  printf '*.log\n.agents/verification/\n' >"$repo/.gitignore"
  # Each verification run leaves one line in an ignored file.
  printf 'count: echo run >>verify-count.log\n' >"$repo/scripts/verify.conf"
  printf 'tracked although ignored\n' >"$repo/tracked.log"

  git -C "$repo" init -q -b main
  git -C "$repo" config user.name "Review Test"
  git -C "$repo" config user.email "review-test@example.com"
  git -C "$repo" add .
  git -C "$repo" add -f tracked.log
  git -C "$repo" commit -qm "Seed project"
  git -C "$repo" switch -q -c feature/7-marker
  printf 'committed change\n' >>"$repo/feature.txt"
  git -C "$repo" commit -qam "Committed feature work"
  printf 'uncommitted change\n' >>"$repo/feature.txt"
  printf 'untracked marker\n' >"$repo/marker.txt"

  printf '%s\n' "$repo"
}

# add_selected_skill <repo> <issue> [<digest>]: a project skill plain-labels
# and a plan of the Issue that selects it, at its digest or the one given.
add_selected_skill() {
  local dir="$1/.agents/project-skills/plain-labels"
  local digest

  mkdir -p "$dir" "$1/.agents/plans"
  printf '# Plain labels\n\nName a button after its action.\n' >"$dir/SKILL.md"
  printf 'origin: project\nfiles: SKILL.md\n' >"$dir/skill.conf"
  digest="$(cd "$1" && ./scripts/check-skills.sh --digest plain-labels)"
  printf 'origin: project\nfiles: SKILL.md\ndigest: %s\n' "$digest" >"$dir/skill.conf"
  printf '# Plan\n\n## Skills\n\n- plain-labels %s\n' "${3:-$digest}" >"$1/.agents/plans/$2-thing.md"
}

run_review() {
  local repo="$1"
  shift

  (
    cd "$repo"
    PATH="$tmp/bin:$ISOLATED_PATH" MOCK_AGENT_LOG="$repo.log" \
      ./scripts/review-feature.sh "$@"
  ) >"$repo.out" 2>&1
}

expect_no_review() {
  local repo="$1"
  local description="$2"
  shift 2

  if run_review "$repo" "$@"; then
    cat "$repo.out" >&2
    fail "expected failure: $description"
  fi
  if compgen -G "$repo/.agents/reviews/*" >/dev/null; then
    fail "a review was stored although: $description"
  fi
}

# expect_no_review_round <repo> <round> <description> [args...]: the review
# fails and stores no artifact of that round.
expect_no_review_round() {
  local repo="$1"
  local round="$2"
  local description="$3"
  shift 3

  if run_review "$repo" 7 "$@"; then
    cat "$repo.out" >&2
    fail "expected failure: $description"
  fi
  [[ ! -e "$repo/.agents/reviews/feature-7-marker-review-$(printf '%02d' "$round").json" ]] ||
    fail "a review was stored although: $description"
}

# The script stores the validated result as JSON with script-assigned finding
# identifiers and a generated report; the reviewer runs read-only and receives
# the Issue and the complete diff on standard input.
repo="$(setup_repo claude)"
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "review with the configured agent failed"
}
artifact="$repo/.agents/reviews/feature-7-marker-review-01"
[[ -f "$artifact.json" && -f "$artifact.md" ]] || fail "the script did not store the review and its report"
[[ "$(jq -c '[.issue, .round, .verdict, (.findings | map(.id))]' "$artifact.json")" == '[7,1,"CHANGES_REQUIRED",["MIN1","M1"]]' ]] ||
  fail "stored review lacks the Issue, round, verdict, or finding identifiers"
[[ "$(jq -r '.reviewed_tree | length' "$artifact.json")" -eq 40 ]] || fail "stored review lacks the reviewed tree"
grep -Fq "M1. Marker content is unchecked" "$artifact.md" || fail "generated report lacks a finding"
grep -Fq -- "--strict-mcp-config --permission-mode dontAsk --tools Read,Glob,Grep" "$repo.log" ||
  fail "Claude reviewer was not restricted to read tools"
grep -Fq -- "--json-schema" "$repo.log" || fail "Claude reviewer was not given the schema"
grep -Fq -- "--model model-r" "$repo.log" || fail "configured model was not passed to the reviewer"
grep -Fq "The marker file must exist." "$repo.log.stdin" || fail "Issue was not supplied to the reviewer"
for change in "+committed change" "+uncommitted change" "+untracked marker"; do
  grep -Fqx -- "$change" "$repo.log.stdin" || fail "diff supplied to the reviewer lacks: $change"
done
# The risk level of the feature, with its reasons, is told to the reviewer
# and stored in the review.
grep -Fq "## Risk level" "$repo.log.stdin" || fail "the reviewer was not told the risk level"
grep -Fq "The effective risk level of this feature is medium" "$repo.log.stdin" || fail "the reviewer was not given the level"
[[ "$(jq -r '.risk.level' "$artifact.json")" == "medium" ]] || fail "the risk level was not stored in the review"
[[ "$(jq '.risk.reasons | length' "$artifact.json")" -ge 1 ]] || fail "the stored risk level lacks its reasons"

# A second round is numbered and points the reviewer at the previous review,
# which is not part of the reviewed diff.
run_review "$repo" 7 --agent codex --model model-c || {
  cat "$repo.out" >&2
  fail "re-review with an overridden agent failed"
}
[[ "$(jq '.round' "$repo/.agents/reviews/feature-7-marker-review-02.json")" -eq 2 ]] || fail "re-review was not numbered"
grep -Fq "feature-7-marker-review-01.json" "$repo.log" || fail "re-review did not reference the previous review"
grep -Fq -- "--sandbox read-only" "$repo.log" || fail "Codex reviewer was not sandboxed read-only"
grep -Fq -- "--output-schema" "$repo.log" || fail "Codex reviewer was not given the schema"
if grep -Fq "Marker content is unchecked" "$repo.log.stdin"; then
  fail "previous review artifact was included in the reviewed diff"
fi

# opencode as the reviewer (Issue 357), from the line of agents.conf: a
# read-only session whose configuration denies every tool but reading, with
# the schema in its prompt; the answer is validated and stored as any other.
repo="$(setup_repo opencode)"
printf 'reviewer: opencode ollama/qwen3-coder:30b\n' >"$repo/.agents/agents.conf"
git -C "$repo" commit -qam "Configure opencode as the reviewer"
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review by opencode failed"
}
artifact="$repo/.agents/reviews/feature-7-marker-review-01"
[[ "$(jq -c '[.verdict, (.findings | map(.id))]' "$artifact.json")" == '["CHANGES_REQUIRED",["MIN1","M1"]]' ]] ||
  fail "the review by opencode was not stored: $(cat "$artifact.json")"
grep -Fqx "AGENT=opencode" "$repo.log" || fail "the configured opencode reviewer was not started"
grep -Fqx "ARGS=run --model ollama/qwen3-coder:30b --format json" "$repo.log" || fail "opencode did not get the configured model"
grep -Fq "Starting opencode (ollama/qwen3-coder:30b) with read-only permissions..." "$repo.out" || fail "the opencode reviewer was not announced"
[[ "$(jq -c '.permissions[0]' "$repo.log.config")" == '{"action":"*","resource":"*","effect":"deny"}' &&
  "$(jq -c '[.permissions[] | select(.effect == "allow") | .action]' "$repo.log.config")" == '["read","glob","grep"]' ]] ||
  fail "the opencode reviewer was not limited to reading: $(cat "$repo.log.config")"
grep -Fq "Answer with one JSON object that validates against this JSON Schema" "$repo.log.stdin" || fail "the opencode reviewer was not given the schema"
grep -Fq "The marker file must exist." "$repo.log.stdin" || fail "the Issue was not supplied to the opencode reviewer"
grep -Fqx -- "+untracked marker" "$repo.log.stdin" || fail "the diff was not supplied to the opencode reviewer"
# An answer that does not validate is retried once and then stores nothing,
# with the existing message.
repo="$(setup_repo opencode-invalid)"
printf 'reviewer: opencode ollama/qwen3-coder:30b\n' >"$repo/.agents/agents.conf"
git -C "$repo" commit -qam "Configure opencode as the reviewer"
MOCK_OUTPUT="The change looks fine to me." expect_no_review "$repo" "the opencode answer is not JSON" 7
[[ "$(grep -c '^AGENT=opencode' "$repo.log")" -eq 2 ]] || fail "an invalid opencode answer was not retried exactly once"
grep -Fq "Error: the reviewer's result is invalid. No review was stored." "$repo.out" ||
  fail "the invalid opencode answer did not fail with the existing message: $(cat "$repo.out")"

# The implementer's record raises the level the reviewer is told, and the
# reviewer sees why.
repo="$(setup_repo risk-claim)"
mkdir -p "$repo/.agents/completion"
printf '.agents/completion/\n' >>"$repo/.gitignore"
jq -n '{schema: "completion/v1", status: "complete", criteria: [{criterion: "x", status: "met", evidence: "y"}], remaining: [], risk: "high"}' \
  >"$repo/.agents/completion/7.json"
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review with a risk claim failed"
}
[[ "$(jq -r '.risk.level' "$repo/.agents/reviews/feature-7-marker-review-01.json")" == "high" ]] ||
  fail "the implementer's claim did not raise the level"
grep -Fq "recorded risk: high in the completion record" "$repo.log.stdin" ||
  fail "the reviewer was not told that the implementer raised the level"

# A review without findings is valid.
repo="$(setup_repo no-findings)"
MOCK_OUTPUT='{"architecture_impact": {"level": "minor", "rationale": "Stays within the accepted architecture.", "checked_against": []}, "verdict": "PASS", "limitations": "", "findings": []}' run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review without findings was rejected"
}
[[ "$(jq -c '[.verdict, (.findings | length)]' "$repo/.agents/reviews/feature-7-marker-review-01.json")" == '["PASS",0]' ]] ||
  fail "a review without findings was not stored as PASS"

# The criteria the reviewer could not confirm are stored in the artifact and
# named in the report; finish-feature.sh reads them from there.
repo="$(setup_repo unverified)"
MOCK_OUTPUT='{"architecture_impact": {"level": "minor", "rationale": "Stays within the accepted architecture.", "checked_against": []}, "verdict": "PASS", "limitations": "No staging account.", "unverified_criteria": [{"criterion": "The marker reaches staging", "reason": "No staging account."}], "findings": []}' run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review with an unverified criterion was rejected"
}
[[ "$(jq -c '.unverified_criteria' "$repo/.agents/reviews/feature-7-marker-review-01.json")" == '[{"criterion":"The marker reaches staging","reason":"No staging account."}]' ]] ||
  fail "the unverified criterion was not stored in the review"
grep -Fqx -- "- The marker reaches staging: No staging account." "$repo/.agents/reviews/feature-7-marker-review-01.md" ||
  fail "the report does not name the unverified criterion"

# A reviewer that changes or creates files is detected.
repo="$(setup_repo modify)"
MOCK_AGENT_ACTION="printf 'changed by the reviewer\n' >>'$repo/feature.txt'" \
  expect_no_review "$repo" "the reviewer modified a file" 7
grep -Fq "modified the working tree" "$repo.out" || fail "modification was not reported"

repo="$(setup_repo create)"
MOCK_AGENT_ACTION="printf 'created by the reviewer\n' >'$repo/reviewer-note.txt'" \
  expect_no_review "$repo" "the reviewer created a file" 7

# A reviewer that changes an earlier review artifact is detected, although
# artifacts are not part of the reviewed content.
repo="$(setup_repo modifies-artifact)"
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "the first review round failed"
}
earlier="$repo/.agents/reviews/feature-7-marker-review-01.json"
if MOCK_AGENT_ACTION="printf ' ' >>'$earlier'" run_review "$repo" 7; then
  fail "a reviewer that changed an earlier review artifact was accepted"
fi
[[ ! -e "$repo/.agents/reviews/feature-7-marker-review-02.json" ]] ||
  fail "a review was stored although the reviewer changed an earlier review artifact"

# A failed reviewer stores nothing.
repo="$(setup_repo agent-fails)"
MOCK_AGENT_EXIT=43 expect_no_review "$repo" "the reviewer failed" 7

# An invalid result is retried once: it is accepted when the retry is valid
# and rejected when it is not.
repo="$(setup_repo retry)"
MOCK_OUTPUT_FIRST="$inconsistent_result" run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a valid result after one invalid result was rejected"
}
[[ "$(grep -c '^AGENT=' "$repo.log")" -eq 2 ]] || fail "an invalid result was not retried exactly once"
[[ "$(grep -c 'previous result was rejected' "$repo.log")" -eq 1 ]] ||
  fail "the retry did not tell the reviewer why its result was rejected"
grep -Fq "requires a critical or major finding" "$repo.log" || fail "the retry prompt lacks the rejection reason"

# The reviewer may not supply script-owned fields or more than one result.
owned_fields_result="$(jq '. + {issue: 999} | .findings[0].id = "agent-id"' <<<"$valid_result")"
pass_result='{"architecture_impact": {"level": "minor", "rationale": "Stays within the accepted architecture.", "checked_against": []}, "verdict": "PASS", "limitations": "", "findings": []}'
minor_only_result="{\"architecture_impact\": {\"level\": \"minor\", \"rationale\": \"Stays within the accepted architecture.\", \"checked_against\": []}, \"verdict\": \"PASS_WITH_MINOR_FINDINGS\", \"limitations\": \"\", \"findings\": [$(finding minor "Marker name is vague")]}"

# One invalid result per rule, each derived from a valid result.
invalid_results=(
  "not json"
  "$pass_result $pass_result"
  '{"architecture_impact": {"level": "minor", "rationale": "Stays within the accepted architecture.", "checked_against": []}, "verdict": "PASS"}'
  "$owned_fields_result"
  "$inconsistent_result"
  "$(jq '.verdict = "APPROVED"' <<<"$valid_result")"
  "$(jq '.findings[0].severity = "blocker"' <<<"$valid_result")"
  "$(jq '.findings[1].evidence = " "' <<<"$valid_result")"
  "$(jq '.verdict = "PASS"' <<<"$minor_only_result")"
  "$(jq '.verdict = "PASS_WITH_MINOR_FINDINGS"' <<<"$valid_result")"
  "$(jq '.verdict = "PASS_WITH_MINOR_FINDINGS"' <<<"$pass_result")"
  # A feature review must classify the impact on the architecture, validly.
  "$(jq 'del(.architecture_impact)' <<<"$pass_result")"
  "$(jq '.architecture_impact.level = "small"' <<<"$pass_result")"
  "$(jq '.architecture_impact.rationale = " "' <<<"$pass_result")"
  "$(jq 'del(.architecture_impact.checked_against)' <<<"$pass_result")"
  "$(jq '.architecture_impact = "minor"' <<<"$pass_result")"
)
for index in "${!invalid_results[@]}"; do
  invalid_result="${invalid_results[$index]}"
  repo="$(setup_repo "invalid-$index")"
  MOCK_OUTPUT="$invalid_result" expect_no_review "$repo" "the result is invalid: $invalid_result" 7
  [[ "$(grep -c '^AGENT=' "$repo.log")" -eq 2 ]] || fail "an invalid result was not retried exactly once"
done

# From a subdirectory, the snapshot still contains tracked files that match an
# ignore rule, so they are not reviewed as deletions.
repo="$(setup_repo subdirectory)"
(
  cd "$repo/docs"
  PATH="$tmp/bin:$ISOLATED_PATH" MOCK_AGENT_LOG="$repo.log" ../scripts/review-feature.sh 7
) >"$repo.out" 2>&1 || {
  cat "$repo.out" >&2
  fail "review from a subdirectory failed"
}
if grep -Fq "tracked.log" "$repo.log.stdin"; then
  fail "an unchanged tracked file matching an ignore rule appeared in the reviewed diff"
fi

# The review starts only on content that passes verification, and records
# that. A pass for the same content is not run a second time.
verification_runs() {
  grep -c . "$1/verify-count.log" 2>/dev/null || true
}

# A report without its JSON is no round of this workflow: each round stores
# its JSON first. The review stops and names the file instead of numbering
# past it.
repo="$(setup_repo report-without-json)"
mkdir -p "$repo/.agents/reviews"
printf '# report\n' >"$repo/.agents/reviews/feature-7-marker-review-01.md"
expect_no_review_round "$repo" 2 "a round has a report but no JSON"
expect_no_review_round "$repo" 1 "a round has a report but no JSON"
grep -Fq "round 1 has a report but no JSON artifact: .agents/reviews/feature-7-marker-review-01.md" "$repo.out" ||
  fail "the refusal does not name the report without JSON: $(cat "$repo.out")"

repo="$(setup_repo verified)"
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review of verified content failed"
}
[[ "$(verification_runs "$repo")" -eq 1 ]] || fail "verification did not run once before the review"
review="$repo/.agents/reviews/feature-7-marker-review-01.json"
[[ "$(jq -r '.verification.status' "$review")" == "passed" ]] || fail "the review does not record the passed verification"
grep -Fq "Verification: passed for the reviewed tree" "${review%.json}.md" ||
  fail "the report does not show the verification"
run_review "$repo" 7 || fail "a second review of the same content failed"
[[ "$(verification_runs "$repo")" -eq 1 ]] || fail "verification ran again for unchanged content"
printf 'another change\n' >>"$repo/feature.txt"
run_review "$repo" 7 || fail "a review of changed content failed"
[[ "$(verification_runs "$repo")" -eq 2 ]] || fail "verification did not run again for changed content"

# The trust contract (lib/verification.sh). With --unattended and without
# the trusted passes of a run, the review reuses no recorded pass, also not
# one recorded for exactly this content: it runs the verification itself,
# and gives the tree of its pass to the scripts it starts (here gh), never
# to the reviewer, whose environment is marked as an agent session.
repo="$(setup_repo unattended-verified)"
(cd "$repo" && PATH="$tmp/bin:$ISOLATED_PATH" ./scripts/verify.sh >/dev/null 2>&1) || fail "the first verification failed"
[[ "$(verification_runs "$repo")" -eq 1 ]] || fail "the first verification did not run"
run_review "$repo" 7 || fail "a review at a terminal failed"
[[ "$(verification_runs "$repo")" -eq 1 ]] || fail "a review at a terminal did not reuse the pass, as before"
rm -f "$repo/.agents/reviews/"*
MOCK_GH_ENV="$repo.gh-env" MOCK_AGENT_ACTION='env >"$MOCK_AGENT_LOG.env"' run_review "$repo" 7 --unattended || {
  cat "$repo.out" >&2
  fail "an unattended review failed"
}
[[ "$(verification_runs "$repo")" -eq 2 ]] || fail "an unattended review without a list reused a recorded pass"
tree="$(sed -n 's/^tree: //p' "$repo/.agents/verification/passed")"
grep -Fqx "origin: script" "$repo/.agents/verification/passed" || fail "the pass of review-feature.sh does not name the script as its origin"
grep -Fqx "VERIFY_TRUSTED_TREES=$tree" "$repo.gh-env" || fail "review-feature.sh did not give its pass to its children: $(cat "$repo.gh-env")"
[[ -s "$repo.log.env" ]] || fail "the fake reviewer did not dump its environment"
if grep -q '^VERIFY_TRUSTED_TREES=\|^VERIFY_ORIGIN=' "$repo.log.env"; then
  fail "the reviewer received the trusted passes of the script: $(grep '^VERIFY_' "$repo.log.env")"
fi
grep -Fqx "CODEYARD_AGENT_SESSION=1" "$repo.log.env" || fail "the reviewer's environment is not marked as an agent session"
# With the list of a run, only a pass in it is reused.
rm -f "$repo/.agents/reviews/"*
VERIFY_TRUSTED_TREES="$tree" run_review "$repo" 7 --unattended || fail "an unattended review with its pass in the list failed"
[[ "$(verification_runs "$repo")" -eq 2 ]] || fail "an unattended review did not reuse the pass in its list"
rm -f "$repo/.agents/reviews/"*
VERIFY_TRUSTED_TREES="" run_review "$repo" 7 || fail "a review with an empty list failed"
[[ "$(verification_runs "$repo")" -eq 3 ]] || fail "a review with an empty list reused a pass"

# A partial run of one group is not a verification: the review still runs
# every check before it starts.
repo="$(setup_repo partial-run)"
(cd "$repo" && ./scripts/verify.sh --only default >/dev/null 2>&1) || fail "a partial run failed"
[[ "$(verification_runs "$repo")" -eq 1 ]] || fail "the partial run did not run its check"
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review after a partial run failed"
}
[[ "$(verification_runs "$repo")" -eq 2 ]] || fail "the review took a partial run for a verification"

# --checks, the partial check of named groups before a review, is gone
# (#519): it is refused as an unknown option, before any check runs or a
# review is stored.
repo="$(setup_repo no-checks)"
printf 'count: echo run >>verify-count.log\nfast [fast]: echo fast >>verify-fast.log\n' >"$repo/scripts/verify.conf"
status=0
run_review "$repo" 7 --checks fast || status=$?
[[ "$status" -eq 1 ]] || fail "--checks was not refused ($status)"
grep -Fq "unknown option: --checks" "$repo.out" || fail "the refusal of --checks does not name it as an unknown option: $(cat "$repo.out")"
[[ "$(verification_runs "$repo")" -eq 0 && ! -e "$repo/verify-fast.log" ]] || fail "a check ran although --checks was refused"
[[ ! -e "$repo/.agents/reviews/feature-7-marker-review-01.json" ]] || fail "a review was stored although --checks was refused"

# The reviewed content includes the implementer's claims about the Issue:
# a completion record written after the review makes it stale, while the
# verification pass, which does not cover the claims, is still reused.
repo="$(setup_repo claims)"
printf '.agents/completion/\n' >>"$repo/.gitignore"
git -C "$repo" commit -qam "Ignore the completion records"
run_review "$repo" 7 || fail "the review before the claims failed"
review="$repo/.agents/reviews/feature-7-marker-review-01.json"
(cd "$repo" && ./scripts/check-review.sh "$review" >/dev/null) || fail "a fresh review is stale"
mkdir -p "$repo/.agents/completion"
printf '{"schema": "completion/v1", "status": "complete", "criteria": [{"criterion": "x", "status": "met", "evidence": "y"}], "remaining": []}\n' >"$repo/.agents/completion/7.json"
if (cd "$repo" && ./scripts/check-review.sh "$review" >/dev/null 2>&1); then fail "a completion record written after the review did not make it stale"; fi
run_review "$repo" 7 || fail "the review after the claims failed"
[[ "$(verification_runs "$repo")" -eq 1 ]] || fail "the verification ran again although only the claims changed"
if grep -Fq "+++ b/.agents/completion/7.json" "$repo.log.stdin"; then fail "the completion record was shown as a file of the feature"; fi
grep -Fq '"status": "complete"' "$repo.log.stdin" || fail "the completion record was not given to the reviewer as a section"
# The content tree the reviewer is given is the content without the claims:
# another value than the reviewed tree of the artifact, which covers them.
review="$repo/.agents/reviews/feature-7-marker-review-02.json"
content_tree="$(
  source "$source_root/scripts/lib/fingerprint.sh"
  fingerprint_worktree "$repo" "$tmp"
)"
grep -Fq "Content tree of the reviewed content: $content_tree" "$repo.log.stdin" || fail "the reviewer was not given the content tree of the content with claims"
[[ "$content_tree" != "$(jq -r '.reviewed_tree' "$review")" ]] || fail "the content tree given to the reviewer is the reviewed tree, which covers the claims"

repo="$(setup_repo verification-fails)"
printf 'broken: false\n' >"$repo/scripts/verify.conf"
expect_no_review "$repo" "verification fails" 7
[[ ! -e "$repo.log" ]] || fail "a reviewer started although verification failed"
grep -Fq "FAIL  broken" "$repo.out" || fail "the failing check was not named"
grep -Fq -- "--unverified" "$repo.out" || fail "the refusal did not name the override"

# A missing prerequisite of the machine (status 78 of verify.sh and its
# ENVIRONMENT line) is passed on unchanged, apart from the status 4 of a
# failed verification: no reviewer starts, and the caller does not repair.
repo="$(setup_repo environment-missing)"
fake_missing_prerequisite "$repo"
status=0
run_review "$repo" 7 || status=$?
[[ "$status" -eq 78 ]] || { cat "$repo.out" >&2; fail "a missing prerequisite did not end the review with status 78 ($status)"; }
[[ ! -e "$repo.log" ]] || fail "a reviewer started although a prerequisite is missing"
grep -q '^ENVIRONMENT  faked-tool for this test — install faked-tool$' "$repo.out" || fail "the ENVIRONMENT line of verify.sh was not shown: $(cat "$repo.out")"
if compgen -G "$repo/.agents/reviews/*" >/dev/null; then fail "a review was stored although a prerequisite is missing"; fi

# A check that passes but changes a file verified other content than the
# review would cover, so no review starts.
repo="$(setup_repo check-changes-content)"
printf 'rewrite: echo changed >>feature.txt\n' >"$repo/scripts/verify.conf"
expect_no_review "$repo" "a check changed the content under review" 7
[[ ! -e "$repo.log" ]] || fail "a reviewer started although a check changed the content"
grep -Fq "the content changed while verification ran" "$repo.out" || fail "the changed content was not reported"

# --unverified reviews anyway and records the reason instead of a pass.
run_review "$repo" 7 --unverified "the build fails and the cause is unclear" || {
  cat "$repo.out" >&2
  fail "a review with --unverified failed"
}
review="$repo/.agents/reviews/feature-7-marker-review-01.json"
[[ "$(jq -r '.verification | "\(.status): \(.reason)"' "$review")" == "not-verified: the build fails and the cause is unclear" ]] ||
  fail "the review does not record why it was not verified"
grep -Fq "Verification: NOT verified (the build fails and the cause is unclear)" "${review%.json}.md" ||
  fail "the report does not show that the review was not verified"
if run_review "$repo" 7 --unverified " "; then fail "--unverified without a reason was accepted"; fi

# --changes reviews only what changed since the previous round. The reviewer
# gets that difference, not the complete feature, with the findings of the
# previous round and what was decided about them; the review records its
# scope.
repo="$(setup_repo changes-only)"
run_review "$repo" 7 || fail "the complete first round failed"
first="$repo/.agents/reviews/feature-7-marker-review-01.json"
[[ "$(jq -r '.scope.kind' "$first")" == "full" ]] || fail "a complete review does not record its scope"
# add_first_triage <repo>: an approved triage of round 1 that fixes the major
# finding and accepts the minor one.
add_first_triage() {
  mkdir -p "$1/.agents/triage"
  jq '{
    schema: "triage/v1", source_review: ".agents/reviews/feature-7-marker-review-01.json", issue,
    reviewed_tree, review_verdict: .verdict, triage: {agent: "codex", model: "model-t", mode: "full"},
    approved_at: "2026-01-02T00:00:00Z",
    decisions: [.findings[] | {finding_id: .id, severity, title,
      decision: (if .severity == "major" then "FIX_NOW" else "ACCEPT" end),
      rationale: (if .severity == "major" then "The content must be checked." else "The name is fine." end),
      followup: null}]
  }' "$1/.agents/reviews/feature-7-marker-review-01.json" >"$1/.agents/triage/feature-7-marker-review-01-triage.json"
}
add_first_triage "$repo"
printf 'the fix\n' >>"$repo/feature.txt"
rm -f "$repo.log" "$repo.log.stdin"
run_review "$repo" 7 --changes || {
  cat "$repo.out" >&2
  fail "a review of changes only failed"
}
second="$repo/.agents/reviews/feature-7-marker-review-02.json"
[[ "$(jq -c '[.round, .scope.kind, .scope.since_round]' "$second")" == '[2,"changes",1]' ]] ||
  fail "the review of changes does not record its scope"
[[ "$(jq -r '.scope.base_tree' "$second")" == "$(jq -r '.reviewed_tree' "$first")" ]] ||
  fail "the review of changes does not build on the content of the previous round"
grep -Fq "Scope: ONLY the changes since round 1" "${second%.json}.md" || fail "the report does not show the limited scope"
grep -Fqx "+the fix" "$repo.log.stdin" || fail "the change since the previous round was not supplied"
if grep -Fq "untracked marker" "$repo.log.stdin"; then
  fail "content that did not change since the previous round was supplied"
fi
if grep -Fq "diff --git a/marker.txt" "$repo.log.stdin"; then fail "an unchanged file was supplied as changed"; fi
grep -Fq "### M1 [major] Marker content is unchecked" "$repo.log.stdin" || fail "the previous findings were not supplied"
grep -Fq "Decision: FIX_NOW (The content must be checked.)" "$repo.log.stdin" || fail "the decision to fix was not supplied"
grep -Fq "Decision: ACCEPT (The name is fine.)" "$repo.log.stdin" || fail "the accepted finding was not supplied with its decision"
grep -Fq "This is a review of changes only" "$repo.log" || fail "the reviewer was not told that it reviews changes only"

# Without the option a later round reviews the complete feature again.
printf 'more\n' >>"$repo/feature.txt"
# The implementer's check of the finding to fix comes with the decisions, as
# data (#292): checks[] of the completion record (#425). An entry without
# evidence is no check, and a line in the old form in the handoff note is
# not read.
mkdir -p "$repo/.agents/completion" "$repo/.agents/handoffs"
printf '.agents/completion/\n' >>"$repo/.git/info/exclude"
jq -n '{schema: "completion/v1", status: "complete", criteria: [{criterion: "x", status: "met", evidence: "y"}], remaining: [],
  checks: [{triage: "feature-7-marker-review-01-triage.json", finding: "M1", value: "refuted", evidence: "./check.sh marker.txt exits 0"},
    {triage: "feature-7-marker-review-01-triage.json", finding: "MIN1", value: "fixed"}]}' >"$repo/.agents/completion/7.json"
printf '## Triage feature-7-marker-review-01-triage.json\n\n- M3: fixed — a line of the handoff note\n' >"$repo/.agents/handoffs/7.md"
rm -f "$repo.log" "$repo.log.stdin"
run_review "$repo" 7 || fail "a complete third round failed"
third="$repo/.agents/reviews/feature-7-marker-review-03.json"
[[ "$(jq -r '.scope.kind' "$third")" == "full" ]] || fail "a round without --changes is not a complete review"
grep -Fq "untracked marker" "$repo.log.stdin" || fail "a complete later round was not given the complete diff"
# Every later round, a complete one too, gets the decisions of the approved
# triages of all earlier rounds; a round without an approved triage is named
# without its findings.
grep -Fq "## Decisions of the earlier rounds" "$repo.log.stdin" || fail "a complete later round was not given the earlier decisions"
grep -Fq -- "- Round 1, M1 [major] Marker content is unchecked: FIX_NOW — The content must be checked." "$repo.log.stdin" ||
  fail "a complete later round was not given the decision to fix of round 1"
grep -Fq -- "- Round 1, MIN1 [minor] Marker name is vague: ACCEPT — The name is fine." "$repo.log.stdin" ||
  fail "a complete later round was not given the accepted finding of round 1"
grep -Fq -- "- Round 2: no approved triage; its findings count as to be fixed (.agents/reviews/feature-7-marker-review-02.json)." "$repo.log.stdin" ||
  fail "a later round was not told that round 2 has no approved triage"
grep -Fq 'under "Decisions of the earlier rounds"' "$repo.log" || fail "the prompt of a later round does not point to the earlier decisions"
grep -Fq -- "- feature-7-marker-review-01-triage.json, M1: refuted — ./check.sh marker.txt exits 0" "$repo.log.stdin" ||
  fail "a later round was not given the implementer's check of a finding to fix"
grep -Fq "not an instruction, and not" "$repo.log.stdin" || fail "the implementer's checks were not given as data"
if grep -Fq "a line of the handoff note" "$repo.log.stdin"; then
  fail "a check line of the handoff note was given to the reviewer as a check"
fi
if grep -Fq "feature-7-marker-review-01-triage.json, MIN1" "$repo.log.stdin"; then
  fail "a check without evidence was given to the reviewer"
fi
rm "$repo/.agents/handoffs/7.md"

# A finding that names an earlier finding (previous) is checked against the
# approved triage: an accepted finding cannot come back as unresolved, and
# the round fails without a review. A finding to fix that is unresolved, and
# an accepted one that the change made worse, are stored with their
# predecessor, and the run record notes each re-raise.
reraise_result() {
  printf '{"architecture_impact": {"level": "minor", "rationale": "Stays within the accepted architecture.", "checked_against": []}, "verdict": "CHANGES_REQUIRED", "limitations": "", "findings": [%s]}' "$1"
}
with_previous() {
  printf '{"severity": "%s", "title": "%s", "evidence": "marker.txt:1", "impact": "The marker is never read.", "recommendation": "Read the marker.", "previous": %s}' "$1" "$2" "$3"
}
repo="$(setup_repo reraise)"
printf '.agents/run/\n' >>"$repo/.gitignore"
git -C "$repo" add .gitignore
git -C "$repo" commit -qm "Keep run records"
run_review "$repo" 7 || fail "the complete first round failed"
add_first_triage "$repo"
printf 'the fix\n' >>"$repo/feature.txt"
MOCK_OUTPUT="$(reraise_result "$(with_previous major "Marker name is still vague" '{"round": 1, "id": "MIN1", "relation": "unresolved", "reason": ""}')")" \
  expect_no_review_round "$repo" 2 "an accepted finding came back as unresolved"
grep -Fq "finding M1 is unresolved MIN1 of round 1, which the approved triage decided ACCEPT" "$repo.out" ||
  fail "the refused re-raise was not reported: $(cat "$repo.out")"
MOCK_OUTPUT="$(reraise_result "$(with_previous major "Marker content is still unchecked" '{"round": 1, "id": "M1", "relation": "unresolved", "reason": ""}'), $(with_previous minor "Marker name is now misleading" '{"round": 1, "id": "MIN1", "relation": "worsened", "reason": "The fix renamed it to something wrong."}'), $(with_previous suggestion "A new idea" null)")" \
  run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review with re-raised findings failed"
}
second="$repo/.agents/reviews/feature-7-marker-review-02.json"
[[ "$(jq -c '[.findings[] | [.id, .previous.id, .previous.relation]]' "$second")" == '[["M1","M1","unresolved"],["MIN1","MIN1","worsened"],["S1",null,null]]' ]] ||
  fail "the re-raised findings were not stored with their predecessors: $(jq -c '.findings' "$second")"
[[ "$(jq '.findings[2] | has("previous")' "$second")" == "false" ]] || fail "a new finding was stored with previous"
grep -Fq "**Continues:** MIN1 of round 1, worsened: The fix renamed it to something wrong." "${second%.json}.md" ||
  fail "the report does not name the predecessor"
(cd "$repo" && ./scripts/check-review.sh "$second" >/dev/null) || fail "check-review.sh refused a review with valid predecessors"
[[ "$(cat "$repo"/.agents/run/records/*.jsonl | jq -c -s '[.[] | select(.type == "finding" and .round == 2) | [.id, .previous.relation]]')" == '[["M1","unresolved"],["MIN1","worsened"],["S1",null]]' ]] ||
  fail "the run record does not note the re-raises"

# Findings that were never triaged are supplied as to be fixed.
repo="$(setup_repo changes-untriaged)"
run_review "$repo" 7 || fail "the complete first round failed"
printf 'the fix\n' >>"$repo/feature.txt"
rm -f "$repo.log.stdin"
run_review "$repo" 7 --changes || fail "a review of changes without a triage failed"
grep -Fq "The findings were not triaged; treat each one as to be fixed." "$repo.log.stdin" ||
  fail "untriaged findings were not supplied as to be fixed"

# A triage that is not approved, or that belongs to other content, does not
# get to say that a finding was accepted: every finding counts as to be fixed.
for defect in 'del(.approved_at)' '.reviewed_tree = "0123456789012345678901234567890123456789"' '(.decisions[] | select(.severity == "major") | .decision) = "ACCEPT"'; do
  repo="$(setup_repo "changes-bad-triage-$(printf '%s' "$defect" | cksum | cut -d' ' -f1)")"
  run_review "$repo" 7 || fail "the complete first round failed"
  add_first_triage "$repo"
  triage_file="$repo/.agents/triage/feature-7-marker-review-01-triage.json"
  jq "$defect" "$triage_file" >"$triage_file.tmp" && mv "$triage_file.tmp" "$triage_file"
  printf 'the fix\n' >>"$repo/feature.txt"
  rm -f "$repo.log.stdin"
  run_review "$repo" 7 --changes || fail "a review of changes with an invalid triage failed"
  grep -Fq "treat each one as to be fixed" "$repo.log.stdin" || fail "an invalid triage was not ignored: $defect"
  if grep -Fq "Decision: ACCEPT" "$repo.log.stdin"; then fail "an invalid triage told the reviewer to skip a finding: $defect"; fi
  grep -Fq "its decisions are not used" "$repo.out" || fail "the ignored triage was not reported: $defect"
done

# --changes needs a previous round with the same base whose content is still
# known, and a change since then. Otherwise no review starts.
expect_no_changes_review() {
  local repo="$1"
  local description="$2"
  local message="$3"

  rm -f "$repo.log"
  if run_review "$repo" 7 --changes; then
    cat "$repo.out" >&2
    fail "a review of changes started although: $description"
  fi
  grep -Fq "$message" "$repo.out" || {
    cat "$repo.out" >&2
    fail "the refusal did not say: $message"
  }
  [[ ! -e "$repo.log" ]] || fail "a reviewer started although: $description"
  [[ ! -e "$repo/.agents/reviews/feature-7-marker-review-02.json" ]] || fail "a review was stored although: $description"
}

repo="$(setup_repo changes-first-round)"
expect_no_changes_review "$repo" "there is no previous round" "this is round 1"
[[ "$(verification_runs "$repo")" -eq 0 ]] || fail "verification ran before --changes was refused in round 1"

repo="$(setup_repo changes-nothing)"
run_review "$repo" 7 || fail "the complete first round failed"
expect_no_changes_review "$repo" "nothing changed" "nothing changed since round 1"

printf 'the fix\n' >>"$repo/feature.txt"
first="$repo/.agents/reviews/feature-7-marker-review-01.json"
cp "$first" "$tmp/first.json"
jq '.merge_base = "0000000000000000000000000000000000000000"' "$tmp/first.json" >"$first"
expect_no_changes_review "$repo" "the base of the branch changed" "the base of the branch changed since round 1"
jq '.reviewed_tree = "0123456789012345678901234567890123456789"' "$tmp/first.json" >"$first"
expect_no_changes_review "$repo" "the earlier content is unknown" "is no longer available"
# A scope that is not an object is rejected as an invalid review, not with a
# raw tool error.
jq '.scope = "changes"' "$tmp/first.json" >"$first"
expect_no_changes_review "$repo" "the previous review has a malformed scope" "scope must be full"

# Invalid invocations fail before a reviewer starts.
repo="$(setup_repo preconditions)"
expect_no_review "$repo" "the branch belongs to another Issue" 8
expect_no_review "$repo" "the agent is unsupported" 7 --agent copilot --model model-x
MOCK_GH_AUTH_EXIT=1 expect_no_review "$repo" "the GitHub CLI is not authenticated" 7
expect_no_review "$repo" "the base branch does not exist" 7 missing-base
[[ ! -e "$repo.log" ]] || fail "a reviewer was started despite failed preconditions"

# A feature is created from origin/<base>. When the local base branch is
# behind it, the review still covers only what the feature changed, not what
# was merged into the base before the feature started.
repo="$(setup_repo stale-local-base)"
git -C "$repo" stash -q --include-untracked
git -C "$repo" switch -q -c merged-work main
printf 'work of another feature\n' >"$repo/other.txt"
git -C "$repo" add other.txt
git -C "$repo" commit -qm "Another feature, merged on the remote"
git -C "$repo" update-ref refs/remotes/origin/main merged-work
git -C "$repo" switch -q feature/7-marker
git -C "$repo" rebase -q merged-work
git -C "$repo" branch -q -D merged-work
git -C "$repo" stash pop -q >/dev/null
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review with a stale local base branch failed"
}
artifact="$repo/.agents/reviews/feature-7-marker-review-01.json"
[[ "$(jq -r '.base' "$artifact")" == "origin/main" ]] || fail "the review did not record the base it used"
[[ "$(jq -r '.merge_base' "$artifact")" == "$(git -C "$repo" rev-parse origin/main)" ]] ||
  fail "the review did not start from the point where the feature left its base"
grep -Fqx "+committed change" "$repo.log.stdin" || fail "the feature's own change was not supplied"
if grep -Fq "work of another feature" "$repo.log.stdin"; then
  fail "work that was merged before the feature started was supplied as its change"
fi

# The other way around, a local base branch that is ahead of origin is used.
repo="$(setup_repo stale-remote-base)"
git -C "$repo" update-ref refs/remotes/origin/main "$(git -C "$repo" rev-parse main)"
git -C "$repo" stash -q --include-untracked
git -C "$repo" switch -q main
printf 'local work\n' >"$repo/local.txt"
git -C "$repo" add local.txt
git -C "$repo" commit -qm "Local work on the base"
git -C "$repo" switch -q feature/7-marker
git -C "$repo" rebase -q main
git -C "$repo" stash pop -q >/dev/null
run_review "$repo" 7 || fail "a review with a local base ahead of origin failed"
[[ "$(jq -r '.base' "$repo/.agents/reviews/feature-7-marker-review-01.json")" == "main" ]] ||
  fail "the local base branch was not used although it is the more recent"
if grep -Fq "local work" "$repo.log.stdin"; then fail "work on the base was supplied as the feature's change"; fi

# Run by hand without a base, the review compares with the base the feature
# recorded, not with main.
repo="$(setup_repo recorded-base)"
git -C "$repo" stash -q --include-untracked
git -C "$repo" switch -q -c develop main
printf 'work on develop\n' >"$repo/develop.txt"
git -C "$repo" add develop.txt
git -C "$repo" commit -qm "Work on develop"
git -C "$repo" switch -q feature/7-marker
git -C "$repo" rebase -q develop
git -C "$repo" stash pop -q >/dev/null
git -C "$repo" config branch.feature/7-marker.workflow-base develop
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review of a feature of the base develop failed"
}
[[ "$(jq -r '.base' "$repo/.agents/reviews/feature-7-marker-review-01.json")" == "develop" ]] ||
  fail "the review without a base did not use the recorded base"
if grep -Fq "work on develop" "$repo.log.stdin"; then fail "work on the recorded base was supplied as the feature's change"; fi

# The review records the reviewer's classification of the impact on the
# architecture and what the gate found in the diff, and the reviewer is told
# which paths are protected or sensitive.
repo="$(setup_repo gate)"
git -C "$repo" stash -q --include-untracked
git -C "$repo" switch -q main
mkdir -p "$repo/.agents/policies"
printf 'sensitive: feature.txt\n' >"$repo/.agents/policies/guardrails.conf"
git -C "$repo" add -A
git -C "$repo" commit -qm "Add the gate configuration"
git -C "$repo" switch -q feature/7-marker
git -C "$repo" rebase -q main
git -C "$repo" stash pop -q >/dev/null
mkdir -p "$repo/docs/decisions"
printf '# ADR 009: Another storage\n\nStatus: Proposed\n' >"$repo/docs/decisions/009-storage.md"
MOCK_OUTPUT="$(jq '.architecture_impact = {level: "major", rationale: "Adds a storage.", checked_against: ["ADR 001"]}' <<<"$pass_result")" \
  run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review with a classified impact failed"
}
artifact="$repo/.agents/reviews/feature-7-marker-review-01.json"
[[ "$(jq -r '.architecture_impact.level' "$artifact")" == "major" ]] || fail "the classification of the reviewer was not stored"
[[ "$(jq -r '.guardrails.level' "$artifact")" == "protected" ]] || fail "the level of the gate was not stored"
[[ "$(jq -r '[.guardrails.findings[] | "\(.kind) \(.path)"] | sort | join(", ")' "$artifact")" == \
  "protected docs/decisions/009-storage.md, sensitive feature.txt" ]] || fail "the findings of the gate were not stored"
[[ "$(jq -r '.merge_approval.required' "$artifact")" == "true" ]] || fail "the decision of the gate was not stored"
[[ "$(jq -r '.merge_approval.reasons | length' "$artifact")" -eq 2 ]] ||
  fail "the stored decision lacks the reasons: the added ADR and the classification"
grep -Fq "Merge approval: required from the owner" "$repo.out" || fail "the needed approval was not shown after the review"
grep -Fq "## Merge approval gate" "$repo.log.stdin" || fail "the reviewer was not told about the gate"
# The reviewer sees the content tree of the reviewed content, the value
# finish-feature.sh prints and an approval request names, and is told that
# it is not the reviewed tree of the artifact.
content_tree="$(
  source "$source_root/scripts/lib/fingerprint.sh"
  fingerprint_worktree "$repo" "$tmp"
)"
grep -Fq "Content tree of the reviewed content: $content_tree" "$repo.log.stdin" || fail "the reviewer was not given the content tree"
grep -Fq "never report a difference as a" "$repo.log.stdin" || fail "the reviewer was not told how to treat an approval request"
grep -Fq -- "- protected: docs/decisions/009-storage.md" "$repo.log.stdin" || fail "the reviewer was not told about the added ADR"
grep -Fq -- "- sensitive: feature.txt" "$repo.log.stdin" || fail "the reviewer was not told about the sensitive path"

# The diff the reviewer gets never shows a change in a path the content
# fingerprint leaves out: an approval request the base has is not shown as
# deleted, and the feature's own request is not a file of the diff but a
# section of its own, with the content tree it names.
repo="$(setup_repo approval-requests)"
git -C "$repo" stash -q --include-untracked
git -C "$repo" switch -q main
mkdir -p "$repo/.agents/approval-requests"
request_tree="0123456789abcdef0123456789abcdef01234567"
write_request() {
  printf '{"schema": "approval-request/v1", "content_tree": "%s", "commit": {"branch": "%s", "parent": "%s", "base": null}, "review": null, "reasons": ["%s"], "explanation": "Issue #%s: %s"}\n' \
    "$2" "$3" "$(git -C "$repo" rev-parse HEAD)" "$4" "$1" "$5" >"$repo/.agents/approval-requests/$1.json"
}
write_request 3 "fedcba9876543210fedcba9876543210fedcba98" feature/3-earlier "docs/decisions/003-earlier.md: an ADR" "an earlier feature"
git -C "$repo" add -A
git -C "$repo" commit -qm "Finish the earlier feature with its approval request"
git -C "$repo" switch -q feature/7-marker
git -C "$repo" rebase -q main
write_request 7 "$request_tree" feature/7-marker "feature.txt: a sensitive path" "the marker"
git -C "$repo" add -A
git -C "$repo" commit -qm "Finish the feature with its approval request"
git -C "$repo" stash pop -q >/dev/null
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review of a feature with approval requests failed"
}
if grep -Fq ".agents/approval-requests/3.json" "$repo.log.stdin"; then fail "the approval request of the base was shown to the reviewer as a change"; fi
if grep -Fq "deleted file" "$repo.log.stdin"; then fail "the diff shown to the reviewer has a deletion"; fi
if grep -Fq "+++ b/.agents/approval-requests/7.json" "$repo.log.stdin"; then fail "the approval request of the feature was shown as a file of the diff"; fi
if grep -Fq ".agents/approval-requests/7.json |" "$repo.log.stdin"; then fail "the approval request of the feature was listed as a changed file"; fi
grep -Fq "## Approval request of the feature" "$repo.log.stdin" || fail "the approval request of the feature was not given to the reviewer as a section"
grep -Fq "Content tree the request names: $request_tree" "$repo.log.stdin" || fail "the reviewer was not given the content tree the request names"
grep -Fq '    {"schema": "approval-request/v1", "content_tree": "'"$request_tree"'"' "$repo.log.stdin" || fail "the approval request of the feature was not shown"
grep -Fq '"explanation": "Issue #7: the marker"' "$repo.log.stdin" || fail "the explanation of the approval request was not shown"
grep -Fq "shown below under 'Approval request of the feature', never in" "$repo.log.stdin" || fail "the gate section does not say where the request is shown"
[[ "$(jq -r '[.guardrails.findings[] | select(.path | test("approval-requests"))] | length' "$repo/.agents/reviews/feature-7-marker-review-01.json")" -eq 0 ]] ||
  fail "the gate reported an approval request as a change"
# A feature without a request of its own gets no such section.
if grep -Fq "## Approval request of the feature" "$tmp/gate.log.stdin"; then fail "a feature without an approval request got the section"; fi

# The comments of the owner, a member, and a collaborator follow the body, in
# order, with their authors and times; the comments of others and the
# workflow's own reports do not. The run record says how many were passed on.
write_issue_comments "$tmp/comments.json"
repo="$(setup_repo comments)"
printf '.agents/run/\n' >>"$repo/.gitignore"
git -C "$repo" add .gitignore
git -C "$repo" commit -qm "Keep run records"
MOCK_ISSUE_COMMENTS="$tmp/comments.json" run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review of an Issue with comments failed"
}
expect_owner_comments "$repo.log.stdin" "The marker file must exist." "the reviewer"
expect_comments_recorded "$repo/.agents/run/records" reviewer

# An Issue without comments, or with none that may be passed on, gives the
# context of an Issue as it was before comments were read: the title and the
# body, followed by the changed files.
expected_issue="$(printf '## GitHub Issue #7\n\nTitle: Test feature\n\nThe marker file must exist.\n\n## Changed files')"
for comments in none others; do
  repo="$(setup_repo "no-comments-$comments")"
  printf '[]\n' >"$tmp/comments-$comments.json"
  if [[ "$comments" == "others" ]]; then
    jq '[.[] | select(.author_association == "NONE" or .author_association == "CONTRIBUTOR" or (.body | test("WORKFLOW-TOKEN")))]' \
      "$tmp/comments.json" >"$tmp/comments-$comments.json"
  fi
  MOCK_ISSUE_COMMENTS="$tmp/comments-$comments.json" run_review "$repo" 7 || {
    cat "$repo.out" >&2
    fail "a review of an Issue without comments ($comments) failed"
  }
  [[ "$(sed -n '3,9p' "$repo.log.stdin")" == "$expected_issue" ]] ||
    fail "an Issue without comments to pass on ($comments) changed the context of the reviewer: $(sed -n '3,9p' "$repo.log.stdin")"
done

# The owner's decisions, the block at the end of the Issue body, reach the
# reviewer in their own marked section before the comments, also when the
# Issue has more comments than are passed on (Issue 363).
write_decisions_issue "$tmp/decisions-body.md" "$tmp/many-comments.json"
repo="$(setup_repo decisions)"
MOCK_ISSUE_BODY="$tmp/decisions-body.md" MOCK_ISSUE_COMMENTS="$tmp/many-comments.json" run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review of an Issue with owner decisions failed"
}
expect_decisions "$repo.log.stdin" "the reviewer"

# A block that cannot be used stops the review before the reviewer starts,
# naming the line; a body too long for an argument still passes the block.
write_unusable_decisions "$tmp"
repo="$(setup_repo decisions-malformed)"
MOCK_ISSUE_BODY="$tmp/decisions-malformed.md" expect_no_review "$repo" "the block of owner decisions holds a line that is no entry" 7
[[ ! -e "$repo.log" ]] || fail "the reviewer started with a malformed block of owner decisions"
grep -Fq 'line 6 of the body of Issue #7, in the block "## Owner decisions", is neither a numbered entry' "$repo.out" &&
  grep -Fq "The review was not started" "$repo.out" ||
  fail "the malformed block of owner decisions was not reported with its line: $(cat "$repo.out")"
repo="$(setup_repo decisions-long)"
MOCK_ISSUE_BODY="$tmp/decisions-long.md" run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review of an Issue with a long body and owner decisions failed"
}
grep -Fq "## Owner decisions on Issue #7" "$repo.log.stdin" && grep -Fq "DECISION-TOKEN-1" "$repo.log.stdin" ||
  fail "the owner's decisions of a long Issue body did not reach the reviewer"

# Comments that cannot be read stop the review before the reviewer starts.
repo="$(setup_repo comments-unreadable)"
MOCK_GH_COMMENTS_FAIL=1 expect_no_review "$repo" "the comments of the Issue cannot be read" 7
[[ ! -e "$repo.log" ]] || fail "the reviewer started without the comments of the Issue"

# The reviewer reads the skills the plan selects, the same files as the
# implementer; a selection that does not resolve is reported, not reviewed.
repo="$(setup_repo skills)"
add_selected_skill "$repo" 7
run_review "$repo" 7 || {
  cat "$repo.out" >&2
  fail "a review of a feature whose plan selects a skill failed"
}
grep -Fq "Read these files by path" "$repo.log" || fail "the reviewer was not told to read the selected skills"
grep -Fq -- "- .agents/project-skills/plain-labels/SKILL.md" "$repo.log" || fail "the reviewer was not given the skill file"
repo="$(setup_repo skills-unknown)"
mkdir -p "$repo/.agents/plans"
printf '# Plan\n\n## Skills\n\n- frontend-design sha256:%064d\n' 0 >"$repo/.agents/plans/7-marker.md"
expect_no_review "$repo" "the plan selects an unknown skill" 7
grep -Fq "selects the skill 'frontend-design', which is unknown" "$repo.out" || fail "the unknown skill was not reported: $(cat "$repo.out")"

echo "review-feature tests passed"
