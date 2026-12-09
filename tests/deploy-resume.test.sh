#!/usr/bin/env bash
# tests/deploy-resume.test.sh — bin/deploy.sh: resuming unfinished hooks, launchd log folders, dry runs, fetch races and unload waits.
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

# ============================================================================
# Hook idempotency: resume from the last completed SHA across a crash
# ============================================================================

# --- marker rewound to the pre-pull SHA: hooks re-run for that range, --
# --- and the marker is rewritten back to HEAD ---------------------------
new_fixture
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
resume_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$resume_calls"
resume_home="$(new_tmpdir)"
pre_pull_sha="$(git -C "$HOST" rev-parse HEAD)"
(
  cd "$DEV" || exit 1
  mkdir -p services
  echo '<plist resume-daemon v1/>' > services/ai.pierless.resume.plist
  git add services/ai.pierless.resume.plist
  git commit -q -m "add resume daemon plist"
  git push -q origin main
)
LAUNCHCTL_CALLS_LOG="$resume_calls" run_deploy env HOME="$resume_home" PIERLESS_SERVICES_DIR="services"
assert_exit 0 "$DEPLOY_EXIT" "hook idempotency: first pull exits 0"
resume_state_dir="$DEPLOY_STATE_DIR"
resume_marker="$resume_state_dir/last-hooked-sha"
post_pull_sha="$(git -C "$HOST" rev-parse HEAD)"
if [ -f "$resume_marker" ]; then
  pass "hook idempotency: marker file written after the first pull"
else
  fail "hook idempotency: marker file written after the first pull (missing $resume_marker)"
fi
assert_eq "$post_pull_sha" "$(cat "$resume_marker" 2>/dev/null)" "hook idempotency: marker matches HEAD after the first pull"

# Rewind the marker to simulate a crash between the fast-forward and its
# hooks finishing, then run again with nothing new to pull.
printf '%s\n' "$pre_pull_sha" > "$resume_marker"
: > "$resume_calls"
LAUNCHCTL_CALLS_LOG="$resume_calls" run_deploy env HOME="$resume_home" PIERLESS_SERVICES_DIR="services" PIERLESS_STATE_DIR="$resume_state_dir"
assert_exit 0 "$DEPLOY_EXIT" "hook idempotency: resume run exits 0"
assert_contains "$DEPLOY_LOG" "hooks: resuming from ${pre_pull_sha}" "hook idempotency: log names the resume point"
resume_calls_content="$(cat "$resume_calls" 2>/dev/null)"
assert_contains "$resume_calls_content" "bootstrap" "hook idempotency: resumed run re-ran the service hook"
assert_eq "$post_pull_sha" "$(cat "$resume_marker" 2>/dev/null)" "hook idempotency: marker rewritten to HEAD after the resume"

# --- up to date, resuming a stale marker's hooks: a hook fails -> exit 2
new_fixture
uptodate_fail_pre_sha="$(git -C "$HOST" rev-parse HEAD)"
(
  cd "$DEV" || exit 1
  echo '{"name":"fixture","v":2}' > package.json
  git add package.json
  git commit -q -m "bump package.json for the resume-hook-failure case"
  git push -q origin main
)
run_deploy env PIERLESS_INSTALL="none"
assert_exit 0 "$DEPLOY_EXIT" "up-to-date resume, hook fails: first (clean) pull exits 0"
uptodate_fail_state_dir="$DEPLOY_STATE_DIR"
uptodate_fail_marker="$uptodate_fail_state_dir/last-hooked-sha"
printf '%s\n' "$uptodate_fail_pre_sha" > "$uptodate_fail_marker"
run_deploy env PIERLESS_INSTALL="package.json=false" PIERLESS_STATE_DIR="$uptodate_fail_state_dir"
assert_exit 2 "$DEPLOY_EXIT" "up-to-date resume, hook fails: exits 2"
assert_contains "$DEPLOY_LOG" "up to date, nothing new to pull — hooks never finished last time" "up-to-date resume, hook fails: log says hooks never finished"
assert_contains "$DEPLOY_LOG" "hooks: resuming from ${uptodate_fail_pre_sha}" "up-to-date resume, hook fails: log names the resume point"
assert_contains "$DEPLOY_LOG" "EXIT 2: a hook failed" "up-to-date resume, hook fails: log names the exit-2 reason"
assert_eq "false" "$(gh_output_value deployed)" "up-to-date resume, hook fails: deployed=false (nothing was pulled)"
assert_eq "$uptodate_fail_pre_sha" "$(cat "$uptodate_fail_marker" 2>/dev/null)" "up-to-date resume, hook fails: marker keeps its old value"
# The hook passes on the next run: the marker advances and the run reports a deploy.
run_deploy env PIERLESS_INSTALL="none" PIERLESS_STATE_DIR="$uptodate_fail_state_dir"
assert_exit 0 "$DEPLOY_EXIT" "up-to-date resume, hook then passes: exits 0"
assert_eq "$(git -C "$HOST" rev-parse HEAD)" "$(cat "$uptodate_fail_marker" 2>/dev/null)" "up-to-date resume, hook then passes: marker advances to HEAD"
assert_eq "true" "$(gh_output_value deployed)" "up-to-date resume, hook then passes: deployed=true so on_recovery can fire"

