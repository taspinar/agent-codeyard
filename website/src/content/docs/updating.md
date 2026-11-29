---
title: "Updating an Agent Codeyard project"
description: "Take over template changes in a project that started from the template, while keeping your project settings: sync, check, verify, commit and open a pull request."
order: 8
---

This page is for a project that was created from Agent Codeyard with `gh repo create --template`, or that adopted it. `sync-template.sh` is not the way to adopt it: an existing repository that did not start from the template adopts the workflow first, as <a href="#adopting">Adopting Agent Codeyard in an existing repository</a> describes, and syncs afterwards.

<a id="update-an-existing-project"></a>

## Update the project

A repository created from the template does not receive later improvements of the workflow. Bringing them over is five steps, from your repository, with no uncommitted changes:

1. **Sync.** Run the script. It takes the latest release of Agent Codeyard. On `main` it first creates a branch; on another branch it works there, so start from `main` to keep the update apart from other work.

   ```
   ./scripts/sync-template.sh
   ```

2. **Check.** Read what it reports: the old and the new version, the release notes of every release in between (with what your project must do under "Action needed in projects"), the files it replaced, merged, added or left alone, and any conflict. Resolve each conflict (<a href="#a-conflict">an example</a> follows).
3. **Verify.** Run `./scripts/verify.sh --all`, so that the workflow's own tests run too.
4. **Commit** the update on its branch.
5. **Open a pull request** and merge it like any other change.

It updates only the files that belong to the template, and never commits or pushes. Your code, your plan, and your own checks are not touched.

<a id="sync"></a>
<a id="keeping-a-project-up-to-date"></a>

## Which files it changes

- It touches only the files listed under `paths:` in [`.agents/template.conf`](https://github.com/taspinar/agent-codeyard/blob/main/.agents/template.conf): the workflow scripts, prompts, policies, schemas, the CI and guardrails workflows, and the workflow documentation. Your code, your requirements, your roadmap, and your `scripts/verify.conf` stay yours. `LICENSE` stays yours too.
- A file you did not change is replaced. A file both sides changed is merged, and a conflict is left in the file and reported. A file the template removed is reported, never deleted.
- Newly owned files are copied only when absent or safely matched; local content is protected.
- To keep a listed file as your own, add `:(exclude)<path>` to the list.

What each file in the repository is for is in the [project map](https://github.com/taspinar/agent-codeyard/blob/main/docs/project-map.md).

## Releases

Agent Codeyard has version numbers `vMAJOR.MINOR.PATCH`, starting at `v0.1.0`. While the major version is 0, MINOR rises for new or changed behaviour and PATCH for fixes only. A version is a Git tag with a [GitHub Release](https://github.com/taspinar/agent-codeyard/releases); the owner of the template makes one by hand with `./scripts/release.sh <version>`, when the CI of `main` passed, not on every merge.

- `./scripts/sync-template.sh` takes the latest release. `--to v0.2.0` takes that release, `--to main` the newest commit. A template without releases is synced from its default branch, as before.
- The sync writes `version:` next to `commit:` in `.agents/template.conf`: `v0.2.0` on a release, `v0.2.0+3` three commits after it. `./scripts/doctor.sh` shows it.
- It prints `Agent Codeyard v0.1.0 → v0.2.0` and links the notes of each release in between.

## Versions and conflicts

Work on a branch and inspect the listed template commits. `--from <commit>` chooses a known starting version, `--to <version-or-ref>` a target, and `--template <url-or-path>` another source: a URL, such as a fork, is recorded for the next sync, while a local clone is only read from, and the URL already recorded stays. Without a recorded version, the script compares files to historical template versions; an ambiguous match stops for your `--from` choice, with the oldest the safe choice. It records the new version in `.agents/template.conf`.

A conflict exits with status 1 and leaves the conflict for you to resolve. Review the result, resolve conflicts, run `./scripts/verify.sh --all`, commit and open a pull request.

<a id="a-conflict"></a>

### A conflict, and the next step

**Example.** `.agents/agents.conf` belongs to the template's files. Say you changed the `reviewer` line to another model, and the template changed the same line. Both sides changed the file, so the script merges it, marks the conflict in the file, reports it, and exits with status 1.

Next step: open `.agents/agents.conf`, keep the line you want between the conflict markers, and remove the markers. Then run `./scripts/verify.sh --all`, commit, and open the pull request. To keep a file as your own for every later sync instead, add `:(exclude)<path>` for it to `paths:`.

See [Taking over template changes](https://github.com/taspinar/agent-codeyard/blob/main/docs/development.md#taking-over-template-changes) for the full merge table and version-selection rules.
