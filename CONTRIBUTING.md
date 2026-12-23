# Contributing

pierless is a small set of shell scripts. Keeping it small is the point. The bar for a change: it makes a deploy safer, or the tool simpler.

An agent reads `AGENTS.md` first for the short version of this file. The system and deploy-flow diagrams live in `docs/architecture.md`.

## The runbook for a change

1. **Branch** from `main`. Name it for the outcome, not the file.
2. **Say what changes for the person running it** in one sentence before you write code. If you cannot, the change is not ready.
3. **Write the test first**, in `tests/`. Tests spawn the real script with a temp repo and stubbed `launchctl`/`gh`; they never reimplement a script's logic. A gate change gets a refuse case and an allow case.
4. **Run the local checks**: `make hooks` once per clone installs the pre-commit hooks, then `make check` runs those same hooks, actionlint and the tests, and `make coverage` adds coverage at CI's 100 percent total bar. The 90 percent changed-lines bar needs a pull request's base, so only CI runs it.
5. **Open the PR** with the template filled in: what changes for the operator, what does not change, how to undo it.
6. **CI must be green** on every check before merge. Nothing is merged with a check skipped.
7. **No release labels, no version bumps in PRs.** The release workflow picks the version after the merge; a PR never carries release metadata.

## What CI runs

Every check runs in parallel on each PR; a typical run finishes in under two minutes.

| Check | Runs on | Blocks merge |
| --- | --- | --- |
| checks: the pre-commit hooks (shellcheck at `--severity=error`, markdown lint, zizmor over every workflow file), then pinact verifies every `uses:` is pinned, then gitleaks over the whole history, Spillproof over the commits the change adds (the general leak rules only) and actionlint over every workflow file | Linux | yes |
| tests: gate, deploy script, installer dry-run, workflow shape; it also renders the launchd definition and lints it | macOS | yes |
| coverage: the Linux run of the same suite under bash line tracing (a failing test fails it), total lines at 100 percent, changed lines at or above 90 percent on a pull request, badge published on main | Linux | yes |
| readme: readmerlin over the README and every docs page; it runs the count-source commands in `readmerlin.json` too, so a stale badge fails the same way a broken link does | Linux | yes |
| `ci` gate: passes only when every check above reports success | Linux | yes, and it is the only check merge asks for |

The checks above feed the gate, which fails on any one of them that is red, skipped or cancelled. That is why the branch rule names one context and not the whole list: a check added later is covered the moment it is wired into the gate's `needs:`, and `tests/workflow.test.sh` fails if one is left out.

The hooks in that first row are the ones your own commit runs, read from `.pre-commit-config.yaml`: there is no second list to keep in step. actionlint stays a CI-only step: ci.yml downloads one pinned, checksum-verified binary for it, which is cheaper than a Go build in every contributor's hook cache.

The macOS leg is the only one that touches launchd, and only in dry-run. Nothing in CI registers a runner or talks to a real repo.

Two workflows sit outside the gate. `readme-check.yml` runs the same readmerlin check once a week, to catch a link that broke with no push here. `dependabot-auto-merge.yml` arms `gh pr merge --auto --rebase` on every Dependabot pull request; the `ci` gate above still has to pass before GitHub merges anything, so this only removes the wait for a human to click merge on a routine action bump.

## Test plan a change must satisfy

| Area | Must be covered |
| --- | --- |
| Gate | allow on the exact workflow, branch, event, job and repository; refuse on each mismatch and on each missing variable; refuse on a branch named with the allowed branch as a prefix |
| Deploy script | fast-forward, diverged, dirty tree parked, stranded branch healed, hook failure exits non-zero after the remaining hooks run, second run waits on the lock |
| Hooks | install only where a manifest changed; load a new daemon definition; unload one renamed to disabled; the runner's own definition is never reloaded from inside a deploy |
| Installer | dry-run creates nothing and prints every action with the token redacted; checksum mismatch refuses; verify step fails when the gate on disk differs from the repo copy |
| Workflow | the queue never cancels a running deploy; the failure command runs once; the recovery command runs only after a run that reports deployed: a real pull, or a run that finishes unfinished hooks |

## Rules that keep it small

- The gate makes no network calls and runs no external command beyond bash builtins. It has no timeout, so it must finish on its own.
- No new runtime dependencies. bash, git, gh, and the GitHub runner, nothing else.
- Every machine-specific value comes from the config file or the environment. Nothing in the code names a person, a channel, or a host.
- A comment explains why, never what. If the what needs a comment, the code is wrong.

## Scorecard alerts accepted on purpose

The owner decided on 2026-11-03 to accept three OpenSSF Scorecard code-scanning alerts. pierless has one maintainer, so a later audit does not need to file these again.

- **Code-Review: won't fix.** The repository has one owner and a required approval cannot come from the author, so it would block every merge, auto-merge included. The main ruleset already requires the `ci` check and linear history.
- **Branch-Protection: false positive.** Scorecard reads classic branch protection. This repository uses a ruleset instead.
- **Fuzzing: won't fix.** No fuzz harness exists. Building one is a separate project and gets its own ticket.

## Reporting a problem

Open an issue with the failing step's output from the GitHub run and the output of `pierless status`. Never paste anything from your `.env`.

## Releasing

pierless is not a package. There is no npm or PyPI publish step: the action is installed straight from this repo, and a consumer's `uses: oficiallyAkshay/pierless@v1` follows a floating major tag, not a registry.

Each merge to `main` that changes what a consumer runs (`action.yml`, `bin/`, `templates/` or `examples/` since the newest `v1.Y.Z` tag) is released by `.github/workflows/release.yml` with the next patch number; a merge of only docs, tests, the CHANGELOG or `.github/` makes no release. `scripts/release/next-tag.sh` picks the version, and `tests/release.test.sh` pins the pick. A pushed `v1.Y.Z` tag still starts the same workflow, for a minor version.

The workflow runs the whole suite, cuts the GitHub release with the CHANGELOG lines added since the previous version tag (on a merge the release creates the tag), and only then moves the floating `v1` tag onto the new commit. Moving `v1` last means a commit that failed its own tests never becomes what every consumer's workflow pulls next. A re-run on a commit that already holds its tag makes nothing new and only moves `v1`.

## License

By contributing you agree your work is released under the MIT license in this repo.
