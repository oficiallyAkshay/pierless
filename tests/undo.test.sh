#!/usr/bin/env bash
# tests/undo.test.sh — bin/deploy.sh: the undo ("undo": true in the job
# file). A job not proven on a new commit puts the checkout back on its last
# good commit, restarts and proves the job there, and holds it there until a
# newer commit; each safety limit refuses the undo and says why.
#
# No associative arrays and no `set -u`: macOS's bash 3.2 (see tests/lib.sh).

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"
# shellcheck source=tests/deploy-fixture.sh
source "$HERE/deploy-fixture.sh"

# The fake launchctl reports every job loaded and records every call. No
# test calls the real launchctl.
LAUNCHCTL_CALLS_LOG="$(new_tmpdir)/launchctl.calls"
export LAUNCHCTL_CALLS_LOG
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'

# The job prints the checkout's commit, unless web/broken is in the
# checkout: then it never reports a commit, like a job in a crash loop.
PROVES_UNLESS_BROKEN='test -f web/broken || git rev-parse HEAD'

# undo_fixture UNDO PROOF — a fresh fixture whose first deploy pulls a job
# file with "undo": UNDO and one job, com.example.web, on web/ with the
# proof command PROOF. Its state is in UNDO_STATE; GOOD is that first
# commit, recorded as the last good one.
undo_fixture() {
  new_fixture
  UNDO_STATE="$(new_tmpdir)/state"
  (
    cd "$DEV" || exit 1
    mkdir -p .pierless web
    printf '{"undo": %s, "jobs": [{"label": "com.example.web", "paths": ["web"], "mode": "restart", "proof": {"command": "%s", "seconds": 1}}]}\n' "$1" "$2" > .pierless/jobs.json
    echo one > web/app.sh
    git add -A
    git commit -q -m "job file"
    git push -q origin main
  )
  deploy_undo
  GOOD="$(git -C "$DEV" rev-parse HEAD)"
  assert_exit 0 "$DEPLOY_EXIT" "fixture: the first deploy exits 0"
  assert_eq "$GOOD" "$(cat "$UNDO_STATE/last-good-sha")" "fixture: the clean deploy is recorded as the last good commit"
  : > "$LAUNCHCTL_CALLS_LOG"
}

# deploy_undo [KEY=VALUE...] — one deploy with the fixture's state.
deploy_undo() {
  run_deploy env PIERLESS_STATE_DIR="$UNDO_STATE" PIERLESS_INSTALL=none PIERLESS_PROOF_POLL=0.1 "$@"
}

# push_broken — DEV pushes a commit that adds web/broken; BAD is its commit.
push_broken() {
  (
    cd "$DEV" || exit 1
    echo broken > web/broken
    git add web/broken
    git commit -q -m "break the job"
    git push -q origin main
  )
  BAD="$(git -C "$DEV" rev-parse HEAD)"
}

host_head() { git -C "$HOST" rev-parse HEAD; }
last_line() { printf '%s\n' "$DEPLOY_LOG" | tail -n 1 | sed 's/^\[[^]]*\] //'; }
kicks() { grep -c "kickstart -k gui/[0-9]*/com.example.web\$" "$LAUNCHCTL_CALLS_LOG"; }

