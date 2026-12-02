#!/usr/bin/env bash
case $0 in */*) bootstrap_dir=${0%/*} ;; *) if [ -f "$0" ]; then bootstrap_dir=.; else bootstrap_dir=$(command -v "$0" 2>/dev/null) && bootstrap_dir=${bootstrap_dir%/*} || bootstrap_dir=.; fi ;; esac; if [ -f "$bootstrap_dir/lib/bootstrap.sh" ]; then . "$bootstrap_dir/lib/bootstrap.sh"; elif [ "${BASH_VERSINFO:-0}" -lt 4 ]; then echo "ENVIRONMENT  Bash 4 or newer (this is ${BASH_VERSION:-not Bash}) — install Bash 4 or newer and put it first on PATH"; echo "Error: ${0##*/} needs Bash 4 or newer and did not find lib/bootstrap.sh; it stopped before it did anything." >&2; exit 78; fi

set -euo pipefail

# Read-only check of the local prerequisites for the template workflow.
# Uses only Bash builtins besides the tools it checks, except for the search
# for the approval requests and plans that a project inherited from the
# template (lib/inherited.sh), which reads Git with sed, grep, and sort, the
# role of the repository (lib/template-repository.sh), which reads
# .agents/template.conf with sed and head, and the preflight of
# ./scripts/verify.sh (lib/environment.sh), which asks the tools it checks
# for their version. It starts no agent session.
# Nothing of the project is changed.

script_dir="${BASH_SOURCE[0]%/*}"
[[ "$script_dir" != "${BASH_SOURCE[0]}" ]] || script_dir="."
root="$script_dir/.."
source "$script_dir/lib/agent.sh"
source "$script_dir/lib/github.sh"
source "$script_dir/lib/attribution.sh"
source "$script_dir/lib/inherited.sh"
source "$script_dir/lib/environment.sh"
source "$script_dir/lib/template-repository.sh"

failed=0
gh_ready=0

ok() {
  echo "OK       $1"
}

warn() {
  echo "WARNING  $1"
  echo "         $2"
}

missing() {
  echo "FAILED   $1"
  echo "         $2"
  failed=1
}

# note: a fact to know that nothing here can change.
note() {
  echo "NOTE     $1"
  echo "         $2"
}

have() {
  command -v "$1" >/dev/null 2>&1
}

# check_main_protection
# Warns when a pull request into 'main' can be merged without a passing status
# check. Rulesets are read first, then classic branch protection.
check_main_protection() {
  local count

  [[ "$gh_ready" -eq 1 ]] || return 0
  count="$(github_required_checks main)"

  if [[ "$count" =~ ^[0-9]+$ && "$count" -gt 0 ]]; then
    ok "branch 'main' requires a passing status check before a merge"
  elif [[ "$count" == "0" ]]; then
    warn "branch 'main' accepts a merge while its checks fail" \
      "Add a ruleset for 'main' that requires the CI status check; see docs/repository-setup.md."
  else
    warn "could not read the rules of branch 'main' on GitHub" \
      "Check that 'main' requires the CI status check; see docs/repository-setup.md."
  fi
}

echo "== Agentic template doctor =="

# The preflight of ./scripts/verify.sh (lib/environment.sh), read-only. Bash 4
# or newer: an older Bash stopped this script before it got here
# (lib/bootstrap.sh). Git and jq are checked below. The prerequisites of the
# workflow self-tests are a warning: verify.sh needs them only when a
# self-test is going to run, and then ends with status 78 without them.
ok "Bash ${BASH_VERSION%%(*} is 4 or newer"

# The Agent Codeyard version of the project, as ./scripts/sync-template.sh
# recorded it in .agents/template.conf (Issue 549), read with builtins only.
template_commit=""
template_version=""
if [[ -f "$root/.agents/template.conf" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      commit:*) [[ -n "$template_commit" ]] || { template_commit="${line#commit:}"; template_commit="${template_commit//[[:space:]]/}"; } ;;
      version:*) [[ -n "$template_version" ]] || { template_version="${line#version:}"; template_version="${template_version//[[:space:]]/}"; } ;;
    esac
  done <"$root/.agents/template.conf" || true
fi
if [[ -n "$template_version" ]]; then
  echo "VERSION  Agent Codeyard $template_version${template_commit:+ (template commit ${template_commit:0:7})}"
