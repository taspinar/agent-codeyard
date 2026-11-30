#!/usr/bin/env bash
case $0 in */*) bootstrap_dir=${0%/*} ;; *) if [ -f "$0" ]; then bootstrap_dir=.; else bootstrap_dir=$(command -v "$0" 2>/dev/null) && bootstrap_dir=${bootstrap_dir%/*} || bootstrap_dir=.; fi ;; esac; if [ -f "$bootstrap_dir/lib/bootstrap.sh" ]; then . "$bootstrap_dir/lib/bootstrap.sh"; elif [ "${BASH_VERSINFO:-0}" -lt 4 ]; then echo "ENVIRONMENT  Bash 4 or newer (this is ${BASH_VERSION:-not Bash}) — install Bash 4 or newer and put it first on PATH"; echo "Error: ${0##*/} needs Bash 4 or newer and did not find lib/bootstrap.sh; it stopped before it did anything." >&2; exit 78; fi

set -euo pipefail

usage() {
  echo "Usage: $0 run [--max-parallel <n>] [--min-free-gb <n>] [--no-supervisor]"
  echo "              [--supervisor-timeout <seconds>]"
  echo "       $0 stop | resume"
  echo "       $0 reset <issue-number>"
  echo
  echo "Runs the features of the queue file .agents/queue.conf of the primary"
  echo "checkout, one line per Issue:"
  echo
  echo "  351"
  echo "  352 after-merge 351"
  echo "  353 after-merge 351 after-merge 352 agents=.agents/agents-fast.conf"
  echo
  echo "'after-merge <n>' starts the Issue only when a pull request of feature/<n>-*"
  echo "is merged; nothing else is a dependency, also not two features that change"
  echo "the same files. 'agents=<file>' runs it with that agent configuration"
  echo "(AGENT_CONFIG_FILE), relative to the primary checkout."
  echo
  echo "run: one pass, which can be repeated at any time (by hand, cron, launchd):"
  echo "  1. a feature whose pull request was merged: git pull --ff-only in the"
  echo "     primary checkout, then ./scripts/cleanup-worktree.sh <issue>;"
  echo "  2. an open pull request of the queue that conflicts with its base:"
  echo "     ./scripts/update-feature.sh <issue> in its worktree, in the background;"
  echo "     when it stops, status.sh names the owner decision, and it is not tried"
  echo "     again until the pull request or its base changes;"
  echo "  3. every Issue whose dependencies are merged and that has not run yet:"
  echo "     ./scripts/run-feature.sh <issue> in the background,"
  echo "     up to --max-parallel steps at a time (default 2)."
  echo "  Before 3, the reactions to the owner on GitHub, each comment once, only of"
  echo "  the owner, a member, or a collaborator (docs/development.md, 'Reacting to"
  echo "  the owner'): a comment after a stop with status 3 starts the step again;"
  echo "  'codeyard: fix' on an open pull request is recorded with record-decision.sh,"
  echo "  then start-feature.sh --resume and run-feature.sh --owner-finding run;"
  echo "  'codeyard: rounds +<n>' is recorded and raises the round limit of the"
  echo "  feature by n, while the total stays within the 20 rounds of run-feature.sh"
  echo "  (else it is not recorded and is an owner decision). A CI check that was cancelled or failed to start is re-run"
  echo "  once; a second time it is an owner decision."
  echo "  Every running step in .agents/queue/ counts, also one of an Issue that was"
  echo "  removed from the queue file. Nothing new starts below --min-free-gb"
  echo "  gigabytes of free space where the worktrees are (default 15), read right"
  echo "  before every start; it is the space free at that moment, and no space is"
  echo "  reserved for the worktree that the step makes. Nor does a step start in a"
  echo "  worktree whose lock another session holds (lib/records.sh). A run that"
  echo "  ended is not started again; reset lets the queue start it once more (not"
  echo "  while a pass is going on)."
  echo "  With the role 'supervisor' in .agents/agents.conf (and without"
  echo "  --no-supervisor), the pass calls ./scripts/supervise.sh, a read-only"
  echo "  language model that only comments: 'criteria' for a comment of the owner"
  echo "  on a feature with an open pull request that is no command and no answer;"
  echo "  'conflicts' before a run starts (the run starts either way); 'screenshots'"
  echo "  for a published pull request when website/reports/ of the primary checkout"
  echo "  and of its worktree hold screenshots; 'status' at the end. Each runs once"
  echo "  per input; its log is .agents/queue/supervisor/log. Each task runs under"
  echo "  GNU timeout, --supervisor-timeout seconds (default QUEUE_SUPERVISOR_TIMEOUT"
  echo "  or 600), killed 10 seconds later if it does not end: a task that times out"
  echo "  is a failed task, said in one line, and the pass goes on without it. Right"
  echo "  before a run starts, after 'conflicts', the stop marker, the worktree lock,"
  echo "  the free space and --max-parallel are read again."
  echo "  The process, the log, and the exit"
  echo "  status of every step are in .agents/queue/<issue>/, and the state of every"
  echo "  Issue in .agents/queue/overview.json, which status.sh shows."
  echo
  echo "stop: ends the queue: the running steps finish, nothing new starts, and no"
  echo "worktree is removed; a pass that is going on starts nothing more, and stop"
  echo "returns when it has ended. resume undoes it."
  exit 1
}

fail() {
  echo "Error: $*" >&2
  exit 1
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/lib/records.sh"
source "$script_dir/lib/base.sh"
source "$script_dir/lib/issue-comments.sh"

[[ $# -ge 1 ]] || usage
action="$1"
shift
max_parallel=2
min_free_gb=15
reset_issue=""
no_supervisor=0
# The most seconds a supervisor task may take (Issue 366): the pass holds
# the queue lock while it runs, so a session that hangs must not hold it.
supervisor_timeout="${QUEUE_SUPERVISOR_TIMEOUT:-600}"
case "$action" in
  run)
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --max-parallel)
          [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]*$ ]] || fail "--max-parallel takes a number of at least 1."
          max_parallel="$2"
          shift
          ;;
        --min-free-gb)
          [[ $# -ge 2 && "$2" =~ ^[0-9]+$ ]] || fail "--min-free-gb takes a whole number of gigabytes."
          min_free_gb="$2"
          shift
          ;;
        --no-supervisor) no_supervisor=1 ;;
        --supervisor-timeout)
          [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]*$ ]] || fail "--supervisor-timeout takes a number of seconds of at least 1."
          supervisor_timeout="$2"
          shift
          ;;
        *) usage ;;
      esac
      shift
    done
    # Only a run uses the limit: stop, resume and reset must work whatever
    # the environment holds, so that the owner can always stop the queue.
    [[ "$supervisor_timeout" =~ ^[1-9][0-9]*$ ]] ||
      fail "QUEUE_SUPERVISOR_TIMEOUT takes a number of seconds of at least 1, not '$supervisor_timeout'."
    ;;
  stop | resume) [[ $# -eq 0 ]] || usage ;;
  reset)
    [[ $# -eq 1 && "$1" =~ ^[0-9]+$ ]] || usage
    reset_issue="$1"
    ;;
  *) usage ;;
esac

command -v jq >/dev/null 2>&1 || fail "jq is required."
primary="$(records_primary)"
[[ -n "$primary" && -d "$primary" ]] || fail "run it inside a checkout of the repository."
primary="$(cd "$primary" && pwd -P)"
current="$(git rev-parse --show-toplevel 2>/dev/null)" || current=""
[[ -n "$current" && "$(cd "$current" && pwd -P)" == "$primary" ]] ||
  fail "run queue.sh from the primary checkout ($primary): it starts the runs there and removes merged worktrees."

queue_file="$primary/.agents/queue.conf"
state="$primary/.agents/queue"
git -C "$primary" check-ignore -q ".agents/queue/overview.json" 2>/dev/null ||
  fail "Git does not ignore .agents/queue/, where the queue keeps its processes and logs. Take over the template's .gitignore with ./scripts/sync-template.sh."
mkdir -p "$state" || fail "$state cannot be created."

case "$action" in
  stop)
    printf 'since=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$state/stopped"
    # A pass that is going on reads the marker again before every pull,
    # cleanup and start, and ends at its next one: stop returns when it has
    # ended, so that nothing starts after it.
    if holder="$(records_lock_holder "$state/lock")"; then
      echo "Waiting for the queue.sh run that is going on to end: $(records_lock_describe "$holder")."
      while records_lock_holder "$state/lock" >/dev/null; do sleep 0.2; done
    fi
    echo "The queue is stopped: the running steps finish, and queue.sh run starts nothing new until ./scripts/queue.sh resume."
    exit 0
    ;;
  resume)
    rm -f "${state:?}/stopped"
    echo "The queue runs again from the next ./scripts/queue.sh run."
    exit 0
    ;;
