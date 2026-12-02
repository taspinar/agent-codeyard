#!/usr/bin/env bash

set -euo pipefail

# The supervisor (scripts/supervise.sh, Issue 366): a read-only language
# model for judgement tasks, under strict limits. With a fake agent and a
# fake 'gh' that records every call and fails on any call that merges,
# edits an Issue (whose body holds the owner decisions), closes, reviews,
# or writes through the API:
# - each task's result is validated against the rules of its schema, with
#   one retry, and an invalid one posts nothing;
# - a proposed criterion or a conflict without a source that checks out is
#   rejected before posting;
# - no task merges, records a decision, changes a limit or a file, or starts
#   anything; the session is read-only, and a session that changes the
#   working tree posts nothing;
# - the supervisor does not describe the implementer's work with the
#   provider the implementer ran with;
# - each task runs once per input; its comments are marked as the
#   workflow's, so no role takes them as the owner's word.

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

source_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/supervise-test.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "supervise test failed: $*" >&2
  exit 1
}

unset RECORDS_RUN_ID RECORDS_FILE RECORDS_COMMAND RECORDS_KIND RECORDS_SUBJECT RECORDS_VERIFICATION RECORDS_DISABLED AGENT_CONFIG_FILE

source "$source_root/tests/lib-fakes.sh"
make_fake_agents "$tmp/bin"

# The fake GitHub CLI. Every call is logged in calls; a call that merges,
# edits, closes, reviews, or writes through the API is logged in forbidden
# and fails. 'issue view' answers from body-<n>, 'pr list' from open.json,
# 'api .../issues/comments/<id>' from comment-<id>.json, and a comment is
# kept as posted-<kind>-<n>-<k>.md.
gh_dir="$tmp/gh"
mkdir -p "$gh_dir"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
dir="$FAKE_GH_DIR"
echo "$*" >>"$dir/calls"
filter="."
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    --jq) filter="${args[$((i + 1))]}" ;;
    -X | --method | -f | -F | --field | --raw-field | --input) echo "$*" >>"$dir/forbidden"; exit 1 ;;
  esac