elif [[ -n "$template_commit" ]]; then
  echo "VERSION  Agent Codeyard: no version recorded, template commit ${template_commit:0:7}; the next ./scripts/sync-template.sh records it"
else
  echo "VERSION  Agent Codeyard: no version recorded in .agents/template.conf"
fi
if [[ -f "$root/scripts/verify-workflow.conf" ]]; then
  toolchain_missing="$(environment_toolchain_missing)"
  if [[ -z "$toolchain_missing" ]]; then
    ok "the workflow self-tests find their toolchain: Bash 4 or newer, GNU sed, GNU timeout and date, jq, and Git"
  else
    while IFS=$'\t' read -r toolchain_what toolchain_install; do
      [[ -n "$toolchain_what" ]] || continue
      warn "$toolchain_what is missing: ./scripts/verify.sh ends with status 78 (ENVIRONMENT) when a workflow self-test is going to run" \
        "Install it: $toolchain_install"
    done <<<"$toolchain_missing"
  fi
fi

if have git; then
  ok "git is installed"
else
  missing "git is not installed" "Install Git: https://git-scm.com/downloads"
fi

if have jq; then
  # The workflow scripts are written for jq 1.6 and later.
  jq_version="$(jq --version 2>/dev/null || true)"
  # The same minimum as the preflight of verify.sh (lib/environment.sh).
  if ! environment_jq_supports "$jq_version"; then
    missing "jq $jq_version is too old" "Install jq 1.6 or later: 'brew install jq' or 'sudo apt-get install jq'"
  else
    ok "jq is installed"
  fi
else
  missing "jq is not installed" "Install jq: 'brew install jq' or 'sudo apt-get install jq'"
fi

if have gh; then
  ok "GitHub CLI (gh) is installed"
  if gh auth status >/dev/null 2>&1; then
    ok "GitHub CLI is authenticated"
    gh_ready=1
  else
    missing "GitHub CLI is not authenticated" "Run: gh auth login"
  fi
else
  missing "GitHub CLI (gh) is not installed" "Install it: https://cli.github.com"
fi

