#!/usr/bin/env bash
case $0 in */*) bootstrap_dir=${0%/*} ;; *) if [ -f "$0" ]; then bootstrap_dir=.; else bootstrap_dir=$(command -v "$0" 2>/dev/null) && bootstrap_dir=${bootstrap_dir%/*} || bootstrap_dir=.; fi ;; esac; if [ -f "$bootstrap_dir/lib/bootstrap.sh" ]; then . "$bootstrap_dir/lib/bootstrap.sh"; elif [ "${BASH_VERSINFO:-0}" -lt 4 ]; then echo "ENVIRONMENT  Bash 4 or newer (this is ${BASH_VERSION:-not Bash}) — install Bash 4 or newer and put it first on PATH"; echo "Error: ${0##*/} needs Bash 4 or newer and did not find lib/bootstrap.sh; it stopped before it did anything." >&2; exit 78; fi

set -euo pipefail

# The arguments as given, for a run that records itself (lib/records.sh).
records_arguments=("$@")

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/lib/agent.sh"
source "$script_dir/lib/review-data.sh"
source "$script_dir/lib/fingerprint.sh"
source "$script_dir/lib/guardrails.sh"
source "$script_dir/lib/exceptions.sh"
source "$script_dir/lib/review-run.sh"
source "$script_dir/lib/planning.sh"
source "$script_dir/lib/base.sh"

fail() {
  echo "Error: $*" >&2
  exit 1
}

agent_parse_args "$@"
agent_reject_unattended
if [[ "${#AGENT_POSITIONAL[@]}" -ne 0 ]]; then
  echo "Usage: $0 [--agent <agent>] [--model <model>]"
  echo
  echo "Run in a planning worktree (branch planning/<name>). The agent and model come"
  echo "from role 'planning-reviewer' in .agents/agents.conf unless --agent and"
  echo "--model are given."
  exit 1
fi