# --- a job that never reports the new commit: undo to the last good one -----
undo_fixture true "$PROVES_UNLESS_BROKEN"
push_broken
deploy_undo
assert_exit 2 "$DEPLOY_EXIT" "undo: the deploy step fails"
assert_eq "$GOOD" "$(host_head)" "undo: the checkout is on the last good commit"
assert_empty "$(git -C "$HOST" status --porcelain)" "undo: the checkout is clean"
assert_eq "2" "$(kicks)" "undo: the job is restarted for the failed commit, then for the last good one"
assert_contains "$DEPLOY_LOG" "proof: com.example.web: not proven:" "undo: the failed commit's proof line"
assert_contains "$DEPLOY_LOG" "undo proof: com.example.web: proven $GOOD" "undo: the job is proven on the last good commit"
assert_contains "$DEPLOY_LOG" "UNDO: $BAD failed its proof; not proven: com.example.web" "undo: the block names the failed commit and the job"
assert_contains "$DEPLOY_LOG" "UNDO: the checkout is on $GOOD, the last good commit; its hooks passed and its jobs are proven" "undo: the block names the last good commit"
assert_contains "$DEPLOY_LOG" "UNDO: revert it in the repository: git revert --no-edit $GOOD..$BAD" "undo: the block gives the revert line"
assert_eq "EXIT 2: $BAD undone (not proven: com.example.web); the checkout is on $GOOD; revert it: git revert --no-edit $GOOD..$BAD" "$(last_line)" "undo: the last line, which the alert quotes, holds all of it"
assert_eq "$BAD $GOOD" "$(cat "$UNDO_STATE/held")" "undo: the hold is recorded outside the checkout"
assert_eq "$GOOD" "$(cat "$UNDO_STATE/last-hooked-sha")" "undo: the hook marker is the last good commit"
assert_eq "$GOOD" "$(cat "$UNDO_STATE/last-good-sha")" "undo: the last good commit stays"

# The revert line undoes the commits in the repository: run in DEV, it
# brings back the last good commit's files.
git -C "$DEV" config user.email "dev@example.com"
git -C "$DEV" config user.name "dev"
undo_revert="$(last_line)"
undo_revert="${undo_revert##*revert it: }"
( cd "$DEV" && eval "$undo_revert" ) >/dev/null 2>&1
assert_empty "$(git -C "$DEV" diff "$GOOD" HEAD --name-only)" "undo: the revert line, run in the repository, restores the last good tree"
git -C "$DEV" reset -q --hard "$BAD"

# A second deploy of the same failed commit does nothing and says why.
: > "$LAUNCHCTL_CALLS_LOG"
deploy_undo
assert_exit 0 "$DEPLOY_EXIT" "held: a deploy of the failed commit exits 0"
assert_eq "$GOOD" "$(host_head)" "held: the checkout stays on the last good commit"
assert_eq "0" "$(kicks)" "held: no restart"
assert_contains "$(last_line)" "HELD: the checkout stays on $GOOD, the last good commit: $BAD was undone" "held: the log says why nothing is deployed"
assert_eq "false" "$(gh_output_value deployed)" "held: no deploy is reported"
DEPLOY_ARGS=--dry-run deploy_undo
assert_contains "$DEPLOY_STDOUT" "HELD: the checkout stays on $GOOD" "held: the dry run says the same"
assert_not_contains "$DEPLOY_STDOUT" "fast-forward" "held: the dry run plans no fast-forward"

# A newer commit clears the hold and deploys as usual.
(
  cd "$DEV" || exit 1
  git rm -q web/broken
  echo two >> web/app.sh
  git commit -q -am "fix the job"
  git push -q origin main
)
fixed="$(git -C "$DEV" rev-parse HEAD)"
DEPLOY_ARGS=--dry-run deploy_undo
assert_contains "$DEPLOY_STDOUT" "plan: clear the hold: origin/main is no longer $BAD" "newer commit: the dry run plans to clear the hold"
assert_eq "$BAD $GOOD" "$(cat "$UNDO_STATE/held")" "newer commit: the dry run keeps the hold"
assert_eq "$GOOD" "$(host_head)" "newer commit: the dry run leaves the checkout"
deploy_undo
assert_exit 0 "$DEPLOY_EXIT" "newer commit: the deploy exits 0"
assert_eq "$fixed" "$(host_head)" "newer commit: the checkout is on it"
assert_contains "$DEPLOY_LOG" "hold cleared: origin/main is no longer $BAD" "newer commit: the hold is cleared"
assert_true "$([ ! -e "$UNDO_STATE/held" ]; echo $?)" "newer commit: no hold is left"
assert_contains "$DEPLOY_LOG" "proof: com.example.web: proven $fixed" "newer commit: the job is proven on it"
assert_eq "$fixed" "$(cat "$UNDO_STATE/last-good-sha")" "newer commit: it is the new last good commit"

