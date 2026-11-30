#!/usr/bin/env bash

set -euo pipefail

# The reactions of scripts/queue.sh run to the owner on GitHub (Issue 365),
# with a fake 'gh' that answers from files and fakes of run-feature.sh,
# start-feature.sh, and record-decision.sh that write what they were asked
# to do: an answer after a stop with status 3 starts the run again; a
# 'codeyard: fix' on an open pull request is recorded as an owner decision
# before the implementer is resumed and run-feature.sh --owner-finding runs;
# 'codeyard: rounds +<n>' is recorded and starts a run that stopped on the
# used rounds again with the higher limit; a comment of someone who is not
# the owner or a collaborator, a report of the workflow, and a command
# older than the watch do nothing; every comment acts once, also over two
# passes and after a pass that stopped once it had started the comment's
# step; a fix or run that used its rounds is an owner decision in
# status.sh; a cancelled CI check is re-run once, and a second cancellation
# is an owner decision. With the role 'supervisor', the queue calls
# supervise.sh for its judgement tasks, and its answers change no rule of
# the queue.

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

source_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$source_root/tests/lib-fakes.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/queue-watch-test.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
fake="$tmp/fake"
mkdir -p "$fake" "$tmp/bin" "$tmp/gh"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "queue watch test failed: $*" >&2
  exit 1
}

# wait_for <file>: waits up to 30 seconds for the file to exist.
wait_for() {
  local i

  for ((i = 0; i < 300; i++)); do
    [[ ! -e "$1" ]] || return 0
    sleep 0.1
  done
  fail "$1 did not appear"
}

# The fake GitHub CLI: 'pr list' from open.json or merged.json, 'api
# repos/{owner}/{repo}/issues/<n>/comments' from comments-<n>.json in the
# shape of the REST API, 'pr checks <n>' from checks-<n>.json, 'run view
# <run> --json jobs' from jobs-<run>.json, 'run rerun' into reruns, 'issue
# view' ("Title <n>", or with --json body the body in body-<n>, where the
# fake record-decision.sh writes its entries).
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
dir="$FAKE_GH_DIR"
state="open" head="" limit=30 filter="."
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    --state) state="${args[$((i + 1))]}" ;;
    --head) head="${args[$((i + 1))]}" ;;
    --limit) limit="${args[$((i + 1))]}" ;;
    --jq) filter="${args[$((i + 1))]}" ;;
  esac
done
case "$1 $2" in
  "pr list")
    jq -c --arg head "$head" --argjson limit "$limit" \
      '[.[] | select($head == "" or .headRefName == $head)] | .[:$limit]' "$dir/$state.json" | jq -r "$filter"
    ;;
  "pr checks") cat "$dir/checks-$3.json" 2>/dev/null || echo '[]' ;;
  "run view")
    [[ "$4 $5" == "--json jobs" && -e "$dir/jobs-$3.json" ]] || exit 1
    jq -r "$filter" "$dir/jobs-$3.json"
    ;;
  "run rerun")
    # The rules of gh 2.45 'run rerun': exactly one of <run-id> or --job
    # (gh: "specify only one of `<run-id>` or `--job`"), and --failed only
    # with a run ID. A call that breaks them fails, as gh does.
    shift 2
    run="" job="" failed="" rest=("$@")
    for ((i = 0; i < ${#rest[@]}; i++)); do
      case "${rest[$i]}" in
        --job | -j) job="${rest[$((i + 1))]:-}"; i=$((i + 1)) ;;
        --failed) failed=1 ;;
        -*) exit 1 ;;
        *) [[ -z "$run" ]] || exit 1; run="${rest[$i]}" ;;
      esac
    done
    [[ -n "$run" || -n "$job" ]] || exit 1
    [[ -z "$run" || -z "$job" ]] || { echo "specify only one of \`<run-id>\` or \`--job\`" >&2; exit 1; }
    [[ -z "$failed" || -n "$run" ]] || exit 1
    # --job takes a job's databaseId (from 'run view --json jobs'), not the
    # number of a browser link: gh answers any other number with 404.
    if [[ -n "$job" ]]; then
      grep -q true <<<"$(jq --arg job "$job" 'any(.jobs[]; (.databaseId | tostring) == $job)' "$dir"/jobs-*.json 2>/dev/null)" ||
        { echo "HTTP 404: Not Found" >&2; exit 1; }
    fi
    echo "$*" >>"$dir/reruns"
    ;;
  "repo view") echo main ;;
  "issue view")
    if [[ " $* " == *" --json body "* ]]; then
      [[ ! -e "$dir/body-fail" ]] || exit 1
      jq -Rs '{body: .}' "$dir/body-$3" 2>/dev/null | jq -r "$filter" || jq -r "$filter" <<<'{"body": ""}'
    else
      echo "Title $3"
    fi
    ;;
  api\ repos/*/comments)
    n="$(sed -n 's#.*/issues/\([0-9]*\)/comments#\1#p' <<<"$2")"
    [[ ! -e "$dir/comments-fail" ]] || exit 1
    jq -r "$filter" "$dir/comments-$n.json" 2>/dev/null || jq -r "$filter" <<<'[]'
    ;;
  *) exit 1 ;;
esac
GH
# The fake df: plenty of space, or the kilobytes of df-kb when it exists.
cat >"$tmp/bin/df" <<'DF'
#!/usr/bin/env bash
kb="$(cat "$FAKE_DIR/df-kb" 2>/dev/null || echo 999999999)"
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/fake 999999999 1 $kb 1% /"
DF
chmod +x "$tmp/bin/gh" "$tmp/bin/df"
echo '[]' >"$tmp/gh/open.json"
echo '[]' >"$tmp/gh/merged.json"
export FAKE_GH_DIR="$tmp/gh" FAKE_DIR="$fake"

git init -q --bare -b main "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/repo" 2>/dev/null
repo="$tmp/repo"
mkdir -p "$repo/scripts/lib" "$repo/.agents"
cp "$source_root/scripts/queue.sh" "$source_root/scripts/status.sh" "$source_root/scripts/cleanup-worktree.sh" "$repo/scripts/"
cp "$source_root/scripts/lib/records.sh" "$source_root/scripts/lib/experience.sh" "$source_root/scripts/lib/completion.sh" \
  "$source_root/scripts/lib/github.sh" "$source_root/scripts/lib/base.sh" "$source_root/scripts/lib/issue-comments.sh" "$repo/scripts/lib/"