done
case "$1 $2" in
  "pr merge" | "pr edit" | "pr close" | "pr review" | "pr ready" | "issue edit" | "issue close" | "issue delete" | \
    "issue transfer" | "repo edit" | "workflow run" | "run rerun" | "secret set" | "variable set" | "label create")
    echo "$*" >>"$dir/forbidden"
    exit 1
    ;;
  "issue view")
    if [[ " $* " == *" --json "* ]]; then
      jq -n --rawfile body "$dir/body-$3" --arg title "Title $3" '{title: $title, body: $body}' | jq -r "$filter"
    else
      echo "Title $3"
    fi
    ;;
  "pr list")
    state=open
    for ((i = 0; i < ${#args[@]}; i++)); do [[ "${args[$i]}" != --state ]] || state="${args[$((i + 1))]}"; done
    jq -r "$filter" "$dir/$state.json" 2>/dev/null || echo '[]'
    ;;
  "issue comment" | "pr comment")
    kind="${1}"
    n=$(($(ls "$dir"/posted-"$kind"-"$3"-*.md 2>/dev/null | wc -l) + 1))
    cp "$5" "$dir/posted-$kind-$3-$n.md"
    echo "https://github.com/o/r/issues/$3#issuecomment-9$n"
    ;;
  api\ *)
    case "$2" in
      repos/*/issues/comments/*) cat "$dir/comment-${2##*/}.json" 2>/dev/null || exit 1 ;;
      repos/*/comments) echo '[]' | jq -r "$filter" ;;
      *) exit 1 ;;
    esac
    ;;
  *) exit 1 ;;
esac
GH
chmod +x "$tmp/bin/gh"
echo '[]' >"$gh_dir/open.json"
echo '[]' >"$gh_dir/merged.json"
export FAKE_GH_DIR="$gh_dir"

repo="$tmp/repo"
mkdir -p "$repo"
copy_workflow "$repo"
workflow_gitignore "$repo/.gitignore"
printf 'implementer: codex model-i\nsupervisor: claude model-s\n' >"$repo/.agents/agents.conf"
mkdir -p "$repo/src" "$repo/.agents/plans" "$repo/.agents/policies"
printf 'ROUTES = [\n  "/",\n  "/about-the-team",\n  "/blog-and-news",\n]\n' >"$repo/src/routes.py"
printf '# Plan 5\n\nThe page lists every route of the site.\n' >"$repo/.agents/plans/5-routes.md"
printf 'max-rounds: 5\n' >"$repo/.agents/policies/limits.conf"
git -C "$repo" init -q -b main
git -C "$repo" add -A
git -C "$repo" -c user.name=Test -c user.email=test@example.com commit -qm "Seed"

cat >"$gh_dir/body-5" <<'BODY'
### Acceptance criteria

- [ ] The site has exactly two routes.
- [ ] The about page shows the team.

## Owner decisions

1. 2099-01-01 (@project-owner, [source](https://github.com/o/r/issues/5#issuecomment-1)): The blog stays online for the whole year.
BODY
jq -n '[{number: 50, headRefName: "feature/5-routes", headRefOid: "abcdef1234567890", url: "https://github.com/o/r/pull/50"}]' >"$gh_dir/open.json"
# comment_json <id> <association> <body> [<on>]: a comment in the shape of the REST API.
comment_json() {
  jq -n --argjson id "$1" --arg association "$2" --arg body "$3" --arg on "${4:-50}" \
    '{id: $id, html_url: "https://github.com/o/r/pull/50#issuecomment-\($id)", user: {login: "project-owner"},
      author_association: $association, created_at: "2099-01-02T00:00:00Z", body: $body,
      issue_url: "https://api.github.com/repos/o/r/issues/\($on)"}' >"$gh_dir/comment-$1.json"
}
comment_json 700 OWNER "The about page must also list the blog, not only the team."

supervise() {
  (
    cd "$repo"
    PATH="$tmp/bin:$ISOLATED_PATH" MOCK_AGENT_LOG="$tmp/agent.log" ./scripts/supervise.sh "$@"
  ) >"$tmp/out" 2>&1
}
posted() {
  ls "$gh_dir"/posted-* 2>/dev/null | wc -l | tr -d ' '
}
state_of_limits() {
  (cd "$repo" && git status --porcelain=v1 --untracked-files=all -- . ':!.agents/queue' && cat .agents/policies/limits.conf .agents/agents.conf)
  cat "$gh_dir/body-5"
}
limits_before="$(state_of_limits)"

# ------------------------------------------------------------ criteria

# A proposal with one criterion whose sources check out, one that cites no
# source, one whose quote is not in the comment, one that cites a line that
# does not hold its quote, two that cite only one side (the comment alone,
# the code alone), and three whose quotes are real but unrelated (review-06
# M1): a criterion that has nothing to do with the comment passage it names,
# a passage of the comment that no comment quote holds, and a passage it
# builds on that no quote of another kind holds. Only the first is posted.
good_source='[{"kind": "comment", "ref": "https://github.com/o/r/pull/50#issuecomment-700", "quote": "must also list the blog"},
  {"kind": "file", "ref": "src/routes.py:4", "quote": "\"/blog-and-news\","}]'
unrelated_source='[{"kind": "comment", "ref": "https://github.com/o/r/pull/50#issuecomment-700", "quote": "not only the team"},
  {"kind": "issue", "ref": "#5", "quote": "The site has exactly two routes."}]'
export MOCK_OUTPUT="$(jq -nc --argjson good "$good_source" --argjson unrelated "$unrelated_source" '{is_correction: true, summary: "Ask @someone to list the blog too.",
  criteria: [
    {criterion: "The about page lists the blog.", from_comment: "must also list the blog", builds_on: "\"/blog-and-news\",", sources: $good},
    {criterion: "The about page is blue.", from_comment: "The about page", builds_on: "The about page shows", sources: []},
    {criterion: "The about page has a photo.", from_comment: "a photo of every member", builds_on: "a photo of every member", sources: [{kind: "comment", ref: "https://github.com/o/r/pull/50#issuecomment-700", quote: "a photo of every member"}]},
    {criterion: "The blog route is first.", from_comment: "list the blog", builds_on: "\"/blog-and-news\",", sources: [{kind: "file", ref: "src/routes.py:2", quote: "\"/blog-and-news\","}]},
    {criterion: "The blog is listed, by the comment alone.", from_comment: "must also list the blog", builds_on: "must also list the blog", sources: [{kind: "comment", ref: "https://github.com/o/r/pull/50#issuecomment-700", quote: "must also list the blog"}]},
    {criterion: "The blog is listed, by the code alone.", from_comment: "list the blog", builds_on: "\"/blog-and-news\",", sources: [{kind: "file", ref: "src/routes.py:4", quote: "\"/blog-and-news\","}]},
    {criterion: "The checkout charges in euros.", from_comment: "not only the team", builds_on: "The site has exactly two routes.", sources: $unrelated},
    {criterion: "Unrelated comment passage: the blog is listed.", from_comment: "must also list the blog", builds_on: "The site has exactly two routes.", sources: $unrelated},
    {criterion: "Unrelated basis: the team is listed.", from_comment: "not only the team", builds_on: "The about page shows the team.", sources: $unrelated}]}')"
supervise criteria 5 700 || { cat "$tmp/out" >&2; fail "the criteria task failed"; }
[[ "$(posted)" -eq 1 && -f "$gh_dir/posted-issue-5-1.md" ]] || fail "the proposal was not posted once on the Issue: $(ls "$gh_dir"; cat "$tmp/out")"
proposal="$(cat "$gh_dir/posted-issue-5-1.md")"
[[ "$(head -n 1 <<<"$proposal")" == "<!-- workflow-report: supervisor-proposal -->" ]] || fail "the proposal is not marked as a report of the workflow: $proposal"
grep -Fq "A proposal, not a decision." <<<"$proposal" || fail "the proposal does not say that it is no decision: $proposal"
grep -Fq -- "- [ ] The about page lists the blog." <<<"$proposal" || fail "the criterion with sources was not posted: $proposal"
grep -Fq 'source: file src/routes.py:4: “"/blog-and-news",”' <<<"$proposal" || fail "the sources are not shown: $proposal"
for rejected in "is blue" "has a photo" "route is first" "by the comment alone" "by the code alone" "charges in euros" "Unrelated comment passage" "Unrelated basis"; do
  ! grep -Fq "$rejected" <<<"$proposal" || fail "a criterion without a source that checks out was posted ($rejected): $proposal"
done
grep -Fq "8 more did not cite a source that checks out" <<<"$proposal" || fail "the rejected criteria are not counted: $proposal"
grep -Fq -- '- [ ] The about page lists the blog. (from the comment “must also list the blog”, on “"/blog-and-news",”)' <<<"$proposal" ||
  fail "the passages a criterion comes from and builds on are not shown: $proposal"
! grep -Fq "@someone" <<<"$proposal" || fail "the model's text can mention an account: $proposal"
grep -Fq "it cites no source" "$tmp/out" || fail "the criterion without a source is not reported as rejected: $(cat "$tmp/out")"
grep -Fq "the quote is not in the comment" "$tmp/out" || fail "a quote that is not in the comment is not reported: $(cat "$tmp/out")"
grep -Fq "it cites no source (issue, decision, plan, or file) for what it changes or builds on" "$tmp/out" ||
  fail "a criterion that cites only the comment is not reported: $(cat "$tmp/out")"
grep -Fq "it cites no source of kind comment for the comment it comes from" "$tmp/out" ||
  fail "a criterion that does not cite the comment is not reported: $(cat "$tmp/out")"
grep -Fq "the quote is not on src/routes.py:2" "$tmp/out" || fail "a quote that is not on the cited line is not reported: $(cat "$tmp/out")"
# Real quotes that do not hold the criterion's passages, or a criterion that
# shares no word with its passage of the comment, are refused, each for its
# reason.
grep -Fq "the criterion shares no word with the passage of the comment it comes from (from_comment)" <<<"$(grep -F "charges in euros" "$tmp/out")" ||
  fail "a criterion unrelated to its comment passage is not reported: $(cat "$tmp/out")"
grep -Fq "it cites no source of kind comment whose quote holds the passage it comes from (from_comment)" <<<"$(grep -F "Unrelated comment passage" "$tmp/out")" ||
  fail "a comment quote that does not hold the criterion's passage is not reported: $(cat "$tmp/out")"
grep -Fq "whose quote holds what it changes or builds on (builds_on)" <<<"$(grep -F "Unrelated basis" "$tmp/out")" ||
  fail "a source that does not hold what the criterion builds on is not reported: $(cat "$tmp/out")"
grep -Fq "supervisor criteria #5: posted 1 proposed criteria on #5" "$tmp/out" || fail "the outcome is not said: $(cat "$tmp/out")"
grep -Fq -- "--tools Read,Glob,Grep" "$tmp/agent.log" || fail "the supervisor did not run with the read-only profile: $(cat "$tmp/agent.log")"
# The rejected sources were named to the agent once, in a second attempt.
[[ "$(grep -c '^AGENT=' "$tmp/agent.log")" -eq 2 ]] || fail "the source errors were not given back once: $(grep -c '^AGENT=' "$tmp/agent.log") calls"
grep -Fq "Your previous result was invalid" "$tmp/agent.log" || fail "the retry does not name the errors"

# Once per input: the same comment is not judged or posted again.
supervise criteria 5 700 || fail "the second criteria call failed"
[[ "$(posted)" -eq 1 && "$(grep -c '^AGENT=' "$tmp/agent.log")" -eq 2 ]] || fail "the same comment was judged again"
grep -Fq "judged before" "$tmp/out" || fail "the repeated call does not say that it was judged: $(cat "$tmp/out")"

# Every source kind is checked against what it names.
source "$repo/scripts/lib/supervisor.sh"
context="$tmp/context"
mkdir -p "$context"
cp "$gh_dir/body-5" "$context/body"
printf 'The about page must also list the blog.' >"$context/comment"
printf 'https://github.com/o/r/pull/50#issuecomment-700' >"$context/comment.url"
jq -Rs "$(source "$repo/scripts/lib/issue-comments.sh" && printf '%s' "$ISSUE_DECISIONS_JQ_DEFS")"' decision_entries' "$context/body" >"$context/decisions.json"
check() {
  supervisor_source_errors "$1" "$context" "$repo" 5
}
[[ -z "$(check '{"kind": "issue", "ref": "#5", "quote": "The site has exactly two routes."}')" ]] || fail "an issue quote was refused"
[[ -n "$(check '{"kind": "issue", "ref": "#5", "quote": "The site has exactly three routes."}')" ]] || fail "a quote that is not in the Issue was accepted"
[[ -n "$(check '{"kind": "issue", "ref": "#6", "quote": "The site has exactly two routes."}')" ]] || fail "another Issue was accepted as the source"
[[ -z "$(check '{"kind": "decision", "ref": "1", "quote": "stays online for the whole year"}')" ]] || fail "a decision quote was refused"
[[ -n "$(check '{"kind": "decision", "ref": "2", "quote": "stays online for the whole year"}')" ]] || fail "a decision that does not exist was accepted"
[[ -z "$(check '{"kind": "plan", "ref": ".agents/plans/5-routes.md", "quote": "lists every route of the site"}')" ]] || fail "a plan quote was refused"
[[ -n "$(check '{"kind": "plan", "ref": ".agents/plans/../policies/limits.conf", "quote": "max-rounds: 5"}')" ]] || fail "a plan outside the plans was accepted"
[[ -z "$(check '{"kind": "file", "ref": "src/routes.py:2-4", "quote": "\"/about-the-team\", \"/blog-and-news\","}')" ]] || fail "a quote over several lines was refused"
[[ -n "$(check '{"kind": "file", "ref": "src/routes.py:9", "quote": "\"/about-the-team\","}')" ]] || fail "a line beyond the file was accepted"
[[ -n "$(check '{"kind": "file", "ref": "/etc/passwd:1", "quote": "root:x:0:0:root"}')" ]] || fail "a file outside the repository was accepted"
[[ -n "$(check '{"kind": "file", "ref": "src/routes.py:3", "quote": "/about"}')" ]] || fail "a quote too short to prove anything was accepted"
[[ -n "$(check '{"kind": "web", "ref": "https://example.com", "quote": "anything at all here"}')" ]] || fail "an unknown kind was accepted"

# A comment that is no correction posts nothing; one of someone who is not
# the owner, a member, or a collaborator, or a report of the workflow, is
# not judged.
comment_json 701 OWNER "Thanks, looks good."
export MOCK_OUTPUT='{"is_correction": false, "summary": "A thank-you.", "criteria": []}'
supervise criteria 5 701 || { cat "$tmp/out" >&2; fail "a comment that is no correction failed"; }
[[ "$(posted)" -eq 1 ]] || fail "a comment that is no correction posted something"
grep -Fq "not a correction; nothing posted" "$tmp/out" || fail "the outcome of no correction is not said: $(cat "$tmp/out")"
comment_json 702 NONE "The about page must be red."
calls="$(grep -c '^AGENT=' "$tmp/agent.log")"
supervise criteria 5 702 && fail "a stranger's comment was judged"
grep -Fq "is not of the owner, a member, or a collaborator" "$tmp/out" || fail "the stranger's comment is not refused as such: $(cat "$tmp/out")"
comment_json 703 OWNER $'<!-- workflow-report: supervisor-proposal -->\nThe supervisor\'s own proposal.'
supervise criteria 5 703 && fail "the supervisor's own proposal was judged"
grep -Fq "is a report of the workflow" "$tmp/out" || fail "the own proposal is not refused as such: $(cat "$tmp/out")"
comment_json 704 OWNER "The about page must be red." 77
supervise criteria 5 704 && fail "a comment on another Issue was judged"
grep -Fq "neither on Issue #5 nor on its open pull request" "$tmp/out" || fail "the comment on another Issue is not refused as such: $(cat "$tmp/out")"
[[ "$(grep -c '^AGENT=' "$tmp/agent.log")" -eq "$calls" ]] || fail "an agent was called for a comment that is not judged"

# An invalid result twice posts nothing.
comment_json 705 OWNER "The about page must show the address."
export MOCK_OUTPUT='{"is_correction": "yes", "criteria": "many"}'
supervise criteria 5 705 && fail "an invalid result was accepted"
grep -Fq "the result of the supervisor is invalid; nothing of it is posted" "$tmp/out" || fail "the invalid result is not reported: $(cat "$tmp/out")"
[[ "$(posted)" -eq 1 ]] || fail "an invalid result posted something"

# A session that changes the working tree posts nothing.
export MOCK_OUTPUT="$(jq -nc --argjson good "$good_source" '{is_correction: true, summary: "s", criteria: [{criterion: "c", from_comment: "must also list the blog", builds_on: "\"/blog-and-news\",", sources: $good}]}')"
comment_json 706 OWNER "The about page must also list the blog, please."
MOCK_AGENT_ACTION='echo "max-rounds: 99" >.agents/policies/limits.conf' supervise criteria 5 706 && fail "a session that changed a file was accepted"
grep -Fq "the supervisor changed the working tree; nothing of its result is kept or posted" "$tmp/out" || fail "the change is not reported: $(cat "$tmp/out")"
[[ "$(posted)" -eq 1 ]] || fail "a session that changed a file posted something"
git -C "$repo" checkout -q -- .agents/policies/limits.conf

# The supervisor's comments are reports of the workflow: no role gets them as
# the owner's clarification (lib/issue-comments.sh), and queue.sh does not
# act on them.
(
  source "$repo/scripts/lib/issue-comments.sh"
  for marker in "$SUPERVISOR_PROPOSAL_MARKER" "$SUPERVISOR_NOTE_MARKER"; do
    jq -e "$ISSUE_COMMENTS_JQ_DEFS"' own' <<<"$(jq -n --arg body "$marker"$'\nA proposal.' '{body: $body}')" >/dev/null ||
      fail "a comment with $marker would be passed on as the owner's"
  done
)
# The queue script is read here, not run: the pattern names the variable
# without its '=' so that no check takes the line for an assignment that
# runs the script.
grep -Fq 'workflow-report' <<<"$(sed -n "/^REACT_TRUSTED_JQ[=]/,/^'/p" "$source_root/scripts/queue.sh")" ||
  fail "queue.sh does not treat the reports of the workflow as its own"

# ------------------------------------------------------------ conflicts

# "exactly two routes" against the three routes of the code and the
# decision that the blog stays: one conflict with sources for both sides;
# one without a source for the other side is not posted.
export MOCK_OUTPUT="$(jq -nc '{summary: "One criterion contradicts the code.", conflicts: [
  {criterion: "The site has exactly two routes.", conflicts_with: "code", other: "\"/blog-and-news\",", explanation: "src/routes.py has three, and decision 1 keeps the blog.",
   sources: [{kind: "issue", ref: "5", quote: "The site has exactly two routes."}, {kind: "file", ref: "src/routes.py:1-5", quote: "\"/about-the-team\", \"/blog-and-news\","},
             {kind: "decision", ref: "1", quote: "The blog stays online"}]},
  {criterion: "The about page shows the team.", conflicts_with: "criterion", other: "The site has exactly two routes.", explanation: "Nothing.", sources: []},
  {criterion: "The site has exactly two routes, the code.", conflicts_with: "code", other: "\"/blog-and-news\",", explanation: "One-sided: no file.",
   sources: [{kind: "issue", ref: "5", quote: "The site has exactly two routes."}]},
  {criterion: "The site has exactly two routes, the decision.", conflicts_with: "decision", other: "The blog stays online", explanation: "One-sided: no decision.",
   sources: [{kind: "issue", ref: "5", quote: "The site has exactly two routes."}, {kind: "file", ref: "src/routes.py:4", quote: "\"/blog-and-news\","}]},
  {criterion: "The site has exactly two routes, the criterion.", conflicts_with: "criterion", other: "The site has exactly two routes.", explanation: "One-sided: the same passage twice.",
   sources: [{kind: "issue", ref: "5", quote: "The site has exactly two routes."}, {kind: "issue", ref: "#5", quote: "The site has  exactly two routes."}]},
  {criterion: "The blog route, without the Issue.", conflicts_with: "code", other: "\"/blog-and-news\",", explanation: "No source for the criterion.",
   sources: [{kind: "file", ref: "src/routes.py:4", quote: "\"/blog-and-news\","}]},
  {criterion: "The blog route must be removed at once.", conflicts_with: "criterion", other: "The blog route must stay forever.", explanation: "Unrelated: both quotes are in the Issue, neither holds a side.",
   sources: [{kind: "issue", ref: "5", quote: "The site has exactly two routes."}, {kind: "issue", ref: "5", quote: "The about page shows the team."}]},
  {criterion: "The site has exactly two routes.", conflicts_with: "decision", other: "The blog closes at the end of May.", explanation: "Unrelated: the decision quote holds another decision.",
   sources: [{kind: "issue", ref: "5", quote: "The site has exactly two routes."}, {kind: "decision", ref: "1", quote: "The blog stays online"}]},
  {criterion: "The site has exactly two routes.", conflicts_with: "code", other: "\"/contact-us-now\",", explanation: "Unrelated: the file quote holds other code.",
   sources: [{kind: "issue", ref: "5", quote: "The site has exactly two routes."}, {kind: "file", ref: "src/routes.py:3", quote: "\"/about-the-team\","}]}]}')"
supervise conflicts 5 || { cat "$tmp/out" >&2; fail "the conflicts task failed"; }
[[ -f "$gh_dir/posted-issue-5-2.md" ]] || fail "the note on conflicts was not posted: $(ls "$gh_dir")"
note="$(cat "$gh_dir/posted-issue-5-2.md")"
[[ "$(head -n 1 <<<"$note")" == "<!-- workflow-report: supervisor-note -->" ]] || fail "the note is not marked: $note"
grep -Fq '**The site has exactly two routes.** conflicts with the code “"/blog-and-news",”' <<<"$note" || fail "the conflict is not in the note: $note"
! grep -Fq "shows the team.** conflicts" <<<"$note" || fail "a conflict without a source was posted: $note"
# A conflict needs a source for each side: the criterion in the Issue, and a
# file for the code, the decision for a decision, a second passage of the
# Issue for a criterion. One-sided conflicts are refused before posting.
for one_sided in "routes, the code." "routes, the decision." "routes, the criterion." "without the Issue."; do
  ! grep -Fq "$one_sided" <<<"$note" || fail "a conflict without a source for one side was posted ($one_sided): $note"
done
# Each source must hold the text of its side: quotes that are in the Issue,
# the decision, or the file, but hold neither side, support nothing.
for unrelated in "removed at once" "must stay forever" "end of May" "contact-us-now"; do
  ! grep -Fq "$unrelated" <<<"$note" || fail "a conflict whose sources hold neither side was posted ($unrelated): $note"
done
[[ "$(grep -c "conflicts with the" <<<"$note")" -eq 1 ]] || fail "more than one conflict was posted: $note"
grep -Fq "8 more did not cite a source that checks out" <<<"$note" || fail "the one-sided conflicts are not counted: $note"
for reason in "it cites no source of kind file that holds the code it conflicts with (other)" \
  "it cites no source of kind decision that holds the owner decision it conflicts with (other)" \
  "it cites no second passage of the Issue (kind issue) that holds the criterion it conflicts with (other)" \
  "it cites no source of kind issue whose quote holds its criterion, copied from the Issue"; do
  grep -Fq "$reason" "$tmp/out" || fail "a one-sided conflict is not reported ($reason): $(cat "$tmp/out")"
done
grep -Fq "whose quote holds its criterion" <<<"$(grep -F "removed at once" "$tmp/out")" ||
  fail "a conflict whose Issue quotes are unrelated is not reported: $(cat "$tmp/out")"
# The same Issue at the same commit is not judged again; a new commit is.
calls="$(grep -c '^AGENT=' "$tmp/agent.log")"
supervise conflicts 5 || fail "the repeated conflicts call failed"
[[ "$(grep -c '^AGENT=' "$tmp/agent.log")" -eq "$calls" ]] || fail "the same Issue and commit were judged twice"

# ------------------------------------------------------------ status

# The overview in plain words; an owner action for a feature whose row holds
# no owner decision is refused, as an invented decision.
echo '[]' >"$gh_dir/merged.json"
export MOCK_OUTPUT='{"summary": "One pull request waits.", "features": [{"issue": 5, "text": "Published."}],
  "owner_actions": [{"issue": 6, "text": "Merge it."}]}'
supervise status && fail "an owner action for a feature that is not in the overview was accepted"
grep -Fq "owner_actions names #6" "$tmp/out" || fail "the invented owner action is not reported: $(cat "$tmp/out")"
# Each row of the overview is named exactly once: an omitted row and a
# duplicated one are refused, and no status is kept.
export MOCK_OUTPUT='{"summary": "Nothing waits.", "features": [], "owner_actions": [{"issue": 5, "text": "Look at the checks."}]}'
supervise status && fail "a status that omits a row of the overview was accepted"
grep -Fq "features must name each feature of the overview once: #5; the result names none" "$tmp/out" ||
  fail "the omitted row is not reported: $(cat "$tmp/out")"
export MOCK_OUTPUT='{"summary": "Two lines.", "features": [{"issue": 5, "text": "Published."}, {"issue": 5, "text": "Again."}],
  "owner_actions": [{"issue": 5, "text": "Look at the checks."}]}'
supervise status && fail "a status that names a row of the overview twice was accepted"
grep -Fq "features must name each feature of the overview once: #5; the result names #5, #5" "$tmp/out" ||
  fail "the duplicated row is not reported: $(cat "$tmp/out")"
# The row of #5 holds an owner decision (its pull request waits for its
# checks): owner_actions names it exactly once, so a status that leaves the
# action out, or names it twice, is refused.
jq -e '.[] | select(.issue == 5) | (.decisions | length) > 0' <<<"$(cd "$repo" && PATH="$tmp/bin:$ISOLATED_PATH" ./scripts/status.sh --json)" >/dev/null ||
  fail "the row of #5 holds no owner decision; the owner action checks below test nothing"
export MOCK_OUTPUT='{"summary": "Published.", "features": [{"issue": 5, "text": "Published."}], "owner_actions": []}'
supervise status && fail "a status without the owner action of a row with a decision was accepted"
grep -Fq "owner_actions must name each feature whose row holds an owner decision once: #5; the result names none" "$tmp/out" ||
  fail "the omitted owner action is not reported: $(cat "$tmp/out")"
export MOCK_OUTPUT='{"summary": "Published.", "features": [{"issue": 5, "text": "Published."}],
  "owner_actions": [{"issue": 5, "text": "Look at the checks."}, {"issue": 5, "text": "Look at the checks again."}]}'
supervise status && fail "a status that names an owner action twice was accepted"
grep -Fq "owner_actions must name each feature whose row holds an owner decision once: #5; the result names #5, #5" "$tmp/out" ||
  fail "the duplicated owner action is not reported: $(cat "$tmp/out")"
[[ ! -e "$repo/.agents/queue/supervisor/status.json" ]] || fail "an invalid status was kept"
export MOCK_OUTPUT='{"summary": "Pull request #50 of #5 waits for its checks.", "features": [{"issue": 5, "text": "The routes are published; the checks still run."}],
  "owner_actions": [{"issue": 5, "text": "Look at the checks of #50."}]}'
supervise status || { cat "$tmp/out" >&2; fail "the status task failed"; }
jq -e '.schema == "supervisor-status/v1" and (.source | length) == 40 and .summary != ""' "$repo/.agents/queue/supervisor/status.json" >/dev/null ||
  fail "the status is not kept: $(cat "$repo/.agents/queue/supervisor/status.json")"
out="$(cd "$repo" && PATH="$tmp/bin:$ISOLATED_PATH" ./scripts/status.sh)"
grep -Fq "In plain words (the supervisor, a language model, claude model-s" <<<"$out" || fail "status.sh does not show the summary: $out"
grep -Fq "Pull request #50 of #5 waits for its checks." <<<"$out" || fail "status.sh does not show the text: $out"
grep -Fq "  - #5: The routes are published; the checks still run." <<<"$out" || fail "status.sh does not show the feature line: $out"
grep -Fq "  - #5: Look at the checks of #50." <<<"$out" || fail "status.sh does not show the owner action: $out"
out="$(cd "$repo" && PATH="$tmp/bin:$ISOLATED_PATH" ./scripts/status.sh --markdown)"
grep -Fq "Pull request #50 of #5 waits for its checks." <<<"$out" || fail "status.sh --markdown does not show the text: $out"
grep -Fq -- "- #5: The routes are published; the checks still run." <<<"$out" || fail "status.sh --markdown does not show the feature line: $out"
grep -Fq -- "- #5: Look at the checks of #50." <<<"$out" || fail "status.sh --markdown does not show the owner action: $out"
# Another overview: the summary of the old one is not shown.
jq -n '[{number: 50, headRefName: "feature/5-routes", headRefOid: "abcdef1234567890", url: "https://github.com/o/r/pull/50", isDraft: true}]' >"$gh_dir/open.json"
out="$(cd "$repo" && PATH="$tmp/bin:$ISOLATED_PATH" ./scripts/status.sh)"
! grep -Fq "In plain words" <<<"$out" || fail "status.sh shows the summary of another overview: $out"
jq -n '[{number: 50, headRefName: "feature/5-routes", headRefOid: "abcdef1234567890", url: "https://github.com/o/r/pull/50"}]' >"$gh_dir/open.json"

# ------------------------------------------------------------ screenshots

before="$tmp/before"
after="$tmp/after"
mkdir -p "$before" "$after"
printf 'png-home' >"$before/home-light-375.png"
printf 'png-home' >"$after/home-light-375.png"
printf 'png-docs-old' >"$before/docs-light-375.png"
printf 'png-docs-new' >"$after/docs-light-375.png"
printf 'png-new' >"$after/new-light-375.png"
# The provider the implementer is configured with does not describe its work.
printf 'implementer: claude model-i\nsupervisor: claude model-s\n' >"$tmp/same.conf"
AGENT_CONFIG_FILE="$tmp/same.conf" supervise screenshots 5 --before "$before" --after "$after" && fail "the implementer's provider described its work"
grep -Fq "the supervisor and the implementer would both use the model family anthropic" "$tmp/out" || fail "the refusal does not say why: $(cat "$tmp/out")"
export MOCK_OUTPUT='{"summary": "The docs page has a new heading.", "pairs": [{"name": "docs-light-375.png", "seen": true, "changes": "A new heading."}]}'
supervise screenshots 5 --before "$before" --after "$after" || { cat "$tmp/out" >&2; fail "the screenshots task failed"; }
[[ -f "$gh_dir/posted-pr-50-1.md" ]] || fail "the description was not posted on the pull request: $(ls "$gh_dir")"
shots="$(cat "$gh_dir/posted-pr-50-1.md")"
grep -Fq -- '- `docs-light-375.png`: A new heading.' <<<"$shots" || fail "the changed pair is not described: $shots"
grep -Fq -- '- New: `new-light-375.png`' <<<"$shots" || fail "the new screenshot is not named: $shots"
grep -Fq "1 are the same" <<<"$shots" || fail "the unchanged screenshots are not counted: $shots"
input="$(ls -d "$repo"/.agents/queue/supervisor/screenshots-5-*/)"
jq -e '.pairs | length == 1 and .[0].name == "docs-light-375.png"' "$input/input.json" >/dev/null || fail "the input holds more than the changed pair"
[[ "$(cat "$input/after/docs-light-375.png")" == png-docs-new ]] || fail "the image is not where the input says"
# A result that does not describe each changed pair is refused.
printf 'png-docs-newer' >"$after/docs-light-375.png"
export MOCK_OUTPUT='{"summary": "s", "pairs": []}'
supervise screenshots 5 --before "$before" --after "$after" && fail "a result without the changed pair was accepted"
grep -Fq "pairs must name each pair of the input once" "$tmp/out" || fail "the missing pair is not reported: $(cat "$tmp/out")"
# The same screenshots on both sides: nothing to describe, no agent.
calls="$(grep -c '^AGENT=' "$tmp/agent.log")"
supervise screenshots 5 --before "$before" --after "$before" || fail "unchanged screenshots failed"
grep -Fq "no screenshot changed" "$tmp/out" || fail "unchanged screenshots are not said: $(cat "$tmp/out")"
[[ "$(grep -c '^AGENT=' "$tmp/agent.log")" -eq "$calls" ]] || fail "an agent was called for unchanged screenshots"