# --- a pull whose hook fails is retried by every later run until it passes
new_fixture
retry_pre_sha="$(git -C "$HOST" rev-parse HEAD)"
(
  cd "$DEV" || exit 1
  echo '{"name":"fixture","v":3}' > package.json
  git add package.json
  git commit -q -m "bump package.json for the retry case"
  git push -q origin main
)
retry_state_dir="$(new_tmpdir)/state"
run_deploy env PIERLESS_INSTALL="package.json=false" PIERLESS_STATE_DIR="$retry_state_dir"
assert_exit 2 "$DEPLOY_EXIT" "failed hook retried: first run exits 2"
retry_marker="$retry_state_dir/last-hooked-sha"
assert_eq "$retry_pre_sha" "$(cat "$retry_marker" 2>/dev/null)" "failed hook retried: marker stays at the pre-pull SHA"
run_deploy env PIERLESS_INSTALL="package.json=false" PIERLESS_STATE_DIR="$retry_state_dir"
assert_exit 2 "$DEPLOY_EXIT" "failed hook retried: second run exits 2 again"
assert_contains "$DEPLOY_LOG" "hooks: resuming from ${retry_pre_sha}" "failed hook retried: second run resumes from the old marker"
assert_contains "$DEPLOY_LOG" "FAILED" "failed hook retried: second run runs the hook again"
assert_not_contains "$DEPLOY_LOG" "up to date, nothing to deploy" "failed hook retried: second run does not claim up to date"
assert_eq "$retry_pre_sha" "$(cat "$retry_marker" 2>/dev/null)" "failed hook retried: marker still at the old value"
run_deploy env PIERLESS_INSTALL="none" PIERLESS_STATE_DIR="$retry_state_dir"
assert_exit 0 "$DEPLOY_EXIT" "failed hook retried: run with a passing hook exits 0"
assert_eq "$(git -C "$HOST" rev-parse HEAD)" "$(cat "$retry_marker" 2>/dev/null)" "failed hook retried: marker advances once the hook passes"

# --- a pull that fails its hook while an older marker exists keeps that marker
new_fixture
older_c0="$(git -C "$HOST" rev-parse HEAD)"
push_commit_from_dev "older-marker first commit"
run_deploy env
older_state_dir="$DEPLOY_STATE_DIR"
older_marker="$older_state_dir/last-hooked-sha"
printf '%s\n' "$older_c0" > "$older_marker"
(
  cd "$DEV" || exit 1
  git pull -q origin main
  echo '{"name":"fixture","v":4}' > package.json
  git add package.json
  git commit -q -m "bump package.json for the older-marker case"
  git push -q origin main
)
run_deploy env PIERLESS_INSTALL="package.json=false" PIERLESS_STATE_DIR="$older_state_dir"
assert_exit 2 "$DEPLOY_EXIT" "failed pull hook, older marker: exits 2"
assert_eq "$older_c0" "$(cat "$older_marker" 2>/dev/null)" "failed pull hook, older marker: marker keeps its old value"

# --- a further pull resumes hooks from an even-older stale marker -------
new_fixture
further_resume_c0="$(git -C "$HOST" rev-parse HEAD)"
push_commit_from_dev "further-resume first commit"
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "further resume: first pull exits 0"
further_resume_state_dir="$DEPLOY_STATE_DIR"
further_resume_marker="$further_resume_state_dir/last-hooked-sha"
further_resume_c1="$(git -C "$HOST" rev-parse HEAD)"
assert_eq "$further_resume_c1" "$(cat "$further_resume_marker" 2>/dev/null)" "further resume: marker matches HEAD after the first pull"
push_commit_from_dev "further-resume second commit"
# Rewind the marker further back than even the previous pull's start —
# simulates a crash that predates the LAST successful deploy, not just
# this one — so this run's own pre-merge SHA (further_resume_c1) is not
# where hooks resume from; the older marker is.
printf '%s\n' "$further_resume_c0" > "$further_resume_marker"
run_deploy env PIERLESS_STATE_DIR="$further_resume_state_dir"
assert_exit 0 "$DEPLOY_EXIT" "further resume: second pull exits 0"
assert_contains "$DEPLOY_LOG" "PULLED 1 commit(s)" "further resume: second pull log names 1 commit"
assert_contains "$DEPLOY_LOG" "hooks: resuming from ${further_resume_c0}" "further resume: log names the older resume point, not the pre-merge SHA"
further_resume_c2="$(git -C "$HOST" rev-parse HEAD)"
assert_eq "$further_resume_c2" "$(cat "$further_resume_marker" 2>/dev/null)" "further resume: marker rewritten to the new HEAD"

# --- marker already equals HEAD, up to date: no hook call at all -------
new_fixture
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
eqhead_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$eqhead_calls"
eqhead_home="$(new_tmpdir)"
(
  cd "$DEV" || exit 1
  mkdir -p services
  echo '<plist eqhead-daemon v1/>' > services/ai.pierless.eqhead.plist
  git add services/ai.pierless.eqhead.plist
  git commit -q -m "add eqhead daemon plist"
  git push -q origin main
)
LAUNCHCTL_CALLS_LOG="$eqhead_calls" run_deploy env HOME="$eqhead_home" PIERLESS_SERVICES_DIR="services"
assert_exit 0 "$DEPLOY_EXIT" "hook idempotency (marker==HEAD): first pull exits 0"
eqhead_state_dir="$DEPLOY_STATE_DIR"
eqhead_marker="$eqhead_state_dir/last-hooked-sha"
head_after_pull="$(git -C "$HOST" rev-parse HEAD)"
assert_eq "$head_after_pull" "$(cat "$eqhead_marker" 2>/dev/null)" "hook idempotency (marker==HEAD): marker matches HEAD after the pull"
: > "$eqhead_calls"
LAUNCHCTL_CALLS_LOG="$eqhead_calls" run_deploy env HOME="$eqhead_home" PIERLESS_SERVICES_DIR="services" PIERLESS_STATE_DIR="$eqhead_state_dir"
assert_exit 0 "$DEPLOY_EXIT" "hook idempotency (marker==HEAD): second run (up to date) exits 0"
assert_contains "$DEPLOY_LOG" "up to date, nothing to deploy" "hook idempotency (marker==HEAD): log says up to date"
assert_not_contains "$DEPLOY_LOG" "hooks: resuming" "hook idempotency (marker==HEAD): no resume line"
eqhead_calls_content="$(cat "$eqhead_calls" 2>/dev/null)"
assert_empty "$eqhead_calls_content" "hook idempotency (marker==HEAD): no launchctl call on the up-to-date run"

