#!/usr/bin/env bash
case $0 in */*) bootstrap_dir=${0%/*} ;; *) if [ -f "$0" ]; then bootstrap_dir=.; else bootstrap_dir=$(command -v "$0" 2>/dev/null) && bootstrap_dir=${bootstrap_dir%/*} || bootstrap_dir=.; fi ;; esac; if [ -f "$bootstrap_dir/lib/bootstrap.sh" ]; then . "$bootstrap_dir/lib/bootstrap.sh"; elif [ "${BASH_VERSINFO:-0}" -lt 4 ]; then echo "ENVIRONMENT  Bash 4 or newer (this is ${BASH_VERSION:-not Bash}) — install Bash 4 or newer and put it first on PATH"; echo "Error: ${0##*/} needs Bash 4 or newer and did not find lib/bootstrap.sh; it stopped before it did anything." >&2; exit 78; fi

set -euo pipefail

# Makes a release of Agent Codeyard (Issue 549): the annotated tag
# v<version> on the current commit of main, and the GitHub Release with the
# notes GitHub generates from the pull requests since the previous release,
# plus an empty section "Action needed in projects" for the owner to fill in
# or delete. The owner runs it by hand, when the owner chooses.
#
# A template-only script: .agents/template.conf excludes it from 'paths:',
# so projects do not receive it. The tag is the version; there is no
# version file.

usage() {
  echo "Usage: $0 <version>"
  echo
  echo "Tags the current commit of main as v<version> and creates its GitHub Release."
  echo "<version> is MAJOR.MINOR.PATCH, with or without a leading 'v', and higher"
  echo "than the last release. The script refuses unless it runs on a clean 'main'"
  echo "(no uncommitted changes, no untracked files), 'main' is the same commit as"
  echo "origin/main, and the CI of that commit passed. It pushes the tag and nothing"
  echo "else. When the GitHub Release cannot be created, it deletes the tag again on"
  echo "origin and locally, so the same command can be run again."
  echo
  echo "While the major version is 0: MINOR for new or changed behaviour, PATCH for"
  echo "fixes only. Fill in 'Action needed in projects' in the release notes, or"
  echo "delete the section when a project needs to do nothing."
  exit 1
}

fail() {
  echo "Error: $*" >&2
  exit 1
}

version_pattern='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

