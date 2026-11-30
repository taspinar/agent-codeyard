#!/usr/bin/env bash
case $0 in */*) bootstrap_dir=${0%/*} ;; *) if [ -f "$0" ]; then bootstrap_dir=.; else bootstrap_dir=$(command -v "$0" 2>/dev/null) && bootstrap_dir=${bootstrap_dir%/*} || bootstrap_dir=.; fi ;; esac; if [ -f "$bootstrap_dir/lib/bootstrap.sh" ]; then . "$bootstrap_dir/lib/bootstrap.sh"; elif [ "${BASH_VERSINFO:-0}" -lt 4 ]; then echo "ENVIRONMENT  Bash 4 or newer (this is ${BASH_VERSION:-not Bash}) — install Bash 4 or newer and put it first on PATH"; echo "Error: ${0##*/} needs Bash 4 or newer and did not find lib/bootstrap.sh; it stopped before it did anything." >&2; exit 78; fi

set -euo pipefail

usage() {
  echo "Usage: $0 [--to <version-or-ref>] [--from <commit>] [--template <url-or-path>]"
  echo
  echo "Takes over the changes the workflow template made since the version this"
  echo "project has. Only the files listed under 'paths:' in .agents/template.conf"
  echo "are touched. Run it from the primary checkout without uncommitted changes"
  echo "to tracked files; on 'main' it first creates a branch."
  echo
  echo "  A file the project did not change is replaced."
  echo "  A file both changed is merged; a conflict is left in the file and reported."
  echo "  A file that is new in the template is added."
  echo "  A file the template newly lists is added when the project has none, otherwise"
  echo "  kept and reported."
  echo "  A file the template removed is reported, never deleted."
  echo
  echo "--to selects the template version: a release such as v0.2.0, or a branch or"
  echo "commit; '--to main' takes the newest commit. Without --to the sync takes the"
  echo "latest release, or the default branch of a template without releases. --from"
  echo "overrides the recorded template commit of the project. --template overrides"
  echo "the recorded location of the template."
  echo
  echo "The sync records the commit under 'commit:' and the version under 'version:'"
  echo "in .agents/template.conf: v<x.y.z> on a release, v<x.y.z>+<n> for a commit"
  echo "<n> commits after it. It prints the old and the new version and the release"
  echo "notes of every release in between."
  echo
  echo "The script never commits or pushes. It exits 1 when a conflict is left."
  exit 1
}

fail() {
  echo "Error: $*" >&2
  exit 1
}

to_ref=""
from_commit=""
template=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --to | --from | --template)
      [[ $# -ge 2 && -n "$2" ]] || fail "$1 requires a value."
      case "$1" in
        --to) to_ref="$2" ;;
        --from) from_commit="$2" ;;
        --template) template="$2" ;;
      esac
      shift 2
      ;;
    *) usage ;;
  esac
done

root="$(git rev-parse --show-toplevel)"
config="$root/.agents/template.conf"
config_relative=".agents/template.conf"

# config_value <file> <key>: prints the value of the first '<key>: ' line.
config_value() {
  [[ -f "$1" ]] || return 0
  sed -n "s/^$2:[[:space:]]*//p" "$1" | head -n 1
}

