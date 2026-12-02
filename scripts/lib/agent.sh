#!/usr/bin/env bash

# Shared agent configuration and launcher for the workflow scripts.
# Source this file; do not execute it. It uses Bash builtins, the selected
# agent CLI, jq when an agent is asked for structured output, and the run
# records of lib/records.sh, which record every call.
#
# Provider and model per role come from .agents/agents.conf. The --agent and
# --model options of a workflow script override that file. A requested model is
# always passed to the provider and is never replaced by another one.
#
# A role of a feature (implementer, reviewer, triage, triage-implementer) may
# have a line per risk level of the feature (lib/risk.sh), '<role>@<level>:
# <provider> <model>'. When a script starts such a role it takes, in this
# order: the command line; the line of the role and the effective level of
# the feature at that moment, raised to the highest level an earlier session
# of the feature ran at (the run records keep it); the plain line of the role.
# Without a level line the plain line applies, as before the levels existed.

# With Bash builtins only: doctor.sh loads this file with a minimal PATH.
agent_library_dir="${BASH_SOURCE[0]%/*}"
[[ "$agent_library_dir" != "${BASH_SOURCE[0]}" ]] || agent_library_dir="."
source "$agent_library_dir/records.sh"
source "$agent_library_dir/attribution.sh"
source "$agent_library_dir/fingerprint.sh"

AGENT_ROLES="project-grill project-planner planning-reviewer implementer reviewer triage triage-implementer analyst assessor supervisor"
# The roles that run for a feature, with its risk level; a '<role>@<level>'
# line of another role never applies.
AGENT_FEATURE_ROLES="implementer reviewer triage triage-implementer"
AGENT_LEVELS="low medium high"
# A reviewing role and the role whose work it reviews, which should use
# different model families (agent_model_family); doctor.sh checks the
# resolved pair, review-feature.sh refuses a reviewer of the family the
# implementer ran with. The supervisor judges the implementer's work in one
# of its tasks (supervise.sh screenshots), which refuses the family the
# implementer ran with.
AGENT_REVIEW_PAIRS="reviewer:implementer planning-reviewer:project-planner planning-reviewer:project-grill supervisor:implementer"
# The roles that run with the 'write' or the 'unattended' profile; doctor.sh
# checks the Codex sandbox when one of them uses Codex.
AGENT_WRITE_ROLES="project-grill project-planner implementer triage-implementer"
# The directories under .agents/ that a Codex write session may write, relative
# to the work directory. Codex 0.164 mounts .agents/, .git/, and .codex/
# read-only in its workspace-write sandbox, also inside the worktree it may
# write otherwise. The implementer and the triage-implementer have to write
# these four (.agents/prompts/implementer.md, triage-implementer.md): the
# completion record, the handoff note, the summary, and the manual steps, all
# of which Git ignores. Nothing else under .agents/ is
# opened: the policies, the prompts, the schemas, the plans, the reviews, the
# triage, the run files, and agents.conf stay as the sandbox leaves them.
AGENT_CODEX_WRITABLE_DIRS=".agents/completion .agents/handoffs .agents/summaries .agents/manual-steps"
# The oldest opencode that a session is started with: the version on which
# the spike of Issue 357 confirmed the flags of 'opencode run', its JSON
# events, and the permission format of its configuration.
AGENT_OPENCODE_MIN_VERSION="2.4.3"
# The configuration of a read-only opencode session (Issue 357): every tool is
# denied, then reading, finding, and searching files are allowed; the last
# matching rule wins. A list of denials would not do: with edit, shell, and
# web access denied, the model fell back to opencode's 'execute' and
# 'subagent' tools, which were still allowed.
AGENT_OPENCODE_READ_ONLY_CONFIG='{
  "$schema": "https://opencode.ai/config.json",
  "permissions": [
    { "action": "*", "resource": "*", "effect": "deny" },
    { "action": "read", "resource": "*", "effect": "allow" },
    { "action": "glob", "resource": "*", "effect": "allow" },
    { "action": "grep", "resource": "*", "effect": "allow" }
  ]
}'
# The permissions of a step-by-step opencode session of the profile 'write'
# (Issue 359): every tool asks the owner at the keyboard first, then reading,
# finding, searching, and editing files are allowed; shell commands and web
# access ask, as does any other tool, opencode's 'execute' and 'subagent'
# among them, and an edit outside the project ('external_directory'). The
# last matching rule wins. agent_opencode_write adds the session's model and
# the agent that carries it.
AGENT_OPENCODE_WRITE_PERMISSIONS='[
  { "action": "*", "resource": "*", "effect": "ask" },
  { "action": "read", "resource": "*", "effect": "allow" },
  { "action": "glob", "resource": "*", "effect": "allow" },
  { "action": "grep", "resource": "*", "effect": "allow" },
  { "action": "edit", "resource": "*", "effect": "allow" },
  { "action": "shell", "resource": "*", "effect": "ask" },
  { "action": "webfetch", "resource": "*", "effect": "ask" },
  { "action": "websearch", "resource": "*", "effect": "ask" },
  { "action": "external_directory", "resource": "*", "effect": "ask" }
]'
# Why opencode runs no unattended session (Issue 359), and what to do instead.
AGENT_OPENCODE_UNATTENDED_REFUSAL="agent 'opencode' cannot run unattended: it has no sandbox, so nothing would enforce the profile 'unattended' when nobody answers its permission questions. Use claude or codex for the roles that run unattended (.agents/agents.conf), or run the whole workflow inside a container."

agent_fail() {
  echo "Error: $*" >&2
  # The stop of a workflow run (lib/records.sh), where the library is loaded.
  ! declare -F records_stop >/dev/null || records_stop "${0##*/}" "$*"
  exit 1
}

# agent_parse_args "$@"
# Separates --agent/--model from the other arguments of a workflow script.
# Sets AGENT_CLI_PROVIDER, AGENT_CLI_MODEL, and the AGENT_POSITIONAL array.
# --unattended sets AGENT_UNATTENDED to 1: the script asks nothing and runs
# its writing agent with the 'unattended' profile. A script that cannot run
# that way calls agent_reject_unattended.
agent_parse_args() {
  AGENT_CLI_PROVIDER=""
  AGENT_CLI_MODEL=""
  AGENT_UNATTENDED=0
  AGENT_POSITIONAL=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --unattended)
        AGENT_UNATTENDED=1
        shift
        ;;
      --agent | --model)
        [[ $# -ge 2 && -n "$2" ]] || agent_fail "$1 requires a value."
        if [[ "$1" == "--agent" ]]; then
          AGENT_CLI_PROVIDER="$2"
        else
          AGENT_CLI_MODEL="$2"
        fi
        shift 2
        ;;
      *)
        AGENT_POSITIONAL+=("$1")
        shift
        ;;
    esac
  done
}

agent_reject_unattended() {
  [[ "${AGENT_UNATTENDED:-0}" -eq 0 ]] ||
    agent_fail "this step needs your decisions and cannot run with --unattended."
}

# agent_require_ignored <root> <path>
# Fails unless Git ignores <path> in the working tree at <root>. A working
# file that is not ignored would be committed with the feature, and would
# change the content that a verification or review was recorded for.
agent_require_ignored() {
  git -C "$1" check-ignore -q "$2" 2>/dev/null ||
    agent_fail "Git does not ignore $2 in $1. Add '$(dirname "$2")/' to .gitignore, or take over the template's .gitignore with ./scripts/sync-template.sh."
}

# What an unattended writing agent is told, in addition to its task.
AGENT_UNATTENDED_PROMPT="This session is unattended: nobody reads along and nobody answers questions.
Do not ask anything and do not wait for the human. When you cannot continue
without a decision of the human, or the work conflicts with the Issue's scope,
the architecture, or an ADR, stop: record the question under 'Open questions'
in the handoff note, and end your final message with one line that starts with
'BLOCKED: ' and gives the reason. Otherwise finish the work and end normally.