workflow_gitignore "$repo/.gitignore"
# Every fake writes one line to the events file, in the order of the calls.
# run-feature.sh exits with run-exit-<issue> (or run-exit-<issue>-fix for
# --owner-finding) and prints run-out-<issue>[-fix], after run-sleep-<issue>[-fix]
# seconds.
cat >"$repo/scripts/run-feature.sh" <<'RUN'
#!/usr/bin/env bash
issue="$1"
echo "run $*" >>"$FAKE_DIR/events"
suffix=""
[[ " $* " != *" --owner-finding "* ]] || suffix="-fix"
cat "$FAKE_DIR/run-out-$issue$suffix" 2>/dev/null
sleep "$(cat "$FAKE_DIR/run-sleep-$issue$suffix" 2>/dev/null || echo 0)"
exit "$(cat "$FAKE_DIR/run-exit-$issue$suffix" 2>/dev/null || echo 0)"
RUN
cat >"$repo/scripts/start-feature.sh" <<'START'
#!/usr/bin/env bash
echo "start $*" >>"$FAKE_DIR/events"
exit "$(cat "$FAKE_DIR/start-exit-$1" 2>/dev/null || echo 0)"
START
cat >"$repo/scripts/record-decision.sh" <<'DECISION'
#!/usr/bin/env bash
if [[ -e "$FAKE_DIR/decision-fail" ]]; then
  echo "Error: the body of Issue #$1 changed while the decision was prepared"
  exit 1
fi
echo "decision $*" >>"$FAKE_DIR/events"
n=$(($(cat "$FAKE_DIR/decisions-$1" 2>/dev/null || echo 0) + 1))
echo "$n" >"$FAKE_DIR/decisions-$1"
# The entry in the block of the Issue body, as record-decision.sh writes it.
body="$FAKE_GH_DIR/body-$1"
[[ -s "$body" ]] || printf 'Body\n\n## Owner decisions\n\n' >"$body"
printf '%s. 2099-01-01 (@project-owner, [source](%s)): %s\n' "$n" "$4" "$2" >>"$body"
echo "Recorded owner decision $n on Issue #$1:"
DECISION
chmod +x "$repo/scripts/"*.sh
git -C "$repo" -c user.name=t -c user.email=t@example.com add -A
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -m init
git -C "$repo" push -q origin main 2>/dev/null
# #2 is finished: its worktree exists and its pull request #20 is open.
git -C "$repo" worktree add -q -b feature/2-x "$tmp/wt-2" origin/main
jq -n '[{number: 20, headRefName: "feature/2-x", headRefOid: "aaaa", mergeable: "MERGEABLE"}]' >"$tmp/gh/open.json"

queue() {
  (cd "$repo" && PATH="$tmp/bin:$ISOLATED_PATH" ./scripts/queue.sh "$@")
}
status() {
  (cd "$repo" && PATH="$tmp/bin:$ISOLATED_PATH" ./scripts/status.sh "$@")
}
overview() {
  jq -r --argjson issue "$1" '.[] | select(.issue == $issue) | "\(.phase): \(.reason) | \(.decision)"' "$repo/.agents/queue/overview.json"
}
events() {
  grep -c -- "$1" "$fake/events" 2>/dev/null || true
}
# comment <id> <login> <association> <created> <body>: a comment in the shape
# of the REST API.
comment() {
  jq -n --argjson id "$1" --arg login "$2" --arg association "$3" --arg created "$4" --arg body "$5" \
    '{id: $id, html_url: "https://github.com/o/r/issues/1#issuecomment-\($id)", user: {login: $login},
      author_association: $association, created_at: $created, body: $body}'
}
# finished <issue> <kind>: waits for the step and removes nothing.
finished() {
  wait_for "$repo/.agents/queue/$1/$2.exit"
}

printf '1\n2\n3\n' >"$repo/.agents/queue.conf"
echo 3 >"$fake/run-exit-1"
echo 1 >"$fake/run-exit-3"
printf 'run-feature.sh stopped: 5 review rounds are used and round 5 still has findings that must be fixed\n' >"$fake/run-out-3"

# ------------------------------------------------------------ the first pass

queue run --max-parallel 5 >/dev/null
finished 1 run
finished 3 run
[[ "$(events '^run 1$')" -eq 1 && "$(events '^run 3$')" -eq 1 ]] || fail "the first pass did not start #1 and #3: $(cat "$fake/events")"
[[ "$(events '^run 2')" -eq 0 ]] || fail "#2, with an open pull request, was started"
for issue in 1 2 3; do
  [[ -s "$repo/.agents/queue/$issue/watch.since" ]] || fail "the watch of #$issue did not start"
done

# ------------------------------------------------------------ the used rounds, without 'rounds +n'

queue run >/dev/null
grep -q "stopped: run-feature.sh ended with status 1: its review rounds are used" <<<"$(overview 3)" ||
  fail "#3 does not say that its rounds are used: $(overview 3)"
grep -q "comment 'codeyard: rounds +<n>' on the Issue to allow n more (at most 15)" <<<"$(overview 3)" || fail "the used rounds are no owner decision: $(overview 3)"
[[ "$(events '^run 3')" -eq 1 ]] || fail "a run that used its rounds was started again without 'codeyard: rounds +n'"
out="$(status)"
grep -q "the review rounds of #3 are used" <<<"$out" || fail "status.sh does not show the used rounds of #3: $out"
grep -q "stopped: run-feature.sh ended with status 3: it needs your answer" <<<"$(overview 1)" ||
  fail "#1 does not say that it waits for an answer: $(overview 1)"

# ------------------------------------------------------------ comments that do nothing

{
  comment 101 stranger NONE 2099-01-01T00:00:00Z "Use the first option, I insist."
  comment 102 project-owner OWNER 2099-01-01T00:00:01Z $'<!-- workflow-report: review-triage -->\nThe triage of round 1.'
} | jq -s . >"$tmp/gh/comments-1.json"
{
  comment 201 project-owner OWNER 2000-01-01T00:00:00Z "codeyard: fix an old correction"
  comment 202 stranger CONTRIBUTOR 2099-01-01T00:00:00Z "codeyard: fix make it red"
} | jq -s . >"$tmp/gh/comments-2.json"
comment 301 stranger NONE 2099-01-01T00:00:00Z "codeyard: rounds +9" | jq -s . >"$tmp/gh/comments-20.json"
comment 401 stranger NONE 2099-01-01T00:00:00Z "codeyard: rounds +9" | jq -s . >"$tmp/gh/comments-3.json"
before="$(wc -l <"$fake/events")"
queue run >/dev/null
sleep 1
[[ "$(wc -l <"$fake/events")" -eq "$before" ]] || fail "a comment of a stranger, a report, or an old command did something: $(tail -n +"$((before + 1))" "$fake/events")"
grep -q "is not the owner, a member, or a collaborator" "$repo/.agents/queue/1/comment-101" || fail "the stranger's answer is not marked as ignored"
grep -q "a report of the workflow" "$repo/.agents/queue/1/comment-102" || fail "the report is not marked as ignored"
grep -q "before the queue watched" "$repo/.agents/queue/2/comment-201" || fail "the old correction is not marked as ignored"
grep -q "is not the owner" "$repo/.agents/queue/2/comment-202" || fail "the stranger's correction is not marked as ignored"
grep -q "is not the owner" "$repo/.agents/queue/2/comment-301" || fail "the stranger's rounds on the pull request are not marked as ignored"
[[ ! -e "$repo/.agents/queue/3/rounds" ]] || fail "a stranger's 'codeyard: rounds +9' raised the limit"