# --- undo off: the proof failure only fails the deploy ----------------------
undo_fixture false "$PROVES_UNLESS_BROKEN"
push_broken
deploy_undo
assert_exit 2 "$DEPLOY_EXIT" "undo off: the deploy step fails"
assert_eq "$BAD" "$(host_head)" "undo off: the checkout stays on the new commit"
assert_not_contains "$DEPLOY_LOG" "UNDO:" "undo off: no undo block"
assert_eq "1" "$(kicks)" "undo off: one restart only"
assert_true "$([ ! -e "$UNDO_STATE/held" ]; echo $?)" "undo off: no hold"
assert_eq "$GOOD" "$(cat "$UNDO_STATE/last-good-sha")" "undo off: the failed commit is not recorded as good"

# --- safety limits: no undo, and a clear report -----------------------------
# refused CASE REASON — the deploy failed, the checkout stays on BAD, no hold,
# and the block says why.
refused() {
  assert_exit 2 "$DEPLOY_EXIT" "$1: the deploy step fails"
  assert_eq "$BAD" "$(host_head)" "$1: the checkout stays on the failed commit"
  assert_true "$([ ! -e "$UNDO_STATE/held" ]; echo $?)" "$1: no hold"
  assert_eq "1" "$(kicks)" "$1: no restart for an undo"
  assert_contains "$DEPLOY_LOG" "UNDO: $BAD failed its proof; not proven: com.example.web" "$1: the block names the failed commit and the job"
  assert_contains "$DEPLOY_LOG" "UNDO: no undo, $2; the checkout stays on $BAD" "$1: the block says why"
  assert_contains "$(last_line)" "EXIT 2: jobs not proven on $BAD (com.example.web), and no undo: $2" "$1: the last line says why"
}

# No last good commit recorded (the first deploy).
undo_fixture true "$PROVES_UNLESS_BROKEN"
rm -f "$UNDO_STATE/last-good-sha"
push_broken
deploy_undo
refused "no last good commit" "no last good commit is recorded for this checkout (its first deploy)"

# Uncommitted edits Pierless did not stash: a hook edits a tracked file.
undo_fixture true "$PROVES_UNLESS_BROKEN"
push_broken
deploy_undo PIERLESS_INSTALL="broken=echo edit >> app.sh"
refused "uncommitted edits" "the checkout has uncommitted edits that Pierless did not stash"
assert_contains "$(git -C "$HOST" status --porcelain)" "web/app.sh" "uncommitted edits: the edit is left in place"
assert_contains "$DEPLOY_LOG" "UNDO: revert it in the repository: git revert --no-edit $GOOD..$BAD" "uncommitted edits: the block still gives the revert line"

# Edits that Pierless stashed before the pull do not stop the undo.
undo_fixture true "$PROVES_UNLESS_BROKEN"
echo local >> "$HOST/README.md"
push_broken
deploy_undo
assert_eq "$GOOD" "$(host_head)" "stashed edits: the undo runs"
assert_contains "$(git -C "$HOST" stash list)" "pierless park" "stashed edits: they stay in the stash"

# A diverged checkout: a hook commits on the checkout, so it is no longer on
# the failed commit.
undo_fixture true "$PROVES_UNLESS_BROKEN"
push_broken
deploy_undo PIERLESS_INSTALL="broken=git commit -q --allow-empty -m local"
assert_exit 2 "$DEPLOY_EXIT" "diverged: the deploy step fails"
assert_true "$([ "$(host_head)" != "$GOOD" ]; echo $?)" "diverged: the checkout is not moved to the last good commit"
assert_true "$([ ! -e "$UNDO_STATE/held" ]; echo $?)" "diverged: no hold"
assert_contains "$DEPLOY_LOG" "UNDO: no undo, the checkout has diverged: it is no longer on $BAD of origin/main" "diverged: the block says why"

# A last good commit that is not an ancestor of the failed one (here a commit
# beside it) is never used: the checkout never moves to it.
undo_fixture true "$PROVES_UNLESS_BROKEN"
side="$(git -C "$HOST" commit-tree "$GOOD^{tree}" -p "$GOOD" -m side)"
echo "$side" > "$UNDO_STATE/last-good-sha"
push_broken
deploy_undo
refused "not an ancestor" "the last good commit $side is not an older commit of $BAD"
assert_true "$([ "$(host_head)" != "$side" ]; echo $?)" "not an ancestor: the checkout is never on that commit"

