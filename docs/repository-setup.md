# Repository Setup

This document lists the GitHub repository settings that should be
configured for every new project created from this template.

These settings are intentionally not all encoded in repository files,
because some GitHub settings and rulesets are not inherited
automatically when creating a new repository from a template.

**What GitHub enforces, and what the scripts only detect.** The workflow
scripts check and report: `check-guardrails.sh` flags a change that needs
the owner, the check `guardrails` shows it on the pull request, `doctor.sh`
warns when `main` has no required check, and no script of the workflow
merges a pull request. None of that stops a person,
or an agent that runs with your GitHub permissions, from merging. Only the
settings below do: a ruleset for `main`, a required status check, and, in a
team, required reviews.

How the workflow itself runs is not described here: the steps are in
[`docs/workflow.md`](workflow.md) and the commands in
[`docs/development.md`](development.md).

A new repository also holds the website of the template itself. Delete
`website/` and `.github/workflows/pages.yml`, and the template's macOS run,
the workflow `macos.yml` in `.github/workflows/`: they are not part of
your project. It also copies `LICENSE`, the MIT licence of the template:
keep it, replace it with the licence of your project, or remove it.
`sync-template.sh` never overwrites it.

The template's site is recognised by its marker file
`website/.codeyard-site`: the website check of `./scripts/verify.sh` and the
website steps of the CI run only where it exists, so a `website/` of your
own is left alone, and a project that keeps the template's site keeps the
marker.

**An existing repository that adopted the workflow** (`assess-repository.sh`
and `adopt-repository.sh`, "Adopting an existing repository" in
[`docs/development.md`](development.md)) gets none of the template's site,
licence, or CI workflows: its own CI stays, and the adoption only adds the
workflow's files. The settings below apply to it as well, with one
difference in section 4: its CI is the project's own.

------------------------------------------------------------------------

## 1. General repository settings

### Features

Enable:

-   Issues

Optional:

-   Projects

Disable unless explicitly needed:

-   Wiki
-   Discussions

------------------------------------------------------------------------

## 2. Pull Request settings

Go to:

**Settings → General → Pull Requests**

Recommended configuration:

-   Enable **Allow squash merging**
-   Disable **Allow merge commits**
-   Disable **Allow rebase merging**
-   Enable **Automatically delete head branches**

Why:

Feature branches may contain multiple implementation and review-fix
commits, while `main` stays clean with one logical commit per merged
feature.

Example:

``` text
feature/12-authentication

- implementation
- fix tests
- address reviewer findings
- fix edge case
```

After squash merge:

``` text
main

- Feature #12: authentication
```

------------------------------------------------------------------------

## 3. Protect the default branch

Go to:

**Settings → Rules → Rulesets → New branch ruleset**

Recommended name:

`Protect main`

Target:

-   Default branch

Enable:

-   Restrict deletions
-   Block force pushes
-   Require a pull request before merging

Do not require human approvals by default for single-developer projects.

Human approval can be added later for:

-   team projects
-   production-critical repositories
-   regulated environments
-   high-risk production deployments

### Code owners

`.github/CODEOWNERS` lists the paths that need the owner: the rules for
agents, the policies and the project's policy overrides under
`.agents/policy-overrides/`, the CI workflows and the project's CI setup
under `.github/actions/`, and the decision records. It ships
with the placeholder `@YOUR_GITHUB_USERNAME`. Replace it with your account,
or with a team; until then the file names nobody and has no effect.

The file takes effect only when the ruleset of `main` requires a review from
code owners. For one developer that would mean approving your own pull
requests, which GitHub does not allow, so leave that setting off and rely on
the merge approval gate of the workflow, which flags these paths in the
commit message and the pull request. In a team, turn it on.

------------------------------------------------------------------------

## 4. Required status checks

The template's CI runs `./scripts/verify.sh` in parallel jobs, one per group
of checks (in the template with `--all` on every push to `main`; on a pull
request, and in a project also on a push, the self-tests run only when a
workflow file changed, and by hand
with `workflow_dispatch`; see "Workflow self-tests" and "A parallel CI" in
[`docs/development.md`](development.md)). The required check is the
aggregate job `verify`, which passes only when every group job succeeded or
was not started because the job `scope` found nothing for it to run;
the jobs `scope`, `mapping`, and `group-<group>` are not required checks.
Add `verify` to the `main` ruleset as a required status
check: enable "Require status checks to pass" and add `verify`. GitHub lists a
check only after it ran once, so open a first pull request before adding it.

