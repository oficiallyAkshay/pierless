#!/usr/bin/env bash
# tests/action.test.sh — action.yml: composite, required inputs present,
# no third-party `uses:`, no checkout step. Text assertions on the file
# (no actionlint dependency here; the Makefile/CI wire actionlint
# separately).

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

REPO_ROOT="$(cd "$HERE/.." && pwd)"
ACTION_FILE="$REPO_ROOT/action.yml"
require_script "$ACTION_FILE"

content="$(cat "$ACTION_FILE")"

assert_contains "$content" "using: composite" "action: is a composite action"

for input in repo on_failure on_recovery on_park state_dir; do
  if printf '%s\n' "$content" | grep -qE "^  ${input}:"; then
    pass "action: input '${input}' present"
  else
    fail "action: input '${input}' present (not found)"
  fi
done

assert_contains "$content" "PIERLESS_ON_PARK: \${{ inputs.on_park }}" "action: on_park input mapped to PIERLESS_ON_PARK env"
assert_contains "$content" "PIERLESS_STATE_DIR: \${{ inputs.state_dir }}" "action: state_dir input mapped to PIERLESS_STATE_DIR env on the deploy step"

# No third-party `uses:` at all — this action never checks anything out
# and calls no other action.
uses_lines="$(printf '%s\n' "$content" | grep -E '^\s*uses:' || true)"
assert_empty "$uses_lines" "action: no 'uses:' of any action (third-party or otherwise)"

assert_not_contains "$content" "actions/checkout" "action: no checkout step"

# No input carries a default of its own: deploy.sh and bin/defaults.sh own them.
input_defaults="$(awk '/^inputs:/ { i = 1; next } /^outputs:/ { i = 0 } i && /^    default:/' "$ACTION_FILE")"
assert_empty "$input_defaults" "action: no input declares a default"
assert_contains "$content" "steps.deploy.outputs.state_dir" "action: the alert steps read the state folder deploy.sh used"

# Run the action's own steps with every optional input unset, which GitHub
# hands to the steps as empty text. Against a real fixture repo this asserts
# the checkout stays clean and the markers land under the real HOME.

# step_script NAME — the run: body of the step called NAME, de-indented.
step_script() {
  awk -v want="    - name: $1" '
    $0 == want { instep = 1; next }
    instep && /^    - name:/ { exit }
    instep && /^      run: \|/ { inrun = 1; next }
    inrun { sub(/^        /, ""); print }
  ' "$ACTION_FILE"
}

state_default=""
base="$(new_tmpdir)"
origin="$base/origin.git"
host="$base/host"
dev="$base/dev"
fake_home="$base/home"
outside="$base/outside"
mkdir -p "$fake_home" "$outside"

git init --bare -q "$origin"
git -C "$origin" symbolic-ref HEAD refs/heads/main
git clone -q "$origin" "$dev" 2>/dev/null
(
  cd "$dev" || exit 1
  git checkout -q -b main
  git config user.email "dev@example.com"
  git config user.name "dev"
  echo one > file.txt
  git add file.txt
  git commit -q -m "first"
  git push -q origin main
)
git clone -q "$origin" "$host"
(
  cd "$dev" || exit 1
  echo two >> file.txt
  git commit -q -am "second"
  git push -q origin main
)

gh_out="$base/github-output"
: > "$gh_out"
(
  cd "$outside" || exit 1
  HOME="$fake_home" \
  PIERLESS_REPO="$host" PIERLESS_BRANCH=main \
  PIERLESS_STATE_DIR="$state_default" \
  PIERLESS_INSTALL=none PIERLESS_PRUNE_WORKTREES=false \
  PIERLESS_ACTION_PATH="$REPO_ROOT" GITHUB_OUTPUT="$gh_out" \
  bash -c "$(step_script Deploy)" >/dev/null 2>&1
)
assert_contains "$(cat "$gh_out")" "exit_code=0" "action defaults: deploy step exits 0"
assert_contains "$(cat "$gh_out")" "deployed=true" "action defaults: deploy step pulled the new commit"
assert_empty "$(git -C "$host" status --porcelain)" "action defaults: checkout is clean after the deploy"
if [ -f "$fake_home/.pierless/last-hooked-sha" ]; then
  pass "action defaults: hook marker sits under \$HOME/.pierless"
else
  fail "action defaults: hook marker sits under \$HOME/.pierless (not found)"
fi

