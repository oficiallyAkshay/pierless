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

# Spillproof screens the new commits of every pull request inside the
# `checks` job: one step there, pinned to a full commit id, and no job,
# workflow or schedule of its own for a leak scan.
checks_block="$(job_block checks)"
spill_uses="$(grep -E '^[[:space:]]+uses: oficiallyAkshay/spillproof@' <<<"$checks_block" || true)"
if grep -qE '@[0-9a-f]{40}( |$)' <<<"$spill_uses"; then
  pass "workflow: the checks job runs Spillproof, pinned to a full commit id"
else
  fail "workflow: the checks job runs Spillproof, pinned to a full commit id (found [$spill_uses])"
fi
assert_eq "1" "$(grep -c 'oficiallyAkshay/spillproof@' "$CI_FILE")" "workflow: Spillproof appears once in ci.yml"
if grep -qE 'spillproof@45c1587657a5159385b83ae00f3cd6a7935d15f9 # v0\.3\.0$' <<<"$spill_uses"; then
  pass "workflow: Spillproof is pinned to v0.3.0"
else
  fail "workflow: Spillproof is pinned to v0.3.0 (found [$spill_uses])"
fi
if grep -rlq 'spillproof' "$REPO_ROOT/.github/workflows" --exclude=ci.yml; then
  fail "workflow: no other workflow runs a leak scan of its own"
else
  pass "workflow: no other workflow runs a leak scan of its own"
fi

test_summary_and_exit