Without a required check a pull request can be merged while CI fails.
`./scripts/doctor.sh` warns when `main` has no such rule, and
`./scripts/publish-feature.sh` warns when it opens a pull request into a
branch without one, but only the ruleset refuses the merge.

A project that splits its CI into more jobs adds those checks as well.

### The check `guardrails`

The workflow `Guardrails` (`.github/workflows/guardrails.yml`) runs the merge
approval gate on every pull request, with the rules and scripts of the base
branch. Its job `Approval gate` reports the decision as a check named
`guardrails`, with the reasons in its summary
(`scripts/gate-pull-request.sh`):

| The pull request | `guardrails` shows | The job `Approval gate` |
| --- | --- | --- |
| changes nothing that only the owner may approve and carries no approval request | success, "No owner approval needed" | succeeds |
| carries an approval request that names its content tree, with or without a protected path | "Action required", "Owner approval required", with the protected paths, the reasons of the request, and the request | succeeds |
| changes a protected path without an approval request, such as a project's setup made by hand | "Action required", "Owner approval required", with the protected paths and the line "no approval request: a pull request made outside the feature workflow, such as a project's setup" | succeeds |
| carries an approval request that is malformed or names another content tree | failure, "Approval request refused", with the reason | fails |
| cannot be checked (the gate itself fails) | failure, "The merge approval gate could not run" | fails |

Any approval request makes the check `action_required`, not only a
protected path: `finish-feature.sh` also writes one when the review rated
the impact on the architecture as major, when the feature was committed
without a review, or for another reason it records, and the check then
waits for you as `finish-feature.sh` does. A protected change without a
request waits for you the same way: it comes from a pull request made by
hand, such as the setup of a new project, since `publish-feature.sh` pushes
no feature that changes a protected path without the request of its finish
commit.

"Owner approval required" is not a defect: it says the pull request waits
for you. A red failure is a defect of the pull request or the gate. The
workflow asks for `checks: write` to create the check, explicitly in its
file, so read-only default permissions (section 5) do not stand in its way.

Whether to require it: GitHub counts only success, neutral, and skipped as
a passing check, so a required `guardrails` refuses the merge of a pull
request that needs you while it shows "Owner approval required". You then merge such a pull
request only by bypassing the ruleset, which needs bypass rights and is
never an accident.

-   **Alone:** do not require it. Require `verify`, read the check, and merge
    a pull request that needs you after you reviewed it.
-   **In a team, or with an agent that may merge:** require `guardrails`
    next to `verify`, and give bypass rights only to the people who approve
    protected changes.

Do not require the job `Approval gate`: it succeeds when the owner's approval
is required. A project that required `guardrails` before this check existed
keeps that rule; it now means the check above.

An adopted repository keeps its own CI, and the adoption adds no CI
workflow: its required checks stay what they were. The project's commands
that CI runs are also the checks of `scripts/verify.conf`, so a feature runs
them before its commit. To make `verify.sh` the gate on GitHub as well, add
a step `./scripts/verify.sh` to the project's CI, in a reviewed change,
and require that job; `./scripts/verify.sh` runs the workflow self-tests
whenever a change touches a workflow file, and `./scripts/verify.sh --all`
in a run started by hand runs them regardless, as the template's `ci.yml`
does with `workflow_dispatch`. A known failure of the baseline fails that step too,
until it is fixed or accepted ("The baseline of an adopted project" in
[`docs/development.md`](development.md)).

Typical required checks:

-   lint
-   type-check
-   unit tests
-   integration tests
-   build

Example flow:

``` text
PR
→ GitHub Actions
→ required checks pass
→ merge allowed
```

Never configure a required check that is not actually produced by a
workflow, because this may block merges.

------------------------------------------------------------------------

## 5. GitHub Actions permissions

Go to:

**Settings → Actions → General**

Enable GitHub Actions.

Use the most restrictive default workflow permissions available.

Prefer read-only permissions by default.

Workflows that need write access should request it explicitly.

Example:

