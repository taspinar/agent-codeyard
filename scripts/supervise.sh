#!/usr/bin/env bash
case $0 in */*) bootstrap_dir=${0%/*} ;; *) if [ -f "$0" ]; then bootstrap_dir=.; else bootstrap_dir=$(command -v "$0" 2>/dev/null) && bootstrap_dir=${bootstrap_dir%/*} || bootstrap_dir=.; fi ;; esac; if [ -f "$bootstrap_dir/lib/bootstrap.sh" ]; then . "$bootstrap_dir/lib/bootstrap.sh"; elif [ "${BASH_VERSINFO:-0}" -lt 4 ]; then echo "ENVIRONMENT  Bash 4 or newer (this is ${BASH_VERSION:-not Bash}) — install Bash 4 or newer and put it first on PATH"; echo "Error: ${0##*/} needs Bash 4 or newer and did not find lib/bootstrap.sh; it stopped before it did anything." >&2; exit 78; fi

set -euo pipefail

usage() {
  echo "Usage: $0 status"
  echo "       $0 criteria <issue> <comment-id>"
  echo "       $0 conflicts <issue>"
  echo "       $0 screenshots <issue> [--before <dir>] [--after <dir>]"
  echo "       [--agent <agent>] [--model <model>]"
  echo
  echo "Runs one judgement task of the supervisor, the optional role 'supervisor'"
  echo "of .agents/agents.conf: a language model with the read-only profile, for"
  echo "what the scripts cannot decide by rule. queue.sh run calls it when the role"
  echo "is configured. It proposes; it never decides:"
  echo
  echo "  status       the overview of status.sh in plain words, which status.sh"
  echo "               shows while the overview is the same; nothing is posted"
  echo "  criteria     a comment of the owner, a member, or a collaborator without"
  echo "               'codeyard: fix', read as a correction: proposed acceptance"
  echo "               criteria, posted on the Issue as the supervisor's proposal"
  echo "  conflicts    acceptance criteria that contradict another one, an owner"
  echo "               decision, or the code of this checkout: a note on the Issue"
  echo "  screenshots  what changed on the screenshots of the website between"
  echo "               website/reports/ of the primary checkout (--before) and of"
  echo "               the feature's worktree (--after): a note on its pull request"
  echo
  echo "Every proposed criterion and every conflict cites its sources (the Issue,"
  echo "the comment, an owner decision, the plan, or the lines of a file), and the"
  echo "script checks each one: an item without a source that checks out is not"
  echo "posted. The supervisor never merges, never records an owner decision, never"
  echo "starts a run, and changes no file and no limit; the result must follow the"
  echo "schema of its task (.agents/schemas/supervisor-<task>.schema.json). Each"
  echo "task runs once per input; its input, result, and what was posted are kept"
  echo "in .agents/queue/supervisor/ of the primary checkout, which Git ignores."
  exit 1
}