# ------------------------------------------------------------ the three comment kinds

jq --argjson c "$(comment 103 project-owner OWNER 2099-01-02T00:00:00Z "Use the second option.")" '. + [$c]' \
  "$tmp/gh/comments-1.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-1.json"
jq --argjson c "$(comment 302 project-owner OWNER 2099-01-02T00:00:00Z $'codeyard: fix\nThe button must be blue.')" '. + [$c]' \
  "$tmp/gh/comments-20.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-20.json"
jq --argjson c "$(comment 402 maintainer COLLABORATOR 2099-01-02T00:00:00Z "codeyard: rounds +2")" '. + [$c]' \
  "$tmp/gh/comments-3.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-3.json"
echo 0 >"$fake/run-exit-1"
echo 0 >"$fake/run-exit-3"
# The fix uses its rounds, without 'rounds +n'.
echo 1 >"$fake/run-exit-2-fix"
printf 'run-feature.sh stopped: 5 review rounds are used and round 7 still has findings that must be fixed\n' >"$fake/run-out-2-fix"
rm -f "$repo/.agents/queue/1/run.exit" "$repo/.agents/queue/3/run.exit"
# The exit records come back as the stops left them, so that the queue sees
# them; the steps are started again and write new ones.
printf '3\n2026-01-01T00:00:00Z\n' >"$repo/.agents/queue/1/run.exit"
printf '1\n2026-01-01T00:00:00Z\n' >"$repo/.agents/queue/3/run.exit"
queue run --max-parallel 5 >/dev/null
finished 1 run
finished 2 fix
finished 3 run
# The answer: #1 runs again.
[[ "$(events '^run 1$')" -eq 2 ]] || fail "the answer of the owner did not start #1 again: $(cat "$fake/events")"
grep -q "^done: the answer to the stop with status 3" "$repo/.agents/queue/1/comment-103" || fail "the answer is not marked as done"
# The correction: the decision first, then the resumed implementer, then
# --owner-finding.
grep -n "" "$fake/events" | grep -E "decision 2 |start 2 |run 2 " >"$tmp/order"
[[ "$(sed -n 1p "$tmp/order")" == *"decision 2 Correction on pull request #20: The button must be blue. --source https://github.com/o/r/issues/1#issuecomment-302" ]] ||
  fail "the correction was not recorded first with its link: $(cat "$tmp/order")"
[[ "$(sed -n 2p "$tmp/order")" == *"start 2 --resume --unattended" ]] || fail "the implementer was not resumed after the record: $(cat "$tmp/order")"
[[ "$(sed -n 3p "$tmp/order")" == *"run 2 --owner-finding" ]] || fail "run-feature.sh --owner-finding did not follow: $(cat "$tmp/order")"
grep -q "owner decision 1 (https://github.com/o/r/issues/1#issuecomment-302)" "$tmp/wt-2/.agents/handoffs/2.md" ||
  fail "the handoff note does not name the correction"
grep -q "> The button must be blue." "$tmp/wt-2/.agents/handoffs/2.md" || fail "the handoff note does not quote the correction"
# The rounds: recorded, and the run that used its rounds goes on with them.
[[ "$(events '^decision 3 Review rounds: the owner allows 2 more review rounds for this feature (codeyard: rounds +2). --source https://github.com/o/r/issues/1#issuecomment-402$')" -eq 1 ]] ||
  fail "'codeyard: rounds +2' was not recorded as a decision: $(cat "$fake/events")"
[[ "$(events '^run 3 --rounds +2 --decision https://github.com/o/r/issues/1#issuecomment-402$')" -eq 1 ]] ||
  fail "the run that used its rounds did not start again with the higher limit: $(cat "$fake/events")"

# ------------------------------------------------------------ exactly once, over two passes

before="$(wc -l <"$fake/events")"
queue run --max-parallel 5 >/dev/null
queue run --max-parallel 5 >/dev/null
sleep 1
[[ "$(wc -l <"$fake/events")" -eq "$before" ]] || fail "a comment acted twice: $(tail -n +"$((before + 1))" "$fake/events")"
# The fix that used its rounds is an owner decision in status.sh.
grep -q "the fix of the owner's correction stopped: its review rounds are used" <<<"$(overview 2)" ||
  fail "the fix that used its rounds is no owner decision: $(overview 2)"
out="$(status)"
grep -q "the fix of the owner's correction stopped: its review rounds are used" <<<"$out" ||
  fail "status.sh does not show the fix that used its rounds: $out"
[[ "$(events '^run 2')" -eq 1 ]] || fail "the fix that used its rounds was started again"
# 'codeyard: rounds +1' on the pull request: the fix goes on with the rounds.
jq --argjson c "$(comment 303 project-owner OWNER 2099-01-03T00:00:00Z "codeyard: rounds +1")" '. + [$c]' \
  "$tmp/gh/comments-20.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-20.json"
echo 0 >"$fake/run-exit-2-fix"
rm -f "$fake/run-out-2-fix"
queue run >/dev/null
wait_for "$fake/events"
for ((i = 0; i < 100; i++)); do [[ "$(events '^run 2 ')" -lt 2 ]] || break; sleep 0.1; done
[[ "$(events '^start 2 --resume --unattended$')" -eq 2 && "$(events '^run 2 --rounds +1 --decision https://github.com/o/r/issues/1#issuecomment-303 --owner-finding$')" -eq 1 ]] ||
  fail "the fix that used its rounds did not go on with 'rounds +1': $(cat "$fake/events")"

# ------------------------------------------------------------ a correction that cannot be recorded

finished 2 fix
touch "$fake/decision-fail"
jq --argjson c "$(comment 304 project-owner OWNER 2099-01-04T00:00:00Z "codeyard: fix and the label too")" '. + [$c]' \
  "$tmp/gh/comments-20.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-20.json"