BLOCKED is only for that. A verification is not a decision: when
./scripts/verify.sh --changed fails on something outside your work, does not
finish within your session, or cannot run here, do not write a BLOCKED line.
Say in your final message and in the handoff note what happened and what you
checked instead, and end normally. The script that started you verifies the
result after your session and stops the run when the verification really
fails.

Do not run the full ./scripts/verify.sh in this session: it runs after your
session, outside it, and the review and the commit reuse that pass. Run
./scripts/verify.sh --changed after your last change instead: every check of
the project and the self-tests of the workflow files you changed, or the
partial check that your task names instead. A failure of the full
verification comes back to you as a repair session.

Ending normally does not mean that the Issue is done. Before you end, write
the completion record that the implementer contract describes under
'Completion', with the status complete, awaiting_evidence, partial, or blocked
as it really is. awaiting_evidence is only for criteria whose evidence cannot
exist yet (CI of the pull request, the owner's approval, the default branch
after the merge). The scripts go on to the review and the commit on 'complete'
or 'awaiting_evidence', and start you again when work remains."

# agent_blocked_reason <final-message-file>
# Prints the reason of the last 'BLOCKED: ' line of an unattended session's
# final message, or nothing when the session did not report one.
agent_blocked_reason() {
  [[ -f "$1" ]] || return 0
  sed -n 's/^[[:space:]]*BLOCKED:[[:space:]]*//p' "$1" | tail -n 1
}

# The model family of a role (Issue 358): which vendor trained the model,
# whatever CLI runs it. Independence of a review means a different family:
# an opencode reviewer with an Anthropic model is no second opinion on a
# Claude Code implementer, and two opencode roles with models of different
# vendors are. The tables below are the only place that maps a provider and
# a model to a family; docs/development.md ("Model family") shows them.
#
# AGENT_FAMILY_BACKENDS: an opencode backend (the part of the model before
# the first '/') whose models are all of one vendor.
AGENT_FAMILY_BACKENDS="anthropic:anthropic openai:openai azure:openai google:google google-vertex:google mistral:mistral deepseek:deepseek xai:xai"
# AGENT_FAMILY_MODELS: the start of a model name (lower case, without the
# backend and any vendor prefix) and its family, for the backends that serve
# models of several vendors, local ones such as ollama or lmstudio and
# routers such as openrouter. The longer prefix comes first where two
# overlap.
AGENT_FAMILY_MODELS="claude:anthropic gpt-oss:openai gpt:openai codex:openai o1:openai o3:openai o4:openai qwen:qwen codestral:mistral devstral:mistral magistral:mistral ministral:mistral mistral:mistral mixtral:mistral codellama:meta llama:meta gemini:google gemma:google deepseek:deepseek phi:microsoft grok:xai kimi:moonshot glm:zhipu granite:ibm"

# agent_model_family <provider> <model>
# Prints the model family of <model> run by <provider>: 'anthropic' for
# claude, 'openai' for codex, and for opencode the family of its backend
# (AGENT_FAMILY_BACKENDS) or, for a backend that serves several vendors, of
# the vendor the model names after the backend ('openrouter/anthropic/...')
# or of the start of the model's own name (AGENT_FAMILY_MODELS). 'unknown'
# for anything else. Bash builtins only: doctor.sh calls it.
agent_model_family() {
  local provider="$1"
  local model="${2,,}"
  local backend
  local rest
  local vendor
  local name
  local entry

  case "$provider" in
    claude) echo anthropic; return 0 ;;
    codex) echo openai; return 0 ;;
    opencode) ;;
    *) echo unknown; return 0 ;;
  esac
  backend="${model%%/*}"
  rest="${model#*/}"
  [[ "$rest" != "$model" ]] || { echo unknown; return 0; }
  for vendor in "$backend" "${rest%%/*}"; do
    for entry in $AGENT_FAMILY_BACKENDS; do
      [[ "$vendor" != "${entry%%:*}" ]] || { echo "${entry#*:}"; return 0; }
    done
    [[ "$rest" == */* ]] || break
  done
  name="${rest##*/}"
  for entry in $AGENT_FAMILY_MODELS; do
    [[ "$name" != "${entry%%:*}"* ]] || { echo "${entry#*:}"; return 0; }
  done
  echo unknown
}

# agent_role_families <issue> <role> [kind]
# Prints the model families that <role> ran with for feature <issue> (or,
# with <kind> 'planning', for the planning named <issue>), one
# per line: the family, a tab, the number of its calls, a tab, and the
# providers and models of those calls ('claude opus, opencode
# anthropic/claude-x'). A call that a record of an earlier version holds
# without a family (records_role_models) gets the family of its provider and
# model, the provider itself for claude and codex. Nothing without a
# recorded call.
agent_role_families() {
  local family
  local provider
  local model
  local count
  local families=" "
  local -A counts=()
  local -A agents=()

  while IFS=$'\t' read -r provider model family count; do
    [[ -n "$provider" ]] || continue
    [[ -n "$family" && "$family" != "-" ]] || family="$(agent_model_family "$provider" "$model")"
    [[ "$families" == *" $family "* ]] || families+="$family "
    counts[$family]=$((${counts[$family]:-0} + count))
    [[ ", ${agents[$family]:-}, " == *", $provider $model, "* ]] ||
      agents[$family]="${agents[$family]:+${agents[$family]}, }$provider $model"
  done < <(records_role_models "$1" "$2" "${3:-feature}")
  for family in $families; do
    printf '%s\t%s\t%s\n' "$family" "${counts[$family]}" "${agents[$family]}"
  done
}

# agent_family_text <family> <provider> <model>
# The family as a message names it: 'anthropic (claude opus)'.
agent_family_text() {
  printf '%s (%s %s)' "$1" "$2" "$3"
}