# --- a run killed before its restart: the next run restarts every daemon --
# --- before it reports a deploy, and the dry-run plan lists the restart --
stub_bin launchctl '
echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"
[ "$1" = kickstart ] && [ "${KICK_FAIL:-}" = 1 ] && exit 1
exit 0'
new_fixture
push_commit_from_dev "killed-before-restart first commit"
killkick_state_dir="$(new_tmpdir)/state"
killkick_calls="$(new_tmpdir)/launchctl-calls.log"
run_deploy env PIERLESS_STATE_DIR="$killkick_state_dir"
killkick_c1="$(git -C "$HOST" rev-parse HEAD)"
(
  cd "$DEV" || exit 1
  git pull -q origin main
  echo '{"name":"fixture","v":5}' > package.json
  git add package.json
  git commit -q -m "bump package.json for the killed-before-restart case"
  git push -q origin main
)
: > "$killkick_calls"
# The hook kills deploy.sh itself: \$\$ reaches its eval unexpanded.
LAUNCHCTL_CALLS_LOG="$killkick_calls" run_deploy env PIERLESS_STATE_DIR="$killkick_state_dir" \
  PIERLESS_INSTALL="package.json=kill -9 \$\$" PIERLESS_KICK="daemon.one daemon.two"
assert_not_contains "$(cat "$killkick_calls")" "kickstart" "killed before restart: the killed run never restarted a daemon"
assert_eq "$killkick_c1" "$(cat "$killkick_state_dir/last-hooked-sha" 2>/dev/null)" "killed before restart: marker still names the earlier SHA"
DEPLOY_ARGS="--dry-run" run_deploy env PIERLESS_STATE_DIR="$killkick_state_dir" PIERLESS_KICK="daemon.one daemon.two"
assert_contains "$DEPLOY_STDOUT" "hooks would resume from ${killkick_c1}" "killed before restart: dry run plans a resume"
assert_contains "$DEPLOY_STDOUT" "plan: hook: kickstart -k daemon.one daemon.two" "killed before restart: dry-run plan lists the restart"
: > "$killkick_calls"
LAUNCHCTL_CALLS_LOG="$killkick_calls" run_deploy env PIERLESS_STATE_DIR="$killkick_state_dir" \
  PIERLESS_INSTALL="none" PIERLESS_KICK="daemon.one daemon.two"
assert_exit 0 "$DEPLOY_EXIT" "killed before restart: resumed run exits 0"
assert_contains "$DEPLOY_LOG" "hooks: resuming from ${killkick_c1}" "killed before restart: resumed run names the resume point"
killkick_content="$(cat "$killkick_calls")"
assert_contains "$killkick_content" "kickstart -k gui/$(id -u)/daemon.one" "killed before restart: resumed run restarts daemon.one"
assert_contains "$killkick_content" "kickstart -k gui/$(id -u)/daemon.two" "killed before restart: resumed run restarts daemon.two"
assert_eq "true" "$(gh_output_value deployed)" "killed before restart: deployed=true only after the restart"

# --- a failed restart: every resume restarts again, a failed one reports --
# --- a failure, and the run after it resumes again -----------------------
stub_bin launchctl '
echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"
[ "$1" = kickstart ] && [ "${KICK_FAIL:-}" = 1 ] && exit 1
exit 0'
new_fixture
failkick_c0="$(git -C "$HOST" rev-parse HEAD)"
push_commit_from_dev "failed-restart commit"
failkick_state_dir="$(new_tmpdir)/state"
failkick_calls="$(new_tmpdir)/launchctl-calls.log"
KICK_FAIL=1 LAUNCHCTL_CALLS_LOG="$failkick_calls" run_deploy env PIERLESS_STATE_DIR="$failkick_state_dir" PIERLESS_KICK="daemon.one daemon.two"
assert_exit 2 "$DEPLOY_EXIT" "failed restart: the pull run exits 2"
assert_eq "$failkick_c0" "$(cat "$failkick_state_dir/last-hooked-sha" 2>/dev/null)" "failed restart: marker pins the pre-pull SHA"
: > "$failkick_calls"
KICK_FAIL=1 LAUNCHCTL_CALLS_LOG="$failkick_calls" run_deploy env PIERLESS_STATE_DIR="$failkick_state_dir" PIERLESS_KICK="daemon.one daemon.two"
assert_exit 2 "$DEPLOY_EXIT" "failed restart on resume: exits 2"
assert_contains "$DEPLOY_LOG" "hook: kickstart FAILED for daemon.one" "failed restart on resume: the restart ran and failed"
assert_eq "false" "$(gh_output_value deployed)" "failed restart on resume: no all-clear"
assert_eq "$failkick_c0" "$(cat "$failkick_state_dir/last-hooked-sha" 2>/dev/null)" "failed restart on resume: marker keeps its old value"
: > "$failkick_calls"
LAUNCHCTL_CALLS_LOG="$failkick_calls" run_deploy env PIERLESS_STATE_DIR="$failkick_state_dir" PIERLESS_KICK="daemon.one daemon.two"
assert_exit 0 "$DEPLOY_EXIT" "failed restart, next run: exits 0"
assert_contains "$DEPLOY_LOG" "hooks: resuming from ${failkick_c0}" "failed restart, next run: resumes again"
failkick_content="$(cat "$failkick_calls")"
assert_contains "$failkick_content" "kickstart -k gui/$(id -u)/daemon.one" "failed restart, next run: restarts daemon.one"
assert_contains "$failkick_content" "kickstart -k gui/$(id -u)/daemon.two" "failed restart, next run: restarts daemon.two"
assert_eq "true" "$(gh_output_value deployed)" "failed restart, next run: deployed=true after the restart"
assert_eq "$(git -C "$HOST" rev-parse HEAD)" "$(cat "$failkick_state_dir/last-hooked-sha" 2>/dev/null)" "failed restart, next run: marker advances to HEAD"

# --- a first deploy with no marker, killed inside a hook: the next run ---
# --- runs the hooks again instead of reporting up to date ----------------
new_fixture
(
  cd "$DEV" || exit 1
  echo '{"name":"fixture","v":6}' > package.json
  git add package.json
  git commit -q -m "bump package.json for the killed-first-deploy case"
  git push -q origin main
)
killfirst_state_dir="$(new_tmpdir)/state"
killfirst_ran="$(new_tmpdir)/hook-ran"
run_deploy env PIERLESS_STATE_DIR="$killfirst_state_dir" PIERLESS_INSTALL="package.json=kill -9 \$\$"
assert_exit 137 "$DEPLOY_EXIT" "killed first deploy: the run was killed inside its hook"
run_deploy env PIERLESS_STATE_DIR="$killfirst_state_dir" PIERLESS_INSTALL="package.json=touch $killfirst_ran"
assert_exit 0 "$DEPLOY_EXIT" "killed first deploy: the next run exits 0"
assert_not_contains "$DEPLOY_LOG" "up to date, nothing to deploy" "killed first deploy: the next run does not claim up to date"
if [ -e "$killfirst_ran" ]; then
  pass "killed first deploy: the next run runs the hook again"