[[ $# -eq 1 && "$1" != -* ]] || usage
version="v${1#v}"
[[ "$version" =~ $version_pattern ]] ||
  fail "'$1' is not a version: give MAJOR.MINOR.PATCH, such as 0.2.0, without leading zeros."

command -v gh >/dev/null 2>&1 || fail "the GitHub CLI 'gh' is not installed."
command -v jq >/dev/null 2>&1 || fail "jq is not installed."

root="$(git rev-parse --show-toplevel)" || fail "run it inside the template's repository."
cd "$root"

[[ "$(git branch --show-current)" == "main" ]] ||
  fail "a release is made from 'main'; this is '$(git branch --show-current)'. Run: git switch main"
[[ -z "$(git status --porcelain)" ]] ||
  fail "there are uncommitted changes or untracked files. A release tags the commit of main as it is on GitHub."

git fetch --quiet --tags origin main ||
  fail "could not fetch 'main' and the tags from origin."
commit="$(git rev-parse HEAD)"
remote_commit="$(git rev-parse FETCH_HEAD)"
[[ "$commit" == "$remote_commit" ]] ||
  fail "'main' (${commit:0:7}) is not origin/main (${remote_commit:0:7}). Run: git pull --ff-only, or push what is missing through a pull request."

# The last release: the highest version among the tags that are versions.
last=""
while IFS= read -r tag; do
  [[ "$tag" =~ $version_pattern ]] && last="$tag"
done < <(git tag -l --sort=v:refname 'v*')
# higher <a> <b>: succeeds when version <a> is higher than version <b>.
higher() {
  local -a a b
  local i

  IFS=. read -r -a a <<<"${1#v}"
  IFS=. read -r -a b <<<"${2#v}"
  for i in 0 1 2; do
    if ((10#${a[i]} > 10#${b[i]})); then return 0; fi
    if ((10#${a[i]} < 10#${b[i]})); then return 1; fi
  done
  return 1
}
if [[ -n "$last" ]]; then
  higher "$version" "$last" || fail "$version is not higher than the last release, $last."
fi
! git rev-parse --verify --quiet "refs/tags/$version" >/dev/null ||
  fail "the tag $version exists already."

# The CI of the commit: every check run completed, at least one, and none
# with a conclusion other than success, neutral, or skipped.
checks="$(gh api "repos/{owner}/{repo}/commits/$commit/check-runs?per_page=100" --paginate \
  --jq '.check_runs[] | [.name, .status, (.conclusion // "")] | @tsv')" ||
  fail "could not read the CI of ${commit:0:7} on GitHub."
[[ -n "$checks" ]] || fail "commit ${commit:0:7} has no CI result on GitHub; wait for its CI to run."
not_passed=()
while IFS=$'\t' read -r name status conclusion; do
  [[ -n "$name" ]] || continue
  if [[ "$status" != "completed" ]]; then
    not_passed+=("$name: $status")
  elif [[ "$conclusion" != "success" && "$conclusion" != "neutral" && "$conclusion" != "skipped" ]]; then
    not_passed+=("$name: $conclusion")
  fi
done <<<"$checks"
if [[ "${#not_passed[@]}" -gt 0 ]]; then
  echo "The CI of ${commit:0:7} did not pass:" >&2
  printf '  %s\n' "${not_passed[@]}" >&2
  fail "a release needs a commit whose CI passed."
fi

# The notes: those GitHub generates from the pull requests since the last
# release, and the section for the action a project must take.
work="$(mktemp -d "${TMPDIR:-/tmp}/release.XXXXXX")"
trap 'rm -rf "$work"' EXIT
notes_args=(-f "tag_name=$version" -f "target_commitish=$commit")
[[ -z "$last" ]] || notes_args+=(-f "previous_tag_name=$last")
gh api --method POST "repos/{owner}/{repo}/releases/generate-notes" "${notes_args[@]}" --jq '.body' >"$work/generated" ||
  fail "could not generate the release notes on GitHub."
{
  cat "$work/generated"
  printf '\n## Action needed in projects\n\n'
  printf '<!-- What a project must do after ./scripts/sync-template.sh takes this release: a new required file, a changed setting, a renamed script. Delete this section when nothing is needed. -->\n'
} >"$work/notes"

git tag -a "$version" -m "Agent Codeyard $version" "$commit"
git push --quiet origin "refs/tags/$version" || {
  git tag -d "$version" >/dev/null
  fail "could not push the tag $version; the local tag is removed again."
}
if ! gh release create "$version" --verify-tag --title "Agent Codeyard $version" --notes-file "$work/notes" >"$work/release"; then
  # A tag without its GitHub Release is no release: take the tag back, so the
  # same version can be released again and the next notes do not start at it.
  git tag -d "$version" >/dev/null || true
  git push --quiet --delete origin "refs/tags/$version" ||
    fail "the GitHub Release of $version was not created, and the tag $version could not be deleted on origin (the local tag is deleted): no release was made. Delete it with: git push --delete origin refs/tags/$version, then run the same command again: ./scripts/release.sh ${version#v}"
  fail "the GitHub Release of $version was not created, so the tag $version is deleted again: no release was made. Run the same command again: ./scripts/release.sh ${version#v}"
fi

echo "Released Agent Codeyard $version (${commit:0:7})${last:+, after $last}."
release_url="$(tail -n 1 "$work/release")"
echo "Release: $release_url"
# gh release edit has no editor: without --notes or --notes-file it changes
# nothing (Issue 553). The notes are edited on the release's edit page, or
# in a file outside the checkout, which a file in it would make dirty.
echo "Fill in 'Action needed in projects' in its notes, or delete the section:"
if [[ "$release_url" == */releases/tag/"$version" ]]; then
  echo "  on GitHub: ${release_url%/releases/tag/*}/releases/edit/$version"
else
  echo "  on GitHub: the button 'Edit' of the release"
fi
echo "  or in a terminal, with the file outside the checkout (a file in it leaves main dirty and the next release refuses):"
# shellcheck disable=SC2016 # printed for the owner to run, not expanded here
notes_file='"${TMPDIR:-/tmp}/notes-'"$version"'.md"'
echo "    gh release view $version --json body -q .body > $notes_file"
echo "    then edit that file, and:"
echo "    gh release edit $version --notes-file $notes_file"
