#!/usr/bin/env bash
# tests/run.sh — runs every tests/*.test.sh, each in its own bash process,
# as many at once as the machine has cores (PIERLESS_TEST_JOBS overrides).
# Prints each file's output in name order, a final tally, and exits
# non-zero on any failure. A file that exits non-zero fails the run, even
# when it printed a "SKIP - " line.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE/.."

# Coverage: every test file (and every bin/ script it execs, since each
# has a #!/usr/bin/env bash shebang and runs as its own bash process)
# sources this on start and appends its own trace lines to the shared
# file — see scripts/ci/trace.sh.
if [ -n "${PIERLESS_TRACE_FILE:-}" ]; then
  export BASH_ENV="$PWD/scripts/ci/trace.sh"
fi

jobs="${PIERLESS_TEST_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}"
results="$(mktemp -d "${TMPDIR:-/tmp}/pierless-run.XXXXXX")"
trap 'rm -rf "$results"' EXIT
# Fixtures a test file may build once and share with the rest of the run.
export PIERLESS_TEST_SHARED_DIR="$results/shared"
mkdir -p "$PIERLESS_TEST_SHARED_DIR"

# Largest files first, so the slowest ones never start last.
# shellcheck disable=SC2012
ls -S tests/*.test.sh 2>/dev/null | xargs -P "$jobs" -I{} \
  bash -c 'name="$(basename "$1")"; bash "$1" > "$2/$name.out" 2>&1; echo $? > "$2/$name.ec"' _ {} "$results"

total_files=0
failed_files=0
not_yet_runnable=0

for f in tests/*.test.sh; do
  [ -e "$f" ] || continue
  total_files=$((total_files + 1))
  name="$(basename "$f")"
  echo "== $f =="
  cat "$results/$name.out" 2>/dev/null
  ec="$(cat "$results/$name.ec" 2>/dev/null || echo "none")"
  if [ "$ec" != "0" ]; then
    failed_files=$((failed_files + 1))
    echo "FAIL: $f (exit $ec)"
  elif grep -q '^SKIP - ' "$results/$name.out"; then
    not_yet_runnable=$((not_yet_runnable + 1))
  fi
  echo
done

echo "---"
echo "$total_files test file(s), $failed_files failed, $not_yet_runnable not yet runnable"

[ "$failed_files" -eq 0 ]