# agent_lookup <root> <role> [level]
# Validates the complete configuration while it reads the file: the structure
# of every line, and the provider and the model of every line, the level
# lines like the plain ones, whether or not the line is the one asked for.
# An invalid line of any role fails before a role is resolved. Only the CLI
# of a provider is not checked here: a missing CLI is reported for the
# provider that is selected (agent_validate), and doctor.sh for the
# providers that the file needs. Sets AGENT_CONFIG_PROVIDER,
# AGENT_CONFIG_MODEL, and AGENT_CONFIG_FAMILY from the plain line of the
# role, AGENT_LEVEL_PROVIDER, AGENT_LEVEL_MODEL, and AGENT_LEVEL_FAMILY from
# its line for <level>, and AGENT_CONFIG_LEVELS
# to the levels the role has a line for. AGENT_CONFIG_LINE and
# AGENT_LEVEL_LINE hold the number and the text of those two lines, as
# "<number> ('<line>')", for a message. What has no line, or the whole
# file, stays empty. The family of a line is the one it declares with a
# third field 'family=<name>', or else agent_model_family of its provider
# and model.
agent_lookup() {
  local root="$1"
  local role="$2"
  local level="${3:-}"
  local config="${AGENT_CONFIG_FILE:-$root/.agents/agents.conf}"
  local comment_pattern='^[[:space:]]*(#.*)?$'
  local entry_pattern='^([a-z][a-z-]*)(@([a-z]+))?:[[:space:]]*([^[:space:]]+)[[:space:]]+([^[:space:]]+)([[:space:]]+([^[:space:]]+))?[[:space:]]*$'
  local family_pattern='^family=([a-z0-9][a-z0-9-]*)$'
  local line
  local line_number=0
  local seen=" "
  local entry_role
  local entry_level
  local entry_key
  local entry_provider
  local entry_model
  local entry_extra
  local entry_family

  AGENT_CONFIG_PROVIDER=""
  AGENT_CONFIG_MODEL=""
  AGENT_CONFIG_FAMILY=""
  AGENT_LEVEL_PROVIDER=""
  AGENT_LEVEL_MODEL=""
  AGENT_LEVEL_FAMILY=""
  AGENT_CONFIG_LEVELS=""
  AGENT_CONFIG_LINE=""
  AGENT_LEVEL_LINE=""

  [[ " $AGENT_ROLES " == *" $role "* ]] || agent_fail "unknown agent role: $role"
  [[ -z "$level" || " $AGENT_LEVELS " == *" $level "* ]] || agent_fail "unknown risk level: $level"
  [[ -f "$config" ]] || return 0

  while IFS= read -r line || [[ -n "$line" ]]; do
    line_number=$((line_number + 1))
    [[ "$line" =~ $comment_pattern ]] && continue
    [[ "$line" =~ $entry_pattern ]] ||
      agent_fail "malformed entry on line $line_number of $config; expected '<role>: <provider> <model> [family=<name>]' or '<role>@<level>: <provider> <model> [family=<name>]'."
    entry_role="${BASH_REMATCH[1]}"
    entry_level="${BASH_REMATCH[3]}"
    entry_provider="${BASH_REMATCH[4]}"
    entry_model="${BASH_REMATCH[5]}"
    entry_extra="${BASH_REMATCH[7]}"
    [[ " $AGENT_ROLES " == *" $entry_role "* ]] ||
      agent_fail "unknown role '$entry_role' on line $line_number of $config. Known roles: $AGENT_ROLES"
    [[ -z "$entry_level" || " $AGENT_LEVELS " == *" $entry_level "* ]] ||
      agent_fail "unknown risk level '$entry_level' on line $line_number of $config; a level line is '<role>@<level>: <provider> <model>' with low, medium, or high."
    entry_key="$entry_role${entry_level:+@$entry_level}"
    [[ "$seen" != *" $entry_key "* ]] ||
      agent_fail "role '$entry_key' is configured more than once in $config."
    seen+="$entry_key "
    agent_check_pair "$entry_provider" "$entry_model" " for role '$entry_key' on line $line_number of $config"
    if [[ -n "$entry_extra" ]]; then
      [[ "$entry_extra" =~ $family_pattern ]] ||
        agent_fail "the third field of line $line_number of $config is '$entry_extra'; the only one allowed is 'family=<name>', the model family in lower-case letters, digits, and '-', such as 'family=anthropic'."
      entry_family="${BASH_REMATCH[1]}"
      [[ "$entry_family" != "unknown" ]] ||
        agent_fail "'family=unknown' on line $line_number of $config declares nothing; name the family of the model, or remove the field."
    else
      entry_family="$(agent_model_family "$entry_provider" "$entry_model")"
    fi

    [[ "$entry_role" == "$role" ]] || continue
    if [[ -z "$entry_level" ]]; then
      AGENT_CONFIG_PROVIDER="$entry_provider"
      AGENT_CONFIG_MODEL="$entry_model"
      AGENT_CONFIG_FAMILY="$entry_family"
      AGENT_CONFIG_LINE="$line_number ('$line')"
    else
      AGENT_CONFIG_LEVELS+="${AGENT_CONFIG_LEVELS:+ }$entry_level"
      if [[ "$entry_level" == "$level" ]]; then
        AGENT_LEVEL_PROVIDER="$entry_provider"
        AGENT_LEVEL_MODEL="$entry_model"
        AGENT_LEVEL_FAMILY="$entry_family"
        AGENT_LEVEL_LINE="$line_number ('$line')"
      fi
    fi
  done <"$config"
}

# agent_check_pair <provider> <model> [where]
# Fails unless the provider is supported, the model is well-formed, and the
# combination is one the provider accepts. <where> names the source of the
# pair in the message, for a line of the configuration; the command line
# and the resolved pair give none. Whether the CLI of the provider is
# installed is not checked here: that is required only of a provider that
# is selected (agent_validate) or that the configuration needs (doctor.sh).
agent_check_pair() {
  local provider="$1"
  local model="$2"
  local where="${3:-}"
  local model_pattern='^[A-Za-z0-9][A-Za-z0-9._:/+@-]*$'

  case "$provider" in
    codex | claude | opencode) ;;
    *) agent_fail "unsupported agent '$provider'$where. Supported agents: codex, claude, opencode." ;;
  esac

  [[ "$model" =~ $model_pattern ]] ||
    agent_fail "model must use only letters, numbers, '.', '_', ':', '/', '+', '@', or '-': $model$where"

  # opencode names a model with its provider: 'ollama/qwen3-coder:30b'.
  [[ "$provider" != "opencode" || "$model" == ?*/?* ]] ||
    agent_fail "an opencode model is '<provider>/<model>', such as 'ollama/qwen3-coder:30b': $model$where"

  case "$provider:$model" in
    codex:fable | claude:astra)
      agent_fail "unsupported agent/model combination: $provider + $model$where."
      ;;
  esac
}

# agent_validate <provider> <model>
# Checks the pair that was selected for a role (agent_check_pair), and that
# the CLI of its provider is installed; for opencode also that its version is
# at least AGENT_OPENCODE_MIN_VERSION.
agent_validate() {
  local version

  agent_check_pair "$1" "$2"
  command -v "$1" >/dev/null 2>&1 ||
    agent_fail "'$1' command not found. Install the $1 CLI or select another agent."
  if [[ "$1" == "opencode" ]]; then
    version="$(agent_opencode_version)"
    [[ -n "$version" ]] ||
      agent_fail "the version of opencode could not be read ('opencode --version'); Codeyard needs opencode $AGENT_OPENCODE_MIN_VERSION or newer."
    agent_version_at_least "$version" "$AGENT_OPENCODE_MIN_VERSION" ||
      agent_fail "opencode $version is too old; Codeyard needs opencode $AGENT_OPENCODE_MIN_VERSION or newer. Upgrade it with 'opencode upgrade'."
  fi
}

# agent_opencode_version
# Prints the version of the installed opencode as <major>.<minor>.<patch>,
# from 'opencode --version' ('opencode v2.4.3' or '2.4.3'), or nothing when
# it cannot be read. Bash builtins only: doctor.sh calls it.
agent_opencode_version() {
  local output
  local pattern='([0-9]+)\.([0-9]+)\.([0-9]+)'

  output="$(opencode --version 2>/dev/null </dev/null)" || return 0
  [[ "$output" =~ $pattern ]] || return 0
  printf '%s.%s.%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
}

