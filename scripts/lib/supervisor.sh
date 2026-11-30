#!/usr/bin/env bash

# The limits of the supervisor (scripts/supervise.sh, Issue 366): what it
# may ask of GitHub, the rules its results must follow, and the source rule
# of everything it proposes. Source this file; it needs jq and git.
#
# The supervisor is a language model with the read-only profile. It
# proposes; it never decides. The script that runs it may read the Issue,
# its comments and pull requests, and post a comment marked as the
# supervisor's (SUPERVISOR_PROPOSAL_MARKER, SUPERVISOR_NOTE_MARKER); every
# other call is refused here, before it reaches GitHub. The markers are
# reports of the workflow (lib/issue-comments.sh): no role gets such a
# comment as the owner's clarification, and queue.sh never acts on one.

SUPERVISOR_PROPOSAL_MARKER="<!-- workflow-report: supervisor-proposal -->"
SUPERVISOR_NOTE_MARKER="<!-- workflow-report: supervisor-note -->"
# The shortest quote a source may have, in characters other than spaces: a
# word or two is found almost anywhere and proves nothing.
SUPERVISOR_MIN_QUOTE=10
# The most lines a 'file' source may cite.
SUPERVISOR_MAX_LINES=200

# supervisor_gh <arguments of gh>
# Runs gh for what the supervisor may do, and refuses everything else with
# status 1, before gh is called:
#   issue view <n> --json ...        pr view <n> --json ...
#   pr list ...                      api repos/{owner}/{repo}/issues/... (GET)
#   issue comment <n> --body-file <file>
#   pr comment <n> --body-file <file>
# So no code path of the supervisor can merge, edit an Issue (whose body
# holds the owner decisions), close, review, or change a setting.
supervisor_gh() {
  local refuse=""
  local arg

  case "${1:-} ${2:-}" in
    "issue view" | "pr view")
      [[ "${3:-}" =~ ^[0-9]+$ && " $* " == *" --json "* ]] || refuse="only 'gh $1 view <n> --json' reads"
      [[ " $* " != *" --web "* ]] || refuse="--web"
      ;;
    "pr list") ;;
    "issue comment" | "pr comment")
      [[ $# -eq 5 && "$3" =~ ^[0-9]+$ && "$4" == "--body-file" ]] || refuse="only 'gh $1 comment <n> --body-file <file>' comments"
      ;;
    api\ *)
      [[ "$2" =~ ^repos/\{owner\}/\{repo\}/issues/([0-9]+/comments|comments/[0-9]+)$ ]] || refuse="only the comments of an Issue are read"
      for arg in "${@:3}"; do
        case "$arg" in
          -X | --method | -X* | --method=* | -f | -F | --field | --raw-field | --input | -f* | -F* | --field=* | --raw-field=* | --input=*)
            refuse="'gh api' only reads"
            ;;
        esac
      done
      ;;
    *) refuse="not a call the supervisor may make" ;;
  esac
  if [[ -n "$refuse" ]]; then
    echo "Error: the supervisor may not run 'gh $*': $refuse." >&2
    return 1
  fi
  gh "$@"
}

# supervisor_normalize: standard input with every run of white space as one
# space, without the space at the ends.
supervisor_normalize() {
  tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}

# supervisor_contains <haystack> <quote>: succeeds when the quote, of at least
# SUPERVISOR_MIN_QUOTE characters other than spaces, is in the haystack, both
# with their white space normalized.
supervisor_contains() {
  local hay quote

  quote="$(printf '%s' "$2" | supervisor_normalize)"
  [[ "${#quote}" -gt 0 ]] || return 1
  [[ "$(printf '%s' "$quote" | tr -d '[:space:]' | wc -c)" -ge "$SUPERVISOR_MIN_QUOTE" ]] || return 1
  hay="$(printf '%s' "$1" | supervisor_normalize)"
  [[ "$hay" == *"$quote"* ]]
}

