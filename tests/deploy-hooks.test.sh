#!/usr/bin/env bash
# tests/deploy-hooks.test.sh — bin/deploy.sh: the services, kick and install hooks, worktree prune, other branches and parked edits.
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

# --- PIERLESS_SERVICES_DIR plist named <self-label>.plist is a hand step ---
# PIERLESS_SERVICES_DIR is documented as repo-relative (deploy.sh's own
# header comment) — an absolute path never matches the relative paths
# `git diff --name-only` reports, so the hook silently no-ops.
new_fixture
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
calls_log="$(new_tmpdir)/launchctl-calls.log"
: > "$calls_log"
(
  cd "$DEV" || exit 1
  mkdir -p services
  echo '<plist self-label v1/>' > services/ai.pierless.self.plist
  git add services/ai.pierless.self.plist
  git commit -q -m "add self plist"
  git push -q origin main
)
(
  cd "$HOST" || exit 1
  git pull -q origin main
)
(
  cd "$DEV" || exit 1
  echo '<plist self-label v2/>' > services/ai.pierless.self.plist
  git add services/ai.pierless.self.plist
  git commit -q -m "change self plist"
  git push -q origin main
)
LAUNCHCTL_CALLS_LOG="$calls_log" run_deploy env PIERLESS_SERVICES_DIR="services" PIERLESS_SELF_LABEL="ai.pierless.self"
assert_exit 0 "$DEPLOY_EXIT" "self-plist change: exits 0"
assert_contains "$DEPLOY_LOG" "reload it by hand" "self-plist change: log calls it a hand step"
calls_content="$(cat "$calls_log" 2>/dev/null || true)"
assert_not_contains "$calls_content" "ai.pierless.self" "self-plist change: launchctl never called with the self label"

# --- services hook: a new plist is copied and bootstrapped ---
new_fixture
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
new_plist_home="$(new_tmpdir)"
new_plist_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$new_plist_calls"
(
  cd "$DEV" || exit 1
  mkdir -p services
  echo '<plist new-daemon v1/>' > services/ai.pierless.newdaemon.plist
  git add services/ai.pierless.newdaemon.plist
  git commit -q -m "add new daemon plist"
  git push -q origin main
)
LAUNCHCTL_CALLS_LOG="$new_plist_calls" run_deploy env HOME="$new_plist_home" PIERLESS_SERVICES_DIR="services"
assert_exit 0 "$DEPLOY_EXIT" "new plist: exits 0"
installed_new_plist="$new_plist_home/Library/LaunchAgents/ai.pierless.newdaemon.plist"
if [ -f "$installed_new_plist" ]; then
  pass "new plist: copy lands in the fake HOME/Library/LaunchAgents"
else
  fail "new plist: copy lands in the fake HOME/Library/LaunchAgents (missing $installed_new_plist)"
fi
new_plist_calls_content="$(cat "$new_plist_calls")"
assert_contains "$new_plist_calls_content" "bootstrap" "new plist: launchctl bootstrap recorded"

# --- services hook: launchctl bootstrap itself fails -> HOOK_FAILED, exit 2 ---
new_fixture
(
  cd "$DEV" || exit 1
  mkdir -p services
  echo '<plist bootstrapfail v1/>' > services/ai.pierless.bootstrapfail.plist
  git add services/ai.pierless.bootstrapfail.plist
  git commit -q -m "add bootstrapfail plist"
  git push -q origin main
)
stub_bin launchctl '
case "$1" in
  bootstrap) exit 1 ;;
  *) exit 0 ;;
esac
'
bootstrapfail_home="$(new_tmpdir)"
run_deploy env HOME="$bootstrapfail_home" PIERLESS_SERVICES_DIR="services"
assert_exit 2 "$DEPLOY_EXIT" "bootstrap fails: exits 2"
assert_contains "$DEPLOY_LOG" "hook: launchctl bootstrap FAILED for ai.pierless.bootstrapfail" "bootstrap fails: log names the failed label"
bootstrapfail_head="$(git -C "$HOST" rev-parse HEAD)"
bootstrapfail_origin_head="$(git -C "$ORIGIN" rev-parse refs/heads/main)"
assert_eq "$bootstrapfail_origin_head" "$bootstrapfail_head" "bootstrap fails: pull still happened despite the hook failure"