# The undo itself is not proven: the job never reports any commit. The
# checkout stays on the last good commit, held, and nothing more changes.
undo_fixture true "true"
push_broken
deploy_undo
assert_exit 2 "$DEPLOY_EXIT" "undo not proven: the deploy step fails"
assert_eq "$GOOD" "$(host_head)" "undo not proven: the checkout stays on the last good commit"
assert_eq "2" "$(kicks)" "undo not proven: one restart for each commit, no more"
assert_contains "$DEPLOY_LOG" "undo proof: com.example.web: not proven" "undo not proven: the undo's proof line"
assert_contains "$DEPLOY_LOG" "UNDO: FAILED, the undo is not proven either on $GOOD: com.example.web; nothing more is changed" "undo not proven: the block reports both failures"
assert_eq "EXIT 2: $BAD not proven (com.example.web), and the undo to $GOOD not proven either (com.example.web); revert it: git revert --no-edit $GOOD..$BAD" "$(last_line)" "undo not proven: the last line names both"
assert_eq "$BAD $GOOD" "$(cat "$UNDO_STATE/held")" "undo not proven: the checkout is held"
assert_eq "$GOOD" "$(cat "$UNDO_STATE/last-good-sha")" "undo not proven: the last good commit stays"

# A failed commit that came in by a merge: the revert line reverts each
# commit of its first-parent line, the merge with -m 1, newest first.
undo_fixture true "$PROVES_UNLESS_BROKEN"
(
  cd "$DEV" || exit 1
  echo note >> README.md
  git commit -q -am "a note"
  git checkout -q -b topic
  echo broken > web/broken
  git add web/broken
  git commit -q -m "break the job"
  git checkout -q main
  git merge -q --no-ff -m "merge topic" topic
  git push -q origin main
)
BAD="$(git -C "$DEV" rev-parse HEAD)"
note="$(git -C "$DEV" rev-parse HEAD^1)"
deploy_undo
assert_exit 2 "$DEPLOY_EXIT" "merge: the deploy step fails"
assert_eq "$GOOD" "$(host_head)" "merge: the checkout is on the last good commit"
assert_contains "$DEPLOY_LOG" "UNDO: revert it in the repository: git revert --no-edit -m 1 $BAD && git revert --no-edit $note" "merge: the revert line reverts the merge with -m 1, then the commit before it"

# A reset that fails (a hook left the index locked) changes nothing more and
# says so.
undo_fixture true "$PROVES_UNLESS_BROKEN"
push_broken
deploy_undo PIERLESS_INSTALL='broken=touch "$(git rev-parse --git-dir)/index.lock"'
refused "reset fails" "git reset to $GOOD failed"
rm -f "$HOST/.git/index.lock"

# --- a drain job blamed on the commit it drained for -------------------------
# Two jobs: com.example.web (restart, on web/, proven by the checkout's
# commit unless web/broken is there) and com.example.queue (drain, on
# queue/, proven by a file outside the checkout). The fake launchctl runs
# queue under the pid in QUEUE_PID.
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"
case "$*" in "print gui/"*/com.example.queue) printf "%s\n" "state = running" "pid = $QUEUE_PID" ;; esac
exit 0'
export QUEUE_PID=4242