# agent_version_at_least <version> <minimum>
# Exits 0 when <version> is <minimum> or newer; both <major>.<minor>.<patch>.
agent_version_at_least() {
  local -a have want
  local i

  IFS=. read -r -a have <<<"$1"
  IFS=. read -r -a want <<<"$2"
  for i in 0 1 2; do
    if ((10#${have[$i]:-0} != 10#${want[$i]:-0})); then
      ((10#${have[$i]:-0} > 10#${want[$i]:-0}))
      return
    fi
  done
  return 0
}

# agent_resolve <root> <role> [provider-override] [model-override] [level]
# Sets AGENT_PROVIDER, AGENT_MODEL, and AGENT_FAMILY (the family the line of
# the configuration declares when the provider and the model are that
# line's, else agent_model_family), or fails before any side effect. With
# a <level>, the risk level of the feature the role runs for, the line
# '<role>@<level>' of the configuration is taken before the plain line of the
# role; the command line comes before both. AGENT_LEVEL holds the level and
# AGENT_SELECTION where the selection came from: 'command-line',
# 'level-line', or 'plain-line'; the run records note both for every call.
agent_resolve() {
  local root="$1"
  local role="$2"
  local override_provider="${3:-}"
  local override_model="${4:-}"
  local level="${5:-}"
  local config_provider
  local config_model
  local config_family
  local configured
  local selection
  local provider
  local model

  agent_lookup "$root" "$role" "$level"

  if [[ -n "$level" && -n "$AGENT_LEVEL_PROVIDER" ]]; then
    config_provider="$AGENT_LEVEL_PROVIDER"
    config_model="$AGENT_LEVEL_MODEL"
    config_family="$AGENT_LEVEL_FAMILY"
    configured="role '$role' at risk level $level ('$role@$level')"
    selection="level-line"
  else
    config_provider="$AGENT_CONFIG_PROVIDER"
    config_model="$AGENT_CONFIG_MODEL"
    config_family="$AGENT_CONFIG_FAMILY"
    configured="role '$role'"
    selection="plain-line"
  fi
  [[ -z "$override_provider$override_model" ]] || selection="command-line"

  provider="${override_provider:-$config_provider}"
  [[ -n "$provider" ]] ||
    agent_fail "no agent is configured for role '$role'. Add '$role: <provider> <model>' to .agents/agents.conf or pass --agent and --model."

  if [[ -n "$override_model" ]]; then
    model="$override_model"
  elif [[ "$provider" == "$config_provider" ]]; then
    model="$config_model"
  else
    agent_fail "--agent $provider differs from the provider configured for $configured; pass --model as well."
  fi

  agent_validate "$provider" "$model"
  AGENT_PROVIDER="$provider"
  AGENT_MODEL="$model"
  if [[ "$provider" == "$config_provider" && "$model" == "$config_model" ]]; then
    AGENT_FAMILY="$config_family"
  else
    AGENT_FAMILY="$(agent_model_family "$provider" "$model")"
  fi
  # The role, the level, and the selection the run records name for the
  # agent calls that follow.
  AGENT_ROLE="$role"
  AGENT_LEVEL="$level"
  AGENT_SELECTION="$selection"
}

# agent_selection_text
# One line that says how the agent of the last agent_resolve was selected,
# for the output of a script.
agent_selection_text() {
  case "${AGENT_SELECTION:-}" in
    command-line) echo "--agent or --model on the command line" ;;
    level-line) echo "the line '$AGENT_ROLE@$AGENT_LEVEL' of .agents/agents.conf" ;;
    *)
      if [[ -n "${AGENT_LEVEL:-}" ]]; then
        echo "the plain line of '$AGENT_ROLE' (no '$AGENT_ROLE@$AGENT_LEVEL' line)"
      else
        echo "the plain line of '$AGENT_ROLE'"
      fi
      ;;
  esac
}

# agent_computed_level <worktree> <base>
# Prints the effective risk level of the feature in <worktree> as
# check-risk.sh computes it now, and after a tab where it comes from, by
# agent_risk_level.
agent_computed_level() {
  local output
  local status=0

  output="$( (cd "$1" && ./scripts/check-risk.sh "$2" </dev/null) 2>&1)" || status=$?
  agent_risk_level "$2" "$status" "$output"
}

# agent_risk_level <base> <status> <output>
# Prints the level of an <output> of check-risk.sh against <base>, with its
# standard error before the first line of its standard output as a run
# with 2>&1 gives it, and its exit <status>; after a tab where the level
# comes from. A level that cannot be determined is high, as the risk
# library has it: a feature that cannot be classified never gets the agent
# of a lesser one.
agent_risk_level() {
  local level

  level="$(printf '%s\n' "$3" | sed -n '1s/^risk: //p')"
  if [[ "$2" -gt 2 || -z "$level" ]]; then
    printf 'high\tthe level could not be determined (check-risk.sh exited with status %s); a feature that cannot be classified is high\n' "$2"
    return 0
  fi
  printf '%s\tcomputed by check-risk.sh against %s\n' "$level" "$1"
}

# agent_feature_level <issue> <level> <why>
# Prints the level that selects the agent of a role of feature <issue>, and
# after a tab why: the <level> computed now, raised to the highest level that
# the run records of the feature hold, so that a later session never runs at
# a weaker configured level than an earlier one did.
agent_feature_level() {
  local issue="$1"
  local level="$2"
  local why="$3"
  local highest=""

  if declare -F records_highest_level >/dev/null; then
    highest="$(records_highest_level "$issue" 2>/dev/null)" || highest=""
  fi
  if [[ -n "$highest" && "$(agent_level_rank "$highest")" -gt "$(agent_level_rank "$level")" ]]; then
    printf '%s\tan earlier session of the feature ran at %s (the run records); %s now, %s\n' "$highest" "$highest" "$level" "$why"
  else
    printf '%s\t%s\n' "$level" "$why"
  fi
}

# agent_level_rank <level>: 0 for low, 1 for medium, 2 for high; -1 otherwise.
agent_level_rank() {
  case "$1" in
    low) echo 0 ;;
    medium) echo 1 ;;
    high) echo 2 ;;
    *) echo -1 ;;
  esac
}

# agent_codex_writable_roots <workdir>
# Prints the configuration value that opens AGENT_CODEX_WRITABLE_DIRS of
# <workdir> in Codex's workspace-write sandbox,
# 'sandbox_workspace_write.writable_roots=["<workdir>/.agents/completion", ...]',
# after creating every directory: a root that does not exist makes every
# command of the session fail ("bwrap: Can't create file ..."), and the
# session cannot create it itself inside the read-only .agents/. The paths
# are TOML strings, so a backslash and a double quote in them are escaped.
# Fails when a directory cannot be created.
agent_codex_writable_roots() {
  local workdir
  local dir
  local path
  local roots=""

  workdir="$(cd "$1" && pwd -P)" || return 1
  for dir in $AGENT_CODEX_WRITABLE_DIRS; do
    mkdir -p "$workdir/$dir" || {
      echo "Error: could not create $workdir/$dir, which a Codex session has to be able to write." >&2
      return 1
    }
    path="$workdir/$dir"
    path="${path//\\/\\\\}"
    path="${path//\"/\\\"}"
    roots+="${roots:+,}\"$path\""
  done
  printf 'sandbox_workspace_write.writable_roots=[%s]' "$roots"
}

# agent_session_notice <provider> [model] [profile]
# Tells the user how an interactive session behaves and how the calling
# script continues, before the agent's own interface takes over the terminal.
# A read-only opencode session shows nothing in the terminal: its line says
# that one starts.
agent_session_notice() {
  if [[ "$1" == "opencode" && "${3:-}" == "read-only" ]]; then
    echo "Starting opencode (${2:-}) with read-only permissions..."
    return 0
  fi
  echo "An interactive $1 session starts now. This script waits for it."
  case "$1" in
    claude)
      echo "- Claude may ask your permission before it runs a shell command. That is"
      echo "  normal; file edits in the worktree are accepted automatically."
      echo "- When the agent says it is done, type /exit. This script then continues."
      ;;
    codex)
      echo "- Codex works inside this worktree without asking, with network access. It"
      echo "  asks your permission for a command that needs more, such as writing"
      echo "  outside the worktree."
      echo "- When the agent says it is done, type /quit. This script then continues."
      ;;
    opencode)
      echo "- opencode edits files in the worktree without asking. It asks your"
      echo "  permission before it runs a shell command, before it uses the web, and"
      echo "  before any other tool. It has no sandbox: what you allow runs unchecked."
      echo "- It starts with the agent codeyard-..., which runs the model of"
      echo "  .agents/agents.conf. Keep that agent and its model for this session."
      echo "- When the agent says it is done, quit opencode (/exit). This script then continues."
      ;;
  esac
  echo
}