# --- services hook: a plist renamed to .plist.disabled is unloaded ---
new_fixture
(
  cd "$DEV" || exit 1
  mkdir -p services
  echo '<plist to-disable v1/>' > services/ai.pierless.tobedisabled.plist
  git add services/ai.pierless.tobedisabled.plist
  git commit -q -m "add tobedisabled plist"
  git push -q origin main
)
( cd "$HOST" || exit 1; git pull -q origin main )
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
disable_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$disable_calls"
(
  cd "$DEV" || exit 1
  git mv services/ai.pierless.tobedisabled.plist services/ai.pierless.tobedisabled.plist.disabled
  git commit -q -m "disable daemon"
  git push -q origin main
)
LAUNCHCTL_CALLS_LOG="$disable_calls" run_deploy env HOME="$(new_tmpdir)" PIERLESS_SERVICES_DIR="services"
assert_exit 0 "$DEPLOY_EXIT" "disabled plist: exits 0"
assert_contains "$DEPLOY_LOG" "renamed to .disabled" "disabled plist: log calls out the rename"
disable_calls_content="$(cat "$disable_calls")"
assert_contains "$disable_calls_content" "bootout" "disabled plist: launchctl bootout recorded"
assert_contains "$disable_calls_content" "ai.pierless.tobedisabled" "disabled plist: bootout named the right label"

# --- services hook: a deleted plist is unloaded and its copy removed ---
new_fixture
(
  cd "$DEV" || exit 1
  mkdir -p services
  echo '<plist to-delete v1/>' > services/ai.pierless.todelete.plist
  git add services/ai.pierless.todelete.plist
  git commit -q -m "add todelete plist"
  git push -q origin main
)
( cd "$HOST" || exit 1; git pull -q origin main )
delete_home="$(new_tmpdir)"
mkdir -p "$delete_home/Library/LaunchAgents"
echo '<plist stale copy/>' > "$delete_home/Library/LaunchAgents/ai.pierless.todelete.plist"
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
delete_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$delete_calls"
(
  cd "$DEV" || exit 1
  git rm -q services/ai.pierless.todelete.plist
  git commit -q -m "remove todelete plist"
  git push -q origin main
)
LAUNCHCTL_CALLS_LOG="$delete_calls" run_deploy env HOME="$delete_home" PIERLESS_SERVICES_DIR="services"
assert_exit 0 "$DEPLOY_EXIT" "deleted plist: exits 0"
assert_contains "$DEPLOY_LOG" "gone (removed or renamed to .disabled) — unloading" "deleted plist: log calls out the removal"
delete_calls_content="$(cat "$delete_calls")"
assert_contains "$delete_calls_content" "bootout" "deleted plist: launchctl bootout recorded"
if [ -f "$delete_home/Library/LaunchAgents/ai.pierless.todelete.plist" ]; then
  fail "deleted plist: stale copy removed from LaunchAgents (still present)"
else
  pass "deleted plist: stale copy removed from LaunchAgents"
fi

# --- PIERLESS_KICK: kickstart called for every named label ---
new_fixture
push_commit_from_dev "kick commit"
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'
kick_calls="$(new_tmpdir)/launchctl-calls.log"
: > "$kick_calls"
LAUNCHCTL_CALLS_LOG="$kick_calls" run_deploy env PIERLESS_KICK="daemon.one daemon.two"
assert_exit 0 "$DEPLOY_EXIT" "kick: exits 0"
kick_calls_content="$(cat "$kick_calls")"
assert_contains "$kick_calls_content" "kickstart -k gui/" "kick: launchctl kickstart -k invoked"
assert_contains "$kick_calls_content" "daemon.one" "kick: daemon.one kicked"
assert_contains "$kick_calls_content" "daemon.two" "kick: daemon.two kicked"

# --- PIERLESS_KICK: kickstart itself fails -> HOOK_FAILED, exit 2 ---
new_fixture
push_commit_from_dev "kickfail commit"
stub_bin launchctl '
case "$1" in
  kickstart) exit 1 ;;
  *) exit 0 ;;