before="$(events '^start 2')"
queue run >/dev/null
sleep 1
[[ "$(events '^start 2')" -eq "$before" ]] || fail "a fix started although its correction was not recorded"
grep -q "record-decision.sh could not record the correction" <<<"$(overview 2)" || fail "the failed record is no owner decision: $(overview 2)"
[[ ! -e "$repo/.agents/queue/2/comment-304" ]] || fail "the correction that was not recorded is marked"
rm -f "$fake/decision-fail"
queue run >/dev/null
finished 2 fix
for ((i = 0; i < 100; i++)); do [[ "$(events '^start 2')" -le "$before" ]] || break; sleep 0.1; done
[[ "$(events '^start 2')" -eq $((before + 1)) ]] || fail "the correction was not taken in the next pass"
[[ "$(events 'and the label too')" -eq 1 ]] || fail "the correction was not recorded exactly once"

# ------------------------------------------------------------ rounds before the first run

# #4 waits for the merge of #9; 'codeyard: rounds +3' before it starts
# applies to its first run.
echo "4 after-merge 9" >>"$repo/.agents/queue.conf"
queue run >/dev/null
comment 501 project-owner OWNER 2099-01-01T00:00:00Z "codeyard: rounds +3" | jq -s . >"$tmp/gh/comments-4.json"
queue run >/dev/null
grep -q "^done: 3 more review rounds (owner decision 1) for the next run of #4" "$repo/.agents/queue/4/comment-501" ||
  fail "the rounds of a waiting Issue are not recorded: $(cat "$repo/.agents/queue/4/comment-501" 2>/dev/null)"
[[ "$(events '^run 4')" -eq 0 ]] || fail "#4 started before the merge of #9"
jq -n '[{number: 99, headRefName: "feature/9-x", headRefOid: "9999", baseRefName: "main", mergeCommit: {oid: "9999"}, body: "Closes #9"}]' >"$tmp/gh/merged.json"
queue run >/dev/null
finished 4 run
[[ "$(events '^run 4 --rounds +3 --decision https://github.com/o/r/issues/1#issuecomment-501$')" -eq 1 ]] ||
  fail "the first run of #4 did not get the rounds the owner added: $(cat "$fake/events")"

# ------------------------------------------------------------ rounds above the ceiling

# The rounds that queue.sh accepts are those that run-feature.sh honors.
# (The limits are read through round_limits: the script is read, not run.)
round_limits() { sed -nE 's/^(MAX_ROUNDS|ROUNDS_CEILING|QUEUE_ROUNDS_BASE|QUEUE_ROUNDS_CEILING)=([0-9]+)$/\2/p' "$1" | paste -sd ' ' -; }
[[ "$(round_limits "$source_root/scripts/run-feature.sh")" == "5 20" && "$(round_limits "$repo/scripts/queue.sh")" == "5 20" ]] ||
  fail "the round limits of queue.sh and run-feature.sh differ"
# #4 has 3 more rounds: 12 more fit the ceiling of 20, 13 (or 100) do not.
decisions_before="$(events '^decision 4 ')"
runs_before="$(events '^run 4')"
jq --argjson a "$(comment 502 project-owner OWNER 2099-01-02T00:00:00Z "codeyard: rounds +13")" \
  --argjson b "$(comment 503 project-owner OWNER 2099-01-03T00:00:00Z "codeyard: rounds +100")" '. + [$a, $b]' \
  "$tmp/gh/comments-4.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-4.json"
queue run >/dev/null
sleep 1
[[ "$(events '^decision 4 ')" -eq "$decisions_before" ]] || fail "rounds above the ceiling were recorded: $(cat "$fake/events")"
[[ "$(events '^run 4')" -eq "$runs_before" ]] || fail "rounds above the ceiling started a run: $(cat "$fake/events")"
[[ "$(awk '{ s += $1 } END { print s + 0 }' "$repo/.agents/queue/4/rounds")" -eq 3 ]] || fail "rounds above the ceiling raised the limit"
for id in 502 503; do
  grep -q "^refused: .*more than the 12 review rounds that can still be added" "$repo/.agents/queue/4/comment-$id" ||
    fail "comment $id above the ceiling is not refused: $(cat "$repo/.agents/queue/4/comment-$id" 2>/dev/null)"
done
queue run >/dev/null
grep -q "'codeyard: rounds +13' (https://github.com/o/r/issues/1#issuecomment-502) is more than the 12 review rounds" <<<"$(overview 4)" ||
  fail "the refused rounds are no owner decision in a later pass: $(overview 4)"
grep -q "'codeyard: rounds +100'" <<<"$(status)" || fail "status.sh does not show the refused rounds: $(status)"
jq --argjson c "$(comment 504 project-owner OWNER 2099-01-04T00:00:00Z "codeyard: rounds +12")" '. + [$c]' \
  "$tmp/gh/comments-4.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-4.json"
queue run >/dev/null
grep -q "^done: 12 more review rounds" "$repo/.agents/queue/4/comment-504" ||
  fail "rounds up to the ceiling are not accepted: $(cat "$repo/.agents/queue/4/comment-504" 2>/dev/null)"

# ------------------------------------------------------------ a pass that stopped halfway

# A pass can stop between its writes: after record-decision.sh, before the
# rounds are added; after they are added, before the comment is marked. The
# next pass records nothing again and adds the rounds once.
# decided <issue> <id> <text>: the decision of comment <id> is on the Issue,
# as a pass that stopped right after record-decision.sh leaves it.
decided() {
  local n=$(($(cat "$fake/decisions-$1" 2>/dev/null || echo 0) + 1))
  echo "$n" >"$fake/decisions-$1"
  printf '%s. 2099-01-01 (@project-owner, [source](https://github.com/o/r/issues/1#issuecomment-%s)): %s\n' "$n" "$2" "$3" >>"$tmp/gh/body-$1"
  echo "$n"
}
decisions_before="$(events '^decision 3 ')"
n405="$(decided 3 405 "Review rounds: the owner allows 1 more review rounds for this feature (codeyard: rounds +1).")"
jq --argjson c "$(comment 405 project-owner OWNER 2099-01-05T00:00:00Z "codeyard: rounds +1")" '. + [$c]' \
  "$tmp/gh/comments-3.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-3.json"