# agent_run <profile> <provider> <model> <workdir> <prompt> [output-file] [context-file] [schema-file]
#
# Profiles:
#   write      Interactive session that may modify the work directory and
#              use the network. What goes beyond that needs the user's
#              permission: Claude asks before it runs a shell command, Codex
#              before a command leaves its work-directory sandbox, opencode
#              before a shell command, web access, or any other tool than
#              reading and editing files (agent_opencode_write). That
#              sandbox mounts .agents/, .git/, and .codex/ read-only (Codex
#              0.164): a Codex session of this profile and of 'unattended'
#              gets AGENT_CODEX_WRITABLE_DIRS opened as writable roots, the
#              directories created first, and nothing else under .agents/.
#              When the project disables agent attribution
#              (.agents/attribution.conf), a Claude session of this profile
#              and of 'unattended' is started with the setting that turns off
#              its commit trailer and its pull request line; Codex has no
#              such setting.
#   unattended Non-interactive session with the reach of 'write': it may
#              modify the work directory and use the network, needs no
#              terminal, asks nothing, and ends by itself. The agent's final
#              message is stored in <output-file>. What 'write' would ask the
#              user is decided without them: Codex stays inside its
#              work-directory sandbox and is refused what leaves it; Claude
#              runs in its 'auto' permission mode, whose own check allows or
#              denies each action, and anything that would still prompt is
#              denied. Like a read-only session it gets no MCP servers, apps,
#              or other tools from the user's configuration, because those
#              act outside the sandbox: Codex runs without the user's
#              config.toml and with apps, browser use, and computer use
#              disabled; Claude runs without MCP configuration. opencode
#              has no sandbox and is refused this profile.
#   read-only  Non-interactive session that cannot modify files. The agent's
#              final message is stored in <output-file>. <context-file>, when
#              given, is supplied to the agent on standard input. With a
#              <schema-file> (JSON Schema), the provider is asked for
#              structured output and <output-file> holds that JSON; the
#              caller must still validate it.
#
# Read-only sessions are isolated from the user's configuration, so they get no
# MCP servers, apps, or other tools that act outside the sandbox. Codex runs in
# its read-only sandbox without the user's config.toml and with apps, browser
# use, computer use, and web search disabled. Claude runs restricted, without
# user, project, or MCP configuration, with only its Read, Glob, and Grep tools,
# and without asking for any further permission.
#
# A profile that the provider cannot enforce is an error; the agent is never
# started with broader permissions instead. Returns the agent's status; a
# Claude session that reports an error returns 1 even when the CLI exits 0.
#
# Every session, of every profile and provider, runs inside an artifact
# manifest (fingerprint_manifest, lib/fingerprint.sh): before the session
# the path, mode, and content hash of every file under .agents/reviews,
# .agents/triage, .agents/exceptions, and .agents/approval-requests of the
# work directory, and of the verification record, are taken, and after it
# again. A session that changed, added, or removed one of those artifacts
# returns 5, whatever the agent's own status, and AGENT_ARTIFACTS_CHANGED
# holds the paths, one per line: an agent changed what it may only read, and
# nothing is tried again. An artifact whose mode or content the manifest could
# not read counts as changed, since an unread value cannot show that it is
# unchanged. A changed verification record is only reported,
# because a reuse trusts no record that an agent wrote (lib/verification.sh).
# This detects; it does not prevent: only a sandbox prevents the write, and
# Claude's 'auto' mode has none.
agent_run() {
  local started
  local call=""
  local status=0
  local manifest_before
  local family

  started="$(date +%s)"
  # The start of the call, so that an interrupted one stays visible, and at
  # its end the duration and the usage its provider reported; nothing of the
  # prompt or of the answer. The model family is the one agent_resolve
  # resolved for this provider and model, so that a declared family
  # ('family=<name>') is recorded too.
  if [[ "$2" == "${AGENT_PROVIDER:-}" && "$3" == "${AGENT_MODEL:-}" && -n "${AGENT_FAMILY:-}" ]]; then
    family="$AGENT_FAMILY"
  else
    family="$(agent_model_family "$2" "$3")"
  fi
  if declare -F records_agent_start >/dev/null; then
    call="$(records_id)"
    records_agent_start "$call" "${AGENT_ROLE:-unknown}" "$1" "$2" "$3" "${AGENT_LEVEL:-}" "${AGENT_SELECTION:-}" "$family"
  fi
  AGENT_ARTIFACTS_CHANGED=""
  manifest_before="$(fingerprint_manifest "$4")"
  agent_run_session "$@" || status=$?
  agent_artifacts_check "$4" "$manifest_before" || status=5
  if declare -F records_agent_call >/dev/null; then
    records_agent_call "${AGENT_ROLE:-unknown}" "$1" "$2" "$3" "$(($(date +%s) - started))" "$status" "${6:-}" "$call" "${AGENT_LEVEL:-}" "${AGENT_SELECTION:-}" "$family"
  fi
  return "$status"
}

# agent_artifacts_check <workdir> <manifest-before>
# Compares the artifact manifest of the work directory with the one taken
# before the session (agent_run). Returns 1 and sets AGENT_ARTIFACTS_CHANGED
# when an artifact of FINGERPRINT_MANIFEST_GUARDED changed; reports a changed
# verification record without failing.
agent_artifacts_check() {
  local changes
  local guarded=""
  local records=""
  local path
  local directory

  changes="$(fingerprint_manifest_changes "$2" "$(fingerprint_manifest "$1")")"
  [[ -n "$changes" ]] || return 0
  while IFS= read -r path; do
    for directory in "${FINGERPRINT_MANIFEST_GUARDED[@]}"; do
      if [[ "$path" == "$directory/"* ]]; then
        guarded+="$path"$'\n'
        continue 2
      fi
    done
    records+="$path"$'\n'
  done <<<"$changes"
  if [[ -n "$records" ]]; then
    echo "The agent session changed the record of the verification; a reuse does not trust a pass that an agent recorded:" >&2
    printf '%s' "$records" | sed 's/^/  /' >&2
  fi
  [[ -n "$guarded" ]] || return 0
  AGENT_ARTIFACTS_CHANGED="${guarded%$'\n'}"
  echo "Error: the agent session changed artifacts that it may only read, or the manifest could not read them; the run stops and nothing is tried again:" >&2
  printf '%s' "$guarded" | sed 's/^/  /' >&2
  return 1
}

# agent_cli <command>...
# Starts the CLI of an agent. Its process does not get the trusted passes of
# the workflow script (VERIFY_TRUSTED_TREES) or its origin (VERIFY_ORIGIN),
# and is marked as an agent session (CODEYARD_AGENT_SESSION=1): a
# verification the agent runs records the origin 'agent-session', and an
# agent cannot add to the list it would have to forge (lib/verification.sh).
agent_cli() {
  # A subshell, so that the script keeps its variables; no 'env', which a
  # restricted PATH may lack.
  (
    unset VERIFY_TRUSTED_TREES VERIFY_ORIGIN
    export CODEYARD_AGENT_SESSION=1
    exec "$@"
  )
}