esac
'
run_deploy env PIERLESS_KICK="daemon.fail"
assert_exit 2 "$DEPLOY_EXIT" "kick fails: exits 2"
assert_contains "$DEPLOY_LOG" "hook: kickstart FAILED for daemon.fail" "kick fails: log names the failed label"

# --- PIERLESS_INSTALL=none skips every install hook ---
new_fixture
(
  cd "$DEV" || exit 1
  echo '{"name":"fixture","v":2}' > package.json
  git add package.json
  git commit -q -m "bump package.json"
  git push -q origin main
)
run_deploy env PIERLESS_INSTALL=none PIERLESS_DEBUG=1
assert_exit 0 "$DEPLOY_EXIT" "install=none: exits 0"
assert_contains "$DEPLOY_LOG" "PIERLESS_INSTALL=none, skipping install hooks" "install=none: log names the skip"
assert_not_contains "$DEPLOY_LOG" "hook: install in" "install=none: no install hook ran"

# --- custom glob=command pair runs in the changed file's directory ---
new_fixture
(
  cd "$DEV" || exit 1
  mkdir -p sub
  echo "x" > sub/marker.txt
  git add sub/marker.txt
  git commit -q -m "add marker"
  git push -q origin main
)
run_deploy env PIERLESS_INSTALL="marker.txt=touch ran-custom-hook.txt"
assert_exit 0 "$DEPLOY_EXIT" "custom glob: exits 0"
if [ -f "$HOST/sub/ran-custom-hook.txt" ]; then
  pass "custom glob: command ran in the changed file's directory"
else
  fail "custom glob: command ran in the changed file's directory (marker not found)"
fi

# --- install hook: the changed file's directory no longer exists on disk --
# (its only file was deleted in a later commit, so git removed the now-empty
# dir on checkout) -> skip logged, deploy still exits 0.
new_fixture
(
  cd "$DEV" || exit 1
  mkdir -p vanishing
  echo "x" > vanishing/marker.txt
  git add vanishing/marker.txt
  git commit -q -m "add vanishing marker"
  git push -q origin main
)
run_deploy env PIERLESS_INSTALL="marker.txt=true"
assert_exit 0 "$DEPLOY_EXIT" "vanishing dir setup: first pull exits 0"
(
  cd "$DEV" || exit 1
  git rm -q vanishing/marker.txt
  git commit -q -m "remove vanishing marker"
  git push -q origin main
)
run_deploy env PIERLESS_INSTALL="marker.txt=true"
assert_exit 0 "$DEPLOY_EXIT" "vanishing dir: exits 0"
assert_contains "$DEPLOY_LOG" "is not a directory" "vanishing dir: log names the skip"
assert_contains "$DEPLOY_LOG" "hook: skip install" "vanishing dir: log calls it a skip, not a failure"

# --- PIERLESS_DEBUG=1 prints debug lines; unset prints none ---
new_fixture
run_deploy env PIERLESS_DEBUG=1
assert_exit 0 "$DEPLOY_EXIT" "debug on: exits 0"
assert_contains "$DEPLOY_LOG" "debug: behind=0 ahead=0" "debug on: debug lines present"

new_fixture
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "debug off: exits 0"
assert_not_contains "$DEPLOY_LOG" "debug:" "debug off: no debug lines"

# --- worktree prune: gh reports MERGED for one branch, OPEN for another ---
new_fixture
push_commit_from_dev "worktree-prune commit"
wt_merged="$(new_tmpdir)/wt-merged"
wt_open="$(new_tmpdir)/wt-open"
git -C "$HOST" worktree add -q -b feature-merged "$wt_merged" >/dev/null 2>&1
git -C "$HOST" worktree add -q -b feature-open "$wt_open" >/dev/null 2>&1
merged_tip="$(git -C "$HOST" rev-parse feature-merged)"
stub_bin gh '
case "$1 $2" in
  "pr list") echo "42 feature-merged '"$merged_tip"'"; exit 0 ;;
  *) exit 1 ;;