esac

# ------------------------------------------------------------ the steps

# step_state <issue> <kind>: the state of the step 'run' or 'update' of an
# Issue: 'none' (never started), 'running', 'ended <status>', or 'ended
# unknown' (its process is gone without an exit status: killed).
step_state() {
  local dir="$state/$1"
  local process

  if [[ -f "$dir/$2.exit" ]]; then
    printf 'ended %s\n' "$(sed -n 1p "$dir/$2.exit")"
  elif [[ -f "$dir/$2.process" ]]; then
    process="$(cat "$dir/$2.process")"
    if records_lock_stale "$process"; then
      # Read again: the step may have ended between the two reads.
      if [[ -f "$dir/$2.exit" ]]; then
        printf 'ended %s\n' "$(sed -n 1p "$dir/$2.exit")"
      else
        echo "ended unknown"
      fi
    else
      echo running
    fi
  else
    echo none
  fi
}

# start_step <issue> <kind> <directory> <command>...: starts the command in
# the directory, in the background and detached from this run, with its
# output in .agents/queue/<issue>/<kind>.log and its exit status in
# <kind>.exit when it ends.
start_step() {
  local issue="$1"
  local kind="$2"
  local directory="$3"
  local dir="$state/$1"
  local pid

  shift 3
  [[ -n "$issue" && -n "$kind" && -d "$directory" ]] || return 1
  mkdir -p "$dir"
  rm -f "$dir/$kind.exit" "$dir/$kind.process"
  nohup bash -c 'cd "$1" || exit 1
exit_file="$2"
shift 2
status=0
"$@" </dev/null || status=$?
printf "%s\n%s\n" "$status" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$exit_file.tmp" && mv "$exit_file.tmp" "$exit_file"' \
    queue-step "$directory" "$dir/$kind.exit" "$@" >"$dir/$kind.log" 2>&1 </dev/null &
  pid=$!
  disown "$pid" 2>/dev/null || true
  printf 'pid=%s\nstarted=%s\ncommand=%s\nsince=%s\n' "$pid" "$(records_process_started "$pid")" "$*" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$dir/$kind.process"
  echo "Started #$issue: $* (PID $pid, log .agents/queue/$issue/$kind.log)"
}

if [[ "$action" == reset ]]; then
  # Under the lock of the queue: a pass could start a step of the Issue
  # between the check and the removal.
  lock_status=0
  records_lock_take "$state/lock" "queue.sh reset" || lock_status=$?
  case "$lock_status" in
    0) trap 'records_lock_release "$state/lock" "$RECORDS_LOCK_OWNER"' EXIT ;;
    1) fail "a queue.sh run is going on: $(records_lock_describe "$RECORDS_LOCK_HOLDER"); run reset again when it has ended." ;;
    *) fail "the lock of the queue cannot be created in $state/lock." ;;
  esac
  [[ "$(step_state "$reset_issue" run)" != running && "$(step_state "$reset_issue" update)" != running &&
    "$(step_state "$reset_issue" fix)" != running ]] ||
    fail "a step of #$reset_issue is running; it is not reset."
  rm -f "${state:?}/$reset_issue/run.exit" "${state:?}/$reset_issue/run.process" \
    "${state:?}/$reset_issue/update.exit" "${state:?}/$reset_issue/update.process" "${state:?}/$reset_issue/update.key" \
    "${state:?}/$reset_issue/fix.exit" "${state:?}/$reset_issue/fix.process"
  echo "#$reset_issue is reset: the next ./scripts/queue.sh run starts it when it is ready."
  exit 0
fi

# One run of the queue at a time: a second one (cron and a run by hand) ends
# at once, without a word of failure.
queue_lock="$state/lock"
lock_status=0
records_lock_take "$queue_lock" "queue.sh run" || lock_status=$?
case "$lock_status" in
  0) trap 'records_lock_release "$queue_lock" "$RECORDS_LOCK_OWNER"' EXIT ;;
  1)
    echo "Another queue.sh run is going on: $(records_lock_describe "$RECORDS_LOCK_HOLDER"). Nothing was done."
    exit 0
    ;;
  *) fail "the lock of the queue cannot be created in $queue_lock." ;;
esac

# ------------------------------------------------------------ the queue file