# drain_fixture — a fresh fixture with the two jobs; BEFORE is its first
# commit, the last good one. Then DEV pushes C2, which changes only
# queue/: queue gets its signal, and its drain is open.
drain_fixture() {
  new_fixture
  UNDO_STATE="$(new_tmpdir)/state"
  QUEUE_PROOF="$(new_tmpdir)/queue.commit"
  QUEUE_PID=4242
  (
    cd "$DEV" || exit 1
    mkdir -p .pierless web queue
    printf '{"undo": true, "jobs": [%s, %s]}\n' \
      '{"label": "com.example.web", "paths": ["web"], "mode": "restart", "proof": {"command": "test -f web/broken || git rev-parse HEAD", "seconds": 1}}' \
      "{\"label\": \"com.example.queue\", \"paths\": [\"queue\"], \"mode\": \"drain\", \"drain\": {\"signal\": \"USR2\", \"seconds\": 600}, \"proof\": {\"file\": \"$QUEUE_PROOF\", \"seconds\": 1}}" \
      > .pierless/jobs.json
    echo one > web/app.sh
    echo one > queue/consumer.sh
    git add -A
    git commit -q -m "job file"
    git push -q origin main
  )
  deploy_undo
  BEFORE="$(git -C "$DEV" rev-parse HEAD)"
  (
    cd "$DEV" || exit 1
    echo two >> queue/consumer.sh
    git commit -q -am "change the queue"
    git push -q origin main
  )
  C2="$(git -C "$DEV" rev-parse HEAD)"
  deploy_undo
}

# push_web [FILE] — DEV pushes C3, which changes only web/ (adds web/FILE).
push_web() {
  (
    cd "$DEV" || exit 1
    echo three > "web/${1:-app.sh}"
    git add web
    git commit -q -m "change the web job"
    git push -q origin main
  )
  C3="$(git -C "$DEV" rev-parse HEAD)"
}

# The queue comes back under a new pid on the old commit: the drain closes
# on C3, which changes only the healthy web job. C2 is blamed and undone.
drain_fixture
assert_exit 0 "$DEPLOY_EXIT" "drain blamed: the deploy of C2 exits 0"
assert_contains "$DEPLOY_LOG" "proof: com.example.queue: draining" "drain blamed: queue drains for C2"
assert_eq "$BEFORE" "$(cat "$UNDO_STATE/last-good-sha")" "drain blamed: the last good commit stays before C2 while queue drains for it"
echo "$BEFORE" > "$QUEUE_PROOF"
QUEUE_PID=5151
push_web
deploy_undo
assert_exit 2 "$DEPLOY_EXIT" "drain blamed: the deploy of C3 fails"
assert_contains "$DEPLOY_LOG" "proof: com.example.queue: not proven: $BEFORE, expected $C3; drained for $C2" "drain blamed: the proof line names the commit the drain was for"
assert_contains "$DEPLOY_LOG" "UNDO: $C2 failed its proof, when its drain closed on $C3; not proven: com.example.queue" "drain blamed: the block blames C2, not C3"
assert_eq "$BEFORE" "$(host_head)" "drain blamed: the checkout is on the commit before C2"
assert_contains "$DEPLOY_LOG" "UNDO: revert it in the repository: git revert --no-edit $BEFORE..$C2" "drain blamed: the revert line names C2"
assert_not_contains "$DEPLOY_LOG" "..$C3" "drain blamed: no revert line names C3"
assert_eq "EXIT 2: $C2 undone (not proven: com.example.queue); the checkout is on $BEFORE; revert it: git revert --no-edit $BEFORE..$C2" "$(last_line)" "drain blamed: the last line names C2"
assert_true "$([ ! -e "$UNDO_STATE/held" ]; echo $?)" "drain blamed: C3 is not held"
assert_not_contains "$DEPLOY_LOG" "UNDO: held:" "drain blamed: no held line"

# The queue comes back proven on C2, and C3 breaks the web job: the last good
# commit moves to C2, and the undo goes back to C2, not before it.
drain_fixture
echo "$C2" > "$QUEUE_PROOF"
QUEUE_PID=5151
push_web broken
deploy_undo
assert_contains "$DEPLOY_LOG" "proof: com.example.queue: proven $C2; drained for $C2" "drain proven: queue is proven on C2"
assert_eq "$C2" "$(cat "$UNDO_STATE/last-good-sha")" "drain proven: the last good commit moves to C2"
assert_contains "$DEPLOY_LOG" "UNDO: $C3 failed its proof; not proven: com.example.web" "drain proven: the block blames C3"
assert_eq "$C2" "$(host_head)" "drain proven: the checkout is on C2"
assert_eq "$C3 $C2" "$(cat "$UNDO_STATE/held")" "drain proven: C3 is held"

test_summary_and_exit