# supervisor_source_errors <source-json> <context-dir> <root> <issue>
# Prints why a source of a proposed criterion or a conflict does not check
# out, one reason per line; nothing when it does. <context-dir> holds what
# the task was given: body (the Issue body), comment and comment.url (the
# comment judged, if any), decisions.json (the entries of the block "Owner
# decisions", as strings "<n>. ..."). A 'file' source is read from the
# commit HEAD of <root>, a 'plan' source from the working tree of <root>.
supervisor_source_errors() {
  local source="$1" context="$2" root="$3" issue="$4"
  local kind ref quote path first last entry lines total

  kind="$(jq -r '.kind // ""' <<<"$source" 2>/dev/null)" || kind=""
  ref="$(jq -r '.ref // ""' <<<"$source" 2>/dev/null)" || ref=""
  quote="$(jq -r '.quote // ""' <<<"$source" 2>/dev/null)" || quote=""
  [[ "$(printf '%s' "$quote" | tr -d '[:space:]' | wc -c)" -ge "$SUPERVISOR_MIN_QUOTE" ]] || {
    echo "its quote has fewer than $SUPERVISOR_MIN_QUOTE characters"
    return 0
  }
  case "$kind" in
    issue)
      [[ "$ref" =~ ^#?$issue$ ]] || { echo "an issue source names #$ref, not #$issue"; return 0; }
      supervisor_contains "$(cat "$context/body")" "$quote" || echo "the quote is not in the body of Issue #$issue"
      ;;
    comment)
      [[ -f "$context/comment" ]] || { echo "this task judges no comment"; return 0; }
      [[ "$ref" == "$(cat "$context/comment.url")" ]] || { echo "the comment source names $ref, not the comment judged"; return 0; }
      supervisor_contains "$(cat "$context/comment")" "$quote" || echo "the quote is not in the comment"
      ;;
    decision)
      [[ "$ref" =~ ^[0-9]+$ ]] || { echo "a decision source names '$ref', not the number of an owner decision"; return 0; }
      entry="$(jq -r --arg n "$ref" 'first(.[] | select(startswith("\($n). "))) // empty' "$context/decisions.json")"
      [[ -n "$entry" ]] || { echo "Issue #$issue has no owner decision $ref"; return 0; }
      supervisor_contains "$entry" "$quote" || echo "the quote is not in owner decision $ref"
      ;;
    plan)
      case "$ref" in
        .agents/plans/"$issue"-*.md) ;;
        *) echo "a plan source names $ref, not .agents/plans/$issue-*.md"; return 0 ;;
      esac
      [[ "$ref" != *..* && -f "$root/$ref" ]] || { echo "the plan $ref does not exist"; return 0; }
      supervisor_contains "$(cat "$root/$ref")" "$quote" || echo "the quote is not in $ref"
      ;;
    file)
      [[ "$ref" =~ ^([^:]+):([0-9]+)(-([0-9]+))?$ ]] || { echo "a file source names '$ref', not <path>:<line> or <path>:<first>-<last>"; return 0; }
      path="${BASH_REMATCH[1]}"
      first="${BASH_REMATCH[2]}"
      last="${BASH_REMATCH[4]:-$first}"
      case "/$path/" in
        //* | */../* | */./*) echo "the path of $ref is not a path in the repository"; return 0 ;;
      esac
      lines="$(git -C "$root" show "HEAD:$path" 2>/dev/null)" || { echo "$path is not a file of the commit HEAD"; return 0; }
      total="$(printf '%s\n' "$lines" | wc -l)"
      if [[ "$first" -lt 1 || "$last" -lt "$first" || "$last" -gt "$total" || $((last - first)) -ge "$SUPERVISOR_MAX_LINES" ]]; then
        echo "$ref is not a range of at most $SUPERVISOR_MAX_LINES lines of $path ($total lines)"
        return 0
      fi
      supervisor_contains "$(printf '%s\n' "$lines" | sed -n "${first},${last}p")" "$quote" || echo "the quote is not on $ref"
      ;;
    *) echo "a source of kind '$kind' is none of issue, comment, decision, plan, file" ;;
  esac
}

