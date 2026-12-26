#!/usr/bin/env bash
# tests/apply.test.sh — the apply step end to end: bin/deploy.sh against a
# fixture repository with a fake launchctl. Three jobs (one plain, one
# drain, one off); a commit that changes two of them is restarted, signalled
# and proven; a second commit whose job never proves, and that changes the
# draining job too, is undone with no second signal, to the commit before
# the first, since the first's drain is still open.
# Each of the five parts (the job file, the restart, the drain, the proof
# and the undo) has an assertion here that fails without it.
#
# No associative arrays and no `set -u`: macOS's bash 3.2 (see tests/lib.sh).

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"
# shellcheck source=tests/deploy-fixture.sh
source "$HERE/deploy-fixture.sh"

# The fake launchctl reports every job loaded and running under pid 4242,
# and records every call. No test calls the real launchctl.
LAUNCHCTL_CALLS_LOG="$(new_tmpdir)/launchctl.calls"
export LAUNCHCTL_CALLS_LOG
: > "$LAUNCHCTL_CALLS_LOG"
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"
case "$1" in print) printf "%s\n" "state = running" "pid = 4242" ;; esac
exit 0'

STATE="$(new_tmpdir)/state"
deploy() {
  run_deploy env PIERLESS_STATE_DIR="$STATE" PIERLESS_INSTALL=none PIERLESS_PROOF_POLL=0.1 "$@"
}
calls() { grep -c "$1" "$LAUNCHCTL_CALLS_LOG"; }
host_head() { git -C "$HOST" rev-parse HEAD; }

# --- the job file arrives ---------------------------------------------------
# web proves by a command that prints the checkout's commit, unless
# web/broken is there: then it never reports one, like a crash loop.
new_fixture
(
  cd "$DEV" || exit 1
  mkdir -p .pierless web queue report
  cat > .pierless/jobs.json <<'JSON'
{
  "undo": true,
  "jobs": [
    {"label": "com.example.web", "paths": ["web"], "mode": "restart",
     "proof": {"command": "test -f web/broken || git rev-parse HEAD", "seconds": 1}},
    {"label": "com.example.queue", "paths": ["queue"], "mode": "drain",
     "drain": {"signal": "USR2", "seconds": 600}},
    {"label": "com.example.report", "paths": ["report", "queue"], "mode": "restart", "off": true}
  ]
}
JSON
  echo one > web/app.sh
  echo one > queue/worker.sh
  echo one > report/nightly.sh
  git add -A
  git commit -q -m "job file"
  git push -q origin main
)
FIRST="$(git -C "$DEV" rev-parse HEAD)"
deploy
assert_exit 0 "$DEPLOY_EXIT" "job file: the first deploy exits 0"
assert_contains "$DEPLOY_LOG" "apply: first deploy with .pierless/jobs.json" "job file: the first deploy reads it and restarts nothing"
assert_eq "0" "$(calls kickstart)" "job file: no restart on the first deploy"
assert_eq "$FIRST" "$(cat "$STATE/last-good-sha")" "job file: the first deploy is the last good commit"

# --- a commit that changes two jobs -----------------------------------------
: > "$LAUNCHCTL_CALLS_LOG"
(
  cd "$DEV" || exit 1
  echo two >> web/app.sh
  echo two >> queue/worker.sh
  git commit -q -am "change web and queue"
  git push -q origin main
)
BOTH="$(git -C "$DEV" rev-parse HEAD)"
deploy
assert_exit 0 "$DEPLOY_EXIT" "change: the deploy exits 0"
assert_eq "$BOTH" "$(host_head)" "change: the checkout is on the new commit"
assert_contains "$DEPLOY_LOG" "apply: com.example.web: restarted" "restart: the plain job is restarted"
assert_eq "1" "$(calls "kickstart -k gui/[0-9]*/com.example.web$")" "restart: once, with kickstart -k"
assert_contains "$DEPLOY_LOG" "apply: com.example.queue: drain: signalled (SIGUSR2)" "drain: the drain job gets its signal"
assert_eq "1" "$(calls "kill SIGUSR2 gui/[0-9]*/com.example.queue$")" "drain: the signal goes through launchctl kill"
assert_eq "0" "$(calls "kickstart.*com.example.queue")" "drain: the drain job is not ended"
assert_contains "$DEPLOY_LOG" "apply: com.example.report: left: off in the file" "off: the job marked off is left alone"
assert_eq "0" "$(calls "com.example.report")" "off: launchctl is never called for it"
assert_contains "$DEPLOY_LOG" "proof: com.example.web: proven $BOTH" "proof: the plain job is proven on the new commit"
assert_contains "$DEPLOY_LOG" "proof: com.example.queue: draining" "proof: the drain job is reported draining"
assert_contains "$DEPLOY_LOG" "proof: 2 job(s): 1 proven, 0 running (no commit proof), 1 draining, 0 not proven" "proof: the summary line"
assert_contains "$(cat "$STATE/proof.json" 2>/dev/null)" "\"ok\": true" "proof: proof.json says ok"
assert_eq "$FIRST" "$(cat "$STATE/last-good-sha")" "proof: the last good commit does not move while the drain job drains"

# --- a commit whose job never proves is undone ------------------------------
: > "$LAUNCHCTL_CALLS_LOG"
(
  cd "$DEV" || exit 1
  echo broken > web/broken
  echo three >> queue/worker.sh
  git add web/broken queue/worker.sh
  git commit -q -m "break web, change queue"
  git push -q origin main
)
BAD="$(git -C "$DEV" rev-parse HEAD)"
deploy
assert_exit 2 "$DEPLOY_EXIT" "undo: the deploy step fails"
assert_contains "$DEPLOY_LOG" "proof: com.example.web: not proven: nothing, expected $BAD" "proof: the broken job is not proven"
assert_eq "$FIRST" "$(host_head)" "undo: the checkout is back on the last good commit"
assert_eq "2" "$(calls "kickstart -k gui/[0-9]*/com.example.web$")" "undo: web is restarted for the failed commit, then for the last good one"
assert_contains "$DEPLOY_LOG" "undo proof: com.example.web: proven $FIRST" "undo: web is proven on the last good commit"
assert_eq "0" "$(calls "kill SIGUSR2 gui/[0-9]*/com.example.queue$")" "undo: the open drain gets no second signal"
assert_eq "0" "$(calls "kickstart.*com.example.queue")" "undo: the open drain is not ended"
assert_eq "1" "$(find "$STATE" -name 'com.example.queue@drain' | wc -l | tr -d ' ')" "undo: one drain record for the drain job"
assert_eq "$BAD $FIRST" "$(cat "$STATE/held" 2>/dev/null)" "undo: the failed commit is held"
assert_contains "$DEPLOY_LOG" "EXIT 2: $BAD undone (not proven: com.example.web); the checkout is on $FIRST; revert it: git revert --no-edit $FIRST..$BAD" "undo: the last line names the commits and the revert"

test_summary_and_exit