``` yaml
permissions:
  contents: read
```

A workflow that needs to comment on a pull request may instead use:

``` yaml
permissions:
  contents: read
  pull-requests: write
```

Follow the principle of least privilege.

------------------------------------------------------------------------

## 6. Security settings

Enable where available:

-   Dependency graph
-   Dependabot alerts
-   Dependabot security updates
-   Secret scanning
-   Push protection

Availability may depend on repository visibility and GitHub plan.

Never rely solely on GitHub secret scanning.

The repository must never contain:

-   `.env`
-   private keys
-   service account JSON files
-   API credentials
-   database passwords
-   production secrets

Only example configuration files should be committed.

Example:

`.env.example`

------------------------------------------------------------------------

## 7. Optional: GCP authentication

For projects deployed to Google Cloud, prefer:

``` text
GitHub Actions
→ OpenID Connect
→ Google Cloud Workload Identity Federation
→ GCP
```

Avoid storing long-lived GCP service account keys in GitHub Secrets
whenever Workload Identity Federation can be used instead.

Agents must not receive unnecessary production credentials.

------------------------------------------------------------------------

## 8. How work reaches `main`

Enable GitHub Issues: an Issue says what has to be done, and a pull request
that closes it is the record of review and integration. Nobody implements on
`main`; planning and every feature get their own branch and worktree, with
one writing agent per worktree.

``` text
GitHub Issue    what needs to be done, and its acceptance criteria
.agents/plans/  how a complex Issue will be implemented
Git history     what actually changed
Pull request    review, checks, and the decision to merge
```

A pull request references its Issue (`Closes #12`), carries the result of
the verification and of the independent review, and is merged by a person.
The steps in between, who acts in each, and what is recorded are in
[`docs/workflow.md`](workflow.md); the commands are in
[`docs/development.md`](development.md).

Agents are contributors, not authorities. CI remains the final technical
check, and a high-risk action needs explicit human approval; the rules are in
`AGENTS.md` and `.agents/policies/`.

------------------------------------------------------------------------

## 9. Optional: production deployment

For applications with production infrastructure, avoid direct deployment
from feature branches.

Recommended flow:

``` text
feature branch
    ↓
Pull Request
    ↓
CI
    ↓
merge to main
    ↓
deploy staging
    ↓
smoke tests
    ↓
production approval
    ↓
deploy production
```

For higher-risk systems, use GitHub Environments for production and
configure required approval before deployment.

------------------------------------------------------------------------

## 10. Optional: production database controls

Agents may:

-   create migration files
-   test migrations locally
-   test migrations in staging
-   generate rollback procedures

Agents must not autonomously:

-   run destructive production SQL
-   execute `DROP`, `TRUNCATE`, or unrestricted `DELETE`
-   change production Cloud SQL configuration
-   retrieve production database credentials
-   perform irreversible production migrations

Production database changes require explicit approval.

------------------------------------------------------------------------

## 11. Recommended repository checklist

Complete this checklist after creating a new repository from the
template.

### General

-   [ ] Repository created from template
-   [ ] `website/`, `.github/workflows/pages.yml`, and the workflow `macos.yml` deleted
-   [ ] The template's checks in `scripts/verify.conf` replaced with the project's own
-   [ ] `LICENSE` kept, replaced, or removed for your project
-   [ ] Correct visibility configured
-   [ ] Issues enabled

### Pull Requests

-   [ ] Squash merge enabled
-   [ ] Merge commits disabled
-   [ ] Rebase merge disabled
-   [ ] Automatically delete head branches enabled

### Branch protection

-   [ ] `main` ruleset created
-   [ ] Deletion of `main` blocked
-   [ ] Force pushes blocked
-   [ ] Pull Request required before merge
-   [ ] `@YOUR_GITHUB_USERNAME` replaced in `.github/CODEOWNERS`
-   [ ] In a team: code owner review required for the paths in `CODEOWNERS`

### CI

-   [ ] GitHub Actions enabled
-   [ ] Workflow permissions restricted
-   [ ] CI implemented
-   [ ] Required status checks configured after CI exists

### Security

-   [ ] Dependency graph enabled
-   [ ] Dependabot alerts enabled
-   [ ] Secret scanning enabled if available
-   [ ] Push protection enabled if available
-   [ ] Repository contains no secrets