(
  cd "$host" || exit 1
  HOME="$fake_home" PIERLESS_STATE_DIR="$state_default" \
  PIERLESS_ON_FAILURE="" PIERLESS_RUN_URL="run-1" \
  PIERLESS_EXIT_CODE=1 \
  PIERLESS_ACTION_PATH="$REPO_ROOT" \
  bash -c "$(step_script 'Failure command')" >/dev/null 2>&1
)
assert_empty "$(git -C "$host" status --porcelain)" "action defaults: checkout is clean after the failure step"
if [ -f "$fake_home/.pierless/last-failed" ]; then
  pass "action defaults: last-failed marker sits under \$HOME/.pierless"
else
  fail "action defaults: last-failed marker sits under \$HOME/.pierless (not found)"
fi

(
  cd "$host" || exit 1
  HOME="$fake_home" PIERLESS_STATE_DIR="$state_default" \
  PIERLESS_ON_RECOVERY="" PIERLESS_DEPLOYED=true \
  PIERLESS_ACTION_PATH="$REPO_ROOT" \
  bash -c "$(step_script 'Recovery command')" >/dev/null 2>&1
)
if [ -f "$fake_home/.pierless/last-failed" ]; then
  fail "action defaults: recovery step clears the marker the failure step wrote"
else
  pass "action defaults: recovery step clears the marker the failure step wrote"
fi

# on_recovery: a failed hook never reports recovery; the run where the hook
# passes reports it once.
rbase="$(new_tmpdir)"
rorigin="$rbase/origin.git"
rhost="$rbase/host"
rdev="$rbase/dev"
rhome="$rbase/home"
mkdir -p "$rhome"
git init --bare -q "$rorigin"
git -C "$rorigin" symbolic-ref HEAD refs/heads/main
git clone -q "$rorigin" "$rdev" 2>/dev/null
(
  cd "$rdev" || exit 1
  git checkout -q -b main
  git config user.email "dev@example.com"
  git config user.name "dev"
  echo one > file.txt
  git add file.txt
  git commit -q -m "first"
  git push -q origin main
)
git clone -q "$rorigin" "$rhost"
(
  cd "$rdev" || exit 1
  echo '{"name":"fixture"}' > package.json
  git add package.json
  git commit -q -m "add package.json"
  git push -q origin main
)

# recovery_cycle INSTALL — runs the Deploy step, then whichever of the
# Failure and Recovery steps the action would run for its exit code.
recovery_cycle() {
  local rout="$rbase/github-output"
  : > "$rout"
  (
    cd "$outside" || exit 1
    HOME="$rhome" PIERLESS_REPO="$rhost" PIERLESS_BRANCH=main \
    PIERLESS_STATE_DIR="$state_default" PIERLESS_INSTALL="$1" \
    PIERLESS_PRUNE_WORKTREES=false PIERLESS_ACTION_PATH="$REPO_ROOT" \
    GITHUB_OUTPUT="$rout" \
    bash -c "$(step_script Deploy)" >/dev/null 2>&1
  )
  local code deployed
  code="$(sed -n 's/^exit_code=//p' "$rout" | tail -n1)"
  deployed="$(sed -n 's/^deployed=//p' "$rout" | tail -n1)"
  if [ "$code" != "0" ]; then
    (
      cd "$rhost" || exit 1
      HOME="$rhome" PIERLESS_STATE_DIR="$state_default" \
      PIERLESS_ON_FAILURE="" PIERLESS_RUN_URL="run" PIERLESS_EXIT_CODE="$code" \
      PIERLESS_ACTION_PATH="$REPO_ROOT" \
      bash -c "$(step_script 'Failure command')" >/dev/null 2>&1
    )
  else
    (
      cd "$rhost" || exit 1
      HOME="$rhome" PIERLESS_STATE_DIR="$state_default" \
      PIERLESS_ON_RECOVERY="echo recovered >> $rbase/recovery-calls" \
      PIERLESS_DEPLOYED="$deployed" \
      PIERLESS_ACTION_PATH="$REPO_ROOT" \
      bash -c "$(step_script 'Recovery command')" >/dev/null 2>&1
    )
  fi
  RECOVERY_CODE="$code"
}

(
  cd "$rhost" || exit 1
  HOME="$rhome" PIERLESS_STATE_DIR="$base/sha-state" \
  PIERLESS_ON_FAILURE="printf '%s %s' \"\$PIERLESS_FROM_SHA\" \"\$PIERLESS_TO_SHA\" > $rbase/failure-env" \
  PIERLESS_RUN_URL="run" PIERLESS_EXIT_CODE=2 \
  PIERLESS_FROM_SHA="1111111" PIERLESS_TO_SHA="2222222" \
  PIERLESS_ACTION_PATH="$REPO_ROOT" \
  bash -c "$(step_script 'Failure command')" >/dev/null 2>&1
)
assert_eq "1111111 2222222" "$(cat "$rbase/failure-env" 2>/dev/null)" "on_failure: environment carries PIERLESS_FROM_SHA and PIERLESS_TO_SHA"