else
  fail "killed first deploy: the next run runs the hook again"
fi

# ============================================================================
# Services hook: a plist's log directories exist before it is bootstrapped
# ============================================================================

# --- StandardOutPath/StandardErrorPath point into a not-yet-existing ---
# --- directory: the services hook creates it before bootstrapping ------
new_fixture
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
logdirs_home="$(new_tmpdir)"
not_yet_dir="$(new_tmpdir)/not-yet-created/logs"
logdir_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$logdir_calls"
(
  cd "$DEV" || exit 1
  mkdir -p services
  {
    echo '<key>StandardOutPath</key>'
    echo "<string>${not_yet_dir}/out.log</string>"
    echo '<key>StandardErrorPath</key>'
    echo "<string>${not_yet_dir}/err.log</string>"
  } > services/ai.pierless.logdirs.plist
  git add services/ai.pierless.logdirs.plist
  git commit -q -m "add logdirs plist"
  git push -q origin main
)
if [ -d "$not_yet_dir" ]; then
  fail "plist log dirs: directory does not exist before the deploy (already present)"
else
  pass "plist log dirs: directory does not exist before the deploy"
fi
LAUNCHCTL_CALLS_LOG="$logdir_calls" run_deploy env HOME="$logdirs_home" PIERLESS_SERVICES_DIR="services"
assert_exit 0 "$DEPLOY_EXIT" "plist log dirs: exits 0"
if [ -d "$not_yet_dir" ]; then
  pass "plist log dirs: StandardOutPath/StandardErrorPath directory created before bootstrap"
else
  fail "plist log dirs: StandardOutPath/StandardErrorPath directory created before bootstrap (missing $not_yet_dir)"
fi
logdir_calls_content="$(cat "$logdir_calls" 2>/dev/null)"
assert_contains "$logdir_calls_content" "bootstrap" "plist log dirs: launchctl bootstrap still ran"

# ============================================================================
# extract_plist_value: the plutil path and the grep-fallback path, each
# forced deterministically regardless of what the host actually has on
# PATH (a real Mac has plutil; ubuntu-latest never does).
# ============================================================================

# --- plutil present (stubbed) and succeeds: its value wins, no fallback -
new_fixture
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
plutilok_home="$(new_tmpdir)"
plutilok_out_dir="$(new_tmpdir)/plutil-stub-out"
plutilok_err_dir="$(new_tmpdir)/plutil-stub-err"
stub_bin plutil '
  case "$2" in
    StandardOutPath) printf "%s" "$PLUTILOK_OUT_VAL" ;;
    StandardErrorPath) printf "%s" "$PLUTILOK_ERR_VAL" ;;
  esac
  exit 0
'
plutilok_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$plutilok_calls"
(
  cd "$DEV" || exit 1
  mkdir -p services
  # Deliberately unparseable as a real plist fragment (no <plist><dict>
  # wrapper) — if the real, unstubbed plutil ever ran against this it
  # would fail and fall through to grep; the stub is what must answer.
  echo '<key>StandardOutPath</key><string>ignored-by-the-stub</string>' > services/ai.pierless.plutilok.plist
  git add services/ai.pierless.plutilok.plist
  git commit -q -m "add plutilok plist"
  git push -q origin main
)
LAUNCHCTL_CALLS_LOG="$plutilok_calls" \
  PLUTILOK_OUT_VAL="${plutilok_out_dir}/out.log" \
  PLUTILOK_ERR_VAL="${plutilok_err_dir}/err.log" \
  run_deploy env HOME="$plutilok_home" PIERLESS_SERVICES_DIR="services"
assert_exit 0 "$DEPLOY_EXIT" "plutil present: exits 0"
if [ -d "$plutilok_out_dir" ]; then
  pass "plutil present: StandardOutPath dir created from the plutil stub's value"
else
  fail "plutil present: StandardOutPath dir created from the plutil stub's value (missing $plutilok_out_dir)"
fi
if [ -d "$plutilok_err_dir" ]; then
  pass "plutil present: StandardErrorPath dir created from the plutil stub's value"
else
  fail "plutil present: StandardErrorPath dir created from the plutil stub's value (missing $plutilok_err_dir)"
fi

# --- plutil present but fails, printing its error on STDOUT (macOS 14
# --- shape): the error text is not taken as a path; grep fallback wins --
new_fixture
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
plutilerr_home="$(new_tmpdir)"
plutilerr_dir="$(new_tmpdir)/plutil-error-fallback-logs"
plutilerr_seen="$(new_tmpdir)/plutil-error-seen"
stub_bin plutil '
  echo "seen" >> "$PLUTILERR_SEEN"
  # macOS 14 prints this on stdout, not stderr, and exits 1.
  echo "$6: Could not extract value, error: No value at that key path or invalid key path: $2"
  exit 1
'
plutilerr_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$plutilerr_calls"
(
  cd "$DEV" || exit 1
  mkdir -p services
  {
    echo '<key>StandardOutPath</key>'
    echo "<string>${plutilerr_dir}/out.log</string>"
    echo '<key>StandardErrorPath</key>'
    echo "<string>${plutilerr_dir}/err.log</string>"
  } > services/ai.pierless.plutilerr.plist
  git add services/ai.pierless.plutilerr.plist
  git commit -q -m "add plutilerr plist"
  git push -q origin main
)
LAUNCHCTL_CALLS_LOG="$plutilerr_calls" PLUTILERR_SEEN="$plutilerr_seen" \
  run_deploy env HOME="$plutilerr_home" PIERLESS_SERVICES_DIR="services"