queue run >/dev/null
[[ "$(events '^decision 3 ')" -eq "$decisions_before" ]] || fail "a decision already on the Issue was recorded again: $(cat "$fake/events")"
[[ "$(grep -c 'issuecomment-405$' "$repo/.agents/queue/3/rounds")" -eq 1 ]] || fail "the recorded rounds +1 were not added once: $(cat "$repo/.agents/queue/3/rounds")"
grep -q "(owner decision $n405)" "$repo/.agents/queue/3/comment-405" || fail "the comment does not name the decision on the Issue: $(cat "$repo/.agents/queue/3/comment-405")"
n406="$(decided 3 406 "Review rounds: the owner allows 2 more review rounds for this feature (codeyard: rounds +2).")"
echo "2 https://github.com/o/r/issues/1#issuecomment-406" >>"$repo/.agents/queue/3/rounds"
jq --argjson c "$(comment 406 project-owner OWNER 2099-01-06T00:00:00Z "codeyard: rounds +2")" '. + [$c]' \
  "$tmp/gh/comments-3.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-3.json"
queue run >/dev/null
queue run >/dev/null
[[ "$(events '^decision 3 ')" -eq "$decisions_before" ]] || fail "a decision already on the Issue was recorded again: $(cat "$fake/events")"
[[ "$(grep -c 'issuecomment-406$' "$repo/.agents/queue/3/rounds")" -eq 1 ]] || fail "the added rounds +2 were added twice: $(cat "$repo/.agents/queue/3/rounds")"
[[ "$(awk '{ s += $1 } END { print s + 0 }' "$repo/.agents/queue/3/rounds")" -eq 5 ]] || fail "the rounds of #3 are not 2 + 1 + 2: $(cat "$repo/.agents/queue/3/rounds")"
grep -q "(owner decision $n406)" "$repo/.agents/queue/3/comment-406" || fail "the comment does not name the decision on the Issue: $(cat "$repo/.agents/queue/3/comment-406")"
# A correction already on the Issue, its comment unmarked: the fix starts
# with that decision, recorded once.
decisions_before="$(events '^decision 2 ')"
starts_before="$(events '^start 2')"
n305="$(decided 2 305 "Correction on pull request #20: and the footer")"
jq --argjson c "$(comment 305 project-owner OWNER 2099-01-05T00:00:00Z "codeyard: fix and the footer")" '. + [$c]' \
  "$tmp/gh/comments-20.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-20.json"
queue run >/dev/null
finished 2 fix
[[ "$(events '^decision 2 ')" -eq "$decisions_before" ]] || fail "a correction already on the Issue was recorded again: $(cat "$fake/events")"
[[ "$(events '^start 2')" -eq $((starts_before + 1)) ]] || fail "the recorded correction did not start its fix once: $(cat "$fake/events")"
grep -q "^done: the correction is owner decision $n305; the fix started" "$repo/.agents/queue/2/comment-305" ||
  fail "the correction does not name the decision on the Issue: $(cat "$repo/.agents/queue/2/comment-305")"
# The body cannot be read: nothing is recorded, the comment waits.
touch "$tmp/gh/body-fail"
jq --argjson c "$(comment 407 project-owner OWNER 2099-01-07T00:00:00Z "codeyard: rounds +1")" '. + [$c]' \
  "$tmp/gh/comments-3.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-3.json"
queue run >/dev/null
[[ "$(events "issuecomment-407$")" -eq 0 ]] || fail "a decision was recorded although the decisions could not be read: $(cat "$fake/events")"
[[ ! -e "$repo/.agents/queue/3/comment-407" ]] || fail "a comment was marked although the decisions could not be read"
grep -q "the owner decisions of Issue #3 could not be read" <<<"$(overview 3)" || fail "the unread decisions are no owner decision: $(overview 3)"
rm -f "$tmp/gh/body-fail"
queue run >/dev/null
finished 3 run

# ------------------------------------------------------------ a pass that stopped after the start

# A pass can stop after it started the step of a comment, before it marked
# the comment done: the comment is still 'recorded <n>' (or unmarked). The
# next pass, while the step runs or after it ended, starts nothing again.
# interrupted <issue> <id> <outcome>: the comment as such a pass leaves it.
interrupted() {
  printf '%s\n' "$3" >"$repo/.agents/queue/$1/comment-$2"
}
# running_step <issue> <kind>: waits until the step started.
running_step() {
  wait_for "$repo/.agents/queue/$1/$2.process"
  [[ ! -e "$repo/.agents/queue/$1/$2.exit" ]] || fail "the $2 step of #$1 is not running"
}
# A correction: its fix still runs, then it ended.
echo 3 >"$fake/run-sleep-2-fix"
starts_before="$(events '^start 2')"
jq --argjson c "$(comment 306 project-owner OWNER 2099-01-06T00:00:00Z "codeyard: fix and the header")" '. + [$c]' \
  "$tmp/gh/comments-20.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-20.json"
queue run >/dev/null
running_step 2 fix
[[ "$(events '^start 2')" -eq $((starts_before + 1)) ]] || fail "the correction 306 did not start its fix: $(cat "$fake/events")"
n306="$(sed -n 's/^done: the correction is owner decision \([0-9]*\);.*/\1/p' "$repo/.agents/queue/2/comment-306")"
interrupted 2 306 "recorded $n306"
queue run >/dev/null
grep -q "^done: the fix step was started for this comment (running)" "$repo/.agents/queue/2/comment-306" ||
  fail "a correction whose fix runs is not marked done: $(cat "$repo/.agents/queue/2/comment-306")"
finished 2 fix
interrupted 2 306 "recorded $n306"
queue run >/dev/null
queue run >/dev/null
sleep 1
[[ "$(events '^start 2')" -eq $((starts_before + 1)) ]] || fail "the fix of correction 306 started again after the pass stopped: $(cat "$fake/events")"
grep -q "^done: the fix step was started for this comment (ended 0)" "$repo/.agents/queue/2/comment-306" ||
  fail "a correction whose fix ended is not marked done: $(cat "$repo/.agents/queue/2/comment-306")"
rm -f "$fake/run-sleep-2-fix"
# A rounds comment that started a stopped run again: the run still runs,
# then it ended (on its rounds again, so that it could be started again).
echo 1 >"$fake/run-exit-3"
printf 'run-feature.sh stopped: 8 review rounds are used and round 8 still has findings that must be fixed\n' >"$fake/run-out-3"
printf '1\n2026-01-01T00:00:00Z\n' >"$repo/.agents/queue/3/run.exit"
printf 'run-feature.sh stopped: 8 review rounds are used\n' >"$repo/.agents/queue/3/run.log"
echo 3 >"$fake/run-sleep-3"
runs_before="$(events '^run 3')"
jq --argjson c "$(comment 408 project-owner OWNER 2099-01-08T00:00:00Z "codeyard: rounds +1")" '. + [$c]' \
  "$tmp/gh/comments-3.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-3.json"
