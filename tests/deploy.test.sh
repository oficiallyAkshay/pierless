#!/usr/bin/env bash
# tests/deploy.test.sh — bin/deploy.sh: pull, refuse, heal, hook failure and the cross-process lock.
#
# Each case copies a fresh bare "origin" repo, a "host" clone (the thing
# under deploy), and a "dev" clone used to push new commits from —
# entirely under a temp dir, torn down at process exit. The fixture and
# harness live in tests/deploy-fixture.sh.

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"
# shellcheck source=tests/deploy-fixture.sh
source "$HERE/deploy-fixture.sh"

# --- up to date ---
new_fixture
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "up to date: exits 0"
assert_contains "$DEPLOY_LOG" "up to date" "up to date: log says up to date"
assert_eq "false" "$(gh_output_value deployed)" "up to date: deployed=false"

# --- one new commit pulls ---
new_fixture
push_commit_from_dev "second commit"
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "one commit: exits 0"
assert_contains "$DEPLOY_LOG" "PULLED 1 commit(s)" "one commit: log says PULLED 1 commit(s)"
assert_eq "true" "$(gh_output_value deployed)" "one commit: deployed=true"
assert_eq "1" "$(gh_output_value commits)" "one commit: commits=1"

# --- a pull logs the SHA it left and the SHA it reached ---
new_fixture
from_sha="$(git -C "$HOST" rev-parse HEAD)"
push_commit_from_dev "sha trail commit"
run_deploy env
to_sha="$(git -C "$HOST" rev-parse HEAD)"
assert_contains "$DEPLOY_LOG" "PULLED 1 commit(s) PIERLESS_FROM_SHA=${from_sha} PIERLESS_TO_SHA=${to_sha}" "sha trail: PULLED line carries both SHAs"
assert_eq "$from_sha" "$(gh_output_value from_sha)" "sha trail: from_sha output is the SHA left"
assert_eq "$to_sha" "$(gh_output_value to_sha)" "sha trail: to_sha output is the SHA reached"

# --- dirty tracked file is parked, not re-applied, pull still happens ---
new_fixture
push_commit_from_dev "third commit"
echo "local edit" >> "$HOST/README.md"
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "dirty tree: exits 0"
assert_contains "$DEPLOY_LOG" "PARKED" "dirty tree: log says PARKED"
stash_list="$(git -C "$HOST" stash list)"
assert_contains "$stash_list" "pierless park" "dirty tree: stash list has pierless park entry"
readme_after="$(cat "$HOST/README.md")"
assert_not_contains "$readme_after" "local edit" "dirty tree: local edit not re-applied"
assert_contains "$readme_after" "third commit" "dirty tree: upstream commit still pulled"

# --- diverged host refuses, nothing pulled ---
new_fixture
push_commit_from_dev "origin-side commit"
(
  cd "$HOST" || exit 1
  echo "host only" >> README.md
  git add README.md
  git commit -q -m "host-only local commit"
)
before_head="$(git -C "$HOST" rev-parse HEAD)"
run_deploy env
assert_exit 4 "$DEPLOY_EXIT" "diverged: exits 4"
after_head="$(git -C "$HOST" rev-parse HEAD)"
assert_eq "$before_head" "$after_head" "diverged: HEAD unchanged, nothing pulled"

# --- stranded branch (merged+deleted upstream) is healed back to main ---
new_fixture
(
  cd "$DEV" || exit 1
  git checkout -q -b feature
  echo "feature work" >> README.md
  git add README.md
  git commit -q -m "feature commit"
  git push -q origin feature
)
(
  cd "$HOST" || exit 1
  git fetch -q origin feature
  git checkout -q feature
)
(
  cd "$DEV" || exit 1
  git checkout -q main
  git merge -q --squash feature
  git commit -q -m "squash-merge feature"
  git push -q origin main
  git push -q origin --delete feature
)
run_deploy env
current_branch="$(git -C "$HOST" symbolic-ref --short HEAD)"
assert_eq "main" "$current_branch" "stranded branch: host switched back to main"
assert_exit 0 "$DEPLOY_EXIT" "stranded branch: exits 0"