# agent_run_session: agent_run without the record of the call.
# agent_codex_errors <events-file>: the error messages of a Codex session,
# from its JSON events, one per line; a message that is itself the JSON of an
# API error gives its inner message.
agent_codex_errors() {
  [[ -s "$1" ]] || return 0
  jq -r 'select(.type == "error" or .type == "turn.failed") | (.message // .error.message // empty)
    | . as $message | (try (fromjson | .error.message // .message // tostring) catch $message)' "$1" 2>/dev/null | awk '!seen[$0]++' || true
}

# agent_report_failure <provider> <prompt> <diagnostics>: says why a session
# failed, as the provider said it in its error messages and its error output,
# and names a usage or rate limit as one, so that you know to wait instead of
# looking for a defect. What looks like a key or a token, a private key with
# its whole body, is replaced first, over the whole text; then every line of
# the prompt of four characters or more is replaced by [prompt] wherever it
# appears, also behind a prefix, and a line that looks like the body of a key
# is replaced; only then is the output cut to its last ten lines.
agent_report_failure() {
  local provider="$1"
  local prompt="$2"
  local diagnostics="$3"
  local lines
  local cleaned

  [[ -n "$diagnostics" ]] || return 0
  if [[ -n "${RECORDS_REDACT_JQ:-}" ]] && command -v jq >/dev/null 2>&1; then
    diagnostics="$(printf '%s' "$diagnostics" | jq -Rrs "$RECORDS_REDACT_JQ redact" 2>/dev/null)" ||
      diagnostics="(the error output could not be shown safely)"
    # The prompt is matched as it was and as the redaction left it, so that
    # a line of the prompt that held a secret is found too.
    prompt="$prompt
$(printf '%s' "$prompt" | jq -Rrs "$RECORDS_REDACT_JQ redact" 2>/dev/null || true)"
  fi
  cleaned="$(printf '%s\n' "$diagnostics" | PROMPT="$prompt" awk '
      BEGIN { n = split(ENVIRON["PROMPT"], parts, "\n") }
      # word <char>: whether a character belongs to a word.
      function word(c) { return c ~ /[A-Za-z0-9_]/ }
      {
        line = $0
        for (i = 1; i <= n; i++) {
          part = parts[i]
          if (length(part) == 0) continue
          # One pass over the text: what is put in is not searched again. A
          # part shorter than four characters is replaced only as a word of
          # its own.
          done = ""
          rest = line
          while ((at = index(rest, part)) > 0) {
            prefix = done substr(rest, 1, at - 1)
            before = substr(prefix, length(prefix), 1)
            after = substr(rest, at + length(part), 1)
            if (length(part) >= 4 || (!word(before) && !word(after))) {
              done = done substr(rest, 1, at - 1) "[prompt]"
            } else {
              done = done substr(rest, 1, at - 1 + length(part))
            }
            rest = substr(rest, at + length(part))
          }
          line = done rest
        }
        if (line ~ /^[[:space:]]*(\[prompt\][[:space:]]*)*$/) next
        # The body of a key whose first line was not in the output.
        if (length(line) >= 40 && line ~ /^[[:space:]]*[A-Za-z0-9+\/=]+[[:space:]]*$/) line = "[redacted]"
        print line
      }')"
  lines="$(printf '%s\n' "$cleaned" | tail -n 10)"
  [[ -n "$lines" ]] || return 0
  echo "The $provider session reported:" >&2
  printf '%s\n' "$lines" | sed 's/^/  /' >&2
  # A limit is named also when later lines push it out of the lines shown.
  if grep -Eiq 'usage limit|rate limit|quota|too many requests|credit balance|limit reached' <<<"$cleaned"; then
    echo "This is a usage limit of $provider, not a defect: run the step again after the time the provider names." >&2
  fi
}

# agent_write_failed <provider> <status>: a write session runs in your
# terminal, where the agent shows its own messages as it works; capturing them
# would take the terminal from it. The script repeats nothing of them, so it
# adds no prompt or secret of its own: it says only that the session failed,
# and returns its status.
agent_write_failed() {
  echo "The $1 session ended with status $2; its own messages are above in this terminal." >&2
  return "$2"
}

agent_run_session() {
  local profile="$1"
  local provider="$2"
  local model="$3"
  local workdir="$4"
  local prompt="$5"
  local output_file="${6:-}"
  local context_file="${7:-/dev/null}"
  local schema_file="${8:-}"
  local codex_schema=()
  local claude_settings=()
  local attribution
  local codex_roots=""
  local claude_read_only=(
    --print
    --restricted
    --strict-mcp-config
    --permission-mode dontAsk
    --tools "Read,Glob,Grep"
    --no-session-persistence
  )
  local envelope
  local status

  case "$profile" in
    write | unattended | read-only) ;;
    *) agent_fail "unknown permission profile '$profile'. Known profiles: write, unattended, read-only." ;;
  esac

  # opencode has no sandbox (Issue 359): a session that nobody watches is
  # refused before anything is said or started. Its 'write' session asks the
  # owner at the keyboard instead.
  if [[ "$provider" == "opencode" && "$profile" == "unattended" ]]; then
    agent_fail "$AGENT_OPENCODE_UNATTENDED_REFUSAL"
  fi

  if [[ "$profile" != "write" && -z "$output_file" ]]; then
    agent_fail "permission profile '$profile' requires an output file."
  fi

  # An unattended session gets its whole task in the prompt; a context or
  # schema file would be dropped without notice.
  if [[ "$profile" == "unattended" && ( "$context_file" != "/dev/null" || -n "$schema_file" ) ]]; then
    agent_fail "permission profile 'unattended' takes no context file or schema file."
  fi

  # Claude Code follows the project's attribution preference through its
  # settings; the setting is given on the command line, so a session the
  # scripts start follows it also without a .claude/settings.json. Only a
  # session that may commit gets it: a read-only session changes nothing.
  if [[ "$provider" == "claude" && "$profile" != "read-only" ]]; then
    attribution="$(attribution_preference "$workdir")" || return 1
    if [[ "$attribution" == "disabled" ]]; then
      claude_settings=(--settings '{"attribution": {"commit": "", "pr": "", "sessionUrl": false}}')
    fi
  fi

  # The runtime directories a Codex session writes are opened in its sandbox
  # and exist before it starts; without them the session cannot record its
  # work (see AGENT_CODEX_WRITABLE_DIRS).
  if [[ "$provider" == "codex" && "$profile" != "read-only" ]]; then
    codex_roots="$(agent_codex_writable_roots "$workdir")" || return 1
  fi

  if [[ "$profile" == "unattended" ]]; then
    echo "An unattended $provider session starts now. It asks nothing and ends by itself;"
    echo "this can take a long time. Its final message is stored in:"
    echo "  $output_file"
    echo
  fi

  if [[ "$profile" == "write" ]]; then
    agent_session_notice "$provider" "$model" write
  fi

  case "$provider:$profile" in
    codex:write)
      (
        cd "$workdir"
        # Codex works freely inside the work directory, with network access
        # so it can install dependencies and run builds; its workspace sandbox
        # blocks the network by default. For a command the sandbox blocks,
        # Codex asks the user instead of failing. Without a sandbox Codex has
        # no policy that asks per command, so that is not used. The runtime
        # directories under .agents/ are writable roots (codex_roots).
        agent_cli codex \
          -c sandbox_workspace_write.network_access=true \
          -c "$codex_roots" \
          --sandbox workspace-write \
          --ask-for-approval on-request \
          --model "$model" \
          --cd "$workdir" \
          "$prompt"
      ) || agent_write_failed codex $?
      ;;
    claude:write)
      (
        cd "$workdir"
        agent_cli claude \
          --permission-mode acceptEdits \
          ${claude_settings[@]+"${claude_settings[@]}"} \
          --model "$model" \
          "$prompt"
      ) || agent_write_failed claude $?
      ;;
    codex:unattended)
      # As a write session, but without a terminal: 'codex exec' never asks,
      # so a command its sandbox blocks is refused instead of approved.
      status=0
      (
        cd "$workdir"
        agent_cli codex exec \
          --ignore-user-config \
          -c sandbox_workspace_write.network_access=true \
          -c "$codex_roots" \
          --sandbox workspace-write \
          --disable apps \
          --disable browser_use \
          --disable computer_use \
          --color never \
          --json \
          --cd "$workdir" \
          --output-last-message "$output_file" \
          --model "$model" \
          "$prompt"
      ) </dev/null >"$output_file.events" 2>"$output_file.log" || status=$?

      # Nothing validates the result afterwards, so a session without a
      # final message counts as failed. Its own output says why.
      if [[ "$status" -ne 0 || ! -s "$output_file" ]]; then
        echo "The unattended codex session failed or left no final message; its log is $output_file.log." >&2
        agent_report_failure codex "$prompt" "$(cat "$output_file.log" 2>/dev/null; agent_codex_errors "$output_file.events")"
        [[ "$status" -ne 0 ]] || status=1
        return "$status"
      fi
      ;;
    claude:unattended)
      command -v jq >/dev/null 2>&1 || agent_fail "jq is required for an unattended Claude session."

      # 'auto' lets Claude's own permission check decide each action; with no
      # one to answer, whatever would still prompt is denied.
      envelope="$output_file.envelope"
      status=0
      (
        cd "$workdir"
        agent_cli claude \
          --print \
          --permission-mode auto \
          --permission-prompts none \
          --strict-mcp-config \
          --output-format json \
          ${claude_settings[@]+"${claude_settings[@]}"} \
          --model "$model" \
          "$prompt"
      ) </dev/null >"$envelope" 2>"$output_file.log" || status=$?

      if [[ "$status" -ne 0 ]] || jq -e '.is_error == true' "$envelope" >/dev/null 2>&1; then
        agent_report_failure claude "$prompt" "$(cat "$output_file.log" 2>/dev/null; jq -r 'select(.is_error == true) | .result // empty' "$envelope" 2>/dev/null)"
        [[ "$status" -ne 0 ]] || status=1
        return "$status"
      fi
      # Nothing validates this result afterwards, so anything but a result
      # envelope with a final message counts as a failed session.
      if ! jq -er '.result | strings' "$envelope" >"$output_file" 2>/dev/null; then
        echo "The unattended claude session returned no final message; its output is in $envelope." >&2
        agent_report_failure claude "$prompt" "$(cat "$output_file.log" 2>/dev/null)"
        return 1
      fi
      ;;
    codex:read-only)
      status=0
      if [[ -n "$schema_file" ]]; then
        codex_schema=(--output-schema "$schema_file")
      fi
      agent_cli codex exec \
        --ignore-user-config \
        --sandbox read-only \
        --disable apps \
        --disable browser_use \
        --disable computer_use \
        -c 'web_search="disabled"' \
        --ephemeral \
        --color never \
        --json \
        --cd "$workdir" \
        --output-last-message "$output_file" \
        --model "$model" \
        ${codex_schema[@]+"${codex_schema[@]}"} \
        "$prompt" <"$context_file" >"$output_file.events" 2>"$output_file.log" || status=$?
      # In --json mode Codex writes its errors as events, so they are not on
      # the terminal: say them here, with its error output.
      if [[ "$status" -ne 0 ]]; then
        agent_report_failure codex "$prompt" "$(cat "$output_file.log" 2>/dev/null; agent_codex_errors "$output_file.events")"
        return "$status"
      fi
      ;;
    claude:read-only)
      if [[ -z "$schema_file" ]]; then
        status=0
        (
          cd "$workdir"
          agent_cli claude "${claude_read_only[@]}" --model "$model" "$prompt"
        ) <"$context_file" >"$output_file" 2>"$output_file.log" || status=$?
        # The ordinary answer is not an error message: only the error output.
        [[ "$status" -eq 0 ]] || agent_report_failure claude "$prompt" "$(cat "$output_file.log" 2>/dev/null)"
        return "$status"
      fi

      command -v jq >/dev/null 2>&1 || agent_fail "jq is required for structured agent output."

      # Claude returns structured output inside a JSON result envelope.
      envelope="$output_file.envelope"
      # Capture the status without toggling errexit, which belongs to the caller.
      status=0
      (
        cd "$workdir"
        agent_cli claude "${claude_read_only[@]}" \
          --model "$model" \
          --output-format json \
          --json-schema "$(<"$schema_file")" \
          "$prompt"
      ) <"$context_file" >"$envelope" 2>"$output_file.log" || status=$?

      if [[ "$status" -ne 0 ]] || jq -e '.is_error == true' "$envelope" >/dev/null 2>&1; then
        agent_report_failure claude "$prompt" "$(cat "$output_file.log" 2>/dev/null; jq -r 'select(.is_error == true) | .result // empty' "$envelope" 2>/dev/null)"
        [[ "$status" -ne 0 ]] || status=1
        return "$status"
      fi

      # Without structured output, hand the raw result to the caller's
      # validation, which rejects it.
      jq -e '.structured_output // (.result | fromjson?)' "$envelope" >"$output_file" 2>/dev/null ||
        jq -r '.result // empty' "$envelope" >"$output_file" 2>/dev/null ||
        cp "$envelope" "$output_file"
      ;;
    opencode:write)
      agent_opencode_write "$model" "$workdir" "$prompt" || agent_write_failed opencode $?
      ;;
    opencode:read-only)
      agent_opencode_read_only "$model" "$workdir" "$prompt" "$output_file" "$context_file" "$schema_file"
      return
      ;;
    *)
      agent_fail "agent '$provider' cannot enforce permission profile '$profile'."
      ;;
  esac
}