esac
'
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "worktree prune: exits 0"
assert_contains "$DEPLOY_LOG" "worktree PRUNED" "worktree prune: log names a pruned worktree"
assert_contains "$DEPLOY_LOG" "(feature-merged, merged PR #42)" "worktree prune: merged branch pruned with its PR number"
assert_contains "$DEPLOY_LOG" "clean but no merged PR found, keeping" "worktree prune: open branch kept"
if [ -d "$wt_merged" ]; then
  fail "worktree prune: merged worktree removed (still present)"
else
  pass "worktree prune: merged worktree removed"
fi
if [ -d "$wt_open" ]; then
  pass "worktree prune: open worktree left in place"
else
  fail "worktree prune: open worktree left in place (was removed)"
fi
if git -C "$HOST" rev-parse --verify --quiet refs/heads/feature-merged >/dev/null 2>&1; then
  fail "worktree prune: merged local branch deleted (still exists)"
else
  pass "worktree prune: merged local branch deleted"
fi
if git -C "$HOST" rev-parse --verify --quiet refs/heads/feature-open >/dev/null 2>&1; then
  pass "worktree prune: open local branch kept"
else
  fail "worktree prune: open local branch kept (was deleted)"
fi

# --- worktree prune: one merged-pull-request lookup per run, however many worktrees ---
new_fixture
push_commit_from_dev "worktree-count commit"
count_dir="$(new_tmpdir)"
for n in 1 2 3 4; do
  git -C "$HOST" worktree add -q -b "feature-count-$n" "$count_dir/wt-$n" >/dev/null 2>&1
done
count_tip="$(git -C "$HOST" rev-parse feature-count-2)"
stub_bin gh 'echo "$*" >> "'"$count_dir"'/gh-calls"; echo "5 feature-count-2 '"$count_tip"'"; exit 0'
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "worktree prune, four worktrees: exits 0"
assert_eq "1" "$(grep -c '^pr list' "$count_dir/gh-calls" 2>/dev/null)" "worktree prune, four worktrees: one gh pr list call"
assert_contains "$DEPLOY_LOG" "(feature-count-2, merged PR #5)" "worktree prune, four worktrees: the merged one is pruned"
assert_contains "$DEPLOY_LOG" "pruned=1 skipped=3" "worktree prune, four worktrees: the other three are kept"

# --- worktree prune: reused name (other head), failed query, empty query all keep ---
new_fixture
push_commit_from_dev "worktree-reuse commit"
wt_reuse="$(new_tmpdir)/wt-reuse"
wt_qfail="$(new_tmpdir)/wt-qfail"
git -C "$HOST" worktree add -q -b feature-reuse "$wt_reuse" >/dev/null 2>&1
git -C "$HOST" worktree add -q -b feature-qfail "$wt_qfail" >/dev/null 2>&1
stub_bin gh 'echo "7 feature-reuse 0000000000000000000000000000000000000000"; exit 0'
run_deploy env
push_commit_from_dev "worktree-qfail commit"
stub_bin gh 'echo "8 feature-qfail '"$(git -C "$HOST" rev-parse feature-qfail)"'"; echo "gh: boom" >&2; exit 1'
run_deploy env
assert_contains "$DEPLOY_LOG" "gh pr list failed" "worktree prune, failed query: log names the failed lookup"
assert_exit 0 "$DEPLOY_EXIT" "worktree prune, other head / failed query: exits 0"
for kept in "$wt_reuse" "$wt_qfail"; do
  if [ -d "$kept" ]; then
    pass "worktree prune, no matching head: $(basename "$kept") kept"
  else
    fail "worktree prune, no matching head: $(basename "$kept") kept (was removed)"
  fi
done
for kept_br in feature-reuse feature-qfail; do
  if git -C "$HOST" rev-parse --verify --quiet "refs/heads/$kept_br" >/dev/null 2>&1; then
    pass "worktree prune, no matching head: $kept_br branch kept"
  else
    fail "worktree prune, no matching head: $kept_br branch kept (was deleted)"
  fi
done