# Providers that .agents/agents.conf assigns to a role are required, on its
# plain line and on its lines per risk level ('<role>@<level>'). The file is
# validated as a whole by agent_lookup: an unsupported provider or model on
# any line, also of a role that is not started, makes it invalid.
codex_roles=""
claude_roles=""
opencode_roles=""
# configured_family <role> [level]: the model family the role resolves to
# for a feature of the level (lib/agent.sh, agent_model_family, or the
# 'family=<name>' of the line), by the line of the level or the plain line,
# followed by a space and its provider and model; nothing when neither line
# exists.
configured_family() {
  agent_lookup "$root" "$1" "${2:-}"
  if [[ -n "${2:-}" && -n "$AGENT_LEVEL_PROVIDER" ]]; then
    printf '%s %s %s' "$AGENT_LEVEL_FAMILY" "$AGENT_LEVEL_PROVIDER" "$AGENT_LEVEL_MODEL"
  elif [[ -n "$AGENT_CONFIG_PROVIDER" ]]; then
    printf '%s %s %s' "$AGENT_CONFIG_FAMILY" "$AGENT_CONFIG_PROVIDER" "$AGENT_CONFIG_MODEL"
  fi
}
# same_family_text <reviewing> <reviewed> <family-of-reviewing> <family-of-reviewed>:
# the pair as a warning names it, when both resolve to one family.
same_family_text() {
  printf "roles '%s' and '%s' use the same model family (%s: %s and %s)" "$1" "$2" "${3%% *}" "${3#* }" "${4#* }"
}
if config_error="$( (agent_lookup "$root" implementer) 2>&1)"; then
  if [[ -f "${AGENT_CONFIG_FILE:-$root/.agents/agents.conf}" ]]; then
    ok "agent configuration is valid"
    for role in $AGENT_ROLES; do
      agent_lookup "$root" "$role"
      role_levels="$AGENT_CONFIG_LEVELS"
      case "$AGENT_CONFIG_PROVIDER" in
        codex) codex_roles+=" $role" ;;
        claude) claude_roles+=" $role" ;;
        opencode) opencode_roles+=" $role" ;;
      esac
      # opencode takes no writing role (lib/agent.sh, Issue 359): each line
      # that gives it one is an error.
      if [[ "$AGENT_CONFIG_PROVIDER" == "opencode" && " $AGENT_WRITE_ROLES " == *" $role "* ]]; then
        missing "line $AGENT_CONFIG_LINE of .agents/agents.conf gives the writing role '$role' to opencode" \
          "$AGENT_OPENCODE_WRITE_REFUSAL"
      fi
      for level in $role_levels; do
        agent_lookup "$root" "$role" "$level"
        case "$AGENT_LEVEL_PROVIDER" in
          codex) codex_roles+=" $role@$level" ;;
          claude) claude_roles+=" $role@$level" ;;
          opencode) opencode_roles+=" $role@$level" ;;
        esac
        if [[ "$AGENT_LEVEL_PROVIDER" == "opencode" && " $AGENT_WRITE_ROLES " == *" $role "* ]]; then
          missing "line $AGENT_LEVEL_LINE of .agents/agents.conf gives the writing role '$role' to opencode" \
            "$AGENT_OPENCODE_WRITE_REFUSAL"
        fi
      done
      if [[ -n "$role_levels" && " $AGENT_FEATURE_ROLES " != *" $role "* ]]; then
        warn "role '$role' has a line per risk level ($role_levels) that never applies" \
          "Only a role of a feature (${AGENT_FEATURE_ROLES// /, }) runs with a risk level; the plain line of '$role' is used."
      fi
    done
    # A reviewing role and the role whose work it reviews should resolve to
    # different model families: for the plain lines, and for every level
    # that either side has a line for. Two 'unknown' families count as the
    # same.
    for pair in $AGENT_REVIEW_PAIRS; do
      reviewing="${pair%%:*}"
      reviewed="${pair#*:}"
      reviewing_family="$(configured_family "$reviewing")"
      reviewed_family="$(configured_family "$reviewed")"
      if [[ -n "$reviewing_family" && -n "$reviewed_family" && "${reviewing_family%% *}" == "${reviewed_family%% *}" ]]; then
        warn "$(same_family_text "$reviewing" "$reviewed" "$reviewing_family" "$reviewed_family")" \
          "Use a model of another family for a reviewing role than for the role whose work it reviews; 'family=<name>' on a line of .agents/agents.conf declares the family of a model that the table of docs/development.md does not know."
      fi
      for level in $AGENT_LEVELS; do
        agent_lookup "$root" "$reviewing" "$level"
        pair_levels="$AGENT_LEVEL_PROVIDER"
        agent_lookup "$root" "$reviewed" "$level"
        pair_levels+="$AGENT_LEVEL_PROVIDER"
        [[ -n "$pair_levels" ]] || continue
        reviewing_family="$(configured_family "$reviewing" "$level")"
        reviewed_family="$(configured_family "$reviewed" "$level")"
        if [[ -n "$reviewing_family" && -n "$reviewed_family" && "${reviewing_family%% *}" == "${reviewed_family%% *}" ]]; then
          warn "$(same_family_text "$reviewing" "$reviewed" "$reviewing_family" "$reviewed_family") for a $level-risk feature" \
            "The pair resolved for the level ('<role>@$level', or the plain line) should use models of different families."
        fi
      done
    done
    # The supervisor (Issue 366) is optional: a configured one runs with the
    # read-only profile and needs its script, prompt, and schemas.
    agent_lookup "$root" supervisor
    if [[ -n "$AGENT_CONFIG_PROVIDER" ]]; then
      supervisor_missing=""
      for path in scripts/supervise.sh scripts/lib/supervisor.sh .agents/prompts/supervisor.md \
        .agents/schemas/supervisor-status.schema.json .agents/schemas/supervisor-criteria.schema.json \
        .agents/schemas/supervisor-conflicts.schema.json .agents/schemas/supervisor-screenshots.schema.json; do
        [[ -f "$root/$path" ]] || supervisor_missing+="${supervisor_missing:+, }$path"
      done
      if [[ " $AGENT_WRITE_ROLES " == *" supervisor "* ]]; then
        missing "the supervisor role is a writing role" "It must run with the read-only profile (scripts/lib/agent.sh, AGENT_WRITE_ROLES)."
      elif [[ -n "$supervisor_missing" ]]; then
        missing "the supervisor role is configured, but its files are missing: $supervisor_missing" \
          "Take over the template's files with ./scripts/sync-template.sh, or remove the line 'supervisor:' from .agents/agents.conf."
      else
        ok "the supervisor role is configured ($AGENT_CONFIG_PROVIDER $AGENT_CONFIG_MODEL), read-only: queue.sh calls it for judgement tasks; it may only comment"
      fi
    else
      ok "the supervisor role is not configured: queue.sh calls no language model"
    fi
  else
    warn "agent configuration .agents/agents.conf was not found" \
      "Every workflow script then needs --agent and --model."
  fi