root="$(git rev-parse --show-toplevel)"
branch="$(git branch --show-current)"
[[ "$branch" == planning/* ]] ||
  fail "review-planning.sh must run in a planning worktree (branch planning/<name>). Current branch: $branch"
name="${branch#planning/}"
records_wrap planning "$name" "$0" ${records_arguments[@]+"${records_arguments[@]}"}

prompt_file="$root/.agents/prompts/planning-reviewer.md"
schema_file="$root/.agents/schemas/review.schema.json"
reviews_dir="$root/.agents/reviews"
[[ -f "$prompt_file" ]] || fail "planning reviewer prompt not found: $prompt_file"
[[ -f "$schema_file" ]] || fail "review schema not found: $schema_file"
review_data_require_jq

for required in "${PLANNING_BASELINE_DOCUMENTS[@]}"; do
  [[ -f "$root/$required" && ! -L "$root/$required" ]] || fail "required planning document is missing: $required"
done
grep -Fqx "Status: Approved" "$root/docs/PROJECT_REQUIREMENTS.md" ||
  fail "the project requirements are not approved. Finish start-planning.sh first."

agent_resolve "$root" planning-reviewer "$AGENT_CLI_PROVIDER" "$AGENT_CLI_MODEL"
agent="$AGENT_PROVIDER"
model="$AGENT_MODEL"
family="$AGENT_FAMILY"

# The reviewer uses another model family (lib/agent.sh, agent_model_family)
# than the roles whose work it reviews: project-grill, who wrote the
# requirements, and project-planner, who wrote the rest (AGENT_REVIEW_PAIRS).
# Their families are those they ran with in this planning, from the run
# records of its name (start-planning.sh and revise-planning.sh record the
# family of each session, also of one selected with --agent and --model);
# a role without a recorded call (no records kept, or a session before
# Issue 358 without a record) has the family of its line in
# .agents/agents.conf, and a role without either is not compared. The
# review refuses to start otherwise, before any agent is called; doctor.sh
# warns about such a configuration beforehand.
for planning_role in project-grill project-planner; do
  role_families="$(agent_role_families "$name" "$planning_role" planning)"
  if [[ -n "$role_families" ]]; then
    while IFS=$'\t' read -r role_family _ role_agents; do
      [[ "$role_family" == "$family" ]] || continue
      fail "the planning reviewer and $planning_role would both use the model family $family: the reviewer $agent $model by $(agent_selection_text), $planning_role $role_agents in the sessions of planning/$name (run records). A reviewing role uses another model family than the role whose work it reviews. Configure a model of another family for 'planning-reviewer' ('family=<name>' declares the family of a model the table does not know), or pass --agent and --model."
    done <<<"$role_families"
    continue
  fi
  agent_lookup "$root" "$planning_role"
  [[ -n "$AGENT_CONFIG_PROVIDER" && "$AGENT_CONFIG_FAMILY" == "$family" ]] || continue
  fail "the planning reviewer and $planning_role would both use the model family $family: the reviewer $agent $model by $(agent_selection_text), $planning_role $AGENT_CONFIG_PROVIDER $AGENT_CONFIG_MODEL by the line '$planning_role' of .agents/agents.conf (no session of it is recorded for planning/$name). A reviewing role uses another model family than the role whose work it reviews. Configure a model of another family for one of them ('planning-reviewer: <provider> <model>'; 'family=<name>' declares the family of a model the table does not know), or pass --agent and --model."
done

# The reviewed scope: the planning documents, and nothing else.
scope=("${PLANNING_SCOPE[@]}")

# The documents whose contents the reviewer receives, in the order of the
# scope: each document that exists, and the direct Markdown files of a
# directory. Of the change requests, only that of this cycle: a change cycle
# has a change request named after its branch.
change_request="docs/changes/$name.md"
[[ -f "$root/$change_request" ]] || change_request=""
paths=()
for entry in "${scope[@]}"; do
  if [[ "$entry" == docs/changes ]]; then
    [[ -z "$change_request" ]] || paths+=("$change_request")
  elif [[ -d "$root/$entry" ]]; then
    while IFS= read -r document; do
      paths+=("$entry/$document")
    done < <(cd "$root" && find "$entry" -mindepth 1 -maxdepth 1 -name '*.md' -type f 2>/dev/null |
      sed "s#^$entry/##" | LC_ALL=C sort)
  elif [[ -f "$root/$entry" ]]; then
    paths+=("$entry")
  fi
done

# The base the planning branched from: the one start-planning.sh recorded
# for the branch, and the default of the project otherwise (lib/base.sh).
base="$(branch_base "$root" "$branch")" || exit 1
if git -C "$root" rev-parse --verify --quiet "origin/$base^{commit}" >/dev/null; then
  base_ref="origin/$base"
elif git -C "$root" rev-parse --verify --quiet "$base^{commit}" >/dev/null; then
  base_ref="$base"
else
  fail "neither origin/$base nor $base exists."
fi
merge_base="$(git -C "$root" merge-base HEAD "$base_ref")"

tmp_work="$(mktemp -d "${TMPDIR:-/tmp}/review-planning.XXXXXX")"
trap 'rm -rf "$tmp_work"' EXIT

tree="$(fingerprint_files "$root" "$tmp_work" "${scope[@]}")" ||
  fail "could not compute the fingerprint of the planning documents."
head_before="$(git -C "$root" rev-parse HEAD)"

context_file="$tmp_work/context.md"
result_file="$tmp_work/result.json"
{
  echo "# Planning review context ($branch)"
  echo
  for path in "${paths[@]}"; do
    echo "## $path"
    echo
    echo '````markdown'
    cat "$root/$path"
    echo '````'
    echo
  done
  echo "## Diff of the planning documents against $base_ref, including uncommitted changes and deletions"
  echo
  GIT_INDEX_FILE="$tmp_work/fingerprint-files.index" git -C "$root" diff --cached --no-color "$merge_base" -- "${scope[@]}"
} >"$context_file"

# The owner's decisions on findings that the triage escalated in earlier
# rounds (finish-planning.sh --resolve), each with the planning documents that
# changed since it was made, so the reviewer can tell whether it still holds.
resolutions="$(exception_planning_records "$root" "$name")"
resolution_count="$(jq 'length' <<<"$resolutions")"
if [[ "$resolution_count" -gt 0 ]]; then
  {
    echo
    echo "## The owner's decisions on earlier findings"
    echo
    jq -c '.[]' <<<"$resolutions" | while IFS= read -r resolution; do
      decided_tree="$(jq -r '.reviewed_tree' <<<"$resolution")"
      if [[ "$decided_tree" == "$tree" ]]; then
        changed="none"
      else
        changed="$(git -C "$root" diff-tree -r --name-only "$decided_tree" "$tree" 2>/dev/null | paste -sd, - | sed 's/,/, /g')"
        [[ -n "$changed" ]] || changed="unknown (the planning documents changed)"
      fi
      jq -r --arg changed "$changed" '
        "- Round \(.round), \(.finding_id) [\(.finding_severity)] \(.finding_title)",
        "  Decision: \(.type), at \(.directed_at)",
        "  Reason: \(.reason)",
        "  Planning documents changed since the decision: \($changed)"' <<<"$resolution"
    done
  } >>"$context_file"
fi

review_number=1
previous_review=""
while true; do
  candidate="$reviews_dir/planning-${name}-review-$(printf "%02d" "$review_number")"
  if [[ ! -e "$candidate.json" && ! -e "$candidate.md" ]]; then
    out="$candidate"
    break
  fi
  if [[ -f "$candidate.json" ]]; then
    previous_review="$candidate.json"
  fi
  review_number=$((review_number + 1))
done
review_relative=".agents/reviews/$(basename "$out")"

echo "Preparing independent planning review:"
echo "  Branch:   $branch"
echo "  Base:     $base_ref"
echo "  Agent:    $agent"
echo "  Model:    $model"
echo "  Files:    ${paths[*]}"
echo "  Output:   $review_relative.json"
if [[ -n "$previous_review" ]]; then
  echo "  Previous: .agents/reviews/$(basename "$previous_review")"
fi
echo

prompt="Read and follow .agents/prompts/planning-reviewer.md.

Standard input contains the planning documents of $branch and their diff
against ${base_ref}. Review those documents."

if [[ -n "$change_request" ]]; then
  prompt+="

This is a change cycle for a planning that was approved before. The human's
change request is $change_request. Review the change, which is the diff, in
the context of the complete planning, and apply the \"Change cycle\" checks
of your contract."
fi

if [[ -n "$previous_review" ]]; then
  prompt+="

This is a re-review. Read the previous review (JSON):
.agents/reviews/$(basename "$previous_review")
and the decisions of its triage, if any
(.agents/triage/$(basename "$previous_review" .json)-triage*.json). Check whether its
findings have been resolved, but review the complete current planning."
fi

if [[ "$resolution_count" -gt 0 ]]; then
  prompt+="

The owner decided on $resolution_count finding(s) of earlier rounds that the
triage escalated; standard input lists them under \"The owner's decisions on
earlier findings\". Apply the \"Owner decisions\" rules of your contract."
fi

prompt+="

You have read-only access. Do not modify, create, or delete any file.
Return the review as JSON that matches the supplied schema. The calling
script validates and stores it."

echo "Starting $agent planning reviewer ($model) with read-only permissions..."
echo

review_run_reviewer "$agent" "$model" "$root" "$prompt" "$context_file" "$schema_file" "$result_file" "$tmp_work"

paths_json="$(printf '%s\n' "${scope[@]}" | jq -R . | jq -s .)"
metadata="$(jq -n \
  --argjson round "$review_number" \
  --arg branch "$branch" \
  --arg base "$base_ref" \
  --arg merge_base "$merge_base" \
  --arg head "$head_before" \
  --arg tree "$tree" \
  --argjson paths "$paths_json" \
  --arg agent "$agent" \
  --arg model "$model" \
  --arg created_at "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" \
  '{
    schema: "review/v1",
    kind: "planning",
    issue: null,
    round: $round,
    branch: $branch,
    base: $base,
    merge_base: $merge_base,
    head: $head,
    reviewed_tree: $tree,
    reviewed_paths: $paths,
    reviewer: {agent: $agent, model: $model},
    created_at: $created_at
  }')"
review_store "$result_file" "$out" "$metadata"
echo "  $review_relative.json  (source of truth)"
echo "  $review_relative.md    (generated report)"
echo
if [[ "$(jq '.findings | length' "$out.json")" -gt 0 ]]; then
  echo "Next: ./scripts/revise-planning.sh --review $review_relative.json"
else
  echo "Next: ./scripts/finish-planning.sh"
fi