# --- worktree prune: merged+clean, but `git worktree remove` itself fails ---
new_fixture
push_commit_from_dev "worktree-prunefail commit"
wt_prunefail="$(new_tmpdir)/wt-prunefail"
git -C "$HOST" worktree add -q -b feature-prunefail "$wt_prunefail" >/dev/null 2>&1
stub_bin gh 'echo "99 feature-prunefail '"$(git -C "$HOST" rev-parse feature-prunefail)"'"; exit 0'
prunefail_git="$(fake_git_failing '*worktree remove*')"
run_deploy env PATH="$prunefail_git:$PATH"
assert_exit 0 "$DEPLOY_EXIT" "worktree prune, remove fails: exits 0 (non-fatal, just skipped)"
# The path git reports may be canonicalized (e.g. /private/var vs /var on
# macOS), so match on the branch name rather than the exact worktree path.
assert_contains "$DEPLOY_LOG" "worktree PRUNE FAILED" "worktree prune, remove fails: log names the failure"
assert_contains "$DEPLOY_LOG" "(feature-prunefail)" "worktree prune, remove fails: log names the failed branch"
if [ -d "$wt_prunefail" ]; then
  pass "worktree prune, remove fails: worktree left in place"
else
  fail "worktree prune, remove fails: worktree left in place (was removed)"
fi
if git -C "$HOST" rev-parse --verify --quiet refs/heads/feature-prunefail >/dev/null 2>&1; then
  pass "worktree prune, remove fails: local branch kept (remove failed before the branch delete)"
else
  fail "worktree prune, remove fails: local branch kept (was deleted)"
fi

# --- PIERLESS_BRANCH tracks a non-main branch end to end ---
base_nb="$(new_tmpdir)"
ORIGIN="$base_nb/origin.git"
HOST="$base_nb/host"
DEV="$base_nb/dev"
git init --bare -q "$ORIGIN"
git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
git clone -q "$ORIGIN" "$DEV"
(
  cd "$DEV" || exit 1
  git checkout -q -b main 2>/dev/null || git checkout -q main
  git config user.email "dev@example.com"
  git config user.name "dev"
  echo "hello" > README.md
  git add README.md
  git commit -q -m "initial commit on main"
  git push -q origin main
  git checkout -q -b release
  git push -q origin release
)
git clone -q "$ORIGIN" "$HOST"
(
  cd "$HOST" || exit 1
  git config user.email "host@example.com"
  git config user.name "host"
  git fetch -q origin release
  git checkout -q release
)
(
  cd "$DEV" || exit 1
  git checkout -q release
  echo "release work" >> README.md
  git add README.md
  git commit -q -m "release commit"
  git push -q origin release
)
run_deploy env PIERLESS_BRANCH=release
assert_exit 0 "$DEPLOY_EXIT" "non-main branch: exits 0"
assert_contains "$DEPLOY_LOG" "PULLED 1 commit(s)" "non-main branch: pulled the release-branch commit"
release_branch_after="$(git -C "$HOST" symbolic-ref --short HEAD)"
assert_eq "release" "$release_branch_after" "non-main branch: host stayed on release"
readme_on_release="$(cat "$HOST/README.md")"
assert_contains "$readme_on_release" "release work" "non-main branch: release commit content landed"


# --- PIERLESS_REPO points at something that is not a git checkout ---
not_a_repo="$(new_tmpdir)/plainfolder"
mkdir -p "$not_a_repo"
out="$(mktemp)"; err="$(mktemp)"
( PIERLESS_REPO="$not_a_repo" PIERLESS_LOG="$(new_tmpdir)/deploy.log" bash "$DEPLOY_SCRIPT" ) >"$out" 2>"$err"
notrepo_ec=$?
notrepo_err="$(cat "$err")"
rm -f "$out" "$err"
assert_exit 64 "$notrepo_ec" "not a git checkout: exits 64"
assert_contains "$notrepo_err" "is not a git checkout" "not a git checkout: clear line naming the problem"

# --- AHEAD only: local unpushed commits, nothing pulled ---
new_fixture
(
  cd "$HOST" || exit 1
  echo "local only commit" >> README.md
  git add README.md
  git commit -q -m "local-only commit"
)
before_ahead_head="$(git -C "$HOST" rev-parse HEAD)"
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "ahead only: exits 0"
assert_contains "$DEPLOY_LOG" "AHEAD 1 (local has un-pushed commits" "ahead only: log names the ahead-only state"
after_ahead_head="$(git -C "$HOST" rev-parse HEAD)"
assert_eq "$before_ahead_head" "$after_ahead_head" "ahead only: HEAD unchanged"
assert_eq "false" "$(gh_output_value deployed)" "ahead only: deployed=false"