recovery_cycle "package.json=false"
assert_eq "2" "$RECOVERY_CODE" "on_recovery: first run with a failing hook exits 2"
recovery_cycle "package.json=false"
assert_eq "2" "$RECOVERY_CODE" "on_recovery: second run with a failing hook exits 2 again"
assert_empty "$(cat "$rbase/recovery-calls" 2>/dev/null)" "on_recovery: not run while the hook still fails"
recovery_cycle "none"
assert_eq "0" "$RECOVERY_CODE" "on_recovery: run with a passing hook exits 0"
assert_eq "1" "$(wc -l < "$rbase/recovery-calls" 2>/dev/null | tr -d ' ')" "on_recovery: runs once after the hook passes"
recovery_cycle "none"
assert_eq "1" "$(wc -l < "$rbase/recovery-calls" 2>/dev/null | tr -d ' ')" "on_recovery: not run again on the next clean run"

# A cancelled or timed-out job reaches the failure step, which then names
# the cause. failure_if is the step's `if:` text; failure_runs evaluates it
# the way GitHub does: with no status function in it, success() is implied,
# and a cancelled job is not a success.
failure_if="$(awk '$0 == "    - name: Failure command" { f = 1; next }
  f && /^      if: / { sub(/^      if: /, ""); print; exit }' "$ACTION_FILE")"
assert_contains "$failure_if" "always()" "failure step: condition holds a status check that a cancelled or timed-out job passes"
# failure_runs EXIT_CODE CANCELLED — 0 when the step would run.
failure_runs() {
  local expr="$failure_if" yes="'1'" ok="'1'" code="'$1'"
  [ "$2" = "yes" ] && ok="''"
  case "$expr" in *"()"*) ;; *) expr="success() && ($expr)" ;; esac
  expr="${expr//always()/$yes}"
  expr="${expr//success()/$ok}"
  expr="${expr//steps.deploy.outputs.exit_code/$code}"
  eval "[[ $expr ]]"
}
failure_runs "" yes; assert_true "$?" "failure step: runs for a cancelled or timed-out job with no exit_code"
failure_runs 2 no; assert_true "$?" "failure step: runs for a non-zero exit_code"
if failure_runs 0 no; then fail "failure step: skipped on a successful run"; else pass "failure step: skipped on a successful run"; fi

cbase="$(new_tmpdir)"
(
  cd "$outside" || exit 1
  HOME="$fake_home" PIERLESS_STATE_DIR="$cbase/state" \
  PIERLESS_ON_FAILURE="printf '%s|%s' \"\$PIERLESS_EXIT_CODE\" \"\$PIERLESS_REASON\" > $cbase/failure-env" \
  PIERLESS_RUN_URL="run" PIERLESS_EXIT_CODE="" PIERLESS_REASON="" \
  PIERLESS_ACTION_PATH="$REPO_ROOT" \
  bash -c "$(step_script 'Failure command')" >/dev/null 2>&1
)
assert_contains "$(cat "$cbase/failure-env" 2>/dev/null)" "cancelled or timed out" "failure step: with no exit_code the reason names the cancel or timeout"
assert_contains "$(cat "$cbase/failure-env" 2>/dev/null)" "1|" "failure step: with no exit_code the command gets a non-zero exit code"

# A setup refusal is the reason, never a line an earlier run left in the log.
sbase="$(new_tmpdir)"
mkdir -p "$sbase/plain"
echo "[earlier] PULLED 1 commit(s) from an earlier run" > "$sbase/deploy.log"
: > "$sbase/out"
(
  cd "$outside" || exit 1
  HOME="$fake_home" PIERLESS_REPO="$sbase/plain" PIERLESS_LOG="$sbase/deploy.log" \
  PIERLESS_ACTION_PATH="$REPO_ROOT" GITHUB_OUTPUT="$sbase/out" \
  bash -c "$(step_script Deploy)" >/dev/null 2>&1
)
setup_reason="$(sed -n 's/^reason=//p' "$sbase/out")"
assert_contains "$setup_reason" "is not a git checkout" "setup refusal: the reason is the refusal"
assert_not_contains "$setup_reason" "earlier run" "setup refusal: the reason is not an earlier run's line"

test_summary_and_exit