else
  missing "agent configuration is invalid" "${config_error#Error: }"
fi

# The project's preference on agent attribution, and how far the clients
# can be made to follow it. What a client cannot be configured to do is said
# as such: the check of finish-feature.sh and publish-feature.sh is then the
# only enforcement.
if attribution="$( (attribution_preference "$root") 2>&1)"; then
  case "$attribution" in
    unconfigured)
      warn "agent attribution is not configured" \
        "Select it in $ATTRIBUTION_CONFIG: '$ATTRIBUTION_SETTING: allowed' or '$ATTRIBUTION_SETTING: disabled'. Until then agents attribute their work as their clients do, and nothing is checked."
      ;;
    allowed)
      ok "agent attribution is allowed ($ATTRIBUTION_CONFIG)"
      ;;
    disabled)
      ok "agent attribution is disabled ($ATTRIBUTION_CONFIG): finish-feature.sh and publish-feature.sh refuse a commit or a description that carries it"
      claude_settings="${ATTRIBUTION_CLAUDE_SETTINGS_FILE:-$root/.claude/settings.json}"
      claude_settings_relative=".claude/settings.json"
      claude_settings_hint="Claude sessions that the scripts start get the setting on their command line. For a session you start yourself, add to $claude_settings_relative: {\"attribution\": {\"commit\": \"\", \"pr\": \"\"}}"
      if [[ ! -f "$claude_settings" ]]; then
        warn "Claude Code's attribution is not turned off: $claude_settings_relative does not exist" "$claude_settings_hint"
      elif ! have jq; then
        warn "Claude Code's attribution in $claude_settings_relative could not be checked without jq" "$claude_settings_hint"
      elif jq -e '(.attribution == false) or (.attribution.commit == "" and .attribution.pr == "") or (.includeCoAuthoredBy == false and (.attribution | type) != "object")' "$claude_settings" >/dev/null 2>&1; then
        ok "Claude Code's attribution is turned off in $claude_settings_relative"
      else
        warn "Claude Code's attribution is not turned off in $claude_settings_relative" "$claude_settings_hint"
      fi
      note "codex has no attribution setting, and Cursor's can be set only for the user, not in the project" \
        "For them, AGENTS.md and the check of finish-feature.sh and publish-feature.sh are what applies."
      ;;
  esac
else
  missing "the attribution configuration is invalid" "${attribution#Error: }"
fi

for agent in codex claude; do
  roles="${agent}_roles"
  if have "$agent"; then
    ok "$agent CLI is installed"
  elif [[ -n "${!roles}" ]]; then
    missing "$agent CLI is not installed" "It is configured for:${!roles}. Install it or change .agents/agents.conf."
  else
    warn "$agent CLI is not installed" "Install it before selecting '$agent' in a workflow script."
  fi
done

# opencode (Issue 357) is checked only for a project that configures it: its
# version is shown, and one older than the minimum fails, as agent_validate
# refuses to start it.
if [[ -n "$opencode_roles" ]]; then
  if ! have opencode; then
    missing "opencode CLI is not installed" "It is configured for:$opencode_roles. Install opencode $AGENT_OPENCODE_MIN_VERSION or newer (https://opencode.ai) or change .agents/agents.conf."
  else
    opencode_version="$(agent_opencode_version)"
    if [[ -z "$opencode_version" ]]; then
      missing "the version of opencode could not be read ('opencode --version')" \
        "It is configured for:$opencode_roles. Codeyard needs opencode $AGENT_OPENCODE_MIN_VERSION or newer."
    elif ! agent_version_at_least "$opencode_version" "$AGENT_OPENCODE_MIN_VERSION"; then
      missing "opencode $opencode_version is too old" \
        "It is configured for:$opencode_roles. Codeyard needs opencode $AGENT_OPENCODE_MIN_VERSION or newer: run 'opencode upgrade'."
    else
      ok "opencode CLI $opencode_version is installed (minimum $AGENT_OPENCODE_MIN_VERSION)"
    fi
  fi