# --- stranded branch, but the checkout back to main itself fails ---------
new_fixture
(
  cd "$DEV" || exit 1
  git checkout -q -b feature2
  echo "feature2 work" >> README.md
  git add README.md
  git commit -q -m "feature2 commit"
  git push -q origin feature2
)
(
  cd "$HOST" || exit 1
  git fetch -q origin feature2
  git checkout -q feature2
)
(
  cd "$DEV" || exit 1
  git checkout -q main
  git merge -q --squash feature2
  git commit -q -m "squash-merge feature2"
  git push -q origin main
  git push -q origin --delete feature2
)
selfheal_fail_git="$(fake_git_failing 'checkout main')"
before_selfheal_fail_branch="$(git -C "$HOST" symbolic-ref --short HEAD)"
run_deploy env PATH="$selfheal_fail_git:$PATH"
assert_exit 4 "$DEPLOY_EXIT" "self-heal checkout failure: exits 4"
assert_contains "$DEPLOY_LOG" "SELF-HEAL FAILED: could not checkout main from feature2" "self-heal checkout failure: log names the failure"
after_selfheal_fail_branch="$(git -C "$HOST" symbolic-ref --short HEAD)"
assert_eq "$before_selfheal_fail_branch" "$after_selfheal_fail_branch" "self-heal checkout failure: still stranded on the old branch"

# --- checked-out branch that was never pushed: heals to main, keeps the branch ---
new_fixture
(
  cd "$HOST" || exit 1
  git checkout -q -b feature3
  echo "feature3 unpushed work" >> README.md
  git add README.md
  git commit -q -m "feature3 unpushed commit"
)
unpushed_tip="$(git -C "$HOST" rev-parse feature3)"
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "never-pushed branch: exits 0"
unpushed_current_branch="$(git -C "$HOST" symbolic-ref --short HEAD)"
assert_eq "main" "$unpushed_current_branch" "never-pushed branch: host switched to main"
assert_eq "$unpushed_tip" "$(git -C "$HOST" rev-parse --verify --quiet refs/heads/feature3 || echo gone)" "never-pushed branch: branch and its commit remain"

# --- hook failure: exit 2, pull still happened, later hooks/prune still ran ---
new_fixture
(
  cd "$DEV" || exit 1
  echo '{"name":"fixture","v":2}' > package.json
  git add package.json
  git commit -q -m "bump package.json"
  git push -q origin main
)
run_deploy env PIERLESS_INSTALL="package.json=false"
assert_exit 2 "$DEPLOY_EXIT" "hook failure: exits 2"
head_after_hookfail="$(git -C "$HOST" rev-parse HEAD)"
origin_head="$(git -C "$ORIGIN" rev-parse refs/heads/main)"
assert_eq "$origin_head" "$head_after_hookfail" "hook failure: pull happened despite hook failure"
pull_line="$(printf '%s\n' "$DEPLOY_LOG" | grep -n 'PULLED' | head -n1 | cut -d: -f1)"
hook_line="$(printf '%s\n' "$DEPLOY_LOG" | grep -n -i 'hook' | head -n1 | cut -d: -f1)"
if [ -n "$pull_line" ] && [ -n "$hook_line" ]; then
  assert_true "$([ "$pull_line" -lt "$hook_line" ] && echo 0 || echo 1)" "hook failure: log shows pull before the hook line"
else
  fail "hook failure: log order check (missing PULLED or hook line — got: $DEPLOY_LOG)"
fi

# --- lock held by a live owner ---
# The wait is cut to 20s in 5s steps, and `sleep` is stubbed to a no-op
# that counts its calls, so the wait loop checks the lock 5 times at full
# speed while a REAL live process (started via the absolute path, before
# the stub goes on PATH) keeps holding the lock the whole time.
new_fixture
lockbase="$(new_tmpdir)"
lockdir="$lockbase/lock"
mkdir -p "$lockdir"
/bin/sleep 300 &
live_owner_pid=$!
echo "$live_owner_pid" > "$lockdir/pid"
sleep_calls="$(new_tmpdir)/sleep-calls"
stub_bin sleep "echo \"\$*\" >> '$sleep_calls'"
out="$(mktemp)"; err="$(mktemp)"; log="$(mktemp)"; ghoutput="$(mktemp)"
( cd "$HOST" && \
  PIERLESS_REPO="$HOST" \
  PIERLESS_LOG="$log" \
  PIERLESS_LOCK_DIR="$lockdir" \
  PIERLESS_LOCK_WAIT_LIMIT=20 \
  PIERLESS_LOCK_POLL=5 \
  GITHUB_OUTPUT="$ghoutput" \
  bash "$DEPLOY_SCRIPT" ) >"$out" 2>"$err"