[[ -f "$queue_file" ]] || fail "there is no queue file $queue_file. Write one line per Issue: '<issue> [after-merge <n>]... [agents=<file>]'."
order=()
declare -A depends=()
declare -A agents=()
line_number=0
while IFS= read -r line || [[ -n "$line" ]]; do
  line_number=$((line_number + 1))
  line="${line%%#*}"
  read -r -a words <<<"$line"
  [[ ${#words[@]} -gt 0 ]] || continue
  issue="${words[0]}"
  [[ "$issue" =~ ^[0-9]+$ ]] || fail "$queue_file, line $line_number: '$issue' is no Issue number."
  [[ -z "${depends[$issue]+set}" ]] || fail "$queue_file, line $line_number: #$issue is listed twice."
  depends[$issue]=""
  agents[$issue]=""
  for ((i = 1; i < ${#words[@]}; i++)); do
    word="${words[$i]}"
    case "$word" in
      after-merge)
        dependency="${words[$((i + 1))]:-}"
        [[ "$dependency" =~ ^[0-9]+$ ]] || fail "$queue_file, line $line_number: 'after-merge' takes an Issue number."
        [[ "$dependency" != "$issue" ]] || fail "$queue_file, line $line_number: #$issue cannot wait for its own merge."
        depends[$issue]+="${depends[$issue]:+ }$dependency"
        i=$((i + 1))
        ;;
      agents=*)
        file="${word#agents=}"
        [[ -n "$file" ]] || fail "$queue_file, line $line_number: 'agents=' names no file."
        [[ "$file" == /* ]] || file="$primary/$file"
        [[ -f "$file" ]] || fail "$queue_file, line $line_number: the agent configuration $file does not exist."
        agents[$issue]="$(cd "$(dirname "$file")" && pwd -P)/$(basename "$file")"
        ;;
      *) fail "$queue_file, line $line_number: unknown word '$word'; a line is '<issue> [after-merge <n>]... [agents=<file>]'." ;;
    esac
  done
  order+=("$issue")
done <"$queue_file"
[[ ${#order[@]} -gt 0 ]] || fail "the queue file $queue_file lists no Issue."

# ------------------------------------------------------------ GitHub

command -v gh >/dev/null 2>&1 || fail "GitHub CLI 'gh' is not installed; without it no merge can be seen."

# pr_list <fields> <arguments of gh pr list>: every pull request of the
# query as one JSON array, repeated with a larger limit until nothing is cut
# off (as status.sh).
pr_list() {
  local fields="$1" limit=200 result
  shift

  while :; do
    result="$(cd "$primary" && gh pr list "$@" --limit "$limit" --json "$fields" 2>/dev/null)" || return 1
    jq -e 'type == "array"' <<<"$result" >/dev/null 2>&1 || return 1
    if [[ "$(jq length <<<"$result")" -lt "$limit" ]]; then
      printf '%s' "$result"
      return 0
    fi
    limit=$((limit * 5))
  done
}

open_prs="$(pr_list number,headRefName,headRefOid,mergeable --state open)" ||
  fail "GitHub could not be read with 'gh'; nothing was started, since no merge can be seen."
merged_prs="$(pr_list number,headRefName --state merged)" ||
  fail "GitHub could not be read with 'gh'; nothing was started, since no merge can be seen."

# is_merged <issue>: a pull request of feature/<issue>-* is merged.
is_merged() {
  jq -e --arg prefix "feature/$1-" 'any(.[]; .headRefName | startswith($prefix))' <<<"$merged_prs" >/dev/null
}

# open_pr <issue>: the open pull request of feature/<issue>-*, or nothing.
open_pr() {
  jq -c --arg prefix "feature/$1-" '[.[] | select(.headRefName | startswith($prefix))] | sort_by(.number) | last // empty' <<<"$open_prs"
}

# worktree_of <issue>: the path of the worktree of feature/<issue>-*.
worktree_of() {
  git -C "$primary" worktree list --porcelain | awk -v prefix="refs/heads/feature/$1-" '
    /^worktree / { path = substr($0, 10) }
    /^branch / && index($2, prefix) == 1 { print path; exit }'
}

# The supervisor (Issue 366): the optional role 'supervisor' of the agent
# configuration, a read-only language model that supervise.sh runs for
# judgement tasks. It only comments and keeps its records; it starts no step,
# records no decision, and changes no limit: what the queue does stays the
# rules of this script.
supervisor=0
if [[ "$no_supervisor" -eq 0 && -x "$primary/scripts/supervise.sh" ]] &&
  grep -Eq '^supervisor:[[:space:]]*[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]*$' \
    "${AGENT_CONFIG_FILE:-$primary/.agents/agents.conf}" 2>/dev/null; then
  supervisor=1
fi

# supervise <task> [<argument>...]: runs the task and prints its outcome in
# one line, 'supervisor <task> ...: <outcome>'; its output goes to
# .agents/queue/supervisor/log. A failure is said, and changes nothing. The
# task runs under GNU timeout (--supervisor-timeout), and its process group
# is killed 10 seconds after the TERM: a task that times out is a failed
# task, so it posts nothing more and the pass goes on as without it.
supervise() {
  local status=0 line

  mkdir -p "$state/supervisor"
  {
    echo "== $(date -u +%Y-%m-%dT%H:%M:%SZ) supervise.sh $*"
    (cd "$primary" && exec timeout --kill-after=10 "$supervisor_timeout" ./scripts/supervise.sh "$@") </dev/null 2>&1 || status=$?
    if [[ "$status" -eq 124 || "$status" -eq 137 ]]; then
      echo "supervisor $1: timed out after $supervisor_timeout s"
    fi
  } >>"$state/supervisor/log"
  line="$(grep '^supervisor ' "$state/supervisor/log" | tail -n 1)"
  if [[ "$status" -eq 124 || "$status" -eq 137 ]]; then
    echo "the supervisor's $1 task timed out after $supervisor_timeout s (log .agents/queue/supervisor/log)"
  elif [[ "$status" -ne 0 ]]; then
    echo "the supervisor's $1 task failed with status $status (log .agents/queue/supervisor/log)"
  else
    echo "${line:-supervisor $1: no outcome}"
  fi
}

# lock_holder <issue>: the holder of the worktree lock of the Issue in one
# line, or nothing when it is free.
lock_holder() {
  local dir held

  dir="$(cd "$primary" && records_worktree_lock_dir feature "$1")" || return 0
  held="$(records_lock_holder "$dir")" || return 0
  records_lock_describe "$held"
}

# ------------------------------------------------------------ the limits

# is_stopped: whether queue.sh stop was given, read again before every
# pull, cleanup and start of a step; once it is, the rest of the pass starts
# nothing.
stopped=0
is_stopped() {
  [[ "$stopped" -eq 1 || ! -f "$state/stopped" ]] || stopped=1
  [[ "$stopped" -eq 1 ]]
}
is_stopped || true

# check_disk: sets disk_reason when the free space where the worktrees are
# made (the directory around the primary checkout, start-feature.sh) is
# below the limit. It is read again right before every start, since a step
# that started earlier in the pass uses space; it checks the space that is
# free at that moment and reserves none. QUEUE_FREE_KB is not read: a test
# puts a fake 'df' on PATH.
worktree_parent="$(dirname "$primary")"
disk_reason=""
check_disk() {
  local free_kb

  free_kb="$(df -Pk -- "$worktree_parent" 2>/dev/null | awk 'NR == 2 { print $4 }')" || free_kb=""
  disk_reason=""
  if [[ ! "$free_kb" =~ ^[0-9]+$ ]]; then
    disk_reason="the free space of $worktree_parent cannot be read with df; nothing new starts"
  elif [[ "$free_kb" -lt $((min_free_gb * 1024 * 1024)) ]]; then
    disk_reason="$((free_kb / 1024 / 1024)) GB free in $worktree_parent, below the limit of $min_free_gb GB for a new run (a worktree can take about 9 GB); free space, then run ./scripts/queue.sh run"
  fi
  [[ -z "$disk_reason" ]]
}

# Every running step counts toward --max-parallel, also one of an Issue that
# was removed from the queue file while it ran: its step directory stays.
running=0
for dir in "$state"/*/; do
  issue="$(basename "$dir")"
  [[ "$issue" =~ ^[0-9]+$ ]] || continue
  [[ "$(step_state "$issue" run)" != running ]] || running=$((running + 1))
  [[ "$(step_state "$issue" update)" != running ]] || running=$((running + 1))
  [[ "$(step_state "$issue" fix)" != running ]] || running=$((running + 1))
done

# ------------------------------------------------------------ after a merge

declare -A reason=()
declare -A decision=()
declare -A phase=()
pulled=0
for issue in "${order[@]}"; do
  is_merged "$issue" || continue
  phase[$issue]="merged"
  reason[$issue]="its pull request is merged"
  ! is_stopped || continue
  worktree="$(worktree_of "$issue")"
  if [[ -z "$worktree" ]]; then
    continue
  fi
  if [[ "$(step_state "$issue" run)" == running || "$(step_state "$issue" update)" == running ||
    "$(step_state "$issue" fix)" == running || -n "$(lock_holder "$issue")" ]]; then
    reason[$issue]="its pull request is merged; its worktree is removed when its session has ended"
    continue
  fi
  ! is_stopped || continue
  if [[ "$pulled" -eq 0 ]]; then
    pulled=1
    if git -C "$primary" pull -q --ff-only; then
      echo "Updated the primary checkout: $(git -C "$primary" log -1 --format='%h %s')"
    else
      echo "Warning: git pull --ff-only failed in $primary; cleanup-worktree.sh tries to update it for the base of the feature." >&2
    fi
  fi
  ! is_stopped || continue
  mkdir -p "$state/$issue"
  cleanup_status=0
  (cd "$primary" && ./scripts/cleanup-worktree.sh "$issue") >"$state/$issue/cleanup.log" 2>&1 </dev/null || cleanup_status=$?
  sed 's/^/  /' "$state/$issue/cleanup.log"
  if [[ "$cleanup_status" -ne 0 ]]; then
    kept="$(grep -m 1 -E '^(Kept|Error)' "$state/$issue/cleanup.log" || true)"
    decision[$issue]="the worktree of the merged #$issue was not removed: ${kept:-cleanup-worktree.sh failed (status $cleanup_status)}; see .agents/queue/$issue/cleanup.log, then run ./scripts/cleanup-worktree.sh $issue"
  fi
done

# The bases of the open pull requests, as the primary checkout knows them
# after one fetch: an update that stopped is tried again only when the pull
# request or its base changed.
fetched=0

# ------------------------------------------------------------ conflicts

for issue in "${order[@]}"; do
  [[ -z "${phase[$issue]:-}" ]] || continue
  pr="$(open_pr "$issue")"
  [[ -n "$pr" ]] || continue
  number="$(jq -r .number <<<"$pr")"
  phase[$issue]="published"
  reason[$issue]="pull request #$number is open"
  [[ "$(jq -r '.mergeable // ""' <<<"$pr")" == CONFLICTING ]] || continue
  worktree="$(worktree_of "$issue")"
  update="$(step_state "$issue" update)"
  if [[ "$update" == running ]]; then
    reason[$issue]="pull request #$number conflicts with its base; update-feature.sh is bringing it up to date"
    continue
  fi
  if [[ "$(step_state "$issue" fix)" == running ]]; then
    reason[$issue]="pull request #$number conflicts with its base; the fix of the owner's correction runs first"
    continue
  fi
  if [[ -z "$worktree" ]]; then
    reason[$issue]="pull request #$number conflicts with its base, and the feature has no worktree here"
    continue
  fi
  if [[ "$fetched" -eq 0 ]]; then
    fetched=1
    git -C "$primary" fetch -q origin 2>/dev/null || true
  fi
  base="$(branch_base "$worktree" 2>/dev/null)" || base=""
  key="$(jq -r '.headRefOid // ""' <<<"$pr") $(git -C "$primary" rev-parse -q --verify "origin/${base:-main}" 2>/dev/null || true)"
  if [[ "$update" == ended* && "$(cat "$state/$issue/update.key" 2>/dev/null)" == "$key" ]]; then
    if [[ "$update" != "ended 0" ]]; then
      why="$(grep -E '^Error: ' "$state/$issue/update.log" 2>/dev/null | tail -n 1 | sed 's/^Error: //' || true)"
      reason[$issue]="pull request #$number conflicts with its base, and update-feature.sh stopped"
      decision[$issue]="update-feature.sh could not bring #$number up to date (${update#ended }): ${why:-see the log}; resolve it in $worktree (log .agents/queue/$issue/update.log), then run ./scripts/update-feature.sh $issue there"
    fi
    continue
  fi
  holder="$(lock_holder "$issue")"
  # The free space now, before the stop marker is read for the last time.
  check_disk || true
  if is_stopped; then
    reason[$issue]="pull request #$number conflicts with its base; the queue is stopped"
  elif [[ -n "$holder" ]]; then
    reason[$issue]="pull request #$number conflicts with its base; its worktree is busy: $holder"
  elif [[ -n "$disk_reason" ]]; then
    reason[$issue]="pull request #$number conflicts with its base; $disk_reason"
    decision[$issue]="free disk space: $disk_reason"
  elif [[ "$running" -ge "$max_parallel" ]]; then
    reason[$issue]="pull request #$number conflicts with its base; $running of $max_parallel steps are running"
  else
    mkdir -p "$state/$issue"
    printf '%s\n' "$key" >"$state/$issue/update.key"
    start_step "$issue" update "$worktree" ./scripts/update-feature.sh "$issue"
    running=$((running + 1))
    reason[$issue]="pull request #$number conflicts with its base; update-feature.sh is bringing it up to date"
  fi
done

# ------------------------------------------------------------ the owner's comments

# The owner reacts on GitHub, and the queue acts on it by fixed rules
# (docs/development.md, "Reacting to the owner"): the comments of the Issue
# and of its open pull request, oldest first, each at most once. What was
# done with a comment is kept in .agents/queue/<issue>/comment-<id>. Only a
# comment of the owner, a member, or a collaborator acts, never a report of
# the workflow (as lib/issue-comments.sh):
#
# - 'codeyard: rounds +<n>' at the start: the limit of review rounds of the
#   feature rises by n, recorded as an owner decision (record-decision.sh);
#   a step that stopped on the used rounds starts again with it. A total
#   above the ceiling of run-feature.sh is refused unrecorded, and stays an
#   owner decision.
# - 'codeyard: fix' at the start, while a pull request of the feature is
#   open: the correction is recorded as an owner decision first, then the
#   implementer is resumed with it (start-feature.sh --resume) and
#   run-feature.sh --owner-finding reviews, fixes, finishes and republishes.
# - any other comment, written after a step stopped with status 3 (a
#   question for the owner): the answer; the step starts again.
#
# A command written before the queue first watched the feature
# (.agents/queue/<issue>/watch.since) is an old one and does nothing. An
# action that cannot start now (a limit, a running step) leaves the comment
# for the next pass, and the later comments of the Issue with it.

REACT_TRUSTED_JQ='
  def own: (.body // "") | test("\\A\\s*<!-- (workflow-report|post-merge-evidence|run-records-summary)\\b");
  def trusted: .association as $a | ["OWNER", "MEMBER", "COLLABORATOR"] | index($a) != null;'

# comments_of <number>: the comments of the Issue or pull request <number>,
# as one JSON array.
comments_of() {
  local raw

  raw="$(cd "$primary" && gh api "repos/{owner}/{repo}/issues/$1/comments" --paginate \
    --jq '.[] | {id, url: .html_url, login: .user.login, association: .author_association, created_at, body} | tojson' \
    </dev/null 2>/dev/null)" || return 1
  printf '%s\n' "$raw" | jq -Rsc '[split("\n")[] | select(length > 0) | fromjson]' 2>/dev/null
}

# add_decision <issue> <text>: one more owner decision of the queue for the
# Issue, after those of the pass before it.
add_decision() {
  decision[$1]="${decision[$1]:+${decision[$1]}; and }$2"
}

# start_blocked <issue>: succeeds, with the reason in blocked_reason, when
# no step of the Issue may start now: the stopped queue, a busy worktree, the
# disk limit (also an owner decision), or --max-parallel.
start_blocked() {
  local holder

  holder="$(lock_holder "$1")"
  check_disk || true
  blocked_reason=""
  if is_stopped; then
    blocked_reason="the queue is stopped (./scripts/queue.sh resume)"
  elif [[ -n "$holder" ]]; then
    blocked_reason="its worktree is busy: $holder"
  elif [[ -n "$disk_reason" ]]; then
    blocked_reason="$disk_reason"
    add_decision "$1" "free disk space: $disk_reason"
  elif [[ "$running" -ge "$max_parallel" ]]; then
    blocked_reason="$running of $max_parallel steps are running (--max-parallel)"
  else
    return 1
  fi
  return 0
}

# The review rounds that run-feature.sh allows without --rounds, and the most
# that --rounds may allow, with the same lowering by RUN_FEATURE_ROUNDS_CEILING
# (scripts/run-feature.sh, MAX_ROUNDS and ROUNDS_CEILING): the rounds the
# owner adds are accepted only while the run can honor them.
QUEUE_ROUNDS_BASE=5
QUEUE_ROUNDS_CEILING=20
if [[ "${RUN_FEATURE_ROUNDS_CEILING:-}" =~ ^[1-9][0-9]*$ && "$RUN_FEATURE_ROUNDS_CEILING" -lt "$QUEUE_ROUNDS_CEILING" ]]; then
  QUEUE_ROUNDS_CEILING="$RUN_FEATURE_ROUNDS_CEILING"
fi

# standing_rounds <issue>: reads the rounds that the owner's standing
# decisions of 'codeyard: rounds +<n>' add (lib/issue-comments.sh,
# issue_decisions_rounds) into ISSUE_DECISIONS_ROUNDS and
# ISSUE_DECISIONS_ROUNDS_ENTRIES: the Issue's block, not the local
# .agents/queue/<issue>/rounds, decides, so a replaced decision adds nothing.
# Without that file the queue added no rounds and the body is not read.
# Returns 1 when the body cannot be read.
standing_rounds() {
  ISSUE_DECISIONS_ROUNDS=0
  ISSUE_DECISIONS_ROUNDS_ENTRIES=""
  [[ -s "$state/$1/rounds" ]] || return 0
  issue_decisions_read "$1" && issue_decisions_rounds "$ISSUE_DECISIONS_BODY"
}

# rounds_added <issue> [<source>]: the sum of the rounds that the owner's
# standing decisions add, without the one with the source link <source>;
# when the body cannot be read, the sum of .agents/queue/<issue>/rounds,
# which is never less, so that no more is accepted than can be honored.
rounds_added() {
  if standing_rounds "$1"; then
    awk -v url="${2:-}" '$2 != url { s += $1 } END { print s + 0 }' <<<"$ISSUE_DECISIONS_ROUNDS_ENTRIES"
  else
    awk -v url="${2:-}" '$2 != url { s += $1 } END { print s + 0 }' "$state/$1/rounds" 2>/dev/null || echo 0
  fi
}

# rounds_hint <issue> <where>: what the owner can comment when the rounds are
# used: 'codeyard: rounds +<n>' with the most that can still be added.
rounds_hint() {
  local room=$((QUEUE_ROUNDS_CEILING - QUEUE_ROUNDS_BASE - $(rounds_added "$1")))

  if [[ "$room" -gt 0 ]]; then
    echo "comment 'codeyard: rounds +<n>' $2 to allow n more (at most $room)"
  else
    echo "the ceiling of $QUEUE_ROUNDS_CEILING review rounds of run-feature.sh is reached, so no 'codeyard: rounds +<n>' can raise it"
  fi
}

# rounds_options <issue>: the options of run-feature.sh for the review rounds
# that the owner's standing decisions of 'codeyard: rounds +<n>' add
# (standing_rounds): --rounds +<sum> --decision <the newest of them>, which
# run-feature.sh checks against the same decisions. Nothing when none stands,
# or when the body cannot be read: the run then has no more rounds than it
# allows anyway.
rounds_options() {
  local url

  standing_rounds "$1" || return 0
  [[ "$ISSUE_DECISIONS_ROUNDS" -gt 0 ]] || return 0
  url="$(tail -n 1 <<<"$ISSUE_DECISIONS_ROUNDS_ENTRIES" | cut -d ' ' -f 2)"
  [[ -n "$url" ]] || return 0
  printf '%s\n' --rounds "+$ISSUE_DECISIONS_ROUNDS" --decision "$url"
}

# start_kind <issue> <kind> [<comment>]: starts the step 'run' (run-feature.sh)
# or 'fix' (the implementer resumed, then run-feature.sh --owner-finding) of
# the Issue, with its agent configuration and the rounds the owner added.
# The ID of the comment the step is started for is kept in
# .agents/queue/<issue>/<kind>.comment before it starts (started_for).
start_kind() {
  local issue="$1" kind="$2" comment="${3:-}"
  local options=() command=()

  if [[ -n "$comment" ]]; then
    printf '%s\n' "$comment" >"$state/$issue/$kind.comment.tmp" && mv "$state/$issue/$kind.comment.tmp" "$state/$issue/$kind.comment"
  else
    rm -f "$state/$issue/$kind.comment"
  fi

  mapfile -t options < <(rounds_options "$issue")
  [[ -z "${agents[$issue]:-}" ]] || command=(env "AGENT_CONFIG_FILE=${agents[$issue]}")
  if [[ "$kind" == run ]]; then
    command+=(./scripts/run-feature.sh "$issue" ${options[@]+"${options[@]}"})
  else
    command+=(bash -c 'set -e; ./scripts/start-feature.sh "$1" --resume --unattended; exec ./scripts/run-feature.sh "$@" --owner-finding' \
      queue-fix "$issue" ${options[@]+"${options[@]}"})
  fi
  start_step "$issue" "$kind" "$primary" "${command[@]}"
  running=$((running + 1))
}

# started_for <issue> <comment>: the kind of the step that a pass started
# for the comment, running or ended, when that pass stopped before it marked
# the comment done; nothing when there is none. The step started when its
# process record (start_step) is not older than <kind>.comment: a pass that
# stopped between the two writes started nothing.
started_for() {
  local dir="$state/$1" kind

  for kind in run fix; do
    if [[ "$(cat "$dir/$kind.comment" 2>/dev/null || true)" == "$2" && -f "$dir/$kind.process" &&
      ! "$dir/$kind.comment" -nt "$dir/$kind.process" ]]; then
      echo "$kind"
      return 0
    fi
  done
}

# rounds_used <issue> <kind>: the step ended because its review rounds were
# used (the stop of run-feature.sh).
rounds_used() {
  grep -q "review rounds are used" "$state/$1/$2.log" 2>/dev/null
}

# mark <issue> <id> <outcome>: what was done with the comment, which is then
# not acted on again.
mark() {
  printf '%s\n' "$3" >"$state/$1/comment-$2.tmp" && mv "$state/$1/comment-$2.tmp" "$state/$1/comment-$2"
  echo "#$1: comment $2: $3"
}

# record <issue> <text> <source>: records an owner decision on the Issue with
# record-decision.sh and prints its number; the output is in
# .agents/queue/<issue>/decision.log.
record() {
  local status=0

  (cd "$primary" && ./scripts/record-decision.sh "$1" "$2" --source "$3") >"$state/$1/decision.log" 2>&1 </dev/null || status=$?
  [[ "$status" -eq 0 ]] || return 1
  sed -n 's/^Recorded owner decision \([0-9][0-9]*\) on Issue.*/\1/p' "$state/$1/decision.log" | sed -n 1p
}

# recorded_decision <issue> <source>: the number of the owner decision in
# the block of the Issue whose source link is <source>, as record-decision.sh
# --source writes it, so that a comment recorded by a pass that stopped
# before it marked the comment is not recorded again; nothing when there is
# none. Returns 1, with the reason in .agents/queue/<issue>/decision.log, when
# the body of the Issue cannot be read.
recorded_decision() {
  issue_decisions_read "$1" || {
    printf 'Error: %s\n' "$ISSUE_DECISIONS_ERROR" >"$state/$1/decision.log"
    return 1
  }
  printf '%s' "$ISSUE_DECISIONS_BODY" | jq -Rsr --arg url "$2" "$ISSUE_DECISIONS_JQ_DEFS"'
    first(decision_entries[] | select(contains("[source](\($url))")) | capture("^(?<n>[0-9]+)\\. ").n) // empty'
}

# note_correction <issue> <number> <url> <text>: the correction in the
# handoff note of the feature, which the resumed implementer reads.
note_correction() {
  local worktree

  worktree="$(worktree_of "$1")"
  [[ -n "$worktree" && -d "$worktree" ]] || return 0
  mkdir -p "$worktree/.agents/handoffs"
  {
    echo
    echo "## Correction of the owner ($(date -u +%Y-%m-%dT%H:%M:%SZ), recorded by queue.sh)"
    echo
    echo "The owner asked for a correction of the finished feature on its pull request:"
    echo "owner decision $2 ($3). Apply it, keep the completion record and the summary"
    echo "true for the result, and end the session; the review of the complete feature,"
    echo "the fixes, the commit and the publication follow."
    echo
    printf '%s\n' "$4" | sed 's/^/> /'
  } >>"$worktree/.agents/handoffs/$1.md"
}

for issue in "${order[@]}"; do
  [[ "${phase[$issue]:-}" != merged ]] || continue
  mkdir -p "$state/$issue"
  [[ -s "$state/$issue/watch.since" ]] || date -u +%Y-%m-%dT%H:%M:%SZ >"$state/$issue/watch.since"
  since="$(cat "$state/$issue/watch.since")"
  pr="$(open_pr "$issue")"
  number=""
  [[ -z "$pr" ]] || number="$(jq -r '.number // empty' <<<"$pr")"
  comments="$(comments_of "$issue")" || {
    echo "Warning: the comments of Issue #$issue could not be read; the queue reacts to them in a later pass." >&2
    continue
  }
  if [[ -n "$number" ]]; then
    pr_comments="$(comments_of "$number")" || {
      echo "Warning: the comments of pull request #$number could not be read; the queue reacts to them in a later pass." >&2
      continue
    }
    comments="$(jq -c --argjson more "$pr_comments" '. + $more' <<<"$comments")"
  fi

  while IFS= read -r comment; do
    [[ -n "$comment" ]] || continue
    id="$(jq -r '.id' <<<"$comment")"
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    outcome="$(cat "$state/$issue/comment-$id" 2>/dev/null || true)"
    # A refused command stays the owner's decision in every pass.
    if [[ "$outcome" == refused:* ]]; then
      add_decision "$issue" "${outcome#refused: }"
      continue
    fi
    [[ -z "$outcome" || "$outcome" == recorded* ]] || continue
    # A step started for the comment by a pass that stopped before it marked
    # the comment done: the action happened, and happens once.
    started="$(started_for "$issue" "$id")"
    if [[ -n "$started" ]]; then
      mark "$issue" "$id" "done: the $started step was started for this comment ($(step_state "$issue" "$started")); not started again"
      continue
    fi
    url="$(jq -r '.url // ""' <<<"$comment")"
    created="$(jq -r '.created_at // ""' <<<"$comment")"
    if jq -e "$REACT_TRUSTED_JQ"' own' <<<"$comment" >/dev/null; then
      mark "$issue" "$id" "ignored: a report of the workflow"
      continue
    fi
    if ! jq -e "$REACT_TRUSTED_JQ"' trusted' <<<"$comment" >/dev/null; then
      mark "$issue" "$id" "ignored: @$(jq -r '.login' <<<"$comment") ($(jq -r '.association' <<<"$comment")) is not the owner, a member, or a collaborator"
      continue
    fi
    first="$(jq -r '(.body // "") | sub("^\\s+"; "") | split("\n")[0] | rtrimstr("\r")' <<<"$comment")"
    # The steps of the feature, now.
    busy=""
    for kind in run update fix; do
      [[ "$(step_state "$issue" "$kind")" != running ]] || busy="$kind"
    done

    if [[ "$first" =~ ^codeyard:[[:space:]]*rounds[[:space:]]+\+([1-9][0-9]*)[[:space:]]*$ ]]; then
      more="${BASH_REMATCH[1]}"
      if [[ "$created" < "$since" ]]; then
        mark "$issue" "$id" "ignored: 'codeyard: rounds +$more' was written before the queue watched #$issue"
        continue
      fi
      recorded="${outcome#recorded }"
      if [[ "$outcome" != recorded* ]]; then
        # A pass that stopped before it marked the comment may have recorded
        # the decision, or added the rounds, already: each happens once.
        appended="$(awk -v url="$url" '$2 == url { print; exit }' "$state/$issue/rounds" 2>/dev/null || true)"
        if [[ -z "$appended" ]]; then
          # Accepted only when run-feature.sh can honor the new total; else
          # it is not recorded, and stays an owner decision in status.sh.
          room=$((QUEUE_ROUNDS_CEILING - QUEUE_ROUNDS_BASE - $(rounds_added "$issue" "$url")))
          if [[ "${#more}" -gt 3 || "$more" -gt "$room" ]]; then
            [[ "$room" -gt 0 ]] || room=0
            mark "$issue" "$id" "refused: 'codeyard: rounds +$more' ($url) is more than the $room review rounds that can still be added: run-feature.sh allows at most $QUEUE_ROUNDS_CEILING rounds; it was not recorded, comment 'codeyard: rounds +<n>' with n at most $room, or continue at a terminal"
            add_decision "$issue" "$(sed 's/^refused: //' "$state/$issue/comment-$id")"
            continue
          fi
        fi
        if ! recorded="$(recorded_decision "$issue" "$url")"; then
          add_decision "$issue" "the owner decisions of Issue #$issue could not be read, so 'codeyard: rounds +$more' ($url) is not recorded yet: $(sed 's/^Error: //' "$state/$issue/decision.log")"
          break
        fi
        if [[ -z "$recorded" ]] && ! recorded="$(record "$issue" "$(issue_decisions_rounds_text "$more")" "$url")"; then
          add_decision "$issue" "record-decision.sh could not record 'codeyard: rounds +$more' ($url): $(grep -m 1 '^Error: ' "$state/$issue/decision.log" | sed 's/^Error: //'); see .agents/queue/$issue/decision.log"
          break
        fi
        [[ -n "$appended" ]] || printf '%s %s\n' "$more" "$url" >>"$state/$issue/rounds"
        mark "$issue" "$id" "recorded $recorded"
      fi
      # A step that stopped on the used rounds goes on with the higher limit.
      again=""
      if [[ -z "$busy" ]]; then
        for kind in fix run; do
          if [[ "$(step_state "$issue" "$kind")" == ended* && "$(step_state "$issue" "$kind")" != "ended 0" ]] && rounds_used "$issue" "$kind"; then
            again="$kind"
            break
          fi
        done
      fi
      if [[ -n "$again" ]]; then
        if start_blocked "$issue"; then
          reason[$issue]="'codeyard: rounds +$more' is recorded; the stopped $again step starts again when it can: $blocked_reason"
          break
        fi
        start_kind "$issue" "$again" "$id"
        mark "$issue" "$id" "done: $more more review rounds (owner decision $recorded); the $again step started again"
      else
        mark "$issue" "$id" "done: $more more review rounds (owner decision $recorded) for the next run of #$issue"
      fi

    elif [[ "$first" =~ ^codeyard:[[:space:]]*fix([[:space:]]|$) ]]; then
      if [[ "$created" < "$since" ]]; then
        mark "$issue" "$id" "ignored: 'codeyard: fix' was written before the queue watched #$issue"
        continue
      fi
      if [[ -z "$number" ]]; then
        mark "$issue" "$id" "ignored: 'codeyard: fix' needs an open pull request of #$issue"
        continue
      fi
      if [[ -n "$busy" ]]; then
        reason[$issue]="pull request #$number is open; the owner's correction waits for the running $busy step"
        break
      fi
      text="$(jq -r '(.body // "") | sub("^\\s+"; "") | sub("^codeyard:\\s*fix[ \t]*"; "") | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "")' <<<"$comment")"
      [[ -n "$text" ]] || text="see the comment"
      if [[ "$outcome" == recorded* ]]; then
        recorded="${outcome#recorded }"
      elif ! recorded="$(recorded_decision "$issue" "$url")"; then
        add_decision "$issue" "the owner decisions of Issue #$issue could not be read, so the correction ($url) is not recorded yet and no fix started: $(sed 's/^Error: //' "$state/$issue/decision.log")"
        break
      elif [[ -n "$recorded" ]]; then
        # Recorded by a pass that stopped before it marked the comment.
        mark "$issue" "$id" "recorded $recorded"
      elif ! recorded="$(record "$issue" "Correction on pull request #$number: $text" "$url")"; then
        add_decision "$issue" "record-decision.sh could not record the correction ($url), so no fix started: $(grep -m 1 '^Error: ' "$state/$issue/decision.log" | sed 's/^Error: //'); see .agents/queue/$issue/decision.log"
        break
      else
        mark "$issue" "$id" "recorded $recorded"
      fi
      if start_blocked "$issue"; then
        reason[$issue]="pull request #$number is open; the owner's correction (owner decision $recorded) is recorded, and its fix starts when it can: $blocked_reason"
        break
      fi
      note_correction "$issue" "$recorded" "$url" "$text"
      start_kind "$issue" fix "$id"
      mark "$issue" "$id" "done: the correction is owner decision $recorded; the fix started"

    else
      # An answer: to the newest step that stopped with status 3, when the
      # comment is newer than that stop.
      answered=""
      if [[ -z "$busy" ]]; then
        for kind in run fix; do
          [[ "$(step_state "$issue" "$kind")" == "ended 3" ]] || continue
          stopped_at="$(sed -n 2p "$state/$issue/$kind.exit")"
          [[ -n "$stopped_at" ]] || continue
          if [[ ! "$created" < "$stopped_at" ]] &&
            { [[ -z "$answered" ]] || [[ "$state/$issue/$kind.exit" -nt "$state/$issue/$answered.exit" ]]; }; then
            answered="$kind"
          fi
        done
      fi
      if [[ -z "$answered" ]]; then
        # A comment on a feature whose pull request is open, written after
        # the watch began, may be a correction in free text: the supervisor
        # proposes criteria from it on the Issue, never a decision.
        note=""
        if [[ "$supervisor" -eq 1 && -n "$number" && ! "$created" < "$since" ]]; then
          note="; $(supervise criteria "$issue" "$id")"
        fi
        mark "$issue" "$id" "seen: no stop of #$issue waits for an answer$note"
        continue
      fi
      if start_blocked "$issue"; then
        reason[$issue]="the owner answered; the stopped $answered step starts again when it can: $blocked_reason"
        break
      fi
      start_kind "$issue" "$answered" "$id"
      mark "$issue" "$id" "done: the answer to the stop with status 3; the $answered step started again"
    fi
  done < <(jq -c 'sort_by(.created_at, .id) | .[]' <<<"$comments")

  # What the steps of the reactions say about the feature now.
  fix="$(step_state "$issue" fix)"
  case "$fix" in
    running)
      phase[$issue]="fixing"
      reason[$issue]="the fix of the owner's correction runs (log .agents/queue/$issue/fix.log)"
      ;;
    "ended 3")
      [[ -n "${reason[$issue]:-}" ]] || reason[$issue]="the fix of the owner's correction stopped with status 3"
      add_decision "$issue" "the fix of the owner's correction needs your answer (log .agents/queue/$issue/fix.log): answer in a comment on the Issue, and the queue resumes it"
      ;;
    "ended 0") ;;
    ended*)
      if rounds_used "$issue" fix; then
        add_decision "$issue" "the fix of the owner's correction stopped: its review rounds are used (log .agents/queue/$issue/fix.log); $(rounds_hint "$issue" "on the Issue or its pull request")"
      else
        add_decision "$issue" "the fix of the owner's correction stopped with status ${fix#ended }: $(grep -E '^(run-feature.sh stopped|Error): ' "$state/$issue/fix.log" 2>/dev/null | tail -n 1 || true) (log .agents/queue/$issue/fix.log)"
      fi
      ;;
  esac
done

# ------------------------------------------------------------ flaky CI

# A CI check of an open pull request of the queue that failed with a
# cancellation or an infrastructure error (not a test failure) is re-run
# once for the head commit; .agents/queue/<issue>/ci-reruns keeps '<head>
# TAB <check> TAB <link> TAB <time of the re-run, UTC>'. When it fails so
# again, the owner decides. A later result is the second failure when its
# link differs, or when it started at or after the re-run (startedAt): right
# after a re-run gh pr checks can still show the old result, which started
# before it, and a result without startedAt raises nothing. A line in the
# older format without the time knows only the link.
FLAKY_STATES="CANCELLED STARTUP_FAILURE"
# started_since <startedAt> <re-run time>: true when both are times and the
# check started at or after the re-run (fractions of a second are dropped).
started_since() {
  [[ -n "$1" && -n "$2" ]] || return 1
  jq -en --arg started "$1" --arg rerun "$2" \
    'def t: sub("\\.[0-9]+"; "") | fromdateiso8601;
     ($started | t) >= ($rerun | t)' >/dev/null 2>&1
}
for issue in "${order[@]}"; do
  [[ "${phase[$issue]:-}" == published ]] || continue
  pr="$(open_pr "$issue")"
  [[ -n "$pr" ]] || continue
  number="$(jq -r .number <<<"$pr")"
  head="$(jq -r '.headRefOid // ""' <<<"$pr")"
  # The supervisor describes what changed on the screenshots of the site,
  # when both sides have them (supervise.sh screenshots).
  worktree="$(worktree_of "$issue")"
  if [[ "$supervisor" -eq 1 && -n "$worktree" ]] && compgen -G "$worktree/website/reports/*.png" >/dev/null &&
    compgen -G "$primary/website/reports/*.png" >/dev/null; then
    supervise screenshots "$issue"
  fi
  checks="$(cd "$primary" && gh pr checks "$number" --json name,state,link,startedAt </dev/null 2>/dev/null)" || true
  jq -e 'type == "array"' <<<"$checks" >/dev/null 2>&1 || continue
  while IFS=$'\t' read -r name check_state link started; do
    [[ -n "$name" ]] || continue
    [[ " $FLAKY_STATES " == *" $check_state "* ]] || continue
    reruns="$state/$issue/ci-reruns"
    earlier_line="$(awk -F '\t' -v head="$head" -v name="$name" '$1 == head && $2 == name { print $3 "\t" $4 }' "$reruns" 2>/dev/null | tail -n 1)" || earlier_line=""
    IFS=$'\t' read -r earlier rerun_time <<<"$earlier_line" || true
    if [[ -z "$earlier" ]]; then
      ! is_stopped || continue
      # The number after /job/ in the link is not always the job's
      # databaseId that 'gh run rerun --job' takes (gh run rerun --help):
      # the ID comes from the jobs of the run, by the check's name, or by
      # that number when it is a databaseId. Without a match the failed
      # jobs of the run are re-run.
      link_job="$(sed -n 's#.*/jobs\{0,1\}/\([0-9][0-9]*\).*#\1#p' <<<"$link")"
      run_id="$(sed -n 's#.*/runs/\([0-9][0-9]*\).*#\1#p' <<<"$link")"
      job=""
      if [[ -n "$run_id" ]]; then
        jobs="$(cd "$primary" && gh run view "$run_id" --json jobs </dev/null 2>/dev/null)" || jobs=""
        job="$(jq -r --arg name "$name" --arg number "$link_job" \
          'first((.jobs // [])[] | select(.name == $name) | .databaseId),
           first((.jobs // [])[] | select($number != "" and (.databaseId | tostring) == $number) | .databaseId)
           | select(. != null) | tostring' <<<"$jobs" 2>/dev/null | head -n 1)" || job=""
      fi
      # Taken before the call: a re-run job cannot start before it.
      rerun_time="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      rerun_status=0
      if [[ -n "$job" ]]; then
        (cd "$primary" && gh run rerun --job "$job" </dev/null) >/dev/null 2>&1 || rerun_status=$?
      elif [[ -n "$run_id" ]]; then
        (cd "$primary" && gh run rerun "$run_id" --failed </dev/null) >/dev/null 2>&1 || rerun_status=$?
      else
        rerun_status=1
      fi
      if [[ "$rerun_status" -ne 0 ]]; then
        add_decision "$issue" "the CI check '$name' of pull request #$number ended with $check_state, and gh could not re-run it ($link); re-run it by hand"
        continue
      fi
      mkdir -p "$state/$issue"
      printf '%s\t%s\t%s\t%s\n' "$head" "$name" "$link" "$rerun_time" >>"$reruns"
      echo "#$issue: re-ran the CI check '$name' of pull request #$number once, which ended with $check_state ($link)."
    elif [[ "$earlier" != "$link" ]] || started_since "$started" "$rerun_time"; then
      add_decision "$issue" "the CI check '$name' of pull request #$number ended with $check_state again after one re-run ($link): not re-run again; look at the CI and re-run or fix it"
    fi
  done < <(jq -r '.[] | [.name // "", (.state // "" | ascii_upcase), .link // "", .startedAt // ""] | @tsv' <<<"$checks")
done

# ------------------------------------------------------------ new runs

for issue in "${order[@]}"; do
  [[ -z "${phase[$issue]:-}" ]] || continue
  run="$(step_state "$issue" run)"
  case "$run" in
    running)
      phase[$issue]="running"
      reason[$issue]="run-feature.sh runs (log .agents/queue/$issue/run.log)"
      continue
      ;;
    "ended 0")
      phase[$issue]="finished"
      reason[$issue]="run-feature.sh ended with status 0 and no pull request is open"
      continue
      ;;
    ended*)
      phase[$issue]="stopped"
      if [[ "$run" == "ended 3" ]]; then
        reason[$issue]="run-feature.sh ended with status 3: it needs your answer; a comment of yours on the Issue starts it again"
      elif rounds_used "$issue" run; then
        reason[$issue]="run-feature.sh ended with status ${run#ended }: its review rounds are used"
        add_decision "$issue" "the review rounds of #$issue are used (log .agents/queue/$issue/run.log): $(rounds_hint "$issue" "on the Issue"), or continue at a terminal as the log says"
      else
        reason[$issue]="run-feature.sh ended with status ${run#ended }; the queue does not start it again (status.sh names the decision; ./scripts/queue.sh reset $issue lets the queue start it again)"
      fi
      continue
      ;;
  esac
  phase[$issue]="waiting"
  waits=""
  for dependency in ${depends[$issue]}; do
    is_merged "$dependency" || waits+="${waits:+, }#$dependency"
  done
  if [[ -n "$waits" ]]; then
    reason[$issue]="waits for the merge of $waits"
    continue
  fi
  holder="$(lock_holder "$issue")"
  # The free space now, before the stop marker is read for the last time.
  check_disk || true
  if is_stopped; then
    reason[$issue]="ready; the queue is stopped (./scripts/queue.sh resume)"
  elif [[ -n "$holder" ]]; then
    reason[$issue]="ready; its worktree is busy: $holder"
  elif [[ -n "$disk_reason" ]]; then
    reason[$issue]="ready; $disk_reason"
    decision[$issue]="free disk space: $disk_reason"
  elif [[ "$running" -ge "$max_parallel" ]]; then
    reason[$issue]="ready; $running of $max_parallel steps are running (--max-parallel)"
  else
    # The supervisor reads the acceptance criteria first; a note on
    # conflicting ones is for the owner, and the run starts either way.
    if [[ "$supervisor" -eq 1 ]]; then
      note="$(supervise conflicts "$issue")"
      echo "#$issue: $note"
      if [[ "$note" == *": posted "* && "$note" != *"(judged before"* ]]; then
        add_decision "$issue" "read the supervisor's note on acceptance criteria that may conflict: ${note#*: posted }"
      fi
    fi
    # The task took its time: what may start is read again right before the
    # start, as for every other start (start_blocked).
    if [[ "$supervisor" -eq 1 ]] && start_blocked "$issue"; then
      reason[$issue]="ready; $blocked_reason"
    else
      # With the review rounds that the owner added (start_kind).
      start_kind "$issue" run
      phase[$issue]="running"
      reason[$issue]="run-feature.sh runs (log .agents/queue/$issue/run.log)"
    fi
  fi
done

# ------------------------------------------------------------ the overview

overview="$(for issue in "${order[@]}"; do
  jq -cn --argjson issue "$issue" --arg phase "${phase[$issue]:-}" --arg reason "${reason[$issue]:-}" \
    --arg decision "${decision[$issue]:-}" --argjson stopped "$stopped" \
    '{issue: $issue, phase: $phase, reason: $reason, decision: $decision, stopped: ($stopped == 1)}'
done | jq -sc .)"
printf '%s\n' "$overview" >"$state/overview.json.tmp" && mv "$state/overview.json.tmp" "$state/overview.json" ||
  fail "the overview could not be kept in $state/overview.json."

# The overview in plain words, which status.sh shows while it is current.
[[ "$supervisor" -eq 0 ]] || supervise status

[[ "$stopped" -eq 0 ]] || echo "The queue is stopped: nothing new starts until ./scripts/queue.sh resume."
jq -r '.[] | "#\(.issue)  \(.phase): \(.reason)" + (if .decision != "" then "\n  owner decision: \(.decision)" else "" end)' <<<"$overview"