# agent_opencode_read_only <model> <workdir> <prompt> <output-file> <context-file> [schema-file]
# The read-only session of opencode (Issue 357). Its configuration,
# AGENT_OPENCODE_READ_ONLY_CONFIG, is written to a file outside the work
# directory for this session and passed with OPENCODE_CONFIG. A work
# directory with its own opencode configuration (.opencode/, opencode.json,
# opencode.jsonc) is refused: opencode reads it too, and a change under
# review could allow there what the session's file denies. 'opencode run'
# has no option for the directory, so it starts in the work directory; the
# prompt, the context, and, with a schema, the instruction to answer with
# one JSON object that validates against it are given together on standard
# input. opencode enforces no schema: the caller validates the answer. Its
# JSON events go to <output-file>.events, where the run records find the
# usage, and its error output to <output-file>.log. The answer is the text of
# the last 'text' event, without a Markdown code fence around it.
#
# opencode exits 0 also when it rejected a tool call, so the exit status is
# not enough: the session failed when it exited with another status, when a
# tool call ended with the status 'error', when an event of the type 'error'
# came, when opencode rejected a permission it could not ask for, or when no
# 'text' event came.
agent_opencode_read_only() {
  local model="$1"
  local workdir="$2"
  local prompt="$3"
  local output_file="$4"
  local context_file="$5"
  local schema_file="${6:-}"
  local events="$output_file.events"
  local log="$output_file.log"
  local session
  local status=0
  local failure=""
  local text
  local escape=$'\e'
  local path

  command -v jq >/dev/null 2>&1 || agent_fail "jq is required for an opencode session."
  agent_opencode_own_config "$workdir" read-only || return 1

  session="$(mktemp -d "${TMPDIR:-/tmp}/codeyard-opencode.XXXXXX")" || {
    echo "Error: could not create the configuration directory of the opencode session." >&2
    return 1
  }
  printf '%s\n' "$AGENT_OPENCODE_READ_ONLY_CONFIG" >"$session/opencode.json"
  {
    printf '%s\n' "$prompt"
    if [[ -s "$context_file" ]]; then
      printf '\n'
      cat "$context_file"
    fi
    if [[ -n "$schema_file" ]]; then
      printf '\nAnswer with one JSON object that validates against this JSON Schema, and with nothing else: no other text and no Markdown code fence.\n\n'
      cat "$schema_file"
    fi
  } >"$session/input"

  agent_session_notice opencode "$model" read-only
  (
    cd "$workdir"
    export OPENCODE_CONFIG="$session/opencode.json"
    agent_cli opencode run --model "$model" --format json
  ) <"$session/input" >"$events" 2>"$log" || status=$?
  rm -rf "$session"

  # Its error output is coloured for a terminal.
  if [[ -s "$log" ]]; then
    sed "s/${escape}\[[0-9;]*m//g" "$log" >"$log.plain" 2>/dev/null && mv "$log.plain" "$log"
  fi

  if [[ "$status" -ne 0 ]]; then
    failure="opencode exited with status $status"
  elif grep -Eq 'cannot ask the user for permission|auto-rejecting' "$log" 2>/dev/null; then
    failure="opencode rejected a permission that it could not ask for"
  elif agent_opencode_events '[.[] | select(.type == "error")] | length > 0' "$events"; then
    failure="opencode reported an error"
  elif agent_opencode_events '[.[] | select(.type == "tool_use" and .part.state.status? == "error")] | length > 0' "$events"; then
    failure="a tool call of the session failed"
  elif ! agent_opencode_events '[.[] | select(.type == "text" and (.part.text? | type) == "string")] | length > 0' "$events"; then
    failure="opencode gave no answer"
  fi
  if [[ -n "$failure" ]]; then
    echo "The opencode session failed: $failure. Its events are in $events, its error output in $log." >&2
    agent_report_failure opencode "$prompt" "$(cat "$log" 2>/dev/null; agent_opencode_errors "$events")"
    [[ "$status" -ne 0 ]] || status=1
    return "$status"
  fi

  text="$(jq -Rrs '[split("\n")[] | select(length > 0) | (try fromjson catch null) | objects
      | select(.type == "text" and (.part.text? | type) == "string")] | last | .part.text' "$events")"
  # A model that wraps its JSON answer in a code fence anyway: the fence goes.
  if [[ -n "$schema_file" ]] && ! jq -e . >/dev/null 2>&1 <<<"$text"; then
    text="$(printf '%s\n' "$text" | sed -e '1{/^[[:space:]]*```[A-Za-z]*[[:space:]]*$/d;}' -e '${/^[[:space:]]*```[[:space:]]*$/d;}')"
  fi
  printf '%s\n' "$text" >"$output_file"
}

