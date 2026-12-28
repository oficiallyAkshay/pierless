#!/usr/bin/env bash
# tests/workflow.test.sh — .github/workflows/ci.yml: the `ci` gate is the
# one context branch protection requires, so it must wait on every other
# job, and no job may hang without a timeout. Text assertions on the file
# (no actionlint dependency here; the Makefile/CI wire actionlint
# separately, as in tests/action.test.sh).

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

REPO_ROOT="$(cd "$HERE/.." && pwd)"
CI_FILE="$REPO_ROOT/.github/workflows/ci.yml"
require_script "$CI_FILE"

# Read the ids out of the file rather than listing them here: a job added
# later is then covered the moment it lands, without touching this test.
# Job ids are the only keys indented exactly two spaces under `jobs:`,
# which is the file's last top-level block.
job_ids="$(awk '
  /^jobs:/ { in_jobs = 1; next }
  in_jobs && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { sub(/:.*/, ""); sub(/^  /, ""); print }
' "$CI_FILE")"

# job_block ID — one job's lines, up to the next thing at job level.
job_block() {
  awk -v id="$1" '
    $0 == "  " id ":" { in_block = 1; next }
    in_block && /^  [^ ]/ { in_block = 0 }
    in_block { print }
  ' "$CI_FILE"
}

if grep -qx 'ci' <<<"$job_ids"; then
  pass "workflow: a job named 'ci' exists"
else
  fail "workflow: a job named 'ci' exists (found [$job_ids])"
fi

ci_block="$(job_block ci)"
assert_contains "$ci_block" "if: always()" "workflow: the ci gate runs with if: always()"

ci_needs="$(printf '%s\n' "$ci_block" | grep -E '^    needs:' || true)"
for id in $job_ids; do
  if [ "$id" != "ci" ]; then
    if grep -qE "(^|[^A-Za-z0-9_-])${id}([^A-Za-z0-9_-]|\$)" <<<"$ci_needs"; then
      pass "workflow: the ci gate needs '$id'"
    else
      fail "workflow: the ci gate needs '$id' (not in [$ci_needs])"
    fi
  fi
done

for id in $job_ids; do
  if grep -qE '^    timeout-minutes:' <<<"$(job_block "$id")"; then
    pass "workflow: job '$id' has a timeout-minutes"
  else
    fail "workflow: job '$id' has a timeout-minutes (none found)"
  fi
done

# `make coverage` claims to run the CI coverage gate locally, so its
# total bar must be the one CI applies on main (no --base locally).
ci_total="$(grep -o 'coverage-check.py --trace coverage/trace.log --min-total [0-9.]*' "$CI_FILE" | awk '{print $NF}')"
make_total="$(grep -o 'coverage-check.py --trace coverage/trace.log --min-total [0-9.]*' "$REPO_ROOT/Makefile" | awk '{print $NF}')"
if [ -n "$ci_total" ] && [ "$make_total" = "$ci_total" ]; then
  pass "coverage: make coverage uses CI's total bar ($ci_total)"
else
  fail "coverage: make coverage uses CI's total bar (ci [$ci_total], Makefile [$make_total])"
fi

# The coverage job already runs the whole suite on Linux, so no other job
# may run it on Linux again: a second Linux run costs runner minutes and
# catches nothing the traced run does not. A job counts as Linux when its
# block names ubuntu anywhere (runs-on or a matrix entry).
linux_suite_jobs=""
for id in $job_ids; do
  block="$(job_block "$id")"
  if grep -q 'tests/run.sh' <<<"$block" && grep -q 'ubuntu' <<<"$block"; then
    linux_suite_jobs="$linux_suite_jobs $id"
  fi
done
assert_eq " coverage" "$linux_suite_jobs" "workflow: only the coverage job runs the suite on Linux"

if grep -qE '^    if:' <<<"$(job_block coverage)"; then
  fail "workflow: the coverage job runs on every event (it has a job-level if:)"
else
  pass "workflow: the coverage job runs on every event"
fi

# repo-checks.yml runs every repository check on each pull request, with no
# path filter, in one job named `repo-checks`. Each tool is one step named
# exactly after it, every step runs after an earlier failure, the token only
# reads, and no tool runs a second time in another workflow.
RC_FILE="$REPO_ROOT/.github/workflows/repo-checks.yml"
require_script "$RC_FILE"
rc_text="$(cat "$RC_FILE")"
assert_contains "$rc_text" "  repo-checks:" "repo-checks: the job is named repo-checks"
if grep -qE '^    (paths|paths-ignore):|^      (paths|paths-ignore):' "$RC_FILE"; then
  fail "repo-checks: no path filter"
else
  pass "repo-checks: no path filter"
fi
assert_contains "$rc_text" "  pull_request:" "repo-checks: runs on pull_request"
assert_contains "$rc_text" "      contents: read" "repo-checks: the job token only reads"
if grep -q 'secrets\.' "$RC_FILE"; then
  fail "repo-checks: no secret"
else
  pass "repo-checks: no secret"
fi
for step in zizmor actionlint spillproof osv-scanner lychee lychee-outside jscpd shellcheck; do
  block="$(awk -v n="      - name: $step" '$0 == n { on = 1; print; next } on && /^      - / { on = 0 } on { print }' "$RC_FILE")"
  if [ -z "$block" ]; then
    fail "repo-checks: a step named exactly '$step'"
    continue
  fi
  pass "repo-checks: a step named exactly '$step'"
  assert_contains "$block" "if: \${{ !cancelled() }}" "repo-checks: '$step' runs after an earlier failure"
  case "$step" in
    lychee-outside | jscpd) assert_contains "$block" "continue-on-error: true" "repo-checks: '$step' only warns" ;;
    *)
      if grep -q 'continue-on-error' <<<"$block"; then
        fail "repo-checks: '$step' blocks"
      else
        pass "repo-checks: '$step' blocks"
      fi
      ;;
  esac
done
# The version itself moves with each Spillproof release, so only the shape of the pin is fixed here.
pinned="$(grep -cE 'uses: oficiallyAkshay/spillproof@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' "$RC_FILE" || true)"
assert_eq "1" "$pinned" "repo-checks: Spillproof is pinned to a full commit id with its version"
unpinned="$(grep -E '^[[:space:]]+- uses: |^[[:space:]]+uses: ' "$RC_FILE" | grep -vE '@[0-9a-f]{40} # v' || true)"
assert_eq "" "$unpinned" "repo-checks: every action is pinned to a full commit id with its version"

# No tool runs twice on a pull request: the four that moved are gone from
# ci.yml, and no other workflow runs any of the seven.
for tool in actionlint spillproof; do
  hits="$(grep -vE '^[[:space:]]*#' "$CI_FILE" | grep -ci "$tool" || true)"
  assert_eq "0" "$hits" "workflow: ci.yml no longer runs $tool"
done
assert_contains "$(grep 'SKIP:' "$CI_FILE")" "shellcheck,zizmor" "workflow: ci.yml's hooks skip the shellcheck and zizmor repo-checks runs"
for other in "$REPO_ROOT"/.github/workflows/*.yml; do
  case "$other" in */repo-checks.yml | */ci.yml) continue ;; esac
  if grep -vE '^[[:space:]]*#' "$other" | grep -qiE 'spillproof|actionlint|zizmor|osv-scanner|lychee|jscpd|shellcheck'; then
    fail "workflow: $(basename "$other") runs a repo-checks tool"
  else
    pass "workflow: $(basename "$other") runs no repo-checks tool"
  fi
done

test_summary_and_exit
