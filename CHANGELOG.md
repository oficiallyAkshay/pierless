# Changelog

One line per merged change, newest first. No version numbers here. Release notes are the '- ' lines a version adds to this file, so add a new line and never reword or move an old one.

- A due job in `drain` mode gets the signal named in the job file and is not ended: it finishes its work on the old code, and launchd starts it again on the new code. A later deploy during the drain sends no second signal; only a drain older than `drain.seconds` ends the job with `kickstart -k`. A drain job that is not running is started. docs/jobs.md shows how a job handles the signal, in shell and in Node.
- A repository can list its launchd jobs in `.pierless/jobs.json`: the paths each job loads, how it restarts (`restart` or `drain` with a signal), and how its running commit is read. A deploy checks the file right after the pull and stops before any hook or restart when it is wrong, naming the job and the reason; a repository without the file deploys as before. `pierless plan <old> <new>` prints what a deploy between two commits would do to each job. The guide is docs/jobs.md and the schema docs/jobs.schema.json.
- The README says `bin/pierless dry-run` previews the install, and says the runner starts at login, so a Mac with no one at it needs automatic login; the deploy script's header lists every output, from_sha and to_sha included, and CONTRIBUTING drops its stale size claim.
- The README check runs inside the required ci gate, so a red README blocks the merge; its own workflow keeps only the weekly run. The README and the example deploy workflow pin v1.0.2, and a test fails when either pin is not the newest release; a change that only moves that pin makes no release.
- A deploy whose branch is missing on origin is refused with `origin/<branch> not found` (exit 64) instead of a diverged report. The deploy log and the runner log, once past 5 MB, keep one old copy and start again (rerun the installer so the runner's .env names its log). The worktree prune asks GitHub for merged pull requests once per run, not once per worktree. Every default lives in bin/defaults.sh and deploy.sh: the action's inputs have none of their own, and it reads the log path and state folder from deploy.sh's new log_path and state_dir outputs.
- A rerun of the installer waits for launchd to drop the old runner before it starts it again, instead of failing with "Bootstrap failed: 5", and registers again when GitHub no longer lists the runner. Status names a runner that GitHub dropped, gives the fix and exits non-zero. The installer deletes the runner archive after a good unpack.
- The test suite runs its files in parallel on every core, and a file that fails after printing a skip line now fails the run. Deploy tests no longer leak a stubbed sleep into later tests, build their git repos once per run, and set the lock wait limit and poll interval (two new test-only settings) instead of looping for real.
- Each merge that changes the action, its scripts, its templates or its examples is released at once with the next patch number, and v1 moves to it; the first such release holds the ref-lock fetch retry and the unload wait.
- The gate hook and its settings live only in the runner's .env, which the runner loads on a launchd start and a hand start alike; the plist no longer carries a second copy. Status no longer shows a last-refusal line, because the runner writes the gate's refusal only to the job's log on GitHub.
- A deploy whose fetch loses a ref-lock race to another fetch of the same repo fetches once more instead of failing, and a changed plist of a running job waits for launchd to drop the old job before bootstrapping it.
- A deploy whose lock folder has no parent no longer waits ten minutes and blames another deploy: the default parent is created, and a custom lock_dir with a missing parent is refused at once with its path. Eight docs and comments now say what the code does.
- CI publishes only the coverage numbers file the README badge reads: the hand-drawn coverage image and its script are gone.
- A dry run on a checkout left on a merged branch plans the switch back and the deploy the real run does, not a refusal: both runs take their verdict from one function.
- A cancelled or timed-out deploy runs on_failure with a reason that says so, a setup refusal is the alert's reason instead of an earlier run's log line, and the example deploy job has a 30-minute limit.
- A deploy that resumes unfinished hooks restarts the kick daemons before it reports a deploy, and a first deploy saves its pre-pull marker before any hook runs, so one killed inside a hook runs its hooks again.
- Two deploys that wait on one stale lock can no longer both take it: removal runs under a second lock and checks the owner again first.
- A pulled deploy logs the commit it left and the commit it reached, and the architecture doc says how to roll back.
- A dry run changes nothing and prints one plan line per step.
- The action's state directory defaults to the real home folder, and a deploy leaves the checkout clean.
- The action carries Marketplace branding (an icon and a colour) in action.yml.
- A deploy whose hook failed is retried by every later run until the hook passes: the hook marker moves only when no hook failed, and on_recovery fires on the run that passes.
- The npm and PyPI packages are dropped before either was ever published: the action is installed from this repo only, and the floating tag a consumer's `uses:` follows is `v1`.
- The same pre-commit hooks run locally and in CI from one config: secrets, shellcheck, markdown lint. CI also scans the whole history for secrets and lints the workflows.
- The runtime-tools, inbound-ports and secrets-to-rotate claims are proven by a test on every run and their badges are written from that proof, not typed by hand.
- The project is pierless, formerly gangplank: the command, every PIERLESS_ variable, the state dir ~/.pierless, the runner label and the launchd label pierless.runner change with it; an existing runner is uninstalled with the old copy and installed again with this one.
- The coverage badge reads the published number through the badge service (the old link pointed one folder too high and never rendered), and the zero-is-good badges carry a colour each instead of one grey.
- A plist whose log path plutil cannot read gets its log folder from the fallback reader on macOS 14 too; plutil there prints its error on stdout, and only its exit status is trusted now.
- A stale lock with no pid file is aged correctly on Linux too; the old stat call read the mount point there and aborted the deploy.
- Tests for every parking, restore, resume and log-dir path in deploy.sh; the coverage checker's --list-uncovered prints the changed lines a PR still misses.
- The code: gate, deploy step as a composite action, installer, CLI, tests, CI and coverage config.
- The deploy hook plist step creates a plist's StandardOutPath/StandardErrorPath directories before bootstrapping it.
- Hook and prune runs resume from the last completed SHA after a crash, even on a run that pulls nothing new (PIERLESS_STATE_DIR/last-hooked-sha).
- Deploy only parks a dirty tree once it knows a fast-forward is happening, pops the stash back if that fast-forward then fails, and can run a PIERLESS_ON_PARK/on_park command once a parked deploy lands.
- Contribution runbook, CI and test plan, PR template.
- README with the system and deploy diagrams.