# --- worktree prune: gh missing from PATH skips the whole step ---
# GitHub's own ubuntu-latest runners ship gh on the default PATH, so a
# hardcoded low-level dir list (e.g. /usr/bin:/bin) is not a reliable way
# to make gh absent there — it only worked on this Mac because gh isn't
# under those two dirs locally. Build the "no gh" condition explicitly
# instead: a PATH containing symlinks for only the binaries bin/deploy.sh
# itself calls (bash, to exec the script under the restricted PATH, plus
# every external command the script shells out to), skipping any that
# aren't present on this host, and never gh.
no_gh_bindir="$(new_tmpdir)/no-gh-bin"
mkdir -p "$no_gh_bindir"
for tool in bash git date mkdir rm cat grep sed sort tr basename dirname id sleep kill printf cp stat; do
  tool_path="$(command -v "$tool" 2>/dev/null || true)"
  [ -n "$tool_path" ] && ln -s "$tool_path" "$no_gh_bindir/$tool"
done
no_gh_path="$no_gh_bindir"
new_fixture
push_commit_from_dev "prune-no-gh commit"
run_deploy env PATH="$no_gh_path"
assert_exit 0 "$DEPLOY_EXIT" "prune without gh: exits 0"
assert_contains "$DEPLOY_LOG" "worktree prune SKIPPED — gh not on PATH" "prune without gh: log names the skip"

# --- worktree prune: a locked worktree is skipped, a dirty one is skipped ---
new_fixture
push_commit_from_dev "prune-locked-dirty commit"
wt_locked="$(new_tmpdir)/wt-locked"
wt_dirty="$(new_tmpdir)/wt-dirty"
git -C "$HOST" worktree add -q -b feature-locked "$wt_locked" >/dev/null 2>&1
git -C "$HOST" worktree add -q -b feature-dirty "$wt_dirty" >/dev/null 2>&1
git -C "$HOST" worktree lock "$wt_locked" >/dev/null 2>&1
echo "uncommitted edit" >> "$wt_dirty/README.md"
stub_bin gh 'echo ""; exit 0'
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "prune locked+dirty: exits 0"
assert_contains "$DEPLOY_LOG" "(feature-locked) — locked by an active session" "prune locked+dirty: locked worktree named and skipped"
assert_contains "$DEPLOY_LOG" "(feature-dirty) — dirty or missing" "prune locked+dirty: dirty worktree named and skipped"
if [ -d "$wt_locked" ]; then
  pass "prune locked+dirty: locked worktree left in place"
else
  fail "prune locked+dirty: locked worktree left in place (was removed)"
fi
if [ -d "$wt_dirty" ]; then
  pass "prune locked+dirty: dirty worktree left in place"
else
  fail "prune locked+dirty: dirty worktree left in place (was removed)"
fi

# ============================================================================
# Parking: decide before touching the tree, park only when a pull is coming
# ============================================================================

# --- dirty tree but nothing to pull: parking is skipped entirely ---
new_fixture
echo "local edit, nothing to pull" >> "$HOST/README.md"
before_dirty_content="$(cat "$HOST/README.md")"
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "dirty+up-to-date: exits 0"
assert_contains "$DEPLOY_LOG" "up to date" "dirty+up-to-date: log says up to date"
assert_not_contains "$DEPLOY_LOG" "PARKED" "dirty+up-to-date: no PARKED line"
after_dirty_content="$(cat "$HOST/README.md")"
assert_eq "$before_dirty_content" "$after_dirty_content" "dirty+up-to-date: file left untouched"
stash_list_uptodate="$(git -C "$HOST" stash list)"
assert_empty "$stash_list_uptodate" "dirty+up-to-date: no stash created"

