#!/usr/bin/env bash

set -euo pipefail

# scripts/release.sh (Issue 549), with a fake gh and a local origin: no real
# tag or release is ever made. It refuses an invalid version, one that is not
# higher than the last release, a branch other than main, changes to tracked
# files or an untracked file, a main that is not origin/main, and a commit
# whose CI did not pass; otherwise it pushes the annotated tag and creates the GitHub Release with
# the generated notes and the section "Action needed in projects". When the
# GitHub Release cannot be created, it deletes the tag on origin and locally,
# writes no file, and the same version can be released again.

# Run as on CI: without the user's global or system Git configuration.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="Release Test" GIT_AUTHOR_EMAIL="release-test@example.com"
export GIT_COMMITTER_NAME="Release Test" GIT_COMMITTER_EMAIL="release-test@example.com"

source_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$source_root/tests/lib-fakes.sh"
bash_path="$(command -v bash)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/release-test.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "release test failed: $*" >&2
  exit 1
}

# The fake gh: the check runs of a commit from MOCK_CHECKS (as the lines its
# --jq gives), the generated notes, and the release, each call logged.
bin="$tmp/bin"
mkdir -p "$bin"
gh_log="$tmp/gh.log"
cat >"$bin/gh" <<FAKE
#!$bash_path
printf '%s\n' "\$*" >>"$gh_log"
case "\$1 \$2" in
  "api repos/{owner}/{repo}/commits/"*)
    [[ -z "\${MOCK_CHECKS_FAIL:-}" ]] || exit 1
    printf '%b' "\${MOCK_CHECKS-ci\tcompleted\tsuccess\n}"
    ;;
  "api --method")
    printf '## What'"'"'s Changed\n* A change by @someone in #1\n'
    ;;
  "release create")
    [[ -z "\${MOCK_RELEASE_FAIL:-}" ]] || { echo "HTTP 422: release creation failed" >&2; exit 1; }
    tag="\$3"
    while [[ \$# -gt 0 ]]; do
      if [[ "\$1" == "--notes-file" ]]; then cp "\$2" "$tmp/notes"; fi
      shift
    done
    echo "https://github.com/owner/codeyard/releases/tag/\$tag"
    ;;
  "release view")
    printf '## What'"'"'s Changed\n\n## Action needed in projects\n'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 97 ;;
esac
FAKE
chmod +x "$bin/gh"

origin="$tmp/origin.git"
git init -q --bare -b main "$origin"
repo="$tmp/repo"
git clone -q "$origin" "$repo" 2>/dev/null
git -C "$repo" switch -q -c main 2>/dev/null || true
echo "one" >"$repo/file.txt"
git -C "$repo" add file.txt
git -C "$repo" commit -qm "One"
git -C "$repo" push -q origin main

release() {
  : >"$gh_log"
  rm -f "$tmp/notes"
  (cd "$repo" && PATH="$bin:$ISOLATED_PATH" "$source_root/scripts/release.sh" "$@") >"$tmp/out" 2>&1
}

# expect_refusal <message> <version>: the release fails with <message>, and
# no tag and no GitHub Release are made.
expect_refusal() {
  local message="$1"
  local tags_before

  shift
  tags_before="$(git -C "$origin" tag -l; git -C "$repo" tag -l)"
  if release "$@"; then
    cat "$tmp/out" >&2
    fail "a release that should fail with '$message' succeeded"
  fi
  grep -Fq -- "$message" "$tmp/out" || { cat "$tmp/out" >&2; fail "the refusal does not say '$message'"; }
  if grep -q '^release create' "$gh_log"; then fail "a refused release created a GitHub Release ($message)"; fi
  [[ "$(git -C "$origin" tag -l; git -C "$repo" tag -l)" == "$tags_before" ]] || fail "a refused release made a tag ($message)"
}

expect_refusal "is not a version" 1.2
expect_refusal "is not a version" 01.2.0
expect_refusal "is not a version" 0.1.0-rc1

# Only on main, without changes, the same commit as origin/main.
git -C "$repo" switch -q -c other
expect_refusal "a release is made from 'main'" 0.1.0
git -C "$repo" switch -q main
echo "changed" >"$repo/file.txt"
expect_refusal "uncommitted changes" 0.1.0
git -C "$repo" checkout -q -- file.txt
echo "untracked" >"$repo/untracked.txt"
expect_refusal "uncommitted changes" 0.1.0
rm "$repo/untracked.txt"
echo "local" >"$repo/local.txt"
git -C "$repo" add local.txt
git -C "$repo" commit -qm "Not pushed"
expect_refusal "is not origin/main" 0.1.0
git -C "$repo" reset -q --hard origin/main
other_clone="$tmp/other"
git clone -q "$origin" "$other_clone" 2>/dev/null
echo "newer" >"$other_clone/newer.txt"
git -C "$other_clone" add newer.txt
git -C "$other_clone" commit -qm "Newer on GitHub"
git -C "$other_clone" push -q origin main
expect_refusal "is not origin/main" 0.1.0
git -C "$repo" pull -q --ff-only origin main

# The CI of the commit: failed, still running, absent, or unreadable.
MOCK_CHECKS='ci\tcompleted\tsuccess\nguardrails\tcompleted\tfailure\n' expect_refusal "guardrails: failure" 0.1.0
MOCK_CHECKS='ci\tin_progress\t\n' expect_refusal "ci: in_progress" 0.1.0
MOCK_CHECKS='' expect_refusal "has no CI result" 0.1.0
MOCK_CHECKS_FAIL=1 expect_refusal "could not read the CI" 0.1.0
commit="$(git -C "$repo" rev-parse HEAD)"
grep -Fq "api repos/{owner}/{repo}/commits/$commit/check-runs" "$gh_log" || fail "the CI was not read for the commit of main: $(cat "$gh_log")"

# The first release: the annotated tag on origin, and the GitHub Release with
# the generated notes and the empty section for the projects.
MOCK_CHECKS='ci\tcompleted\tsuccess\npages\tcompleted\tskipped\n' release 0.1.0 || { cat "$tmp/out" >&2; fail "the first release failed"; }
[[ "$(git -C "$origin" cat-file -t v0.1.0)" == "tag" ]] || fail "v0.1.0 is not an annotated tag on origin"
[[ "$(git -C "$origin" rev-parse v0.1.0^{commit})" == "$commit" ]] || fail "v0.1.0 does not tag the commit of main"
[[ "$(git -C "$origin" for-each-ref --format='%(refname)' | LC_ALL=C sort | paste -sd ' ' -)" == "refs/heads/main refs/tags/v0.1.0" ]] ||
  fail "the release pushed more than its tag: $(git -C "$origin" for-each-ref)"
grep -Eq '^api --method POST repos/\{owner\}/\{repo\}/releases/generate-notes -f tag_name=v0.1.0 -f target_commitish='"$commit"' --jq \.body$' "$gh_log" ||
  fail "the notes of the first release were not generated as expected: $(cat "$gh_log")"
grep -Eq '^release create v0.1.0 --verify-tag --title Agent Codeyard v0.1.0 --notes-file ' "$gh_log" || fail "the GitHub Release was not created: $(cat "$gh_log")"
grep -Fqx "* A change by @someone in #1" "$tmp/notes" && grep -Fqx "## Action needed in projects" "$tmp/notes" ||
  fail "the release notes lack the generated part or the section for the projects: $(cat "$tmp/notes")"
grep -Fq "Released Agent Codeyard v0.1.0" "$tmp/out" || fail "the release was not reported: $(cat "$tmp/out")"
# The step to fill in the notes works (Issue 553): the edit page of the
# release, or gh release view / edit --notes-file with a file outside the
# checkout; never 'gh release edit' alone, which changes nothing.
grep -Fqx "  on GitHub: https://github.com/owner/codeyard/releases/edit/v0.1.0" "$tmp/out" ||
  fail "the edit page of the release is not printed: $(cat "$tmp/out")"
grep -Fqx '    gh release view v0.1.0 --json body -q .body > "${TMPDIR:-/tmp}/notes-v0.1.0.md"' "$tmp/out" &&
  grep -Fqx '    gh release edit v0.1.0 --notes-file "${TMPDIR:-/tmp}/notes-v0.1.0.md"' "$tmp/out" ||
  fail "the terminal commands to edit the notes are not printed: $(cat "$tmp/out")"
! grep -Eq 'gh release edit v0\.1\.0 *$' "$tmp/out" || fail "release.sh still prints 'gh release edit' alone: $(cat "$tmp/out")"
# The printed commands work: the file lies outside the checkout.
notes_cmd="$(sed -n 's/^    \(gh release view .*\)$/\1/p' "$tmp/out")"
(cd "$repo" && TMPDIR="$tmp" PATH="$bin:$ISOLATED_PATH" bash -c "$notes_cmd") || fail "the printed gh release view command failed"
[[ -f "$tmp/notes-v0.1.0.md" && -z "$(git -C "$repo" status --porcelain)" ]] || fail "the printed command did not write the notes outside the checkout"

# A version not higher than the last release; then the next one, whose notes
# start after it.
expect_refusal "is not higher than the last release, v0.1.0" 0.1.0
expect_refusal "is not higher than the last release, v0.1.0" v0.0.9
echo "two" >"$repo/file.txt"
git -C "$repo" commit -qam "Two"
git -C "$repo" push -q origin main
git -C "$repo" tag v0.10.0-beta # not a release: ignored as the last one

# The GitHub Release fails after the tag was pushed: the tag is deleted on
# origin and locally, no file is left in the checkout, and the same version
# is released on the next run.
if MOCK_RELEASE_FAIL=1 release 0.2.0; then cat "$tmp/out" >&2; fail "a release whose GitHub Release failed succeeded"; fi
grep -Fq "no release was made" "$tmp/out" || { cat "$tmp/out" >&2; fail "the failure does not say that no release was made"; }
grep -q '^release create v0.2.0 ' "$gh_log" || fail "the failing GitHub Release was not attempted: $(cat "$gh_log")"
grep -Fq "./scripts/release.sh 0.2.0" "$tmp/out" || fail "the failure does not say to run the same command again: $(cat "$tmp/out")"
! git -C "$origin" rev-parse --verify --quiet refs/tags/v0.2.0 >/dev/null || fail "a failed GitHub Release left the tag v0.2.0 on origin"
! git -C "$repo" rev-parse --verify --quiet refs/tags/v0.2.0 >/dev/null || fail "a failed GitHub Release left the tag v0.2.0 in the checkout"
[[ -z "$(git -C "$repo" status --porcelain)" ]] || fail "a failed GitHub Release left a file in the checkout: $(git -C "$repo" status --porcelain)"
# When origin refuses to delete the tag, the script says so and prints the
# command; after that command the same version is released.
printf '#!%s\nwhile read -r old new ref; do [[ "$new" != 0000000000000000000000000000000000000000 ]] || exit 1; done\n' "$bash_path" >"$origin/hooks/pre-receive"
chmod +x "$origin/hooks/pre-receive"
if MOCK_RELEASE_FAIL=1 release 0.2.0; then cat "$tmp/out" >&2; fail "a release whose GitHub Release failed succeeded"; fi
grep -Fq "could not be deleted on origin" "$tmp/out" && grep -Fq "git push --delete origin refs/tags/v0.2.0" "$tmp/out" ||
  { cat "$tmp/out" >&2; fail "the failure does not report the tag left on origin with the command to delete it"; }
! git -C "$repo" rev-parse --verify --quiet refs/tags/v0.2.0 >/dev/null || fail "the local tag v0.2.0 was not deleted"
[[ -z "$(git -C "$repo" status --porcelain)" ]] || fail "a failed GitHub Release left a file in the checkout: $(git -C "$repo" status --porcelain)"
rm "$origin/hooks/pre-receive"
git -C "$repo" push -q --delete origin refs/tags/v0.2.0
release 0.2.0 || { cat "$tmp/out" >&2; fail "the second release failed"; }
grep -Fq -- "-f previous_tag_name=v0.1.0" "$gh_log" || fail "the notes of the second release do not start after v0.1.0: $(cat "$gh_log")"
[[ "$(git -C "$origin" rev-parse v0.2.0^{commit})" == "$(git -C "$repo" rev-parse HEAD)" ]] || fail "v0.2.0 was not pushed"
git -C "$repo" tag -d v0.10.0-beta >/dev/null
echo "three" >"$repo/file.txt"
git -C "$repo" commit -qam "Three"
git -C "$repo" push -q origin main
release 0.10.0 || { cat "$tmp/out" >&2; fail "0.10.0 was not taken as higher than 0.2.0"; }

echo "release tests passed"