# local_location <location>: succeeds when Git reads <location> as a local
# path, not as the URL of a remote repository: a file:// URL, or a value
# without '<scheme>://' and without a ':' before its first '/' (the form
# 'host:path' or 'user@host:path' is a remote one, as for Git).
local_location() {
  local location="$1"

  [[ "$location" != file://* ]] || return 0
  [[ "$location" != *://* ]] || return 1
  [[ "${location%%/*}" != *:* ]]
}

# plain_path <path>: succeeds when neither <path> nor a directory above it,
# inside the project, is a symbolic link. Writing through a link would change
# a file that is not the template's.
plain_path() {
  local current="$1"

  while [[ "$current" != "." && "$current" != "/" ]]; do
    [[ ! -L "$root/$current" ]] || return 1
    current="$(dirname "$current")"
  done
}

# The configuration is written at the end, so it must be a file of the
# project itself, like every file the sync writes.
plain_path "$config_relative" && [[ ! -e "$config" || -f "$config" ]] ||
  fail "$config_relative is not a regular file of this project (it is, or lies under, a symbolic link). The sync writes there, so it stops."

[[ -n "$template" ]] || template="$(config_value "$config" repository)"
[[ -n "$template" ]] ||
  fail "no template is recorded in $config_relative. Pass --template <url-or-path>."

# The location the sync records under 'repository:', so that a sync from
# another location, such as a fork, is continued from there. A local path,
# such as a clone of the template on this machine, does not replace a URL:
# the URL is what tells the template from a project
# (scripts/lib/template-repository.sh), and a path there would make the
# framework-only self-tests run in the project.
previous_template="$(config_value "$config" repository | sed 's/[[:space:]]*$//')"
recorded_template="$template"
kept_note=""
if local_location "$template" && [[ -n "$previous_template" ]] && ! local_location "$previous_template"; then
  recorded_template="$previous_template"
  kept_note="$config_relative: kept 'repository: $previous_template'; the sync came from the local path $template, which is not recorded"
fi

[[ -z "$(git -C "$root" status --porcelain --untracked-files=no)" ]] ||
  fail "there are uncommitted changes to tracked files. Commit or stash them first, so the sync can be reviewed and undone on its own."

work="$(mktemp -d "${TMPDIR:-/tmp}/sync-template.XXXXXX")"
trap 'rm -rf "$work"' EXIT

echo "Fetching the template: $template"
git clone --quiet --bare "$template" "$work/template.git" 2>"$work/clone.err" || {
  cat "$work/clone.err" >&2
  fail "could not fetch the template."
}
template_git() {
  git --git-dir="$work/template.git" "$@"
}

# Releases (Issue 549): the tags v<MAJOR>.<MINOR>.<PATCH> of the template.
# The tag is the version; a tag of another form is not a release.
version_pattern='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

# release_tags [<git tag option>...]: prints the release tags, lowest version
# first, that the options select.
release_tags() {
  local tag

  while IFS= read -r tag; do
    [[ ! "$tag" =~ $version_pattern ]] || printf '%s\n' "$tag"
  done < <(template_git tag -l --sort=v:refname "$@" 'v*')
}

# version_of <commit>: prints the version of <commit>: the release tag
# v<x.y.z> it carries, or v<x.y.z>+<n> when it is <n> commits after the
# highest release it contains, as 'git describe' counts them. Prints nothing
# when it contains no release.
version_of() {
  local tag
  local count

  tag="$(release_tags --merged "$1" | tail -n 1)"
  [[ -n "$tag" ]] || return 0
  count="$(template_git rev-list --count "$tag..$1")"
  if [[ "$count" -eq 0 ]]; then
    printf '%s\n' "$tag"
  else
    printf '%s+%s\n' "$tag" "$count"
  fi
}

# release_link <tag>: prints the address of the release notes of <tag> on
# GitHub, from the recorded location of the template; nothing for a
# template that is not on GitHub.
release_link() {
  local location="$recorded_template"
  local path=""

  if [[ "$location" =~ ^(https?|ssh|git)://([^/@]*@)?github\.com(:[0-9]*)?/(.+)$ ]]; then
    path="${BASH_REMATCH[4]}"
  elif [[ "$location" =~ ^[^/@:]+@github\.com:(.+)$ ]]; then
    path="${BASH_REMATCH[1]}"
  fi
  path="${path%/}"
  path="${path%.git}"
  [[ -n "$path" ]] || return 0
  printf 'https://github.com/%s/releases/tag/%s\n' "$path" "$1"
}

latest_release="$(release_tags | tail -n 1)"
# A version given without its 'v', such as '--to 0.2.0', names the release.
if [[ -n "$to_ref" && "v${to_ref#v}" =~ $version_pattern ]] &&
  ! template_git rev-parse --verify --quiet "$to_ref^{commit}" >/dev/null; then
  to_ref="v${to_ref#v}"
fi
to_default=0
if [[ -z "$to_ref" && -n "$latest_release" ]]; then
  to_ref="$latest_release"
  to_default=1
  echo "Taking the latest release, $latest_release (--to main takes the newest commit)."
fi

target="$(template_git rev-parse --verify --quiet "${to_ref:-HEAD}^{commit}")" ||
  fail "the template has no version '${to_ref:-HEAD}'."

# The template-owned files are those of the target version, so a file the
# template started to own is picked up; an older template without the list
# falls back to the project's own.
template_git show "$target:$config_relative" >"$work/target.conf" 2>/dev/null || : >"$work/target.conf"
paths_value="$(config_value "$work/target.conf" paths)"
[[ -n "$paths_value" ]] || paths_value="$(config_value "$config" paths)"
[[ -n "$paths_value" ]] ||
  fail "neither the template nor $config_relative lists the template files under 'paths:'."
specs=()
read -r -a specs <<<"$paths_value"
# The project decides what is its own: every exclusion in its list stays in
# force, whatever the template lists.
project_specs=()
read -r -a project_specs <<<"$(config_value "$config" paths)"
for spec in ${project_specs[@]+"${project_specs[@]}"}; do
  [[ "$spec" != ":(exclude)"* && "$spec" != ":!"* && "$spec" != ":^"* ]] || specs+=("$spec")
done

# The template version the project has: given, recorded, or else the template
# commit with the most files identical to the project's.
base="$from_commit"
[[ -n "$base" ]] || base="$(config_value "$config" commit)"
if [[ -n "$base" ]]; then
  base="$(template_git rev-parse --verify --quiet "$base^{commit}")" ||
    fail "the template has no commit '$base'. Pass --from <commit>."
else
  echo "No template version is recorded; looking for the best match..."
  git -C "$root" ls-files -s | sed 's/^[0-9]* \([0-9a-f]*\) [0-9]'$'\t''/\1 /' | LC_ALL=C sort >"$work/project.blobs"
  best=0
  candidates=()
  while IFS= read -r commit; do
    template_git ls-tree -r "$commit" | sed 's/^[0-9]* blob \([0-9a-f]*\)'$'\t''/\1 /' | LC_ALL=C sort >"$work/commit.blobs"
    matches="$(LC_ALL=C comm -12 "$work/project.blobs" "$work/commit.blobs" | grep -c . || true)"
    # Newest first, so an equal count keeps the newer commit as the base.
    if [[ "$matches" -gt "$best" ]]; then
      best="$matches"
      base="$commit"
      candidates=("$commit")
    elif [[ "$matches" -eq "$best" ]]; then
      candidates+=("$commit")
    fi
  # The default branch when the sync takes the latest release, so that a
  # project made from a newer commit is not taken for the release.
  done < <(if [[ "$to_default" -eq 1 ]]; then template_git rev-list HEAD; else template_git rev-list "$target"; fi)
  [[ -n "$base" && "$best" -gt 0 ]] ||
    fail "no template version shares a file with this project. Pass --from <commit>."
  # Several versions can match equally well, when the template changed only
  # files that the project changed too. Taking the newest would then skip
  # those template changes, so the choice is the user's.
  ambiguous=0
  for commit in "${candidates[@]}"; do
    template_git diff --quiet "$commit" "$base" -- "${specs[@]}" || ambiguous=1
  done
  if [[ "$ambiguous" -eq 1 ]]; then
    echo "Error: the template version of this project cannot be determined." >&2
    echo "These versions match it equally well ($best identical files) and differ in template files:" >&2
    for commit in "${candidates[@]}"; do
      template_git log -1 --format='  %h %ad %s' --date=short "$commit" >&2
    done
    echo "Pass --from <commit> with the version the project was created from or last synced with; the oldest is the safe choice." >&2
    exit 1
  fi
  echo "The project matches template commit ${base:0:7} best ($best identical files); using it as the base."
  echo "Pass --from <commit> when that is not the version the project was created from."
fi
recorded="$(config_value "$config" commit)"
recorded_version="$(config_value "$config" version | sed 's/[[:space:]]*$//')"
target_version="$(version_of "$target")"
base_version="$(version_of "$base")"

# A project that a sync with '--to main' brought past the latest release
# stays where it is: taking the release would go back.
if [[ "$to_default" -eq 1 && "$base" != "$target" ]] &&
  template_git merge-base --is-ancestor "$target" "$base"; then
  echo "The project has template commit ${base:0:7}${base_version:+ ($base_version)}, newer than the latest release, $latest_release; nothing to take."
  echo "Run with --to main to take the newest commit."
  exit 0
fi

template_git merge-base --is-ancestor "$base" "$target" ||
  fail "template commit ${base:0:7} is not part of version ${target:0:7}. Pass --to or --from."

if [[ "$base" == "$target" && "$recorded" == "$target" &&
  "$recorded_version" == "$target_version" &&
  "$previous_template" == "$recorded_template" ]]; then
  echo "Already up to date with template commit ${target:0:7}${target_version:+ ($target_version)}."
  exit 0
fi

branch="$(git -C "$root" branch --show-current)"
if [[ "$branch" == "main" ]]; then
  branch="fix/sync-template-${target:0:7}"
  git -C "$root" switch -q -c "$branch" 2>/dev/null ||
    fail "could not create branch $branch. When it is left from an earlier sync, switch to it or delete it, and run the sync again."
  echo "Created branch $branch."
fi

# version_label <version> <commit>: the version, or the commit for a template
# without a release.
version_label() {
  if [[ -n "$1" ]]; then printf '%s' "$1"; else printf 'commit %s' "${2:0:7}"; fi
}

echo
if [[ -n "$target_version$base_version" ]]; then
  echo "Agent Codeyard $(version_label "$base_version" "$base") → $(version_label "$target_version" "$target")"
  between=()
  while IFS= read -r tag; do
    [[ -n "$tag" ]] && between+=("$tag")
  done < <(release_tags --merged "$target" --no-merged "$base")
  if [[ "${#between[@]}" -gt 0 ]]; then
    echo "Release notes, with what a project must do under 'Action needed in projects':"
    for tag in "${between[@]}"; do
      link="$(release_link "$tag")"
      echo "  $tag: ${link:-the release $tag of the template}"
    done
  fi
  echo
fi
if [[ "$base" == "$target" ]]; then
  echo "The project already has template commit ${target:0:7}; only recording it and its location."
else
  echo "Template changes from ${base:0:7} to ${target:0:7}:"
  template_git log --format='  %h %s' "$base..$target"
fi
echo

replaced=()
merged=()
added=()
conflicts=()
notes=()
[[ -z "$kept_note" ]] || notes+=("$kept_note")

# mode_of <commit> <path>: prints the Git file mode, or nothing when absent.
mode_of() {
  template_git ls-tree "$1" -- "$2" | cut -c1-6
}

# set_mode <path>: gives the project's file the executable bit of the target.
set_mode() {
  if [[ "$(mode_of "$target" "$1")" == "100755" ]]; then
    chmod +x "$root/$1"
  else
    chmod -x "$root/$1"
  fi
}

# A file is never rewritten in place: the new content is written next to it
# and moved over it. One of the files can be this script, which Bash is still
# reading, and a file that keeps its inode would change under it.
staged_suffix=".sync-template.$$"

# template_version <commit> <path>
# Prints the template's version of <path> at <commit>, without the lines
# that are the template's own setting and never a project's: the line
# 'parallel: <n>' of scripts/verify.conf, the number of checks that run at a
# time, which the template chose for its own checks on its own host. A
# project runs its checks one at a time until it sets its own line, and a
# line it set is kept: the sync neither adds, changes, nor removes it.
template_version() {
  if [[ "$2" == "scripts/verify.conf" ]]; then
    template_git show "$1:$2" >"$work/version" || return 1
    grep -Ev '^[[:space:]]*parallel[[:space:]]*:' "$work/version" || true
  else
    template_git show "$1:$2"
  fi
}

# take <path>: writes the target version of <path> into the project.
take() {
  mkdir -p "$(dirname "$root/$1")"
  template_version "$target" "$1" >"$root/$1$staged_suffix"
  mv -f "$root/$1$staged_suffix" "$root/$1"
  set_mode "$1"
}

# merge <path>: merges the template's change into the project's file. Exits
# non-zero when a conflict is left in the file.
merge() {
  local merge_status=0

  cp -p "$root/$1" "$root/$1$staged_suffix"
  git merge-file -L project -L "template ${base:0:7}" -L "template ${target:0:7}" \
    "$root/$1$staged_suffix" "$work/base" "$work/target" >/dev/null 2>&1 || merge_status=$?
  mv -f "$root/$1$staged_suffix" "$root/$1"
  return "$merge_status"
}

# The files owned in the base version and in the target version, to tell a
# file the template started to list under 'paths:' from one it always owned.
# The project's exclusions apply to both. A base version that predates the
# list falls back to the project's own, which the project got from that
# version or wrote itself.
template_git show "$base:$config_relative" >"$work/base.conf" 2>/dev/null || : >"$work/base.conf"
base_paths_value="$(config_value "$work/base.conf" paths)"
if [[ -z "$base_paths_value" ]]; then
  base_paths_value="$(config_value "$config" paths)"
  [[ -z "$base_paths_value" ]] ||
    echo "Template commit ${base:0:7} does not list its files under 'paths:'; using the list in $config_relative as its files."
fi
: >"$work/owned.base"
# Whether the base ownership is known at all; every guard below tests this
# flag. A valid list that matches no file is an empty ownership set, not
# missing information.
base_ownership_known=0
if [[ -n "$base_paths_value" ]]; then
  base_ownership_known=1
  base_specs=()
  read -r -a base_specs <<<"$base_paths_value"
  for spec in ${project_specs[@]+"${project_specs[@]}"}; do
    [[ "$spec" != ":(exclude)"* && "$spec" != ":!"* && "$spec" != ":^"* ]] || base_specs+=("$spec")
  done
  empty_tree="$(template_git hash-object -t tree /dev/null)"
  template_git diff --no-renames --name-only "$empty_tree" "$base" -- "${base_specs[@]}" | LC_ALL=C sort >"$work/owned.base"
fi

while IFS=$'\t' read -r status path; do
  [[ -n "$path" ]] || continue
  file="$root/$path"
  if ! plain_path "$path"; then
    notes+=("$path: is, or lies under, a symbolic link in the project; left unchanged")
    continue
  fi
  if [[ -e "$file" && ! -f "$file" ]]; then
    notes+=("$path: is not a regular file in the project; left unchanged")
    continue
  fi
  mode_changed=0
  [[ "$status" == "A" || "$(mode_of "$base" "$path")" == "$(mode_of "$target" "$path")" ]] || mode_changed=1
  case "$status" in
    D)
      # A file the base version did not own is not one the template removes
      # from the project.
      if [[ "$base_ownership_known" -eq 1 ]] && ! grep -Fxq -- "$path" "$work/owned.base"; then
        continue
      fi
      [[ ! -e "$file" ]] ||
        notes+=("$path: removed from the template; delete it when the project no longer needs it")
      continue
      ;;
    A) : >"$work/base" ;;
    *) template_version "$base" "$path" >"$work/base" ;;
  esac
  template_version "$target" "$path" >"$work/target"

  if [[ ! -e "$file" ]]; then
    if [[ "$status" == "A" ]]; then
      take "$path"
      added+=("$path")
    elif [[ "$base_ownership_known" -eq 1 ]] && ! grep -Fxq -- "$path" "$work/owned.base"; then
      take "$path"
      added+=("$path (newly owned by the template)")
    else
      notes+=("$path: changed in the template, but the project has no such file; left out")
    fi
  elif cmp -s "$file" "$work/target"; then
    # Same content already; a change of the executable bit still applies.
    if [[ "$mode_changed" -eq 1 ]]; then
      set_mode "$path"
      replaced+=("$path (file mode)")
    fi
  elif [[ "$status" != "A" && "$base_ownership_known" -eq 1 ]] && ! grep -Fxq -- "$path" "$work/owned.base"; then
    # Newly owned: the base version is not the template's to merge against.
    notes+=("$path: newly owned by the template, but the project has its own version; kept. Compare it with the template's, and replace it when the project does not need its own")
  elif [[ "$status" != "A" ]] && cmp -s "$file" "$work/base"; then
    take "$path"
    replaced+=("$path")
  elif merge "$path"; then
    [[ "$mode_changed" -eq 0 ]] || set_mode "$path"
    merged+=("$path")
  else
    [[ "$mode_changed" -eq 0 ]] || set_mode "$path"
    conflicts+=("$path")
  fi
done < <(template_git diff --no-renames --name-status "$base" "$target" -- "${specs[@]}")

# A file the template started to list under 'paths:' without changing it is
# not in the diff above; one that changed too was handled there.
if [[ "$base_ownership_known" -eq 1 ]]; then
  template_git diff --no-renames --name-only "$empty_tree" "$target" -- "${specs[@]}" | LC_ALL=C sort >"$work/owned.target"
  template_git diff --no-renames --name-only "$base" "$target" -- "${specs[@]}" | LC_ALL=C sort >"$work/changed"
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    file="$root/$path"
    if ! plain_path "$path"; then
      notes+=("$path: newly owned by the template, but is, or lies under, a symbolic link in the project; left unchanged")
      continue
    fi
    if [[ -e "$file" && ! -f "$file" ]]; then
      notes+=("$path: newly owned by the template, but is not a regular file in the project; left unchanged")
      continue
    fi
    template_version "$target" "$path" >"$work/target"
    if [[ ! -e "$file" ]]; then
      take "$path"
      added+=("$path (newly owned by the template)")
    elif ! cmp -s "$file" "$work/target"; then
      notes+=("$path: newly owned by the template, but the project has its own version; kept. Compare it with the template's, and replace it when the project does not need its own")
    fi
  done < <(LC_ALL=C comm -13 "$work/owned.base" "$work/owned.target" | LC_ALL=C comm -23 - "$work/changed")
fi

# Record the template the project now follows and the version it has, and
# the location chosen above.
mkdir -p "$(dirname "$config")"
[[ -f "$config" ]] || printf 'paths: %s\n' "$paths_value" >"$config"
# The version goes on the line after 'commit:'; a template without a release
# gives none, and a 'version:' line left from before is dropped.
{
  has_repository=0
  has_commit=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      repository:*)
        printf 'repository: %s\n' "$recorded_template"
        has_repository=1
        ;;
      commit:*)
        printf 'commit: %s\n' "$target"
        [[ -z "$target_version" ]] || printf 'version: %s\n' "$target_version"
        has_commit=1
        ;;
      version:*) ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <"$config"
  [[ "$has_repository" -eq 1 ]] || printf '\nrepository: %s\n' "$recorded_template"
  if [[ "$has_commit" -eq 0 ]]; then
    printf '\ncommit: %s\n' "$target"
    [[ -z "$target_version" ]] || printf 'version: %s\n' "$target_version"
  fi
} >"$work/config"
cp "$work/config" "$config$staged_suffix"
mv -f "$config$staged_suffix" "$config"