assert_exit 0 "$DEPLOY_EXIT" "plutil fails on stdout: exits 0"
if [ -s "$plutilerr_seen" ]; then
  pass "plutil fails on stdout: the plutil stub was actually consulted"
else
  fail "plutil fails on stdout: the plutil stub was actually consulted"
fi
if [ -d "$plutilerr_dir" ]; then
  pass "plutil fails on stdout: grep fallback created the log dir"
else
  fail "plutil fails on stdout: grep fallback created the log dir (missing $plutilerr_dir)"
fi
if [ -d "$DEV/services/ai.pierless.plutilerr.plist: Could not extract value, error: No value at that key path or invalid key path: StandardOutPath" ] \
   || ls -d "$DEV"/services/*"Could not extract"* >/dev/null 2>&1; then
  fail "plutil fails on stdout: no directory was created from the error text"
else
  pass "plutil fails on stdout: no directory was created from the error text"
fi
plutilerr_calls_content="$(cat "$plutilerr_calls" 2>/dev/null)"
assert_contains "$plutilerr_calls_content" "bootstrap" "plutil fails on stdout: launchctl bootstrap still ran"

# --- plutil absent (hidden from PATH): grep fallback extracts the value -
# NOTE: this test builds its own restricted PATH via bindir_without, so it
# writes its own launchctl stub straight into that dir rather than using
# stub_bin — stub_bin's dir is shared across the whole file (the earlier
# "plutil present" test already left a plutil stub in it), and prepending
# it here would silently put plutil right back on PATH.
new_fixture
noplutil_home="$(new_tmpdir)"
noplutil_dir="$(new_tmpdir)/grep-fallback-logs"
noplutil_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$noplutil_calls"
(
  cd "$DEV" || exit 1
  mkdir -p services
  {
    echo '<key>StandardOutPath</key>'
    echo "<string>${noplutil_dir}/out.log</string>"
    echo '<key>StandardErrorPath</key>'
    echo "<string>${noplutil_dir}/err.log</string>"
  } > services/ai.pierless.noplutil.plist
  git add services/ai.pierless.noplutil.plist
  git commit -q -m "add noplutil plist"
  git push -q origin main
)
noplutil_bindir="$(bindir_without plutil)"
cat > "$noplutil_bindir/launchctl" <<'EOF'
#!/usr/bin/env bash
echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"
exit 0
EOF
chmod +x "$noplutil_bindir/launchctl"
if [ -d "$noplutil_dir" ]; then
  fail "plutil absent: log dir does not exist before the deploy (already present)"
else
  pass "plutil absent: log dir does not exist before the deploy"
fi
LAUNCHCTL_CALLS_LOG="$noplutil_calls" run_deploy env HOME="$noplutil_home" PIERLESS_SERVICES_DIR="services" \
  PATH="$noplutil_bindir"
assert_exit 0 "$DEPLOY_EXIT" "plutil absent: exits 0"
if [ -d "$noplutil_dir" ]; then
  pass "plutil absent: grep fallback still found StandardOutPath/StandardErrorPath and created the dir"
else
  fail "plutil absent: grep fallback still found StandardOutPath/StandardErrorPath and created the dir (missing $noplutil_dir)"
fi
noplutil_calls_content="$(cat "$noplutil_calls" 2>/dev/null)"
assert_contains "$noplutil_calls_content" "bootstrap" "plutil absent: launchctl bootstrap still ran"

# --- only StandardErrorPath is set: StandardOutPath is skipped cleanly --
new_fixture
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
erronly_home="$(new_tmpdir)"
erronly_out_dir="$(new_tmpdir)/erronly-out-should-not-exist"
erronly_err_dir="$(new_tmpdir)/erronly-err"
stub_bin plutil '
  case "$2" in
    StandardErrorPath) printf "%s" "$ERRONLY_ERR_VAL" ;;
    StandardOutPath) printf "" ;;
  esac
  exit 0
'
erronly_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$erronly_calls"
(
  cd "$DEV" || exit 1
  mkdir -p services
  echo '<key>StandardErrorPath</key><string>ignored-by-the-stub</string>' > services/ai.pierless.erronly.plist
  git add services/ai.pierless.erronly.plist
  git commit -q -m "add erronly plist"
  git push -q origin main
)
LAUNCHCTL_CALLS_LOG="$erronly_calls" \
  ERRONLY_ERR_VAL="${erronly_err_dir}/err.log" \
  run_deploy env HOME="$erronly_home" PIERLESS_SERVICES_DIR="services"
assert_exit 0 "$DEPLOY_EXIT" "StandardErrorPath only: exits 0"
if [ -d "$erronly_err_dir" ]; then
  pass "StandardErrorPath only: its log dir is created"
else
  fail "StandardErrorPath only: its log dir is created (missing $erronly_err_dir)"
fi
if [ -d "$erronly_out_dir" ]; then
  fail "StandardErrorPath only: no StandardOutPath dir is invented (found $erronly_out_dir)"
else
  pass "StandardErrorPath only: no StandardOutPath dir is invented"
fi
erronly_calls_content="$(cat "$erronly_calls" 2>/dev/null)"
assert_contains "$erronly_calls_content" "bootstrap" "StandardErrorPath only: launchctl bootstrap still ran"

# --- dry run: PIERLESS_DRY_RUN=1 and --dry-run change nothing, print the plan ---
# One commit behind, with a dirty tree, a package.json change, a new plist
# and PIERLESS_KICK set: every state-changing step has something to do.
for dry_mode in env flag; do
  new_fixture
  (
    cd "$DEV" || exit 1
    mkdir -p services
    echo '<plist dry v1/>' > services/ai.pierless.dry.plist
    echo '{"name":"fixture","v":3}' > package.json
    git add services/ai.pierless.dry.plist package.json
    git commit -q -m "dry-run commit"
    git push -q origin main
  )
  echo "local edit" >> "$HOST/README.md"
  echo "scratch" > "$HOST/scratch.txt"
  # The checkout already holds the remote commit (a fetch ran earlier), so
  # the counts can be read without the dry run fetching anything itself.
  git_quiet -C "$HOST" fetch origin
  stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
  dry_calls="$(new_tmpdir)/launchctl-calls.log"
  : > "$dry_calls"
  dry_home="$(new_tmpdir)"
  dry_head_before="$(git -C "$HOST" rev-parse HEAD)"
  dry_tracking_before="$(git -C "$HOST" rev-parse refs/remotes/origin/main)"
  dry_status_before="$(git -C "$HOST" status --porcelain)"
  if [ "$dry_mode" = "env" ]; then
    DEPLOY_ARGS="" LAUNCHCTL_CALLS_LOG="$dry_calls" run_deploy env HOME="$dry_home" PIERLESS_DRY_RUN=1 \
      PIERLESS_SERVICES_DIR=services PIERLESS_KICK="daemon.one" PIERLESS_ON_PARK="touch ran-on-park.txt" \
      PIERLESS_INSTALL="package.json=touch ran-install-hook.txt"
  else
    DEPLOY_ARGS="--dry-run" LAUNCHCTL_CALLS_LOG="$dry_calls" run_deploy env HOME="$dry_home" \
      PIERLESS_SERVICES_DIR=services PIERLESS_KICK="daemon.one" PIERLESS_ON_PARK="touch ran-on-park.txt" \
      PIERLESS_INSTALL="package.json=touch ran-install-hook.txt"
  fi
  assert_exit 0 "$DEPLOY_EXIT" "dry run ($dry_mode): exits 0"
  assert_eq "$dry_head_before" "$(git -C "$HOST" rev-parse HEAD)" "dry run ($dry_mode): HEAD unchanged"
  assert_eq "$dry_tracking_before" "$(git -C "$HOST" rev-parse refs/remotes/origin/main)" "dry run ($dry_mode): remote-tracking ref not updated"
  assert_empty "$(git -C "$HOST" stash list)" "dry run ($dry_mode): stash list unchanged"
  assert_eq "$dry_status_before" "$(git -C "$HOST" status --porcelain)" "dry run ($dry_mode): working tree unchanged"
  assert_empty "$(cat "$dry_calls")" "dry run ($dry_mode): launchctl stub log unchanged"
  if [ -e "$HOST/ran-install-hook.txt" ] || [ -e "$HOST/ran-on-park.txt" ]; then
    fail "dry run ($dry_mode): no install or park hook ran"
  else
    pass "dry run ($dry_mode): no install or park hook ran"
  fi
  assert_contains "$DEPLOY_STDOUT" "plan: hook: run PIERLESS_ON_PARK" "dry run ($dry_mode): plan line for the park command"
  assert_empty "$DEPLOY_LOG" "dry run ($dry_mode): deploy log file not written"
  if [ -e "$DEPLOY_LOCK_DIR" ] || [ -e "$DEPLOY_STATE_DIR" ] || [ -e "$dry_home/Library" ]; then
    fail "dry run ($dry_mode): no lock, state or LaunchAgents folder created"
  else
    pass "dry run ($dry_mode): no lock, state or LaunchAgents folder created"
  fi
  assert_contains "$DEPLOY_STDOUT" "plan: behind 1, ahead 0 of origin/main" "dry run ($dry_mode): plan line gives behind and ahead"
  assert_contains "$DEPLOY_STDOUT" "plan: park 2 file(s)" "dry run ($dry_mode): plan line names the parked files"
  assert_contains "$DEPLOY_STDOUT" "plan: fast-forward 1 commit(s)" "dry run ($dry_mode): plan line for the fast-forward"
  assert_contains "$DEPLOY_STDOUT" "plan: hook: install in" "dry run ($dry_mode): plan line for the install hook"
  assert_contains "$DEPLOY_STDOUT" "plan: hook: plist changes" "dry run ($dry_mode): plan line for the daemon load"
  assert_contains "$DEPLOY_STDOUT" "plan: hook: kickstart -k daemon.one" "dry run ($dry_mode): plan line for the kickstart"
  assert_eq "" "$(gh_output_value deployed)" "dry run ($dry_mode): GITHUB_OUTPUT not written"
done

# --- dry run: the remote commit is not in the checkout -> unknown, no fetch ---
new_fixture
(
  cd "$DEV" || exit 1
  echo "unseen" >> README.md
  git add README.md
  git commit -q -m "never fetched"
  git push -q origin main
)
echo "unseen local edit" >> "$HOST/README.md"
dry_unseen_head="$(git -C "$HOST" rev-parse HEAD)"
dry_unseen_tracking="$(git -C "$HOST" rev-parse refs/remotes/origin/main)"
DEPLOY_ARGS="--dry-run" run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "dry run, remote commit unseen: exits 0"
assert_contains "$DEPLOY_STDOUT" "plan: behind/ahead of origin/main unknown" "dry run, remote commit unseen: plan says unknown"
assert_contains "$DEPLOY_STDOUT" "plan: park 1 file(s) if behind: README.md" "dry run, remote commit unseen: park plan still printed"
assert_contains "$DEPLOY_STDOUT" "plan: hooks unknown" "dry run, remote commit unseen: hook plan says unknown"
assert_empty "$(git -C "$HOST" stash list)" "dry run, remote commit unseen: stash list unchanged"
assert_eq "$dry_unseen_tracking" "$(git -C "$HOST" rev-parse refs/remotes/origin/main)" "dry run, remote commit unseen: no fetch happened"
assert_eq "$dry_unseen_head" "$(git -C "$HOST" rev-parse HEAD)" "dry run, remote commit unseen: HEAD unchanged"

# --- dry run: unknown remote commit, clean tree ---
new_fixture
push_commit_from_dev "unseen clean"
DEPLOY_ARGS="--dry-run" run_deploy env
assert_contains "$DEPLOY_STDOUT" "plan: nothing to park, working tree clean" "dry run, unseen and clean: plan says nothing to park"

# --- dry run: up to date, with and without unfinished hooks ---
new_fixture
DEPLOY_ARGS="--dry-run" run_deploy env
assert_contains "$DEPLOY_STDOUT" "plan: up to date, nothing to deploy" "dry run, up to date: plan says nothing to deploy"
dry_first_sha="$(git -C "$HOST" rev-parse HEAD)"
push_commit_from_dev "second for resume"
git_quiet -C "$HOST" pull origin main
dry_marker_dir="$(new_tmpdir)"
printf '%s\n' "$dry_first_sha" > "$dry_marker_dir/last-hooked-sha"
DEPLOY_ARGS="--dry-run" run_deploy env PIERLESS_STATE_DIR="$dry_marker_dir"
assert_contains "$DEPLOY_STDOUT" "plan: up to date, nothing to pull — hooks would resume from $dry_first_sha" "dry run, up to date, marker behind: plan says hooks would resume"
assert_eq "$dry_first_sha" "$(cat "$dry_marker_dir/last-hooked-sha" | tr -d '[:space:]')" "dry run, up to date, marker behind: marker file untouched"

# --- dry run: behind with a clean tree and an older hook marker ---
push_commit_from_dev "third for resume"
git_quiet -C "$HOST" fetch origin
DEPLOY_ARGS="--dry-run" run_deploy env PIERLESS_STATE_DIR="$dry_marker_dir"
assert_contains "$DEPLOY_STDOUT" "plan: behind 1, ahead 0" "dry run, behind and clean: counts printed"
assert_contains "$DEPLOY_STDOUT" "plan: nothing to park, working tree clean" "dry run, behind and clean: plan says nothing to park"

# --- dry run: ahead only, and diverged ---
new_fixture
(
  cd "$HOST" || exit 1
  echo "host only" >> README.md
  git add README.md
  git commit -q -m "host-only commit"
)
DEPLOY_ARGS="--dry-run" run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "dry run, ahead: exits 0"
assert_contains "$DEPLOY_STDOUT" "plan: local has un-pushed commits" "dry run, ahead: plan says it would not pull"
push_commit_from_dev "origin side for diverge"
git_quiet -C "$HOST" fetch origin
dry_div_head="$(git -C "$HOST" rev-parse HEAD)"
DEPLOY_ARGS="--dry-run" run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "dry run, diverged: exits 0"
assert_contains "$DEPLOY_STDOUT" "plan: diverged" "dry run, diverged: plan says the fast-forward would be refused"
assert_eq "$dry_div_head" "$(git -C "$HOST" rev-parse HEAD)" "dry run, diverged: HEAD unchanged"

# --- dry run: stranded on a squash-merged branch -> plans the heal, not a refusal ---
# The host keeps a stale, unpruned origin/drystrand ref: the dry run must ask
# the remote itself, as the real run asks its ref after a pruning fetch.
new_fixture
(
  cd "$DEV" || exit 1
  git checkout -q -b drystrand
  echo "drystrand work" >> README.md
  git add README.md
  git commit -q -m "drystrand commit"
  git push -q origin drystrand
)
git_quiet -C "$HOST" fetch origin drystrand
git_quiet -C "$HOST" checkout drystrand
(
  cd "$DEV" || exit 1
  git checkout -q main
  git merge -q --squash drystrand
  git commit -q -m "squash-merge drystrand"
  git push -q origin main
  git push -q origin --delete drystrand
)
git_quiet -C "$HOST" fetch origin main
dry_strand_head="$(git -C "$HOST" rev-parse HEAD)"
dry_strand_refs="$(git -C "$HOST" for-each-ref refs/remotes)"
DEPLOY_ARGS="--dry-run" run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "dry run, stranded branch: exits 0"
assert_contains "$DEPLOY_STDOUT" "plan: switch from drystrand to main" "dry run, stranded branch: plan names the heal"
assert_contains "$DEPLOY_STDOUT" "plan: behind 1, ahead 0 of origin/main" "dry run, stranded branch: counts are for main, as the real run's"
assert_contains "$DEPLOY_STDOUT" "plan: fast-forward 1 commit(s)" "dry run, stranded branch: plan is the healed fast-forward"
assert_not_contains "$DEPLOY_STDOUT" "plan: diverged" "dry run, stranded branch: no refusal line"
assert_eq "drystrand" "$(git -C "$HOST" symbolic-ref --short HEAD)" "dry run, stranded branch: still on the old branch"
assert_eq "$dry_strand_head" "$(git -C "$HOST" rev-parse HEAD)" "dry run, stranded branch: HEAD unchanged"
assert_eq "$dry_strand_refs" "$(git -C "$HOST" for-each-ref refs/remotes)" "dry run, stranded branch: remote-tracking refs unchanged"
if [ -e "$DEPLOY_STATE_DIR" ]; then
  fail "dry run, stranded branch: no state folder created"
else
  pass "dry run, stranded branch: no state folder created"
fi

# --- dry run: the current-branch remote read fails -> unknown, never a heal ---
dry_lsfail_git="$(fake_git_failing 'ls-remote --exit-code*')"
DEPLOY_ARGS="--dry-run" run_deploy env PATH="$dry_lsfail_git:$PATH"
assert_exit 0 "$DEPLOY_EXIT" "dry run, branch read fails: exits 0"
assert_contains "$DEPLOY_STDOUT" "plan: behind/ahead of origin/main unknown" "dry run, branch read fails: plan says unknown"
assert_not_contains "$DEPLOY_STDOUT" "plan: switch" "dry run, branch read fails: no heal planned"

# --- fetch loses a ref-lock race to another fetch: fetch again, deploy ---
# Another fetch into the same repo moved origin/main forward between this
# fetch reading the ref and locking it. The git wrapper below plays that
# race RACE_FAIL_TIMES times (default once): it runs the real fetch, then
# fails it with git's own ref-lock message.
REAL_GIT="$(command -v git)"
race_fixture() {
  new_fixture
  push_commit_from_dev "race commit"
  RACE_OLD="$(git -C "$HOST" rev-parse refs/remotes/origin/main)"
  RACE_NEW="$(git -C "$ORIGIN" rev-parse refs/heads/main)"
  race_bindir="$(new_tmpdir)/race-bin"
  mkdir -p "$race_bindir"
  cat > "$race_bindir/git" <<EOF
#!/usr/bin/env bash
if [ "\$1" = fetch ]; then
  n="\$(cat "$race_bindir/fetches" 2>/dev/null || echo 0)"
  if [ "\$n" -lt "\${RACE_FAIL_TIMES:-1}" ]; then
    echo "\$((n + 1))" > "$race_bindir/fetches"
    "$REAL_GIT" "\$@" || exit \$?
    echo "error: cannot lock ref 'refs/remotes/origin/main': is at \$RACE_FOUND but expected \$RACE_EXPECTED" >&2
    exit 1
  fi
fi
exec "$REAL_GIT" "\$@"
EOF
  chmod +x "$race_bindir/git"
}

race_fixture
run_deploy env PATH="$race_bindir:$PATH" RACE_FOUND="$RACE_NEW" RACE_EXPECTED="$RACE_OLD"
assert_exit 0 "$DEPLOY_EXIT" "fetch ref-lock race, ref moved forward: exits 0"
assert_contains "$DEPLOY_LOG" "fetched again" "fetch ref-lock race: log names the second fetch"
assert_contains "$DEPLOY_LOG" "PULLED 1 commit(s)" "fetch ref-lock race: deploy still pulled"
assert_not_contains "$DEPLOY_LOG" "FETCH FAILED" "fetch ref-lock race: no FETCH FAILED line"

race_fixture
run_deploy env PATH="$race_bindir:$PATH" RACE_FOUND="$RACE_OLD" RACE_EXPECTED="$RACE_NEW"
assert_exit 5 "$DEPLOY_EXIT" "fetch ref-lock, ref found older than expected: exits 5"
assert_contains "$DEPLOY_LOG" "FETCH FAILED" "fetch ref-lock, ref found older: logs FETCH FAILED"
assert_not_contains "$DEPLOY_LOG" "fetched again" "fetch ref-lock, ref found older: no second fetch"

race_fixture
run_deploy env PATH="$race_bindir:$PATH" RACE_FOUND="$RACE_NEW" RACE_EXPECTED="$RACE_OLD" RACE_FAIL_TIMES=2
assert_exit 5 "$DEPLOY_EXIT" "fetch ref-lock race twice: fetches again once only, exits 5"
assert_contains "$DEPLOY_LOG" "FETCH FAILED" "fetch ref-lock race twice: logs FETCH FAILED"
assert_eq "2" "$(cat "$race_bindir/fetches")" "fetch ref-lock race twice: two fetches, no third"

# --- services hook: a changed plist waits for its old job to unload ---
# A running KeepAlive job is still listed for a moment after bootout
# returns; bootstrapping in that window fails with error 5. The stub lists
# the label for UNLOAD_LISTED_FOR more checks after bootout, then drops it.
# sleep is stubbed for these three runs only, so each wait costs no time.
unload_plist_fixture() {
  new_fixture
  (
    cd "$DEV" || exit 1
    mkdir -p services
    echo '<plist unload v1/>' > services/ai.pierless.unload.plist
    git add services/ai.pierless.unload.plist
    git commit -q -m "add unload plist"
    git push -q origin main
  )
  unload_home="$(new_tmpdir)"
  unload_calls="$(new_tmpdir)/launchctl-calls.log"
  : > "$unload_calls"
}
stub_bin launchctl '
echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"
case "$1" in
  bootout) echo "${UNLOAD_LISTED_FOR:-0}" > "$LAUNCHCTL_CALLS_LOG.listed"; exit "${BOOTOUT_EXIT:-0}" ;;
  print)
    n="$(cat "$LAUNCHCTL_CALLS_LOG.listed" 2>/dev/null || echo 0)"
    [ "$n" -gt 0 ] || exit 113
    echo "$((n - 1))" > "$LAUNCHCTL_CALLS_LOG.listed"; exit 0 ;;
  bootstrap)
    n="$(cat "$LAUNCHCTL_CALLS_LOG.listed" 2>/dev/null || echo 0)"
    [ "$n" -gt 0 ] && exit 5; exit 0 ;;
  *) exit 0 ;;
esac
'
stub_bin sleep 'exit 0'
unload_plist_fixture
LAUNCHCTL_CALLS_LOG="$unload_calls" UNLOAD_LISTED_FOR=2 run_deploy env HOME="$unload_home" \
  PIERLESS_SERVICES_DIR="services" PIERLESS_UNLOAD_WAIT=10
assert_exit 0 "$DEPLOY_EXIT" "reload of a running job: exits 0"
assert_contains "$DEPLOY_LOG" "PULLED 1 commit(s)" "reload of a running job: deploy logs PULLED"
assert_not_contains "$DEPLOY_LOG" "bootstrap FAILED" "reload of a running job: no bootstrap failure"
unload_seq="$(sed 's/ gui.*//' "$unload_calls" | tr '\n' ' ')"
assert_eq "launchctl bootout launchctl print launchctl print launchctl print launchctl bootstrap " "$unload_seq" \
  "reload of a running job: bootstrap waits until print no longer lists the label"