DEPLOY_EXIT=$?
DEPLOY_LOG="$(cat "$log" 2>/dev/null || true)"
unstub_bin sleep
assert_exit 3 "$DEPLOY_EXIT" "live lock: exits 3 once the wait limit is reached"
assert_contains "$DEPLOY_LOG" "10 minutes" "live lock: log names the reason"
assert_eq "5 5 5 5 " "$(tr '\n' ' ' < "$sleep_calls")" "live lock: 5 checks of the lock, 4 waits of the set poll interval"
kill "$live_owner_pid" >/dev/null 2>&1 || true
rm -f "$out" "$err" "$log" "$ghoutput"

# --- stale lock from a dead pid is removed, deploy proceeds ---
new_fixture
push_commit_from_dev "stale-lock commit"
lockbase2="$(new_tmpdir)"
lockdir2="$lockbase2/lock"
mkdir -p "$lockdir2"
dead_pid > "$lockdir2/pid"
run_deploy env PIERLESS_LOCK_DIR="$lockdir2"
assert_contains "$DEPLOY_LOG" "stale lock" "stale lock: log mentions stale lock removal"
assert_exit 0 "$DEPLOY_EXIT" "stale lock: deploy still proceeds"

# --- stale lock with NO pid file at all (aged past the 600s cap) -------
# A lock dir can exist with no pid file when the owner was killed before
# it got to `echo "$$" > pid` — touch -t (not -d: its date syntax differs
# between BSD and GNU touch) sets a fixed, unambiguously-old mtime the
# same way on both platforms, no epoch arithmetic needed.
new_fixture
push_commit_from_dev "stale-lock-nopid commit"
lockbase3="$(new_tmpdir)"
lockdir3="$lockbase3/lock"
mkdir -p "$lockdir3"
touch -t 202001010000 "$lockdir3"
run_deploy env PIERLESS_LOCK_DIR="$lockdir3"
assert_contains "$DEPLOY_LOG" "stale lock with no pid file removed" "stale lock, no pid file: log names the removal"
assert_exit 0 "$DEPLOY_EXIT" "stale lock, no pid file: deploy still proceeds"
assert_contains "$DEPLOY_LOG" "PULLED 1 commit(s)" "stale lock, no pid file: deploy actually pulled"

# --- two waiters, one dead-pid lock: only one deploy runs at a time -----
# Wrapper rm/git on a private PATH make the race deterministic. The first two
# `rm -rf <lock>` calls pause 0.3s and 0.9s, so both waiters have read the dead
# pid before either removes; on the old code the slower one then deletes the
# faster one's live lock, and the two `git fetch` windows (0.9s each) overlap.
new_fixture
race_dir="$(new_tmpdir)"
race_lock="$race_dir/lock"
mkdir -p "$race_lock" "$race_dir/bin"
# The pauses and the deploy's own wait take real time: no sleep stub is on
# PATH here. The waiters poll the lock every second.
dead_pid > "$race_lock/pid"
race_real_git="$(command -v git)"
cat > "$race_dir/bin/rm" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "-rf" ] && [ "\$2" = "$race_lock" ]; then
  if mkdir "$race_dir/rm1" 2>/dev/null; then /bin/sleep 0.3
  elif mkdir "$race_dir/rm2" 2>/dev/null; then /bin/sleep 0.9
  fi
fi
exec /bin/rm "\$@"
EOF
cat > "$race_dir/bin/git" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "fetch" ]; then
  echo start >> "$race_dir/fetches"
  /bin/sleep 0.9
  echo end >> "$race_dir/fetches"
fi
exec "$race_real_git" "\$@"
EOF
chmod +x "$race_dir/bin/rm" "$race_dir/bin/git"
race_pids=""
for race_n in 1 2; do
  (
    until [ -e "$race_dir/go" ]; do :; done
    cd "$HOST" && \
    PATH="$race_dir/bin:$PATH" \
    PIERLESS_LOCK_POLL=1 \
    PIERLESS_REPO="$HOST" \
    PIERLESS_LOG="$race_dir/log$race_n" \
    PIERLESS_DEBUG=1 \
    PIERLESS_LOCK_DIR="$race_lock" \
    PIERLESS_STATE_DIR="$race_dir/state$race_n" \
    GITHUB_OUTPUT="$race_dir/out$race_n" \
    bash "$DEPLOY_SCRIPT" >/dev/null 2>&1
  ) &
  race_pids="$race_pids $!"
done
touch "$race_dir/go"
for race_pid in $race_pids; do wait "$race_pid"; done
race_fetches="$(tr '\n' ' ' < "$race_dir/fetches")"
race_logs="$(cat "$race_dir/log1" "$race_dir/log2" 2>/dev/null | tr '\n' '|')"
assert_not_contains "$race_fetches" "start start" "two waiters, one dead lock: fetches never overlap (lock logs: $race_logs)"
assert_contains "$race_fetches" "start end" "two waiters, one dead lock: one deploy ran"