# --- dirty tree and diverged: refused, edit stays in the tree, no stash ---
new_fixture
push_commit_from_dev "diverged-origin commit"
(
  cd "$HOST" || exit 1
  echo "host only commit" >> README.md
  git add README.md
  git commit -q -m "host-only commit for diverged+dirty"
)
echo "uncommitted local edit" >> "$HOST/README.md"
before_diverged_dirty_head="$(git -C "$HOST" rev-parse HEAD)"
run_deploy env
assert_exit 4 "$DEPLOY_EXIT" "dirty+diverged: exits 4"
after_diverged_dirty_head="$(git -C "$HOST" rev-parse HEAD)"
assert_eq "$before_diverged_dirty_head" "$after_diverged_dirty_head" "dirty+diverged: HEAD unchanged"
diverged_dirty_readme="$(cat "$HOST/README.md")"
assert_contains "$diverged_dirty_readme" "uncommitted local edit" "dirty+diverged: edit still in the tree"
stash_list_diverged="$(git -C "$HOST" stash list)"
assert_empty "$stash_list_diverged" "dirty+diverged: no stash created"

# --- dirty tree with a pull to do: parked, deployed, on_park hook fires ---
new_fixture
push_commit_from_dev "onpark commit"
echo "local edit before a real pull" >> "$HOST/README.md"
stub_bin record-on-park '{
  echo "FILES:$PIERLESS_PARKED_FILES" >> "$ONPARK_LOG"
  echo "STASH:$PIERLESS_STASH_NAME" >> "$ONPARK_LOG"
  echo "RUNURL:$PIERLESS_RUN_URL" >> "$ONPARK_LOG"
}'
onpark_log="$(new_tmpdir)/onpark.log"
: > "$onpark_log"
ONPARK_LOG="$onpark_log" run_deploy env PIERLESS_ON_PARK="record-on-park" PIERLESS_RUN_URL="https://example.test/run/1"
assert_exit 0 "$DEPLOY_EXIT" "dirty+new commit: exits 0"
assert_contains "$DEPLOY_LOG" "PARKED 1 file(s): README.md" "dirty+new commit: log names the parked file"
stash_list_onpark="$(git -C "$HOST" stash list)"
assert_contains "$stash_list_onpark" "pierless park" "dirty+new commit: stash present"
onpark_content="$(cat "$onpark_log" 2>/dev/null)"
assert_contains "$onpark_content" "FILES:README.md" "dirty+new commit: on_park called with the parked file named"
assert_contains "$onpark_content" "STASH:pierless park" "dirty+new commit: on_park called with the stash name"
assert_contains "$onpark_content" "RUNURL:https://example.test/run/1" "dirty+new commit: on_park sees PIERLESS_RUN_URL when set"

# --- on_park hook fails: non-fatal, deploy still exits 0 ---------------
new_fixture
push_commit_from_dev "onpark-fail commit"
echo "local edit ahead of a failing on_park hook" >> "$HOST/README.md"
stub_bin failing-on-park 'exit 7'
run_deploy env PIERLESS_ON_PARK="failing-on-park"
assert_exit 0 "$DEPLOY_EXIT" "on_park hook fails: still exits 0 (non-fatal)"
assert_contains "$DEPLOY_LOG" "PARKED 1 file(s): README.md" "on_park hook fails: parked file still logged"
assert_contains "$DEPLOY_LOG" "hook: PIERLESS_ON_PARK command failed (non-fatal)" "on_park hook fails: failure line logged"

# --- multiple parked files are all named in the PARKED line -------------
new_fixture
push_commit_from_dev "multi-park commit"
echo "edit one" >> "$HOST/README.md"
echo "new untracked file" > "$HOST/scratch.txt"
run_deploy env
assert_exit 0 "$DEPLOY_EXIT" "multi-park: exits 0"
assert_contains "$DEPLOY_LOG" "PARKED 2 file(s):" "multi-park: log names 2 files"
assert_contains "$DEPLOY_LOG" "README.md" "multi-park: log lists README.md"
assert_contains "$DEPLOY_LOG" "scratch.txt" "multi-park: log lists scratch.txt"
stash_list_multipark="$(git -C "$HOST" stash list)"
assert_contains "$stash_list_multipark" "pierless park" "multi-park: stash present"