fi

if have git; then
  # finish-feature.sh commits as you, after the implementation, the review,
  # and the triage are done; without a name and an address Git refuses the
  # commit then ("unable to auto-detect email address").
  if [[ -n "$(git config user.name 2>/dev/null)" && -n "$(git config user.email 2>/dev/null)" ]]; then
    ok "git has a commit identity (user.name and user.email)"
  else
    missing "git has no commit identity: finish-feature.sh could not commit" \
      "Run: git config --global user.name \"Your Name\" && git config --global user.email \"you@example.com\""
  fi
  if git rev-parse --show-toplevel >/dev/null 2>&1; then
    ok "current directory is inside a Git repository"
    # Whether this is the template, as ./scripts/verify.sh and the job
    # 'scope' of ci.yml decide it (lib/template-repository.sh): read here,
    # so a wrong role is seen before a verification runs the self-tests
    # that test the template itself, or skips them.
    { IFS= read -r template_role || true; IFS= read -r template_reason || true; } < <(template_repository_role "$root" || true)
    case "$template_role" in
      template)
        note "this repository is the template: ./scripts/verify.sh runs the framework-only self-tests" "$template_reason"
        ;;
      project)
        note "this repository is a project made from the template: ./scripts/verify.sh skips the framework-only self-tests" \
          "$template_reason. In a clone of the template, set its origin to the template's URL: git remote set-url origin <url>"
        ;;
      *)
        warn "whether this repository is the template cannot be told, so ./scripts/verify.sh runs the framework-only self-tests here: $template_reason" \
          "In a project, put the template's URL in 'repository:' of .agents/template.conf, and give the repository an origin that is a URL; see docs/development.md, \"Framework-only self-tests\"."
        ;;
    esac
    if git remote get-url origin >/dev/null 2>&1; then
      ok "remote 'origin' is configured"
      # The approval requests and plans of the template's own Issues, which
      # "Use this template" copied into the project (lib/inherited.sh).
      inherited="$(inherited_files "$root")"
      if [[ -n "$inherited" ]]; then
        warn "$(printf '%s\n' "$inherited" | grep -c .) approval request(s) and plan(s) of the template's own Issues remain in this project (.agents/approval-requests/, .agents/plans/); their numbers collide with this project's Issues" \
          "Run ./scripts/start-planning.sh: it removes them in the planning pull request."
      elif inherited_shallow "$root"; then
        warn "this shallow clone does not hold the project's first commit, so whether approval requests or plans of the template's own Issues remain cannot be told" \
          "Run: git fetch --unshallow origin. ./scripts/start-planning.sh fetches the full history itself."
      fi
      # Never prompt and never wait indefinitely on an unresponsive remote.
      if GIT_TERMINAL_PROMPT=0 \
        GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh} -o BatchMode=yes -o ConnectTimeout=10" \
        GIT_HTTP_LOW_SPEED_LIMIT=1 GIT_HTTP_LOW_SPEED_TIME=10 \
        git ls-remote --exit-code --heads origin main >/dev/null 2>&1; then
        ok "branch 'main' is reachable on origin"
        # Reading a public repository works with any identity; pushing does
        # not. A dry run asks the remote for permission without changing it.
        if GIT_TERMINAL_PROMPT=0 \
          GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh} -o BatchMode=yes -o ConnectTimeout=10" \
          GIT_HTTP_LOW_SPEED_LIMIT=1 GIT_HTTP_LOW_SPEED_TIME=10 \
          git push --dry-run --quiet origin HEAD:refs/heads/doctor-push-check >/dev/null 2>&1; then
          ok "you can push to origin"
          check_main_protection
        else
          missing "you cannot push to origin" \
            "Check that the remote URL uses the GitHub account that owns the repository: git remote get-url origin; ssh -T git@github.com"
        fi
      else
        missing "branch 'main' is not reachable on origin" \
          "Check network access and that origin has a 'main' branch: git ls-remote --heads origin main"
      fi
    else
      missing "remote 'origin' is not configured" "Run: git remote add origin <repository-url>"
    fi
  else
    missing "current directory is not inside a Git repository" "Run this script from the project checkout."
  fi
fi

echo
if [[ "$failed" -ne 0 ]]; then
  echo "Doctor found problems. Fix the FAILED items above and run it again." >&2
  exit 1
fi

echo "All required prerequisites are available."