# agent_opencode_own_config <workdir> <profile>
# Fails, and says why, when <workdir> has its own opencode configuration
# (.opencode/, opencode.json, opencode.jsonc): opencode reads it too, and it
# could allow there what the session's configuration denies or asks for.
agent_opencode_own_config() {
  local path

  for path in .opencode opencode.json opencode.jsonc; do
    if [[ -e "$1/$path" ]]; then
      echo "Error: $1 has its own opencode configuration ($path); a $2 opencode session is not started there, because that configuration could allow what the session's denies or asks for. Use another agent for this role." >&2
      return 1
    fi
  done
}

# agent_opencode_write <model> <workdir> <prompt>
# The step-by-step session of opencode with the profile 'write' (Issue 359):
# its interactive interface in the work directory, in the owner's terminal.
# Its configuration, the model and AGENT_OPENCODE_WRITE_PERMISSIONS, is
# written to a file outside the work directory for this session and passed
# with OPENCODE_CONFIG; it allows edits and asks before shell commands, web
# access, and any other tool. --standalone runs a private server, which reads
# that configuration, instead of a background service that another session
# may have started with its own. The interface has no option for the model
# or the directory (opencode v2.4.3 has --model only for 'opencode run'), so
# the session starts in the work directory and the model is chosen through
# the agent the interface starts with: the configuration defines a primary
# agent of its own, 'codeyard-<id>' with a name new to every session, whose
# 'model' is the session's model, and makes it the 'default_agent'. The
# top-level 'model' alone is not enough: on the owner's real check (Issue
# 359) the interface ignored it and ran the model last chosen for its
# built-in agent 'build', of another provider. A name new to every session
# has no model chosen for it earlier, in this session or another. The
# top-level 'model' stays, for anything that reads it. The role prompt is
# given with --prompt, as Claude Code and Codex get it on their command line. A work directory with
# its own opencode configuration is refused (agent_opencode_own_config).
# Whatever opencode keeps of the session is under its own data directory, not
# in the work directory; the checks after the session are those of every
# agent (agent_run, and the calling script).
agent_opencode_write() {
  local model="$1"
  local workdir="$2"
  local prompt="$3"
  local session
  local agent
  local status=0

  command -v jq >/dev/null 2>&1 || agent_fail "jq is required for an opencode session."
  agent_opencode_own_config "$workdir" write || return 1

  session="$(mktemp -d "${TMPDIR:-/tmp}/codeyard-opencode.XXXXXX")" || {
    echo "Error: could not create the configuration directory of the opencode session." >&2
    return 1
  }
  agent="codeyard-${session##*.}"
  jq -n --arg model "$model" --arg agent "$agent" --argjson permissions "$AGENT_OPENCODE_WRITE_PERMISSIONS" \
    '{"$schema": "https://opencode.ai/config.json", model: $model, default_agent: $agent,
      agent: {($agent): {mode: "primary", model: $model, description: "Codeyard step-by-step session with the model of .agents/agents.conf"}},
      permissions: $permissions}' \
    >"$session/opencode.json" || {
    rm -rf "$session"
    echo "Error: could not write the configuration of the opencode session." >&2
    return 1
  }
  (
    cd "$workdir"
    export OPENCODE_CONFIG="$session/opencode.json"
    agent_cli opencode --standalone --prompt "$prompt"
  ) || status=$?
  rm -rf "$session"
  return "$status"
}

# agent_require_unattended <root> <role>...
# Fails before any session when a line of the configuration that one of the
# roles can resolve to at some risk level names opencode, which runs no
# unattended session: the message names the role and the line. The plain
# line of a role counts while a level has no line of its own.
agent_require_unattended() {
  local root="$1"
  local role
  local level
  local found

  shift
  for role in "$@"; do
    for level in $AGENT_LEVELS; do
      agent_lookup "$root" "$role" "$level"
      found=""
      if [[ -n "$AGENT_LEVEL_PROVIDER" ]]; then
        [[ "$AGENT_LEVEL_PROVIDER" != "opencode" ]] || found="$AGENT_LEVEL_LINE"
      elif [[ "$AGENT_CONFIG_PROVIDER" == "opencode" ]]; then
        found="$AGENT_CONFIG_LINE"
      fi
      [[ -z "$found" ]] ||
        agent_fail "the role '$role' runs unattended in this workflow, and line $found of ${AGENT_CONFIG_FILE:-.agents/agents.conf} gives it to opencode. $AGENT_OPENCODE_UNATTENDED_REFUSAL"
    done
  done
}

# agent_opencode_events <jq-filter> <events-file>
# Exits 0 when <jq-filter>, applied to the array of the JSON events of an
# opencode session, is true. Lines that are not JSON are left out.
agent_opencode_events() {
  [[ -s "$2" ]] || return 1
  jq -Rse '[split("\n")[] | select(length > 0) | (try fromjson catch null) | objects] | '"$1" "$2" >/dev/null 2>&1
}

# agent_opencode_errors <events-file>: the error messages of an opencode
# session, from its JSON events, one per line: of an 'error' event, whose
# shape the spike did not see, and of a failed tool call.
agent_opencode_errors() {
  [[ -s "$1" ]] || return 0
  jq -Rr '(try fromjson catch null) | objects
    | if .type == "error" then (.error.message? // .error.data.message? // .message? // .part.error? // (.error | tostring?) // tostring)
      elif .type == "tool_use" and .part.state.status? == "error" then "\(.part.tool // "tool"): \(.part.state.error? // .part.state.output? // "failed")"
      else empty end | tostring' "$1" 2>/dev/null | awk '!seen[$0]++' || true
}