# --- PARK FAILED: git stash push itself fails, deploy refused -----------
new_fixture
push_commit_from_dev "parkfail commit"
echo "local edit that can never be parked" >> "$HOST/README.md"
parkfail_git="$(fake_git_failing 'stash push*')"
before_parkfail_head="$(git -C "$HOST" rev-parse HEAD)"
run_deploy env PATH="$parkfail_git:$PATH"
assert_exit 4 "$DEPLOY_EXIT" "park failed: exits 4"
assert_contains "$DEPLOY_LOG" "PARK FAILED: git stash push failed" "park failed: log names the failure"
after_parkfail_head="$(git -C "$HOST" rev-parse HEAD)"
assert_eq "$before_parkfail_head" "$after_parkfail_head" "park failed: HEAD unchanged, nothing pulled"
parkfail_readme="$(cat "$HOST/README.md")"
assert_contains "$parkfail_readme" "local edit that can never be parked" "park failed: edit stays in the tree"

# --- merge fails despite behind-only check: parked edits are restored ---
new_fixture
push_commit_from_dev "mergefail commit"
echo "local edit to restore after a failed merge" >> "$HOST/README.md"
mergefail_git="$(fake_git_failing 'merge --ff-only*')"
before_mergefail_head="$(git -C "$HOST" rev-parse HEAD)"
run_deploy env PATH="$mergefail_git:$PATH"
assert_exit 4 "$DEPLOY_EXIT" "merge failed: exits 4"
assert_contains "$DEPLOY_LOG" "MERGE FAILED despite behind-only check" "merge failed: log names the failure"
assert_contains "$DEPLOY_LOG" "RESTORED parked edits — no deploy happened" "merge failed: log says edits were restored"
after_mergefail_head="$(git -C "$HOST" rev-parse HEAD)"
assert_eq "$before_mergefail_head" "$after_mergefail_head" "merge failed: HEAD unchanged"
mergefail_readme="$(cat "$HOST/README.md")"
assert_contains "$mergefail_readme" "local edit to restore after a failed merge" "merge failed: edit restored to the tree"
mergefail_stash_list="$(git -C "$HOST" stash list)"
assert_empty "$mergefail_stash_list" "merge failed: stash popped, nothing left in it"

# --- merge AND the restoring stash pop both fail: edits stay in the stash
new_fixture
push_commit_from_dev "restorefail commit"
echo "local edit stuck in the stash" >> "$HOST/README.md"
restorefail_git="$(fake_git_failing 'merge --ff-only*|stash pop')"
before_restorefail_head="$(git -C "$HOST" rev-parse HEAD)"
run_deploy env PATH="$restorefail_git:$PATH"
assert_exit 4 "$DEPLOY_EXIT" "restore failed: exits 4"
assert_contains "$DEPLOY_LOG" "RESTORE FAILED: git stash pop failed" "restore failed: log names the failure"
after_restorefail_head="$(git -C "$HOST" rev-parse HEAD)"
assert_eq "$before_restorefail_head" "$after_restorefail_head" "restore failed: HEAD unchanged"
restorefail_readme="$(cat "$HOST/README.md")"
assert_not_contains "$restorefail_readme" "local edit stuck in the stash" "restore failed: edit not back in the tree (still stashed)"
restorefail_stash_list="$(git -C "$HOST" stash list)"
assert_contains "$restorefail_stash_list" "pierless park" "restore failed: edit still recoverable from the stash"

# --- clean tree with a pull to do: nothing parked, on_park never runs ---
new_fixture
push_commit_from_dev "no-park commit"
stub_bin record-on-park-2 'echo "CALLED" >> "$ONPARK_LOG2"'
onpark_log2="$(new_tmpdir)/onpark2.log"
: > "$onpark_log2"
ONPARK_LOG2="$onpark_log2" run_deploy env PIERLESS_ON_PARK="record-on-park-2"
assert_exit 0 "$DEPLOY_EXIT" "clean+new commit: exits 0"
assert_not_contains "$DEPLOY_LOG" "PARKED" "clean+new commit: no PARKED line"
onpark2_content="$(cat "$onpark_log2" 2>/dev/null)"
assert_empty "$onpark2_content" "clean+new commit: on_park never invoked"

test_summary_and_exit