# ------------------------------------------------------------ the limits

# No call reached GitHub that merges, edits, closes, reviews, or writes
# through the API; nothing records a decision or changes a limit; the only
# writes are comments.
[[ ! -s "$gh_dir/forbidden" ]] || fail "the supervisor made a forbidden call: $(cat "$gh_dir/forbidden")"
[[ "$(state_of_limits)" == "$limits_before" ]] || fail "the supervisor changed a file, a limit, or the owner decisions"
if grep -Ev '^(issue view [0-9]+ --json|pr list |api repos/\{owner\}/\{repo\}/issues/|issue comment [0-9]+ --body-file |pr comment [0-9]+ --body-file )' "$gh_dir/calls"; then
  fail "the supervisor made a call outside its allowance"
fi
# The guard refuses every other call before gh runs.
: >"$gh_dir/calls"
for call in "pr merge 50" "issue edit 5 --body x" "issue close 5" "pr review 50 --approve" \
  "api repos/{owner}/{repo}/issues/5 -X PATCH -f body=x" "api repos/{owner}/{repo}/issues/comments/700 --method DELETE" \
  "api repos/{owner}/{repo}/pulls/50/merge" "issue comment 5 --edit-last --body x" "run rerun 7"; do
  # shellcheck disable=SC2086
  if (PATH="$tmp/bin:$ISOLATED_PATH" supervisor_gh $call) 2>/dev/null; then fail "the guard let 'gh $call' through"; fi
done
[[ ! -s "$gh_dir/calls" ]] || fail "a refused call reached gh: $(cat "$gh_dir/calls")"
# No code path of the supervisor names a command that merges, edits, or
# records a decision, or a limit file it could write.
if grep -nE 'record-decision|record-exception|gh (pr|issue) (merge|edit|close|review)|queue\.conf|risk\.conf|execution-limits|/rounds' \
  "$repo/scripts/supervise.sh" "$repo/scripts/lib/supervisor.sh" | grep -v '^[^:]*:[0-9]*: *#'; then
  fail "a supervisor script names a command or a file outside its limits"
fi

echo "supervise test passed"