unload_plist_fixture
LAUNCHCTL_CALLS_LOG="$unload_calls" BOOTOUT_EXIT=3 run_deploy env HOME="$unload_home" \
  PIERLESS_SERVICES_DIR="services" PIERLESS_UNLOAD_WAIT=10
assert_exit 0 "$DEPLOY_EXIT" "bootout says no such process: exits 0"
unload_seq="$(sed 's/ gui.*//' "$unload_calls" | tr '\n' ' ')"
assert_eq "launchctl bootout launchctl print launchctl bootstrap " "$unload_seq" \
  "bootout says no such process: bootstrap follows at once"

unload_plist_fixture
LAUNCHCTL_CALLS_LOG="$unload_calls" UNLOAD_LISTED_FOR=99 run_deploy env HOME="$unload_home" \
  PIERLESS_SERVICES_DIR="services" PIERLESS_UNLOAD_WAIT=2
assert_exit 2 "$DEPLOY_EXIT" "job never unloads: the wait is capped and the failed bootstrap still exits 2"
assert_contains "$DEPLOY_LOG" "still listed 2s after bootout" "job never unloads: log names the capped wait"
assert_contains "$DEPLOY_LOG" "hook: launchctl bootstrap FAILED for ai.pierless.unload" "job never unloads: bootstrap failure still logged"
unstub_bin sleep

test_summary_and_exit