print_list() {
  local title="$1"

  shift
  [[ $# -gt 0 ]] || return 0
  echo "$title"
  printf '  %s\n' "$@"
}

print_list "Replaced (the project had not changed them):" ${replaced[@]+"${replaced[@]}"}
print_list "Merged with the project's changes:" ${merged[@]+"${merged[@]}"}
print_list "Added:" ${added[@]+"${added[@]}"}
print_list "Needs your attention:" ${notes[@]+"${notes[@]}"}
print_list "CONFLICTS, marked in the file with <<<<<<< and >>>>>>>:" ${conflicts[@]+"${conflicts[@]}"}
echo
echo "Recorded template commit ${target:0:7}${target_version:+ ($target_version)} in $config_relative."
echo "Nothing is committed. To undo, discard the changes with 'git checkout -- .' and"
echo "delete the files listed under 'Added'."
echo
if [[ "${#conflicts[@]}" -gt 0 ]]; then
  echo "Resolve the conflicts above, then:" >&2
else
  echo "Next:"
fi
echo "  ./scripts/verify.sh --all"
echo "  git add -A && git commit -m \"Sync workflow scripts with the template (${target_version:-${target:0:7}})\""
echo "  Push the branch and open a pull request."
[[ "${#conflicts[@]}" -eq 0 ]] || exit 1
