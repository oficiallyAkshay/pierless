#!/usr/bin/env bash
# tests/run.test.sh — tests/run.sh itself, run on a folder of small fake
# test files: the exit code decides a file's result before any skip line
# does, and the files run in parallel but report in name order.

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

RUN_SCRIPT="$HERE/run.sh"
require_script "$RUN_SCRIPT"

# fake_suite FILE=BODY... — a folder holding a copy of run.sh and one
# tests/FILE per argument; prints the folder.
fake_suite() {
  local dir pair
  dir="$(new_tmpdir)"
  mkdir -p "$dir/tests"
  cp "$RUN_SCRIPT" "$dir/tests/run.sh"
  for pair in "$@"; do
    printf '#!/usr/bin/env bash\n%s\n' "${pair#*=}" > "$dir/tests/${pair%%=*}"
  done
  printf '%s\n' "$dir"
}

run_suite() {
  SUITE_OUT="$(bash "$1/tests/run.sh" 2>&1)"
  SUITE_EXIT=$?
}

# --- a file that prints a skip line and then fails is a failure ---
suite="$(fake_suite 'a.test.sh=echo "ok - a"' 'b.test.sh=echo "SKIP - not ready"; exit 1')"
run_suite "$suite"
if [ "$SUITE_EXIT" -ne 0 ]; then
  pass "skip line then exit 1: the run fails"
else
  fail "skip line then exit 1: the run fails (got exit 0: $SUITE_OUT)"
fi
assert_contains "$SUITE_OUT" "FAIL: tests/b.test.sh (exit 1)" "skip line then exit 1: the file is named as failed"
assert_contains "$SUITE_OUT" "2 test file(s), 1 failed, 0 not yet runnable" "skip line then exit 1: counted as failed, not as a skip"

# --- a file that prints a skip line and exits 0 is a skip ---
suite="$(fake_suite 'a.test.sh=echo "ok - a"' 'b.test.sh=echo "SKIP - not ready"; exit 0')"
run_suite "$suite"
assert_exit 0 "$SUITE_EXIT" "skip line then exit 0: the run passes"
assert_contains "$SUITE_OUT" "2 test file(s), 0 failed, 1 not yet runnable" "skip line then exit 0: counted as a skip"

# --- files run at the same time, and report in name order ---
# a.test.sh waits for b.test.sh to start, so a run that is not parallel
# never finishes a.test.sh's wait and fails it.
suite="$(new_tmpdir)"
suite="$(fake_suite \
  "a.test.sh=i=0; until [ -e '$suite/b-started' ]; do i=\$((i + 1)); [ \$i -gt 100 ] && exit 1; sleep 0.1; done; echo 'ok - a'" \
  "b.test.sh=touch '$suite/b-started'; echo 'ok - b'")"
PIERLESS_TEST_JOBS=2 run_suite "$suite"
assert_exit 0 "$SUITE_EXIT" "parallel: two files run at the same time"
order="$(printf '%s\n' "$SUITE_OUT" | grep '^ok - ' | tr '\n' ' ')"
assert_eq "ok - a ok - b " "$order" "parallel: output is in name order"

test_summary_and_exit