queue run >/dev/null
running_step 3 run
[[ "$(events '^run 3')" -eq $((runs_before + 1)) ]] || fail "'codeyard: rounds +1' did not start the stopped run again: $(cat "$fake/events")"
n408="$(sed -n 's/^done: 1 more review rounds (owner decision \([0-9]*\)).*/\1/p' "$repo/.agents/queue/3/comment-408")"
interrupted 3 408 "recorded $n408"
queue run >/dev/null
grep -q "^done: the run step was started for this comment (running)" "$repo/.agents/queue/3/comment-408" ||
  fail "a rounds comment whose run runs is not marked done: $(cat "$repo/.agents/queue/3/comment-408")"
finished 3 run
interrupted 3 408 "recorded $n408"
queue run >/dev/null
queue run >/dev/null
sleep 1
[[ "$(events '^run 3')" -eq $((runs_before + 1)) ]] || fail "the run of rounds comment 408 started again after the pass stopped: $(cat "$fake/events")"
grep -q "^done: the run step was started for this comment (ended 1)" "$repo/.agents/queue/3/comment-408" ||
  fail "a rounds comment whose run ended is not marked done: $(cat "$repo/.agents/queue/3/comment-408")"
[[ "$(grep -c 'issuecomment-408$' "$repo/.agents/queue/3/rounds")" -eq 1 ]] || fail "the rounds of comment 408 were added twice"
rm -f "$fake/run-sleep-3"
echo 0 >"$fake/run-exit-3"
rm -f "$fake/run-out-3"

# ------------------------------------------------------------ the rounds of the standing decisions

# The rounds that the queue passes are those of the standing decisions of
# 'codeyard: rounds +<n>' in the Issue's block, not of its local rounds file:
# a replaced rounds decision adds nothing, a correction is never the
# decision, and the standing ones are added together.
standing_before="$(awk '{ s += $1 } END { print s + 0 }' "$repo/.agents/queue/3/rounds")"
n402="$(sed -n 's/^\([0-9]*\)\. .*issuecomment-402)): Review rounds: .*/\1/p' "$tmp/gh/body-3")"
[[ -n "$n402" ]] || fail "the decision of 'codeyard: rounds +2' (402) is not in the body of #3: $(cat "$tmp/gh/body-3")"
decided 3 410 "Replaces decision $n402. No more rounds from that comment." >/dev/null
decided 3 411 "Correction on pull request #30: and the title" >/dev/null
runs_before="$(events '^run 3')"
jq --argjson c "$(comment 409 project-owner OWNER 2099-01-09T00:00:00Z "codeyard: rounds +1")" '. + [$c]' \
  "$tmp/gh/comments-3.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-3.json"
queue run >/dev/null
finished 3 run
expected="$((standing_before - 2 + 1))"
[[ "$(events "^run 3 --rounds +$expected --decision https://github.com/o/r/issues/1#issuecomment-409$")" -eq 1 && "$(events '^run 3')" -eq $((runs_before + 1)) ]] ||
  fail "the run of #3 did not get the $expected rounds of the standing decisions (the replaced +2 counted, or the correction is the decision): $(cat "$fake/events")"

# ------------------------------------------------------------ flaky CI

# The jobs of run 7 as 'gh run view 7 --json jobs' gives them: the
# databaseId differs from the number in the check's browser link.
jq -n '{jobs: [{name: "group-self-tests-1", databaseId: 9070}, {name: "group-docs", databaseId: 9071},
  {name: "group-lint", databaseId: 9072}]}' >"$tmp/gh/jobs-7.json"
jq -n '[{name: "group-self-tests-1", state: "CANCELLED", link: "https://github.com/o/r/actions/runs/7/job/70"},
  {name: "group-docs", state: "FAILURE", link: "https://github.com/o/r/actions/runs/7/job/71"},
  {name: "group-lint", state: "SUCCESS", link: "https://github.com/o/r/actions/runs/7/job/72"}]' >"$tmp/gh/checks-20.json"
queue run >/dev/null
[[ "$(cat "$tmp/gh/reruns" 2>/dev/null)" == "--job 9070" ]] || fail "the cancelled check was not re-run once by its job's databaseId, or a test failure was: $(cat "$tmp/gh/reruns" 2>/dev/null)"
grep -q "^aaaa	group-self-tests-1	https://github.com/o/r/actions/runs/7/job/70	[0-9TZ:-]*$" "$repo/.agents/queue/2/ci-reruns" || fail "the re-run is not recorded"
queue run >/dev/null
[[ "$(wc -l <"$tmp/gh/reruns")" -eq 1 ]] || fail "the same cancelled check was re-run twice"
[[ "$(overview 2)" != *"CI check"* ]] || fail "a re-run that has not finished is an owner decision: $(overview 2)"
# The re-run is cancelled too: the owner decides.
jq -n '[{name: "group-self-tests-1", state: "CANCELLED", link: "https://github.com/o/r/actions/runs/7/job/73"}]' >"$tmp/gh/checks-20.json"
queue run >/dev/null
[[ "$(wc -l <"$tmp/gh/reruns")" -eq 1 ]] || fail "a second cancellation was re-run"
grep -q "the CI check 'group-self-tests-1' of pull request #20 ended with CANCELLED again after one re-run" <<<"$(overview 2)" ||
  fail "the second cancellation is no owner decision: $(overview 2)"
out="$(status)"
grep -q "ended with CANCELLED again after one re-run" <<<"$out" || fail "status.sh does not show the second cancellation: $out"
# The re-run fails with the same link. Right after the re-run, gh pr
# checks can still show the old result (it started before the re-run):
# that raises nothing; a result that started after the re-run is the
# second failure, though its link is unchanged.
jq -n '[{name: "group-docs", state: "CANCELLED", startedAt: "2000-01-01T00:00:00Z",
  link: "https://github.com/o/r/actions/runs/7/job/71"}]' >"$tmp/gh/checks-20.json"
queue run >/dev/null
[[ "$(sed -n 2p "$tmp/gh/reruns")" == "--job 9071" ]] || fail "the cancelled check group-docs was not re-run: $(cat "$tmp/gh/reruns")"
grep -q . <<<"$(awk -F '\t' '$2 == "group-docs" && $4 ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$/' \
  "$repo/.agents/queue/2/ci-reruns")" || fail "the re-run time is not recorded: $(cat "$repo/.agents/queue/2/ci-reruns")"
queue run >/dev/null
[[ "$(wc -l <"$tmp/gh/reruns")" -eq 2 ]] || fail "the old result of group-docs was re-run again"
[[ "$(overview 2)" != *"'group-docs' of pull request #20 ended with CANCELLED again"* ]] ||
  fail "the old result right after the re-run is an owner decision: $(overview 2)"