# --- dead-pid lock whose break guard is held by a LIVE deploy: waiter waits, exits 3 ---
new_fixture
guard_lock="$(new_tmpdir)/lock"
mkdir -p "$guard_lock" "$guard_lock.break"
dead_pid > "$guard_lock/pid"
/bin/sleep 60 &
guard_holder=$!
echo "$guard_holder" > "$guard_lock.break/pid"
stub_bin sleep 'exit 0'
run_deploy env PIERLESS_LOCK_DIR="$guard_lock" PIERLESS_LOCK_WAIT_LIMIT=20
unstub_bin sleep
kill "$guard_holder" >/dev/null 2>&1 || true
assert_exit 3 "$DEPLOY_EXIT" "break guard held: waiter exits 3 and does not remove the lock"
[ -d "$guard_lock" ]
assert_true "$?" "break guard held: lock left in place"

# --- dead-pid lock plus a FRESH pid-less guard: its holder may be mid-write ---
# sleep is stubbed, so the old wait-count rule cleared it on the second pass
# and two waiters could hold the guard together. The guard must also outlast
# every pass of the shortened wait.
new_fixture
fresh_lock="$(new_tmpdir)/lock"
mkdir -p "$fresh_lock" "$fresh_lock.break"
dead_pid > "$fresh_lock/pid"
# A background loop touches the guard until the deploy exits, so it stays fresh
# on a slow runner: it models a holder that is still writing.
fresh_done="$(new_tmpdir)/done"
(
  while [ ! -e "$fresh_done" ]; do
    touch "$fresh_lock.break"
    /bin/sleep 0.2
  done
) &
fresh_toucher=$!
stub_bin sleep 'exit 0'
run_deploy env PIERLESS_LOCK_DIR="$fresh_lock" PIERLESS_LOCK_WAIT_LIMIT=20
unstub_bin sleep
touch "$fresh_done"
wait "$fresh_toucher"
assert_exit 3 "$DEPLOY_EXIT" "fresh pid-less break guard: waiter does not clear it, exits 3"
assert_not_contains "$DEPLOY_LOG" "stale break guard removed" "fresh pid-less break guard: not cleared"

# --- dead-pid lock plus a break guard left by a killed deploy ----------
# Two shapes: killed after writing its pid (dead pid), and killed between
# mkdir and the pid write (bare folder, cleared once its mtime is 5s old, so
# the bare one is back-dated with touch -t).
for guard_shape in dead-pid bare; do
  new_fixture
  push_commit_from_dev "stale-guard $guard_shape commit"
  crash_lock="$(new_tmpdir)/lock"
  mkdir -p "$crash_lock" "$crash_lock.break"
  dead_pid > "$crash_lock/pid"
  [ "$guard_shape" = "dead-pid" ] && cp "$crash_lock/pid" "$crash_lock.break/pid"
  [ "$guard_shape" = "bare" ] && touch -t 202001010000 "$crash_lock.break"
  run_deploy env PIERLESS_LOCK_DIR="$crash_lock"
  assert_exit 0 "$DEPLOY_EXIT" "stale break guard ($guard_shape): deploy proceeds"
  assert_contains "$DEPLOY_LOG" "stale break guard removed" "stale break guard ($guard_shape): log names the removal"
  assert_contains "$DEPLOY_LOG" "PULLED 1 commit(s)" "stale break guard ($guard_shape): deploy actually pulled"
done

# --- lock folder whose parent is missing: never waited out as a held lock ---
# The old wait loop waited out its cap and exited 3, blaming another deploy;
# a zero wait limit makes that old behaviour show at once.
new_fixture
nolock_parent="$(new_tmpdir)/missing"
run_deploy env PIERLESS_LOCK_DIR="$nolock_parent/lock" PIERLESS_LOCK_WAIT_LIMIT=0
assert_exit 64 "$DEPLOY_EXIT" "custom lock folder, parent missing: refused at once as bad configuration"
assert_contains "$DEPLOY_STDERR" "$nolock_parent" "custom lock folder, parent missing: names the folder"
assert_not_contains "$DEPLOY_LOG" "10 minutes" "custom lock folder, parent missing: blames no other deploy"
new_fixture
nolock_home="$(new_tmpdir)"
run_deploy env -u PIERLESS_LOCK_DIR HOME="$nolock_home"
assert_exit 0 "$DEPLOY_EXIT" "default lock folder, parent missing: created, deploy proceeds"
[ -d "$nolock_home/.pierless" ]
assert_true "$?" "default lock folder, parent missing: its state folder is created"