# The sources each side of an item needs, in jq: input an item of the task
# $task, output one reason per side that no source of the right kind
# supports; $min is SUPERVISOR_MIN_QUOTE. A proposed criterion binds each
# side to its source: 'from_comment', the passage of the comment it comes
# from, copied exactly, is in the quote of a 'comment' source, and
# 'builds_on', the passage it changes or builds on, copied exactly, is in the
# quote of a source of another kind (the Issue, a decision, the plan, or a
# file); and the criterion shares a word (of at least four letters, none of
# the few words every requirement uses) with 'from_comment', so that a
# criterion cannot stand next to a passage of the comment it does not come
# from. A conflict binds each side to its source: its 'criterion',
# copied from the Issue, is in the quote of an 'issue' source, and its
# 'other' side, copied as well, is in the quote of a source of the kind
# 'conflicts_with' names: another passage of the Issue (one that does not
# hold the criterion) for a criterion, an owner decision for a decision, a
# file for the code. White space is normalized as by supervisor_contains.
SUPERVISOR_SIDES_JQ='
  def norm: tostring | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ");
  def long: (gsub("\\s"; "") | length) >= $min;
  def words($text): [$text | tostring | ascii_downcase | scan("[[:alnum:]]{4,}")]
    - ["must", "should", "shall", "also", "only", "that", "this", "with", "from", "when", "each", "every", "have", "does", "will", "than", "then", "there", "their", "into"] | unique;
  [(.sources // []) | if type == "array" then .[] else empty end | select(type == "object")] as $sources
  | ($sources | map(.kind)) as $kinds
  | def quotes($kind): $sources | map(select(.kind == $kind) | .quote | norm) | unique;
  if $task == "criteria" then
      ((.from_comment // "") | norm) as $from
      | ((.builds_on // "") | norm) as $basis
      | (if ($kinds | index("comment")) | not then "it cites no source of kind comment for the comment it comes from"
         elif ($from | long) | not then "its passage of the comment (from_comment) has fewer than \($min) characters"
         elif quotes("comment") | any(contains($from)) then empty
         else "it cites no source of kind comment whose quote holds the passage it comes from (from_comment)" end),
        (if ($kinds | map(select(. != "comment")) | length) == 0
           then "it cites no source (issue, decision, plan, or file) for what it changes or builds on"
         elif ($basis | long) | not then "its passage of what it builds on (builds_on) has fewer than \($min) characters"
         elif [$sources[] | select(.kind != "comment") | .quote | norm] | any(contains($basis)) then empty
         else "it cites no source (issue, decision, plan, or file) whose quote holds what it changes or builds on (builds_on)" end),
        (if ($from | long) and ((words(.criterion // "") - (words(.criterion // "") - words($from))) | length) == 0
         then "the criterion shares no word with the passage of the comment it comes from (from_comment)" else empty end)
    elif $task == "conflicts" then
      ((.criterion // "") | norm) as $criterion
      | ((.other // "") | norm) as $other
      | (if ($criterion | long) and (quotes("issue") | any(contains($criterion))) then empty
         else "it cites no source of kind issue whose quote holds its criterion, copied from the Issue" end),
        (if ($other | long) | not then "its other side (other) has fewer than \($min) characters"
         elif .conflicts_with == "criterion" then
           (if $other != $criterion and (quotes("issue") | any(contains($other) and (contains($criterion) | not))) then empty
            else "it cites no second passage of the Issue (kind issue) that holds the criterion it conflicts with (other)" end)
         elif .conflicts_with == "decision" then
           (if quotes("decision") | any(contains($other)) then empty
            else "it cites no source of kind decision that holds the owner decision it conflicts with (other)" end)
         elif .conflicts_with == "code" then
           (if quotes("file") | any(contains($other)) then empty
            else "it cites no source of kind file that holds the code it conflicts with (other)" end)
         else empty end)
    else empty end'

# supervisor_check_items <items-json> <context-dir> <root> <issue> [<task>]
# Applies the source rule to each item of the JSON array <items-json>, each
# with a list 'sources': prints the array with every item given 'errors',
# the reasons it is rejected. An item without a source, with one that does
# not check out, or, for the task criteria or conflicts, without a source for
# each of its sides (SUPERVISOR_SIDES_JQ), is rejected.
supervisor_check_items() {
  local items="$1" context="$2" root="$3" issue="$4" task="${5:-}"
  local count index source_count position errors line result="[]"

  count="$(jq 'length' <<<"$items")"
  for ((index = 0; index < count; index++)); do
    errors=""
    source_count="$(jq --argjson i "$index" '.[$i].sources | if type == "array" then length else 0 end' <<<"$items")"
    [[ "$source_count" -gt 0 ]] || errors="it cites no source"
    for ((position = 0; position < source_count; position++)); do
      while IFS= read -r line; do
        [[ -n "$line" ]] && errors+="${errors:+$'\n'}source $((position + 1)): $line"
      done < <(supervisor_source_errors "$(jq -c --argjson i "$index" --argjson p "$position" '.[$i].sources[$p]' <<<"$items")" \
        "$context" "$root" "$issue")
    done
    if [[ "$source_count" -gt 0 ]]; then
      while IFS= read -r line; do
        [[ -n "$line" ]] && errors+="${errors:+$'\n'}$line"
      done < <(jq -r --argjson i "$index" --arg task "$task" --argjson min "$SUPERVISOR_MIN_QUOTE" ".[\$i] | $SUPERVISOR_SIDES_JQ" <<<"$items")
    fi
    result="$(jq -c --argjson i "$index" --arg errors "$errors" \
      '. + [$items[$i] + {errors: ($errors | split("\n") | map(select(length > 0)))}]' --argjson items "$items" <<<"$result")"
  done
  printf '%s\n' "$result"
}

# The structural rules of each task's result, in jq; the schemas under
# .agents/schemas/supervisor-<task>.schema.json say the same. Input: the
# result; $input: the input of the task.
SUPERVISOR_RULES_JQ='
  def text: type == "string" and test("\\S");
  def fields($allowed; $where):
    if type != "object" then "\($where) is not an object"
    else ((keys - $allowed) as $extra | if ($extra | length) > 0 then "\($where) has unexpected fields: \($extra | join(", "))" else empty end),
         (($allowed - keys) as $absent | if ($absent | length) > 0 then "\($where) lacks fields: \($absent | join(", "))" else empty end)
    end;
  def sources_rules($where):
    if (.sources | type) != "array" then "\($where).sources is not a list"
    else (.sources | to_entries[] | .key as $k | .value
      | fields(["kind", "quote", "ref"]; "\($where).sources[\($k)]"),
        (if (.kind | IN("issue", "comment", "decision", "plan", "file")) then empty else "\($where).sources[\($k)].kind is none of issue, comment, decision, plan, file" end),
        (if (.ref | type) == "string" and (.quote | type) == "string" then empty else "\($where).sources[\($k)] needs a ref and a quote as text" end))
    end;
  def list_of($name; $allowed):
    if (.[$name] | type) != "array" then "\($name) is not a list"
    else .[$name] | to_entries[] | .key as $k | .value
      | fields($allowed; "\($name)[\($k)]"),
        (if has("issue") and ((.issue | type) != "number" or .issue != (.issue | floor)) then "\($name)[\($k)].issue is not an Issue number" else empty end)
    end;
  def status_rules:
    ($input.overview | map({key: (.issue | tostring), value: ((.decisions // []) | length)}) | from_entries) as $rows
    | fields(["features", "owner_actions", "summary"]; "the result"),
      (if (.summary | text) then empty else "summary is empty" end),
      list_of("features"; ["issue", "text"]),
      (.features[]? | select($rows[.issue | tostring] == null) | "features names #\(.issue), which the overview does not hold"),
      (if (.features | type) == "array" then
         ([.features[] | .issue? | tostring] | sort) as $got | ($rows | keys | sort) as $want
         | if $got == $want then empty
           else "features must name each feature of the overview once: #\($want | join(", #")); the result names \(if ($got | length) == 0 then "none" else "#\($got | join(", #"))" end)" end
       else empty end),
      (.features[]? | select((.text | text) | not) | "the line of #\(.issue) is empty"),
      list_of("owner_actions"; ["issue", "text"]),
      (.owner_actions[]? | select(($rows[.issue | tostring] // 0) == 0)
        | "owner_actions names #\(.issue), whose row holds no owner decision: the supervisor adds no decision"),
      (if (.owner_actions | type) == "array" then
         ([.owner_actions[] | .issue? | tostring] | sort) as $got | ($rows | to_entries | map(select(.value > 0) | .key) | sort) as $want
         | if $got == $want then empty
           else "owner_actions must name each feature whose row holds an owner decision once: \(if ($want | length) == 0 then "none" else "#\($want | join(", #"))" end); the result names \(if ($got | length) == 0 then "none" else "#\($got | join(", #"))" end)" end
       else empty end),
      (.owner_actions[]? | select((.text | text) | not) | "the owner action of #\(.issue) is empty");
  def criteria_rules:
    fields(["criteria", "is_correction", "summary"]; "the result"),
    (if (.is_correction | type) == "boolean" then empty else "is_correction is not true or false" end),
    (if (.summary | text) then empty else "summary is empty" end),
    list_of("criteria"; ["builds_on", "criterion", "from_comment", "sources"]),
    (.criteria | if type == "array" then to_entries[] | .key as $k | .value
      | (if (.criterion | text) and (.from_comment | text) and (.builds_on | text) then empty
         else "criteria[\($k)] needs a criterion, the passage of the comment it comes from (from_comment), and the passage it builds on (builds_on)" end),
        sources_rules("criteria[\($k)]")
      else empty end),
    (if .is_correction == false and ((.criteria // []) | length) > 0 then "criteria are proposed although is_correction is false" else empty end);
  def conflicts_rules:
    fields(["conflicts", "summary"]; "the result"),
    (if (.summary | text) then empty else "summary is empty" end),
    (.conflicts | if type == "array" then to_entries[] | .key as $k | .value
      | fields(["conflicts_with", "criterion", "explanation", "other", "sources"]; "conflicts[\($k)]"),
        (if (.criterion | text) and (.other | text) and (.explanation | text) then empty else "conflicts[\($k)] needs a criterion, the other side, and an explanation" end),
        (if (.conflicts_with | IN("criterion", "decision", "code")) then empty else "conflicts[\($k)].conflicts_with is none of criterion, decision, code" end),
        sources_rules("conflicts[\($k)]")
      else "conflicts is not a list" end);
  def screenshots_rules:
    ($input.pairs | map(.name)) as $names
    | fields(["pairs", "summary"]; "the result"),
      (if (.summary | text) then empty else "summary is empty" end),
      (.pairs | if type == "array" then
          (to_entries[] | .key as $k | .value | fields(["changes", "name", "seen"]; "pairs[\($k)]"),
            (if (.seen | type) == "boolean" and (.changes | text) then empty else "pairs[\($k)] needs seen and changes" end)),
          ((map(.name) | sort) as $got | if $got == ($names | sort) then empty
           else "pairs must name each pair of the input once: \($names | sort | join(", ")); the result names \($got | join(", "))" end)
        else "pairs is not a list" end);
'

# supervisor_result_errors <task> <result-file> <input-file>
# Prints what is wrong with the structure of a task's result, one error per
# line; nothing when it follows the rules of its schema.
supervisor_result_errors() {
  [[ -s "$2" ]] && jq -es 'length == 1 and (.[0] | type) == "object"' "$2" >/dev/null 2>&1 || {
    echo "the result is not one JSON object"
    return 0
  }
  jq -r --slurpfile in "$3" '$in[0] as $input | '"$SUPERVISOR_RULES_JQ"' '"$1"'_rules' "$2" 2>/dev/null ||
    echo "the result does not follow the schema of the task '$1'"
}

# The text a model wrote, made safe to post in a comment, in jq: no mention
# ('@name' would notify the account), no HTML comment (which could hide text
# or forge a marker), on one line.
SUPERVISOR_SAFE_JQ='
  def safe: tostring | gsub("[\\r\\n\\t]"; " ") | gsub("@"; "@​") | gsub("<!--"; "&lt;!--")
    | gsub("  +"; " ") | sub("^ "; "") | sub(" $"; "");'