### Deployment

If applicable:

-   [ ] Staging environment configured
-   [ ] Production environment configured
-   [ ] Production approval gate configured
-   [ ] GCP Workload Identity Federation configured
-   [ ] No long-lived GCP credentials stored unnecessarily

------------------------------------------------------------------------

## 12. Template repository specific setting

Only for the template repository itself:

Go to:

**Settings → General**

Enable:

-   **Template repository**

Repositories created from this template should normally not themselves
be marked as template repositories unless they are intentionally
intended to become new templates.

## 13. Template website: a rename or custom domain

These steps apply only when retaining the template's website. The template
has taken them once: the repository is now `taspinar/agent-codeyard`, and the
site is served from the custom domain `https://agentcodeyard.com` with the
base path `/`. The steps remain the procedure for a later change of the name
or the address. Configure product names,
repository URL, site origin and the default base path in `website/site.config.ts`. Internal navigation uses that base
path. The validation defaults in `website/check.sh` are separate.

For a repository rename, update the repository URL and default base path in
that file, use `BASE_PATH=/new-repository-name/` for local builds, and update
the website and repository links in `README.md`. Audit literal repository
links in the documentation content too: they link to source files, not through
the site's navigation helper. In `website/check.sh`, replace
the project base path (currently `/agent-codeyard/`) in the `for base in … /`
list with the new one, retaining `/`, and keep `default_site_url` in sync with
the site origin in `site.config.ts` (update it if the owner or domain changes).
Update the path in the check's usage comment and `website/validation.md`
too. Run `website/check.sh --build` to build, link-check and browser-test
the new project path and `/`. The Pages workflow gets its actual origin
and base path from `actions/configure-pages`; keep Settings → Pages set to
**GitHub Actions** and the Actions variable `PUBLISH_DOCUMENTATION=true`.

For a custom domain, set the local build environment to
`SITE_URL=https://docs.example.org BASE_PATH=/` (and update defaults in
`website/site.config.ts` if desired). In Settings → Pages, enter the
custom domain. Verify domain ownership in GitHub before pointing DNS at it.
At the DNS provider, a subdomain uses a DNS `CNAME` pointing to
`<owner>.github.io`, without the repository path; an apex uses GitHub's
published A/AAAA records or an ALIAS/ANAME as supported by the provider.
Use the current values in [GitHub's custom-domain instructions](https://docs.github.com/en/pages/configuring-a-custom-domain-for-your-github-pages-site/managing-a-custom-domain-for-your-github-pages-site).
After DNS validation and certificate provisioning, enable **Enforce HTTPS**.

A DNS `CNAME` record and a repository `CNAME` file are different. This site
publishes with a custom Actions workflow: GitHub ignores a `CNAME` file and
does not require one. If switching to branch-based publishing in the future,
the published root needs a `CNAME` containing only the domain; for an Astro
build that would come from `website/public/CNAME`. Do not add that file
as a substitute for the Pages setting with the current workflow.

Before publication, build and check the intended address locally:

```sh
cd website
SITE_URL=https://docs.example.org BASE_PATH=/ npm run build
./check.sh dist / https://docs.example.org
```

After the owner's merge, inspect the Documentation Actions run and open the
published address, a nested Docs page and its assets. CI checks both the
project path and `/`; it cannot prove DNS, the Pages account setting or the
future deployment before they exist.

## 14. Workflow profile

The workflow profile decides what a `low` and a `medium` feature cost
("Workflow profiles" in [`docs/development.md`](development.md)). The
template ships none. For a small project, a few features and one owner,
`profile: light` is the usual choice: documentation changes are committed
without a review, and a `medium` feature with only minor findings gets one
review and one triage. Prefer `standard` when the project deploys from CI.

Light pays off only when the later features stay off the high-risk paths,
which is what a skeleton feature does ("A skeleton feature" in
[`docs/development.md`](development.md)). The project planner suggests the
profile in the roadmap with its reason; you decide. Approving the planning
records the roadmap with the suggestion, and the line is written by a
feature, usually the skeleton feature, into the project's policy override:

```text
# .agents/policy-overrides/risk.conf
profile: light
```

The override is protected, so that feature needs your approval at the merge.
No script selects a profile for you.