# --- PIERLESS_REPO unset -> bad config ---
new_fixture
out="$(mktemp)"; err="$(mktemp)"
( cd "$HOST" && env -u PIERLESS_REPO PIERLESS_LOG="$(new_tmpdir)/deploy.log" bash "$DEPLOY_SCRIPT" ) >"$out" 2>"$err"
DEPLOY_EXIT=$?
assert_exit 64 "$DEPLOY_EXIT" "PIERLESS_REPO unset: exits 64"
rm -f "$out" "$err"

# --- fetch failure ---
new_fixture
mv "$ORIGIN" "${ORIGIN}.gone"
run_deploy env
assert_exit 5 "$DEPLOY_EXIT" "fetch failure: exits 5"
mv "${ORIGIN}.gone" "$ORIGIN" 2>/dev/null || true

# --- PIERLESS_PRUNE_WORKTREES=false skips the prune ---
# The skip note is logged at debug level (deploy.sh's debug() helper only
# writes when PIERLESS_DEBUG=1) — set it so the note is observable.
new_fixture
push_commit_from_dev "prune-skip commit"
run_deploy env PIERLESS_PRUNE_WORKTREES=false PIERLESS_DEBUG=1
assert_exit 0 "$DEPLOY_EXIT" "prune skipped: exits 0"
assert_contains "$DEPLOY_LOG" "skipping prune" "prune skipped: log names the prune step"

# --- no origin/<branch>: refused by name, never read as diverged ---
new_fixture
run_deploy env PIERLESS_BRANCH=nosuch
assert_exit 64 "$DEPLOY_EXIT" "missing branch: exits 64"
assert_contains "$DEPLOY_STDERR" "origin/nosuch not found" "missing branch: names the missing branch"
assert_not_contains "$DEPLOY_LOG" "DIVERGED" "missing branch: not logged as diverged"
DEPLOY_ARGS=--dry-run run_deploy env PIERLESS_BRANCH=nosuch
assert_exit 64 "$DEPLOY_EXIT" "missing branch, dry run: exits 64"
assert_contains "$DEPLOY_STDERR" "origin/nosuch not found" "missing branch, dry run: names the missing branch"

# --- a log past 5 MB keeps one old copy and starts a new file ---
new_fixture
logs="$(new_tmpdir)"
head -c 5242881 /dev/zero > "$logs/deploy.log"
head -c 5242881 /dev/zero > "$logs/runner.log"
echo "older copy" > "$logs/deploy.log.1"
run_deploy env PIERLESS_LOG="$logs/deploy.log" PIERLESS_RUNNER_LOG="$logs/runner.log"
assert_exit 0 "$DEPLOY_EXIT" "log rotation: exits 0"
for f in deploy.log runner.log; do
  [ "$(wc -c < "$logs/$f.1" | tr -d ' ')" -ge 5242881 ]
  assert_true "$?" "log rotation: $f.1 is the old copy"
  [ "$(wc -c < "$logs/$f" | tr -d ' ')" -lt 4096 ]
  assert_true "$?" "log rotation: $f starts again"
done
assert_contains "$(cat "$logs/deploy.log")" "up to date" "log rotation: this run's lines go to the new deploy.log"
[ ! -e "$logs/deploy.log.2" ] && [ ! -e "$logs/runner.log.2" ]
assert_true "$?" "log rotation: only one old copy is kept"
old_copy="$(cksum < "$logs/deploy.log.1")"
run_deploy env PIERLESS_LOG="$logs/deploy.log" PIERLESS_RUNNER_LOG="$logs/runner.log"
assert_eq "$old_copy" "$(cksum < "$logs/deploy.log.1")" "log rotation: a log under the limit is left alone"

# --- the paths it used are outputs the action reads ---
new_fixture
run_deploy env
assert_contains "$(gh_output_value log_path)" "/" "outputs: log_path is set"
assert_eq "$DEPLOY_STATE_DIR" "$(gh_output_value state_dir)" "outputs: state_dir is the folder this run used"
out_home="$(new_tmpdir)"
run_deploy env HOME="$out_home" PIERLESS_LOG= PIERLESS_STATE_DIR=
assert_eq "$out_home/.pierless/deploy.log" "$(gh_output_value log_path)" "outputs: default log_path is under HOME"
assert_eq "$out_home/.pierless" "$(gh_output_value state_dir)" "outputs: default state_dir is under HOME"

test_summary_and_exit