jq -n '[{name: "group-docs", state: "CANCELLED", link: "https://github.com/o/r/actions/runs/7/job/71"}]' >"$tmp/gh/checks-20.json"
queue run >/dev/null
[[ "$(overview 2)" != *"'group-docs' of pull request #20 ended with CANCELLED again"* ]] ||
  fail "a same-link result without startedAt is an owner decision: $(overview 2)"
jq -n '[{name: "group-docs", state: "CANCELLED", startedAt: "2099-01-01T00:00:00Z",
  link: "https://github.com/o/r/actions/runs/7/job/71"}]' >"$tmp/gh/checks-20.json"
queue run >/dev/null
[[ "$(wc -l <"$tmp/gh/reruns")" -eq 2 ]] || fail "a second cancellation with the same link was re-run"
grep -q "the CI check 'group-docs' of pull request #20 ended with CANCELLED again after one re-run" <<<"$(overview 2)" ||
  fail "a second cancellation with the same link is no owner decision: $(overview 2)"
# A ci-reruns line in the old three-field format: a same-link result raises
# nothing, as before; a different link is the second failure.
printf 'aaaa\tgroup-old\thttps://github.com/o/r/actions/runs/7/job/75\n' >>"$repo/.agents/queue/2/ci-reruns"
jq -n '[{name: "group-old", state: "CANCELLED", startedAt: "2099-01-01T00:00:00Z",
  link: "https://github.com/o/r/actions/runs/7/job/75"}]' >"$tmp/gh/checks-20.json"
queue run >/dev/null
[[ "$(wc -l <"$tmp/gh/reruns")" -eq 2 ]] || fail "a check of an old ci-reruns line was re-run"
[[ "$(overview 2)" != *"'group-old' of pull request #20"* ]] || fail "an old-format line with the same link is an owner decision: $(overview 2)"
jq -n '[{name: "group-old", state: "CANCELLED", link: "https://github.com/o/r/actions/runs/7/job/76"}]' >"$tmp/gh/checks-20.json"
queue run >/dev/null
grep -q "the CI check 'group-old' of pull request #20 ended with CANCELLED again after one re-run" <<<"$(overview 2)" ||
  fail "an old-format line with a different link is no owner decision: $(overview 2)"
# A check whose link names the run but no job (and whose run has no job
# of its name): the failed jobs of that run are re-run, with the run ID alone.
jq -n '[{name: "group-setup", state: "STARTUP_FAILURE", link: "https://github.com/o/r/actions/runs/8"}]' >"$tmp/gh/checks-20.json"
queue run >/dev/null
[[ "$(sed -n 3p "$tmp/gh/reruns")" == "8 --failed" ]] || fail "a check without a job was not re-run by its run ID: $(cat "$tmp/gh/reruns")"
[[ "$(overview 2)" != *"gh could not re-run it"* ]] || fail "a re-run was refused: $(overview 2)"
# A job link whose run has no job of the check's name, and whose number is
# no databaseId: the number is not passed to --job; the run's failed jobs are.
jq -n '[{name: "group-other", state: "CANCELLED", link: "https://github.com/o/r/actions/runs/7/job/74"}]' >"$tmp/gh/checks-20.json"
queue run >/dev/null
[[ "$(sed -n 4p "$tmp/gh/reruns")" == "7 --failed" ]] || fail "a job without a databaseId was not re-run by its run ID: $(cat "$tmp/gh/reruns")"
[[ "$(overview 2)" != *"gh could not re-run it"* ]] || fail "a re-run was refused: $(overview 2)"
echo '[]' >"$tmp/gh/checks-20.json"

# ------------------------------------------------------------ the supervisor

# Without the role 'supervisor' the queue calls no supervisor (every pass
# above). With it (Issue 366), the queue calls supervise.sh, here a fake
# that writes what it was asked: 'criteria' for a comment of the owner in
# free text on a feature with an open pull request, 'conflicts' before a run
# starts, 'screenshots' for a published pull request with screenshots on
# both sides, and 'status' at the end of the pass. What the supervisor
# answers changes no rule of the queue: the run starts either way.
cat >"$repo/scripts/supervise.sh" <<'SUPERVISE'
#!/usr/bin/env bash
echo "supervise $*" >>"$FAKE_DIR/events"
if [[ "$1" == conflicts && -e "$FAKE_DIR/conflict-$2" ]]; then
  echo "supervisor conflicts #$2: posted 1 possible conflicts on #$2: https://github.com/o/r/issues/$2#issuecomment-1"
else
  echo "supervisor $1${2:+ #$2}: nothing posted"
fi
SUPERVISE
chmod +x "$repo/scripts/supervise.sh"
printf 'supervisor: codex model-s\n' >"$repo/.agents/agents.conf"
queue run --no-supervisor >/dev/null
[[ "$(events '^supervise')" -eq 0 ]] || fail "--no-supervisor called the supervisor: $(cat "$fake/events")"
queue run >/dev/null
[[ "$(events '^supervise status$')" -eq 1 ]] || fail "the pass did not call the status task once at its end: $(cat "$fake/events")"
# A comment in free text on the open pull request of #2; another written
# before the watch, and a stranger's, are not judged.
jq --argjson a "$(comment 310 project-owner OWNER 2099-01-10T00:00:00Z "The header should be smaller.")" \
  --argjson b "$(comment 311 project-owner OWNER 2000-01-10T00:00:00Z "An old remark.")" \
  --argjson c "$(comment 312 stranger NONE 2099-01-10T00:00:01Z "Make it pink.")" '. + [$a, $b, $c]' \
  "$tmp/gh/comments-20.json" >"$tmp/c" && mv "$tmp/c" "$tmp/gh/comments-20.json"
queue run >/dev/null
[[ "$(events '^supervise criteria 2 310$')" -eq 1 && "$(events '^supervise criteria')" -eq 1 ]] ||
  fail "the owner's comment in free text was not given to the supervisor once, or another was: $(cat "$fake/events")"
grep -q "^seen: no stop of #2 waits for an answer; supervisor criteria #2: nothing posted" "$repo/.agents/queue/2/comment-310" ||
  fail "the supervisor's outcome is not kept with the comment: $(cat "$repo/.agents/queue/2/comment-310")"