fail() {
  echo "Error: $*" >&2
  exit 1
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/lib/agent.sh"
source "$script_dir/lib/issue-comments.sh"
source "$script_dir/lib/supervisor.sh"
command -v jq >/dev/null 2>&1 || fail "jq is required."

agent_parse_args "$@"
agent_reject_unattended
set -- ${AGENT_POSITIONAL[@]+"${AGENT_POSITIONAL[@]}"}
[[ $# -ge 1 ]] || usage
task="$1"
shift
issue=""
comment_id=""
before=""
after=""
case "$task" in
  status) [[ $# -eq 0 ]] || usage ;;
  criteria)
    [[ $# -eq 2 && "$1" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ ]] || usage
    issue="$1"
    comment_id="$2"
    ;;
  conflicts)
    [[ $# -eq 1 && "$1" =~ ^[0-9]+$ ]] || usage
    issue="$1"
    ;;
  screenshots)
    [[ $# -ge 1 && "$1" =~ ^[0-9]+$ ]] || usage
    issue="$1"
    shift
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --before) [[ $# -ge 2 ]] || usage; before="$2"; shift ;;
        --after) [[ $# -ge 2 ]] || usage; after="$2"; shift ;;
        *) usage ;;
      esac
      shift
    done
    ;;
  *) usage ;;
esac

primary="$(records_primary)"
[[ -n "$primary" && -d "$primary" ]] || fail "run it inside a checkout of the repository."
primary="$(cd "$primary" && pwd -P)"
# The supervisor reads the primary checkout, the code of the default branch
# as queue.sh keeps it, and keeps its records there.
root="$primary"
state="$primary/.agents/queue/supervisor"
git -C "$primary" check-ignore -q ".agents/queue/supervisor/x" 2>/dev/null ||
  fail "Git does not ignore .agents/queue/, where the supervisor keeps its records. Take over the template's .gitignore with ./scripts/sync-template.sh."
for file in .agents/prompts/supervisor.md ".agents/schemas/supervisor-$task.schema.json"; do
  [[ -f "$root/$file" ]] || fail "$file is missing in $root."
done
agent_resolve "$root" supervisor "$AGENT_CLI_PROVIDER" "$AGENT_CLI_MODEL"

work="$(mktemp -d "${TMPDIR:-/tmp}/supervise.XXXXXX")"
trap 'rm -rf "$work"' EXIT
context="$work/context"
mkdir -p "$context"

# say <outcome>: the one line that queue.sh keeps of the task.
say() {
  echo "supervisor $task${issue:+ #$issue}: $*"
}

# read_issue: the title and the body of the Issue, and the entries of its
# block "Owner decisions", into the context.
read_issue() {
  local data

  data="$(supervisor_gh issue view "$issue" --json title,body </dev/null)" || fail "Issue #$issue cannot be read."
  jq -r '.title // ""' <<<"$data" >"$context/title"
  jq -r '.body // ""' <<<"$data" >"$context/body"
  jq -Rs "$ISSUE_DECISIONS_JQ_DEFS"' decision_entries' "$context/body" >"$context/decisions.json" 2>/dev/null ||
    fail "the block \"Owner decisions\" of Issue #$issue cannot be read."
}

# open_pr: the open pull request of feature/<issue>-*, as JSON; nothing when
# there is none.
open_pr() {
  supervisor_gh pr list --state open --limit 200 --json number,headRefName,headRefOid,url </dev/null |
    jq -c --arg prefix "feature/$issue-" '[.[] | select(.headRefName | startswith($prefix))] | sort_by(.number) | last // empty'
}

# plan_path: the feature plan of the Issue, relative to the root; nothing
# when there is none.
plan_path() {
  local path

  for path in "$root"/.agents/plans/"$issue"-*.md; do
    [[ -f "$path" ]] && { printf '%s\n' "${path#"$root"/}"; return 0; }
  done
  return 0
}

# ------------------------------------------------------------ the input

case "$task" in
  status)
    "$script_dir/status.sh" --json >"$work/overview.json" </dev/null 2>"$work/status.err" ||
      fail "status.sh failed: $(tail -n 3 "$work/status.err" | tr '\n' ' ')"
    overview_hash="$(git hash-object "$work/overview.json")"
    if [[ "$(jq 'length' "$work/overview.json")" -eq 0 ]]; then
      say "no feature to summarize"
      exit 0
    fi
    jq -n --slurpfile overview "$work/overview.json" '{task: "status", overview: $overview[0]}' >"$work/input.json"
    ;;
  criteria)
    comment="$(supervisor_gh api "repos/{owner}/{repo}/issues/comments/$comment_id" </dev/null)" ||
      fail "comment $comment_id cannot be read."
    jq -e "$ISSUE_COMMENTS_JQ_DEFS"' {association: .author_association, body} | own | not' <<<"$comment" >/dev/null ||
      fail "comment $comment_id is a report of the workflow, not the owner's."
    jq -e "$ISSUE_COMMENTS_JQ_DEFS"' {association: .author_association} | trusted' <<<"$comment" >/dev/null ||
      fail "comment $comment_id is not of the owner, a member, or a collaborator."
    pr="$(open_pr)" || fail "the pull requests cannot be read."
    on="$(jq -r '.issue_url // "" | sub(".*/issues/"; "")' <<<"$comment")"
    [[ "$on" == "$issue" || ( -n "$pr" && "$on" == "$(jq -r .number <<<"$pr")" ) ]] ||
      fail "comment $comment_id is neither on Issue #$issue nor on its open pull request."
    read_issue
    jq -r '.body // ""' <<<"$comment" >"$context/comment"
    jq -r '.html_url // ""' <<<"$comment" | tr -d '\n' >"$context/comment.url"
    jq -n --argjson issue "$issue" --rawfile title "$context/title" --rawfile body "$context/body" \
      --slurpfile decisions "$context/decisions.json" --argjson comment "$comment" --arg plan "$(plan_path)" \
      '{task: "criteria", issue: $issue, title: $title, body: $body, decisions: $decisions[0],
        comment: {url: $comment.html_url, login: $comment.user.login, created_at: $comment.created_at, body: $comment.body},
        plan: (if $plan == "" then null else $plan end)}' >"$work/input.json"
    ;;
  conflicts)
    read_issue
    head="$(git -C "$root" rev-parse HEAD)"
    jq -n --argjson issue "$issue" --rawfile title "$context/title" --rawfile body "$context/body" \
      --slurpfile decisions "$context/decisions.json" --arg head "$head" --arg plan "$(plan_path)" \
      '{task: "conflicts", issue: $issue, title: $title, body: $body, decisions: $decisions[0], head: $head,
        plan: (if $plan == "" then null else $plan end)}' >"$work/input.json"
    ;;
  screenshots)
    # Independence: the supervisor does not judge the implementer's work with
    # the model family (lib/agent.sh) the implementer ran with, or is
    # configured with.
    while IFS=$'\t' read -r family _ implementer_agents; do
      [[ "$family" != "$AGENT_FAMILY" ]] ||
        fail "the supervisor would describe the work of the implementer of #$issue with the model family $AGENT_FAMILY ($AGENT_PROVIDER $AGENT_MODEL), the family the implementer ran with ($implementer_agents, the run records). Configure a model of another family for 'supervisor' in .agents/agents.conf, or pass --agent and --model."
    done < <(agent_role_families "$issue" implementer 2>/dev/null || true)
    implementer_family="$( (agent_lookup "$root" implementer && printf '%s' "$AGENT_CONFIG_FAMILY") 2>/dev/null || true)"
    [[ "$implementer_family" != "$AGENT_FAMILY" ]] ||
      fail "the supervisor and the implementer would both use the model family $AGENT_FAMILY; the supervisor describes the implementer's work with a model of another family. Configure a model of another family for 'supervisor' in .agents/agents.conf, or pass --agent and --model."
    pr="$(open_pr)" || fail "the pull requests cannot be read."
    [[ -n "$pr" ]] || { say "no open pull request"; exit 0; }
    number="$(jq -r .number <<<"$pr")"
    if [[ -z "$after" ]]; then
      worktree="$(git -C "$primary" worktree list --porcelain | awk -v prefix="branch refs/heads/feature/$issue-" '
        /^worktree / { path = substr($0, 10) } index($0, prefix) == 1 { print path; exit }')"
      [[ -n "$worktree" ]] && after="$worktree/website/reports"
    fi
    [[ -n "$before" ]] || before="$primary/website/reports"
    if ! compgen -G "$before/*.png" >/dev/null || ! compgen -G "${after:-/nonexistent}/*.png" >/dev/null; then
      say "no screenshots to compare (before: ${before}, after: ${after:-no worktree})"
      exit 0
    fi
    for side in before after; do
      dir="${!side}"
      for file in "$dir"/*.png; do
        printf '%s\t%s\n' "$(basename "$file")" "$(git hash-object "$file")"
      done | LC_ALL=C sort >"$work/$side.tsv"
    done
    max="${SUPERVISOR_MAX_SCREENSHOTS:-12}"
    [[ "$max" =~ ^[1-9][0-9]*$ ]] || max=12
    jq -n --rawfile before "$work/before.tsv" --rawfile after "$work/after.tsv" --argjson max "$max" '
      def table: split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]}) | from_entries;
      ($before | table) as $b | ($after | table) as $a
      | ([$b | keys[] | select($a[.] != null and $a[.] != $b[.])]) as $changed
      | {changed: $changed[:$max], skipped: $changed[$max:],
         added: [$a | keys[] | select($b[.] == null)], removed: [$b | keys[] | select($a[.] == null)],
         unchanged: ([$b | keys[] | select($a[.] == $b[.])] | length)}' >"$work/compare.json"
    if jq -e '(.changed + .added + .removed) | length == 0' "$work/compare.json" >/dev/null; then
      say "no screenshot changed ($(jq .unchanged "$work/compare.json") the same)"
      exit 0
    fi
    jq -n --argjson issue "$issue" --argjson number "$number" --arg head "$(jq -r .headRefOid <<<"$pr")" \
      --slurpfile compare "$work/compare.json" --rawfile before "$work/before.tsv" --rawfile after "$work/after.tsv" \
      '{task: "screenshots", issue: $issue, pull_request: $number, head: $head, compare: $compare[0], before: $before, after: $after}' \
      >"$work/key.json"
    ;;
esac

# The key of the input: each task runs once per input.
if [[ "$task" == screenshots ]]; then
  key="$(git hash-object "$work/key.json" | cut -c1-16)"
else
  key="$(git hash-object "$work/input.json" | cut -c1-16)"
fi
dir="$state/$task${issue:+-$issue}-$key"
if [[ -f "$dir/outcome" ]]; then
  say "$(cat "$dir/outcome") (judged before: ${dir#"$primary"/})"
  exit 0
fi
mkdir -p "$dir"

if [[ "$task" == screenshots ]]; then
  # The images the supervisor opens, inside the checkout it reads.
  mkdir -p "$dir/before" "$dir/after"
  jq -r '.compare.changed[]' "$work/key.json" | while IFS= read -r name; do
    cp "$before/$name" "$dir/before/$name"
    cp "$after/$name" "$dir/after/$name"
  done
  jq --arg dir "${dir#"$root"/}" '{task, issue, pull_request, head,
      pairs: [.compare.changed[] | {name: ., before: "\($dir)/before/\(.)", after: "\($dir)/after/\(.)"}],
      added: .compare.added, removed: .compare.removed, not_shown: .compare.skipped, unchanged: .compare.unchanged}' \
    "$work/key.json" >"$work/input.json"
fi
cp "$work/input.json" "$dir/input.json"

# ------------------------------------------------------------ the judgement

# checked_items <result-file>: the result's items, with the reasons of the
# source rule; for criteria and conflicts only.
checked_items() {
  local field

  case "$task" in
    criteria) field=criteria ;;
    conflicts) field=conflicts ;;
    *) echo '[]'; return 0 ;;
  esac
  supervisor_check_items "$(jq -c ".$field // []" "$1")" "$context" "$root" "$issue" "$task"
}

prompt="$(cat "$root/.agents/prompts/supervisor.md")

Your task: $task. Standard input contains its input as JSON. Return JSON that matches the supplied schema."
schema="$root/.agents/schemas/supervisor-$task.schema.json"
status_before="$(git -C "$root" status --porcelain=v1 --untracked-files=all)"
content_before="$(fingerprint_worktree "$root" "$work")"
artifacts_before="$(fingerprint_artifacts "$root")"
attempt_prompt="$prompt"
for attempt in 1 2; do
  : >"$work/result.json"
  set +e
  agent_run read-only "$AGENT_PROVIDER" "$AGENT_MODEL" "$root" "$attempt_prompt" "$work/result.json" "$work/input.json" "$schema"
  agent_status=$?
  set -e
  if [[ "$(git -C "$root" status --porcelain=v1 --untracked-files=all)" != "$status_before" ||
    "$(fingerprint_worktree "$root" "$work")" != "$content_before" ||
    "$(fingerprint_artifacts "$root")" != "$artifacts_before" ]]; then
    git -C "$root" status --short >&2
    fail "the supervisor changed the working tree; nothing of its result is kept or posted."
  fi
  [[ "$agent_status" -eq 0 ]] || fail "the supervisor failed with status $agent_status; nothing is posted. The input is in ${dir#"$primary"/}/input.json."
  errors="$(supervisor_result_errors "$task" "$work/result.json" "$work/input.json")"
  source_errors=""
  if [[ -z "$errors" ]]; then
    source_errors="$(checked_items "$work/result.json" | jq -r 'to_entries[] | .key as $k | .value.errors[] | "item \($k + 1): \(.)"')"
  fi
  if [[ -z "$errors" && ( -z "$source_errors" || "$attempt" -eq 2 ) ]]; then
    break
  fi
  if [[ "$attempt" -eq 2 ]]; then
    printf 'Error: the result of the supervisor is invalid; nothing of it is posted:\n' >&2
    printf '%s\n' "$errors" | sed 's/^/  - /' >&2
    exit 1
  fi
  attempt_prompt="$prompt

Your previous result was invalid:
$errors$source_errors
Return a corrected result. Cite only sources whose quote is exactly where the source says."
done
cp "$work/result.json" "$dir/result.json"
agent_text="$AGENT_PROVIDER $AGENT_MODEL"

# ------------------------------------------------------------ the outcome

# post <kind> <number> <file>: posts the comment once; the outcome
# 'posting' before the call keeps a pass that stopped during it from posting
# it again.
post() {
  local url

  printf 'posting %s\n' "$2" >"$dir/outcome"
  url="$(supervisor_gh "$1" comment "$2" --body-file "$3" </dev/null)" || {
    rm -f "$dir/outcome"
    fail "the comment could not be posted on #$2; it is in ${3#"$primary"/}."
  }
  printf '%s\n' "${url:-#$2}"
}

# What the model wrote, as it is posted: safe text (SUPERVISOR_SAFE_JQ) in
# the Markdown of the script.
SOURCES_MD_JQ='
  def sources_md: .sources | map("  - source: \(.kind) \(.ref | safe): “\(.quote | .[0:300] | safe)”") | join("\n");'

case "$task" in
  status)
    jq -n --arg source "$overview_hash" --arg agent "$agent_text" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --slurpfile result "$work/result.json" \
      '{schema: "supervisor-status/v1", source: $source, written_at: $at, agent: $agent} + $result[0]' >"$state/status.json.tmp"
    mv "$state/status.json.tmp" "$state/status.json"
    outcome="the status in plain words is in .agents/queue/supervisor/status.json"
    ;;
  criteria | conflicts)
    checked_items "$work/result.json" >"$dir/items.json"
    accepted="$(jq '[.[] | select(.errors | length == 0)] | length' "$dir/items.json")"
    rejected="$(jq '[.[] | select(.errors | length > 0)] | length' "$dir/items.json")"
    rejected_text=""
    if [[ "$rejected" -gt 0 ]]; then
      rejected_text=" ($rejected rejected by the source rule)"
      echo "Rejected by the source rule, not posted:"
      jq -r '.[] | select(.errors | length > 0) | "  - \(.criterion): \(.errors | join("; "))"' "$dir/items.json"
    fi
    if [[ "$task" == criteria && "$(jq -r .is_correction "$work/result.json")" != true ]]; then
      outcome="not a correction; nothing posted"
    elif [[ "$accepted" -eq 0 ]]; then
      outcome="nothing posted: no $([[ "$task" == criteria ]] && echo "proposed criterion" || echo conflict) with a source that checks out$rejected_text"
    else
      {
        if [[ "$task" == criteria ]]; then
          echo "$SUPERVISOR_PROPOSAL_MARKER"
          echo "### The supervisor's proposal: acceptance criteria from a comment"
          echo
          echo "**A proposal, not a decision.** The supervisor (a language model, $agent_text, read-only) read [this comment]($(cat "$context/comment.url")) as a correction of #$issue and proposes the criteria below. Nothing changes until you decide: add the criteria you accept to the Issue, or comment \`codeyard: fix\` with the correction on the pull request."
        else
          echo "$SUPERVISOR_NOTE_MARKER"
          echo "### The supervisor's note: acceptance criteria that may conflict"
          echo
          echo "**A note, not a decision.** The supervisor (a language model, $agent_text, read-only) compared the acceptance criteria of #$issue with each other, with the owner decisions, and with the code at $(jq -r .head "$work/input.json" | cut -c1-12). Settle what applies in the Issue, or record a decision."
        fi
        echo
        jq -r "$SUPERVISOR_SAFE_JQ"' .summary | safe' "$work/result.json"
        echo
        if [[ "$task" == criteria ]]; then
          jq -r "$SUPERVISOR_SAFE_JQ$SOURCES_MD_JQ"' .[] | select(.errors | length == 0) | "- [ ] \(.criterion | safe) (from the comment “\(.from_comment | safe)”, on “\(.builds_on | safe)”)\n\(sources_md)"' "$dir/items.json"
        else
          jq -r "$SUPERVISOR_SAFE_JQ$SOURCES_MD_JQ"' .[] | select(.errors | length == 0)
            | "- **\(.criterion | safe)** conflicts with the \(.conflicts_with) “\(.other | safe)”: \(.explanation | safe)\n\(sources_md)"' "$dir/items.json"
        fi
        if [[ "$rejected" -gt 0 ]]; then
          echo
          echo "$rejected more did not cite a source that checks out and are not shown (the source rule)."
        fi
      } >"$dir/posted.md"
      url="$(post issue "$issue" "$dir/posted.md")"
      outcome="posted $accepted $([[ "$task" == criteria ]] && echo "proposed criteria" || echo "possible conflicts") on #$issue: $url"
    fi
    ;;
  screenshots)
    number="$(jq -r .pull_request "$work/input.json")"
    {
      echo "$SUPERVISOR_NOTE_MARKER"
      echo "### The supervisor's note: what changed on the screenshots of the website"
      echo
      echo "**A description, not a review.** The supervisor (a language model, $agent_text, read-only) compared the screenshots of the base (\`website/reports/\` of the primary checkout) with those of this pull request (head $(jq -r .head "$work/input.json" | cut -c1-12)). $(jq -r .unchanged "$work/input.json") are the same."
      echo
      jq -r "$SUPERVISOR_SAFE_JQ"' .summary | safe' "$work/result.json"
      echo
      jq -r "$SUPERVISOR_SAFE_JQ"' .pairs[]
        | "- `\(.name | safe)`: " + (if .seen then "" else "the supervisor could not see the images. " end) + (.changes | safe)' "$work/result.json"
      jq -r '(if (.added | length) > 0 then "- New: \(.added | map("`\(.)`") | join(", "))" else empty end),
        (if (.removed | length) > 0 then "- Gone: \(.removed | map("`\(.)`") | join(", "))" else empty end),
        (if (.not_shown | length) > 0 then "- Changed, not looked at (more than the limit): \(.not_shown | map("`\(.)`") | join(", "))" else empty end)' \
        "$work/input.json"
    } >"$dir/posted.md"
    url="$(post pr "$number" "$dir/posted.md")"
    outcome="described the screenshots on pull request #$number: $url"
    ;;
esac
printf '%s\n' "$outcome" >"$dir/outcome"
say "$outcome"