queue run >/dev/null
[[ "$(events '^supervise criteria')" -eq 1 ]] || fail "a comment was given to the supervisor twice"
# A new Issue: the supervisor reads its criteria before its run, and a note
# on conflicts is an owner decision of the pass, while the run starts.
echo 5 >>"$repo/.agents/queue.conf"
: >"$fake/conflict-5"
queue run >/dev/null
finished 5 run
[[ "$(grep -n -e '^supervise conflicts 5$' -e '^run 5' "$fake/events" | cut -d: -f2 | paste -sd ' ' -)" == "supervise conflicts 5 run 5" ]] ||
  fail "the supervisor did not read the criteria of #5 before its run, or the run did not start: $(cat "$fake/events")"
grep -q "read the supervisor's note on acceptance criteria that may conflict: 1 possible conflicts on #5" <<<"$(overview 5)" ||
  fail "the note on conflicts is no owner decision: $(overview 5)"
# Screenshots on both sides of the published #2.
mkdir -p "$tmp/wt-2/website/reports" "$repo/website/reports"
printf 'a' >"$tmp/wt-2/website/reports/home.png"
printf 'b' >"$repo/website/reports/home.png"
queue run >/dev/null
[[ "$(events '^supervise screenshots 2$')" -eq 1 ]] || fail "the screenshots of #2 were not given to the supervisor: $(cat "$fake/events")"
# The supervisor that fails changes nothing of the pass.
printf '#!/usr/bin/env bash\nexit 1\n' >"$repo/scripts/supervise.sh"
queue run >/dev/null || fail "a failing supervisor failed the pass"
grep -q "the supervisor's status task failed with status 1" <<<"$(queue run)" || fail "the failure of the supervisor is not said"

# What may start is read again after the conflicts task, which takes its
# time: a stop of the queue, or a disk that fills, during the task prevents
# the start. The fake does that during 'conflicts' when asked to.
cat >"$repo/scripts/supervise.sh" <<'SUPERVISE'
#!/usr/bin/env bash
echo "supervise $*" >>"$FAKE_DIR/events"
if [[ "$1" == conflicts ]]; then
  [[ ! -e "$FAKE_DIR/stop-during-$2" ]] || printf 'since=2099-01-01T00:00:00Z\n' >.agents/queue/stopped
  [[ ! -e "$FAKE_DIR/fill-during-$2" ]] || echo 1024 >"$FAKE_DIR/df-kb"
  [[ ! -e "$FAKE_DIR/hang-during-$2" ]] || sleep 300
fi
echo "supervisor $1${2:+ #$2}: nothing posted"
SUPERVISE
chmod +x "$repo/scripts/supervise.sh"
echo 6 >>"$repo/.agents/queue.conf"
: >"$fake/stop-during-6"
queue run >/dev/null
[[ "$(events '^supervise conflicts 6$')" -eq 1 ]] || fail "the supervisor did not read the criteria of #6: $(cat "$fake/events")"
[[ "$(events '^run 6')" -eq 0 && ! -e "$repo/.agents/queue/6/run.process" ]] ||
  fail "#6 started although the queue was stopped during the conflicts task: $(cat "$fake/events")"
[[ "$(overview 6)" == "waiting: ready; the queue is stopped (./scripts/queue.sh resume) |"* ]] ||
  fail "#6 does not say that the stop prevented its start: $(overview 6)"
rm "$fake/stop-during-6"
queue resume >/dev/null
: >"$fake/fill-during-6"
queue run >/dev/null
[[ "$(events '^run 6')" -eq 0 ]] || fail "#6 started although the disk fell below the limit during the conflicts task: $(cat "$fake/events")"
[[ "$(overview 6)" == "waiting: ready; 0 GB free in "*"below the limit of 15 GB"*"| free disk space: 0 GB free in "* ]] ||
  fail "#6 does not say that the disk prevented its start, as an owner decision: $(overview 6)"
rm "$fake/fill-during-6" "$fake/df-kb"
queue run >/dev/null
finished 6 run
[[ "$(events '^run 6$')" -eq 1 ]] || fail "#6 did not start once nothing blocked it: $(cat "$fake/events")"

# A supervisor task that hangs is stopped at --supervisor-timeout: the pass
# says so, ends, releases the lock, and still starts the ready run.
echo 7 >>"$repo/.agents/queue.conf"
: >"$fake/hang-during-7"
began="$(date +%s)"
out="$(QUEUE_SUPERVISOR_TIMEOUT=1 queue run)" || fail "a supervisor task that timed out failed the pass"
[[ $(($(date +%s) - began)) -lt 60 ]] || fail "the pass waited for the hanging supervisor task"
grep -q "^#7: the supervisor's conflicts task timed out after 1 s" <<<"$out" || fail "the timeout is not said in one line: $out"
grep -q "^supervisor conflicts: timed out after 1 s" "$repo/.agents/queue/supervisor/log" || fail "the timeout is not in the log"
finished 7 run
[[ "$(events '^run 7$')" -eq 1 ]] || fail "#7 did not start after its supervisor task timed out: $(cat "$fake/events")"
[[ ! -e "$repo/.agents/queue/lock" ]] || fail "the queue lock was kept after the pass: $(ls -la "$repo/.agents/queue/lock")"
rm "$fake/hang-during-7"
out="$(queue run --supervisor-timeout 5)"
[[ "$out" != *"Another queue.sh run"* ]] || fail "the next pass found the lock taken: $out"
queue run --supervisor-timeout 0 >/dev/null 2>&1 && fail "--supervisor-timeout 0 was taken"
QUEUE_SUPERVISOR_TIMEOUT=x queue run >/dev/null 2>&1 && fail "QUEUE_SUPERVISOR_TIMEOUT=x was taken"
# The timeout applies to runs only: stop, resume and reset work with a
# malformed QUEUE_SUPERVISOR_TIMEOUT, so the owner can always stop the queue.
out="$(QUEUE_SUPERVISOR_TIMEOUT=x queue stop 2>&1)" || fail "stop failed with QUEUE_SUPERVISOR_TIMEOUT=x: $out"
[[ -f "$repo/.agents/queue/stopped" ]] || fail "stop with QUEUE_SUPERVISOR_TIMEOUT=x wrote no marker"
out="$(QUEUE_SUPERVISOR_TIMEOUT=x queue resume 2>&1)" || fail "resume failed with QUEUE_SUPERVISOR_TIMEOUT=x: $out"
[[ ! -e "$repo/.agents/queue/stopped" ]] || fail "resume with QUEUE_SUPERVISOR_TIMEOUT=x kept the marker"
out="$(QUEUE_SUPERVISOR_TIMEOUT=x queue reset 7 2>&1)" || fail "reset failed with QUEUE_SUPERVISOR_TIMEOUT=x: $out"

echo "queue watch test passed"
