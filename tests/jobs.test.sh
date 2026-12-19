#!/usr/bin/env bash
# tests/jobs.test.sh — bin/jobs.sh and the job file, .pierless/jobs.json:
# reading every field, each refusal stopping a deploy before any hook or
# restart, a deploy with no job file, `pierless plan`, and the schema and
# guide in docs/.
#
# No associative arrays and no `set -u`: macOS's bash 3.2 (see tests/lib.sh).

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"
# shellcheck source=tests/deploy-fixture.sh
source "$HERE/deploy-fixture.sh"

JOBS_SCRIPT="$REPO_ROOT/bin/jobs.sh"
CLI="$REPO_ROOT/bin/pierless"
SCHEMA="$REPO_ROOT/docs/jobs.schema.json"
GUIDE="$REPO_ROOT/docs/jobs.md"
require_script "$JOBS_SCRIPT"
require_script "$SCHEMA"
require_script "$GUIDE"

JOBS_OUT=""
JOBS_ERR=""
JOBS_EXIT=""
# run_jobs ARGS... — runs bin/jobs.sh, keeping its output and exit code.
run_jobs() {
  local out err
  out="$(mktemp)"; err="$(mktemp)"
  bash "$JOBS_SCRIPT" "$@" >"$out" 2>"$err"
  JOBS_EXIT=$?
  JOBS_OUT="$(cat "$out")"
  JOBS_ERR="$(cat "$err")"
  rm -f "$out" "$err"
}

# checkout_with JSON — prints a fresh folder holding JSON as its job file.
checkout_with() {
  local dir
  dir="$(new_tmpdir)"
  mkdir -p "$dir/.pierless"
  printf '%s\n' "$1" > "$dir/.pierless/jobs.json"
  printf '%s\n' "$dir"
}

# guide_example — the first json block of the guide.
guide_example() {
  awk '/^```json$/ { on = 1; next } /^```$/ { if (on) exit } on' "$GUIDE"
}

T=$'\t'

# --- a valid file: every field of every job --------------------------------
valid="$(checkout_with "$(guide_example)")"
run_jobs check "$valid"
assert_exit 0 "$JOBS_EXIT" "valid file: exits 0"
assert_empty "$JOBS_ERR" "valid file: nothing on stderr"
expected="com.example.web${T}mode=restart${T}signal=${T}drain_seconds=${T}proof_file=run/web.commit${T}proof_seconds=30${T}off=false${T}paths=web,shared/*.sh
com.example.queue${T}mode=drain${T}signal=TERM${T}drain_seconds=600${T}proof_command=queue/bin/version${T}proof_seconds=660${T}off=false${T}paths=queue,shared/*.sh
com.example.report${T}mode=restart${T}signal=${T}drain_seconds=${T}proof_file=run/report.commit${T}proof_seconds=30${T}off=true${T}paths=report"
assert_eq "$expected" "$JOBS_OUT" "valid file: every field of every job is read"

# --- refusals read directly -------------------------------------------------
JOB_OK='"label": "com.example.web", "paths": ["web"], "mode": "restart", "proof": {"file": "run/web.commit", "seconds": 30}'

# refused_by JSON REASON MSG — jobs.sh check refuses JSON with REASON.
refused_by() {
  run_jobs check "$(checkout_with "$1")"
  assert_exit 64 "$JOBS_EXIT" "$3: exits 64"
  assert_contains "$JOBS_ERR" "pierless: .pierless/jobs.json refused — $2" "$3: prints the reason"
  assert_empty "$JOBS_OUT" "$3: prints no job"
}

refused_by '{"jobs": [{'"$JOB_OK"', "proof": {"file": "a", "seconds": 1}}]}' 'job 1 (com.example.web): repeats the field "proof"' "repeated field"
refused_by '{"jobs": [{'"$JOB_OK"'}], "extra": 1}' 'unknown field "extra" at the top level' "unknown top-level field"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "drain", "drain": {"signal": "TERM", "seconds": 5, "x": 1}, "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (a): unknown field "drain.x"' "unknown drain field"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "restart", "proof": {"file": "f", "seconds": 1, "x": 1}}]}' 'job 1 (a): unknown field "proof.x"' "unknown proof field"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "restart", "proof": {"file": "f", "command": "c", "seconds": 1}}]}' 'job 1 (a): proof takes file or command, not both' "proof with both"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "restart", "proof": {"seconds": 1}}]}' 'job 1 (a): proof needs file or command' "proof with neither"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "restart", "proof": {"file": "f", "seconds": 0}}]}' 'job 1 (a): proof.seconds must be a whole number of seconds above 0' "zero seconds"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "restart", "proof": {"file": "f"}}]}' 'job 1 (a): proof.seconds is missing' "missing seconds"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "restart"}]}' 'job 1 (a): proof is missing' "missing proof"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "restart", "drain": {"signal": "TERM", "seconds": 5}, "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (a): drain is set but mode is restart' "drain with mode restart"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "drain", "drain": {"signal": "term", "seconds": 5}, "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (a): drain.signal must be a signal name' "lower-case signal"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "stop", "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (a): mode must be "restart" or "drain"' "unknown mode"
refused_by '{"jobs": [{"label": "a b", "paths": ["web"], "mode": "restart", "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (a b): label may hold only' "label with a space"
refused_by '{"jobs": [{"paths": ["web"], "mode": "restart", "proof": {"file": "f", "seconds": 1}}]}' 'job 1: label must be a launchd label' "missing label"
refused_by '{"jobs": [{"label": "a", "paths": [], "mode": "restart", "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (a): paths must be a list of at least one' "empty paths"
refused_by '{"jobs": [{"label": "a", "paths": ["/etc"], "mode": "restart", "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (a): path "/etc" leaves the repository' "absolute path"
refused_by '{"jobs": [{"label": "a", "paths": ["web/../../x"], "mode": "restart", "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (a): path "web/../../x" leaves the repository' "path climbing out"
refused_by '{"jobs": [{"label": "a", "paths": ["web"], "mode": "restart", "proof": {"file": "f", "seconds": 1}, "off": "yes"}]}' 'job 1 (a): off must be true or false' "off not a boolean"
refused_by '{"jobs": ["a"]}' 'job 1: must be an object' "job not an object"
refused_by '{"jobs": {}}' 'jobs must be a list' "jobs not a list"
refused_by '[]' 'the top level must be an object' "top level a list"
refused_by '' 'the file is empty' "empty file"
refused_by '{"jobs": [{"label": "a\nb"}]}' 'the file is not valid JSON: a string holds the escape \n' "escape in a string"
refused_by '{"jobs": []} x' 'the file is not valid JSON: text follows the end' "text after the end"
refused_by '{"jobs": [1 2]}' 'the file is not valid JSON: a list needs a comma' "list without a comma"
refused_by '{"jobs" []}' 'the file is not valid JSON: a key needs a colon' "key without a colon"
refused_by '{"jobs": [], "a": 1 "b": 2}' 'the file is not valid JSON: an object needs a comma' "object without a comma"
refused_by $'{"jobs": "a\nb"}' 'the file is not valid JSON: a string holds a control character at line 1' "newline in a string"
never_ends="$(new_tmpdir)"
mkdir -p "$never_ends/.pierless"
printf '{"jobs": "open' > "$never_ends/.pierless/jobs.json"
run_jobs check "$never_ends"
assert_contains "$JOBS_ERR" "the file is not valid JSON: a string never ends" "string never ends: prints the reason"
refused_by '{"jobs": ' 'the file is not valid JSON: the file ends too early' "file ends early"
refused_by '{"jobs": [nope]}' 'the file is not valid JSON: unexpected "n" at line 1' "bare word"
run_jobs check "$(checkout_with '{"$schema": "x", "jobs": [{"label": "a", "paths": ["./web/"], "mode": "restart", "proof": {"file": "f", "seconds": 1}, "off": false}], "_": null}')"
assert_contains "$JOBS_ERR" 'unknown field "_"' "null value parses, then its unknown field is refused"

# A file that exists but cannot be read (a folder in its place).
unreadable="$(new_tmpdir)"
mkdir -p "$unreadable/.pierless/jobs.json"
run_jobs check "$unreadable"
assert_exit 64 "$JOBS_EXIT" "job file is a folder: exits 64"
assert_contains "$JOBS_ERR" "the file cannot be read" "job file is a folder: says it cannot be read"

# No file: no apply step, nothing printed.
run_jobs check "$(new_tmpdir)"
assert_exit 0 "$JOBS_EXIT" "no job file: exits 0"
assert_empty "$JOBS_OUT$JOBS_ERR" "no job file: prints nothing"

run_jobs bogus
assert_exit 64 "$JOBS_EXIT" "unknown verb: exits 64"
run_jobs check
assert_exit 64 "$JOBS_EXIT" "check with no checkout: exits 64"
run_jobs --help
assert_contains "$JOBS_OUT" "usage: jobs.sh check" "--help: prints the usage"

# --- each refusal stops a deploy before any hook or restart ----------------
LAUNCHCTL_CALLS_LOG="$(new_tmpdir)/launchctl.calls"
export LAUNCHCTL_CALLS_LOG
stub_bin launchctl 'echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"; exit 0'

# push_jobs_file JSON — commits JSON as the job file in DEV and pushes it.
push_jobs_file() {
  (
    cd "$DEV" || exit 1
    git pull -q origin main
    mkdir -p .pierless
    printf '%s\n' "$1" > .pierless/jobs.json
    echo "change $RANDOM" >> package.json
    git add .pierless/jobs.json package.json
    git commit -q -m "job file"
    git push -q origin main
  )
}

# deploy_refuses JSON REASON MSG — a deploy that pulls JSON as its job file
# exits 64 with REASON as its last log line, and runs no install hook, no
# launchctl call and no marker move.
deploy_refuses() {
  local pre state installed
  new_fixture
  pre="$(git -C "$HOST" rev-parse HEAD)"
  push_jobs_file "$1"
  : > "$LAUNCHCTL_CALLS_LOG"
  state="$(new_tmpdir)/state"
  installed="$(new_tmpdir)/installed"
  run_deploy env PIERLESS_KICK="com.example.web" PIERLESS_STATE_DIR="$state" \
    PIERLESS_INSTALL="package.json=touch $installed"
  assert_exit 64 "$DEPLOY_EXIT" "$3: deploy exits 64"
  assert_contains "$(printf '%s\n' "$DEPLOY_LOG" | tail -n 1)" "EXIT 64: pierless: .pierless/jobs.json refused — $2" "$3: the last log line gives the reason"
  assert_empty "$(cat "$LAUNCHCTL_CALLS_LOG")" "$3: no launchctl call"
  assert_eq "1" "$([ -e "$installed" ] && echo 0 || echo 1)" "$3: no install hook ran"
  assert_eq "$pre" "$(cat "$state/last-hooked-sha" 2>/dev/null)" "$3: the hook marker stays before the pull"
  assert_eq "true" "$(gh_output_value deployed)" "$3: the pull is reported"
}

deploy_refuses '{"jobs": [' "the file is not valid JSON" "unreadable file"
deploy_refuses '{"jobs": [{'"$JOB_OK"', "restart": "now"}]}' 'job 1 (com.example.web): unknown field "restart"' "unknown field"
deploy_refuses '{"jobs": [{'"$JOB_OK"'}, {'"$JOB_OK"'}]}' 'job 2 (com.example.web): repeats the label of job 1' "repeated label"
deploy_refuses '{"jobs": [{"label": "com.example.web", "paths": ["../other"], "mode": "restart", "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (com.example.web): path "../other" leaves the repository' "path outside the repository"
deploy_refuses '{"jobs": [{"label": "com.example.queue", "paths": ["queue"], "mode": "drain", "drain": {"seconds": 60}, "proof": {"file": "f", "seconds": 1}}]}' 'job 1 (com.example.queue): mode drain needs drain.signal' "drain with no signal"

# The next run resumes, refuses again, and passes once the file is fixed.
new_fixture
push_jobs_file '{"jobs": [{"label": "com.example.queue", "paths": ["queue"], "mode": "drain", "proof": {"file": "f", "seconds": 1}}]}'
refused_state="$(new_tmpdir)/state"
run_deploy env PIERLESS_KICK="com.example.web" PIERLESS_STATE_DIR="$refused_state" PIERLESS_INSTALL=none
assert_exit 64 "$DEPLOY_EXIT" "refused then resumed: first run exits 64"
: > "$LAUNCHCTL_CALLS_LOG"
run_deploy env PIERLESS_KICK="com.example.web" PIERLESS_STATE_DIR="$refused_state" PIERLESS_INSTALL=none
assert_exit 64 "$DEPLOY_EXIT" "refused then resumed: the resumed run refuses again"
assert_contains "$DEPLOY_LOG" "mode drain needs drain.signal and drain.seconds" "refused then resumed: the resumed run gives the reason"
assert_eq "false" "$(gh_output_value deployed)" "refused then resumed: the resumed run reports no deploy"
assert_empty "$(cat "$LAUNCHCTL_CALLS_LOG")" "refused then resumed: no launchctl call"
push_jobs_file "{\"jobs\": [{$JOB_OK}]}"
run_deploy env PIERLESS_KICK="com.example.web" PIERLESS_STATE_DIR="$refused_state" PIERLESS_INSTALL=none
assert_exit 0 "$DEPLOY_EXIT" "fixed file: deploy exits 0"
assert_contains "$(cat "$LAUNCHCTL_CALLS_LOG")" "kickstart -k gui/" "fixed file: the kick runs"
assert_eq "$(git -C "$HOST" rev-parse HEAD)" "$(cat "$refused_state/last-hooked-sha" 2>/dev/null)" "fixed file: the marker reaches HEAD"

# A dirty tree parked by a refused pull is still reported.
new_fixture
push_jobs_file '{"jobs": [}'
echo "local edit" >> "$HOST/README.md"
run_deploy env PIERLESS_INSTALL=none
assert_exit 64 "$DEPLOY_EXIT" "refused pull with parked edits: exits 64"
assert_contains "$DEPLOY_LOG" "PARKED 1 file(s): README.md" "refused pull with parked edits: the parked file is logged"

# --- no job file: the deploy runs its hooks as before -----------------------
new_fixture
push_commit_from_dev "no job file"
: > "$LAUNCHCTL_CALLS_LOG"
run_deploy env PIERLESS_KICK="com.example.web" PIERLESS_INSTALL=none
assert_exit 0 "$DEPLOY_EXIT" "no job file: deploy exits 0"
assert_contains "$(cat "$LAUNCHCTL_CALLS_LOG")" "kickstart -k gui/" "no job file: the kick runs"
assert_not_contains "$DEPLOY_LOG" "jobs.json" "no job file: the log never names a job file"
unstub_bin launchctl

# --- plan: one line per job for a pair of commits --------------------------
plan_repo="$(new_tmpdir)/repo"
git init -q "$plan_repo"
git -C "$plan_repo" config user.email "t@example.com"
git -C "$plan_repo" config user.name "t"
mkdir -p "$plan_repo/.pierless" "$plan_repo/web" "$plan_repo/shared" "$plan_repo/queue" "$plan_repo/report" "$plan_repo/cache" "$plan_repo/idle"
for f in web/app.sh shared/util.sh queue/worker.sh report/nightly.sh cache/warm.sh idle/sleep.sh; do
  echo one > "$plan_repo/$f"
done
cat > "$plan_repo/.pierless/jobs.json" <<'JSON'
{
  "jobs": [
    {"label": "com.example.web", "paths": ["web/*.html", "shared/*.sh"], "mode": "restart", "proof": {"file": "run/web.commit", "seconds": 30}},
    {"label": "com.example.queue", "paths": ["queue/"], "mode": "drain", "drain": {"signal": "USR2", "seconds": 600}, "proof": {"command": "queue/bin/version", "seconds": 660}},
    {"label": "com.example.idle", "paths": ["idle", "web/app.sh.bak"], "mode": "restart", "proof": {"file": "run/idle.commit", "seconds": 30}},
    {"label": "com.example.cache", "paths": ["./cache"], "mode": "restart", "proof": {"file": "run/cache.commit", "seconds": 30}},
    {"label": "com.example.report", "paths": ["report"], "mode": "restart", "proof": {"file": "run/report.commit", "seconds": 30}, "off": true}
  ]
}
JSON
git -C "$plan_repo" add -A
git -C "$plan_repo" commit -q -m one
plan_old="$(git -C "$plan_repo" rev-parse HEAD)"
for f in web/app.sh shared/util.sh queue/worker.sh report/nightly.sh cache/warm.sh; do
  echo two >> "$plan_repo/$f"
done
git -C "$plan_repo" commit -q -am two
plan_new="$(git -C "$plan_repo" rev-parse HEAD)"

plan_out="$(PIERLESS_REPO="$plan_repo" PIERLESS_JOBS_OFF="com.example.cache" bash "$CLI" plan "$plan_old" "$plan_new" 2>&1)"
plan_ec=$?
assert_exit 0 "$plan_ec" "plan: exits 0"
assert_eq "com.example.web: restart
com.example.queue: drain (USR2, up to 600s)
com.example.idle: leave: no change under its paths
com.example.cache: leave: switched off
com.example.report: leave: off in the file" "$plan_out" "plan: one line per job, one of each result"
assert_eq "$plan_new" "$(git -C "$plan_repo" rev-parse HEAD)" "plan: changes nothing"
assert_empty "$(git -C "$plan_repo" status --porcelain)" "plan: leaves the tree clean"

run_jobs plan "$plan_repo" "$plan_old" "$plan_new"
assert_contains "$JOBS_OUT" "com.example.cache: restart" "plan: without PIERLESS_JOBS_OFF the changed job restarts"
plan_all="$(PIERLESS_JOBS_OFF=all bash "$JOBS_SCRIPT" plan "$plan_repo" "$plan_old" "$plan_new")"
assert_contains "$plan_all" "com.example.web: leave: switched off" "plan: PIERLESS_JOBS_OFF=all switches every job off"

# A job whose path is the whole repository restarts on any change.
whole_repo="$(new_tmpdir)/repo"
git init -q "$whole_repo"
git -C "$whole_repo" config user.email "t@example.com"
git -C "$whole_repo" config user.name "t"
mkdir -p "$whole_repo/.pierless"
echo '{"jobs": [{"label": "com.example.all", "paths": ["."], "mode": "restart", "proof": {"file": "run/all.commit", "seconds": 30}}]}' > "$whole_repo/.pierless/jobs.json"
echo one > "$whole_repo/any.txt"
git -C "$whole_repo" add -A
git -C "$whole_repo" commit -q -m one
echo two >> "$whole_repo/any.txt"
git -C "$whole_repo" commit -q -am two
run_jobs plan "$whole_repo" HEAD~1 HEAD
assert_eq "com.example.all: restart" "$JOBS_OUT" "plan: a job whose path is . restarts on any change"

run_jobs plan "$plan_repo" "$plan_new" "$plan_old~1"
assert_exit 64 "$JOBS_EXIT" "plan: a commit that is not there exits 64"
assert_contains "$JOBS_ERR" "is not a commit" "plan: names the missing commit"
run_jobs plan "$plan_repo" "nope" "$plan_new"
assert_exit 64 "$JOBS_EXIT" "plan: an old commit that is not there exits 64"
run_jobs plan "$plan_repo" "$plan_old"
assert_exit 64 "$JOBS_EXIT" "plan: two arguments are refused"

git -C "$plan_repo" rm -q .pierless/jobs.json
git -C "$plan_repo" commit -q -m three
run_jobs plan "$plan_repo" "$plan_new" HEAD
assert_eq "no .pierless/jobs.json at HEAD: no apply step" "$JOBS_OUT" "plan: no job file at the new commit"
mkdir -p "$plan_repo/.pierless"
echo '{"jobs": [{"label": "a"}]}' > "$plan_repo/.pierless/jobs.json"
git -C "$plan_repo" add .pierless/jobs.json
git -C "$plan_repo" commit -q -m four
run_jobs plan "$plan_repo" "$plan_new" HEAD
assert_exit 64 "$JOBS_EXIT" "plan: a wrong file at the new commit exits 64"
assert_contains "$JOBS_ERR" "job 1 (a): paths must be" "plan: gives the reason"

# --- apply: restart only the jobs whose code changed, once per commit -------
# The fake launchctl records every call. com.example.gone is not loaded,
# com.example.disabled is disabled, and a kickstart of com.example.broken
# fails; every other call succeeds. No test calls the real launchctl.
stub_bin launchctl '
echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"
case "$*" in
  print-disabled*) printf "\t\"com.example.disabled\" => disabled\n\t\"com.example.web\" => enabled\n" ;;
  "print gui/"*/com.example.gone) echo "Could not find service" >&2; exit 113 ;;
  "kickstart -k gui/"*/com.example.broken) echo "Could not kickstart service: 5: Input/output error" >&2; exit 5 ;;
esac
exit 0'

# job JSON pieces: job LABEL PATH [EXTRA] — one restart-mode job.
job() {
  printf '{"label": "%s", "paths": ["%s"], "mode": "restart", "proof": {"file": "run/x.commit", "seconds": 30}%s}' "$1" "$2" "${3:-}"
}

# dev_change FILE... — appends a line to each FILE in DEV, then commits and
# pushes them in one commit.
dev_change() {
  (
    cd "$DEV" || exit 1
    git pull -q origin main
    for f in "$@"; do
      mkdir -p "$(dirname "$f")"
      echo "change $RANDOM" >> "$f"
    done
    git add "$@"
    git commit -q -m "change $*"
    git push -q origin main
  )
}

# kicks LABEL — the number of kickstart -k calls for LABEL.
kicks() {
  grep -c "^launchctl kickstart -k gui/[0-9]*/$1\$" "$LAUNCHCTL_CALLS_LOG"
}

# apply_fixture JOBS... — a fresh fixture whose first deploy pulls a job
# file holding JOBS (and a file under each job's folder), with its state
# in APPLY_STATE. That first deploy is checked: it restarts nothing and
# writes a marker for each job.
apply_fixture() {
  local list="" j
  for j in "$@"; do list="${list:+$list, }$j"; done
  new_fixture
  APPLY_STATE="$(new_tmpdir)/state"
  (
    cd "$DEV" || exit 1
    mkdir -p .pierless web api cron
    printf '{"jobs": [%s]}\n' "$list" > .pierless/jobs.json
    for f in web/app.sh api/app.sh cron/app.sh; do echo one > "$f"; done
    git add -A
    git commit -q -m "job file"
    git push -q origin main
  )
  : > "$LAUNCHCTL_CALLS_LOG"
  run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
}

three_jobs() {
  apply_fixture "$(job com.example.web web)" "$(job com.example.api api)" "$(job com.example.cron cron)"
}

# The first deploy after the job file appears restarts nothing.
three_jobs
head_sha="$(git -C "$HOST" rev-parse HEAD)"
assert_exit 0 "$DEPLOY_EXIT" "apply, first deploy: exits 0"
assert_contains "$DEPLOY_LOG" "apply: first deploy with .pierless/jobs.json: no earlier commit, so no job is restarted" "apply, first deploy: says it restarts nothing"
assert_contains "$DEPLOY_LOG" "apply: com.example.api: left: first deploy with the job file" "apply, first deploy: one line per job"
assert_eq "0" "$(grep -c kickstart "$LAUNCHCTL_CALLS_LOG")" "apply, first deploy: no kickstart"
assert_eq "com.example.api@$head_sha com.example.cron@$head_sha com.example.web@$head_sha" "$(ls "$APPLY_STATE/restarted" | sort | tr '\n' ' ' | sed 's/ $//')" "apply, first deploy: a marker for each job and the new commit"
assert_empty "$(git -C "$HOST" status --porcelain --ignored)" "apply, first deploy: nothing is written in the checkout"

# A commit that changes one job's path restarts that job only.
: > "$LAUNCHCTL_CALLS_LOG"
dev_change web/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
assert_exit 0 "$DEPLOY_EXIT" "apply, one job changed: exits 0"
assert_eq "1" "$(grep -c "kickstart -k" "$LAUNCHCTL_CALLS_LOG")" "apply, one job changed: exactly one kickstart -k"
assert_eq "1" "$(kicks com.example.web)" "apply, one job changed: the kickstart is for the changed job"
assert_contains "$DEPLOY_LOG" "apply: com.example.web: restarted" "apply, one job changed: the job is reported restarted"
assert_contains "$DEPLOY_LOG" "apply: com.example.api: left: no change under its paths" "apply, one job changed: an unchanged job is reported left"
assert_contains "$DEPLOY_LOG" "apply: com.example.cron: left: no change under its paths" "apply, one job changed: one line for each job"
assert_true "$([ -e "$APPLY_STATE/restarted/com.example.web@$(git -C "$HOST" rev-parse HEAD)" ]; echo $?)" "apply, one job changed: its marker names the new commit"

# The same deploy run twice for one commit restarts the job one time. The
# first run fails an install hook, so the second resumes the same range.
: > "$LAUNCHCTL_CALLS_LOG"
dev_change api/app.sh package.json
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL="package.json=false"
assert_exit 2 "$DEPLOY_EXIT" "apply, run twice: the first run fails its install hook"
assert_contains "$DEPLOY_LOG" "apply: com.example.api: restarted" "apply, run twice: the first run restarts the job"
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
assert_exit 0 "$DEPLOY_EXIT" "apply, run twice: the second run passes"
assert_contains "$DEPLOY_LOG" "hooks: resuming from" "apply, run twice: the second run resumes the same commit"
assert_contains "$DEPLOY_LOG" "apply: com.example.api: left: restarted for this commit already" "apply, run twice: the second run finds the marker"
assert_eq "1" "$(kicks com.example.api)" "apply, run twice: one restart in total"

# Old markers are pruned; recent ones stay.
touch -t 200001010000 "$APPLY_STATE/restarted/com.example.old@0000"
: > "$APPLY_STATE/restarted/com.example.recent@0000"
dev_change cron/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
assert_eq "1" "$([ -e "$APPLY_STATE/restarted/com.example.old@0000" ] && echo 0 || echo 1)" "apply, prune: a marker older than the kept window is removed"
assert_true "$([ -e "$APPLY_STATE/restarted/com.example.recent@0000" ]; echo $?)" "apply, prune: a recent marker stays"

# Switched-off jobs and jobs marked off get no launchctl call that acts on them.
apply_fixture "$(job com.example.web web ', "off": true')" "$(job com.example.api api)" \
  "$(job com.example.gone cron)" "$(job com.example.disabled cron)"
: > "$LAUNCHCTL_CALLS_LOG"
dev_change web/app.sh api/app.sh cron/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none PIERLESS_JOBS_OFF="com.example.api"
calls="$(cat "$LAUNCHCTL_CALLS_LOG")"
assert_exit 0 "$DEPLOY_EXIT" "apply, switched off: exits 0"
assert_not_contains "$calls" "com.example.web" "apply, switched off: no launchctl call for a job marked off"
assert_not_contains "$calls" "com.example.api" "apply, switched off: no launchctl call for a job in PIERLESS_JOBS_OFF"
assert_not_contains "$calls" "kickstart" "apply, switched off: no kickstart for a job not loaded or disabled"
assert_not_contains "$calls" "enable" "apply, switched off: nothing is enabled"
assert_not_contains "$calls" "bootstrap" "apply, switched off: nothing is loaded"
assert_contains "$DEPLOY_LOG" "apply: com.example.web: left: off in the file" "apply, switched off: the off job gives its reason"
assert_contains "$DEPLOY_LOG" "apply: com.example.api: left: switched off" "apply, switched off: the PIERLESS_JOBS_OFF job gives its reason"
assert_contains "$DEPLOY_LOG" "apply: com.example.gone: left: switched off (not loaded)" "apply, switched off: a job that is not loaded gives its reason"
assert_contains "$DEPLOY_LOG" "apply: com.example.disabled: left: switched off (disabled)" "apply, switched off: a disabled job gives its reason"

# A job whose definition file and code both changed is restarted one time:
# by the reload of its definition, not again by the apply step.
apply_fixture "$(job com.example.web web)" "$(job com.example.api api)"
: > "$LAUNCHCTL_CALLS_LOG"
dev_change web/app.sh services/com.example.web.plist services/com.example.api.plist
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none HOME="$(new_tmpdir)" PIERLESS_SERVICES_DIR=services
assert_exit 0 "$DEPLOY_EXIT" "apply, definition and code changed: exits 0"
assert_eq "1" "$(grep -c "bootstrap gui/[0-9]* .*/com.example.web.plist" "$LAUNCHCTL_CALLS_LOG")" "apply, definition and code changed: the reload loads the job once"
assert_eq "0" "$(kicks com.example.web)" "apply, definition and code changed: no second restart"
assert_eq "0" "$(kicks com.example.api)" "apply, definition changed only: no second restart"
assert_contains "$DEPLOY_LOG" "apply: com.example.web: left: its definition file changed, and the reload restarted it" "apply, definition and code changed: the line says the reload restarted it"
assert_contains "$DEPLOY_LOG" "apply: com.example.api: left: its definition file changed" "apply, definition changed only: the job is due"

# A failed restart fails the deploy with the job's label and the error; the
# next run tries again.
apply_fixture "$(job com.example.broken web)"
: > "$LAUNCHCTL_CALLS_LOG"
dev_change web/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
assert_exit 2 "$DEPLOY_EXIT" "apply, failed restart: the deploy fails"
assert_contains "$DEPLOY_LOG" "apply: com.example.broken: failed: launchctl kickstart -k: Could not kickstart service: 5: Input/output error" "apply, failed restart: the log names the job and the launchctl error"
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
assert_exit 2 "$DEPLOY_EXIT" "apply, failed restart: the next run fails again"
assert_eq "2" "$(kicks com.example.broken)" "apply, failed restart: the next run tries the restart again"

# apply read directly: a drain job, the usage, and a marker folder that
# cannot be written.
: > "$LAUNCHCTL_CALLS_LOG"
apply_marks="$(new_tmpdir)/marks"
PIERLESS_JOBS_OFF="com.example.cache" run_jobs apply "$plan_repo" "$plan_old" "$plan_new" "$apply_marks"
assert_exit 0 "$JOBS_EXIT" "apply direct: exits 0"
assert_eq "com.example.web: restarted
com.example.queue: drain: started, it was not running
com.example.idle: left: no change under its paths
com.example.cache: left: switched off
com.example.report: left: off in the file" "$JOBS_OUT" "apply direct: one line per job, one of each result"
assert_eq "1" "$(kicks com.example.web)" "apply direct: the restart-mode job is restarted"
blocked="$(new_tmpdir)/file"
: > "$blocked"
run_jobs apply "$plan_repo" "$plan_old" "$plan_new" "$blocked/marks"
assert_exit 1 "$JOBS_EXIT" "apply direct, marker cannot be written: exits 1"
assert_contains "$JOBS_OUT" "com.example.web: failed: cannot write its marker in $blocked/marks, so it is not restarted" "apply direct, marker cannot be written: the job is not restarted"
assert_eq "1" "$(kicks com.example.web)" "apply direct, marker cannot be written: no kickstart"
run_jobs apply "$plan_repo" "$plan_old" "$plan_new"
assert_exit 64 "$JOBS_EXIT" "apply direct: three arguments are refused"
run_jobs apply "$plan_repo" nope "$plan_new" "$apply_marks"
assert_exit 64 "$JOBS_EXIT" "apply direct: an old commit that is not there exits 64"
unstub_bin launchctl

# --- drain: a due job gets its signal and finishes its work on the old code -
# The fake launchctl prints "pid = <DRAIN_PID>" for com.example.queue (no pid
# line when DRAIN_PID is empty: the job is loaded but not running) and fails
# the call named by DRAIN_FAIL (kill, kickstart or kickstart-k).
stub_bin launchctl '
echo "launchctl $*" >> "$LAUNCHCTL_CALLS_LOG"
case "$*" in
  print-disabled*) exit 0 ;;
  "print gui/"*/com.example.queue) [ -n "$DRAIN_PID" ] && printf "\tstate = running\n\tpid = %s\n" "$DRAIN_PID"; exit 0 ;;
  "kill "*) [ "$DRAIN_FAIL" = kill ] && { echo "Could not signal service" >&2; exit 3; } ;;
  "kickstart -k "*) [ "$DRAIN_FAIL" = kickstart-k ] && { echo "Could not kickstart service" >&2; exit 5; } ;;
  "kickstart "*) [ "$DRAIN_FAIL" = kickstart ] && { echo "Could not start service" >&2; exit 5; } ;;
esac
exit 0'
export DRAIN_PID=4242 DRAIN_FAIL=""
DRAIN_JOB='{"label": "com.example.queue", "paths": ["web"], "mode": "drain", "drain": {"signal": "USR2", "seconds": 600}, "proof": {"file": "run/queue.commit", "seconds": 30}}'

# signals LABEL — the number of launchctl kill calls for LABEL.
signals() {
  grep -c "^launchctl kill SIGUSR2 gui/[0-9]*/$1\$" "$LAUNCHCTL_CALLS_LOG"
}

apply_fixture "$DRAIN_JOB"
drain_record="$APPLY_STATE/restarted/com.example.queue@drain"
: > "$LAUNCHCTL_CALLS_LOG"
dev_change web/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
first_drain_sha="$(git -C "$HOST" rev-parse HEAD)"
assert_exit 0 "$DEPLOY_EXIT" "drain, due: exits 0"
assert_eq "1" "$(signals com.example.queue)" "drain, due: the job gets the named signal"
assert_eq "0" "$(kicks com.example.queue)" "drain, due: no kickstart -k"
assert_contains "$DEPLOY_LOG" "apply: com.example.queue: drain: signalled (SIGUSR2)" "drain, due: the line says signalled"
assert_contains "$(cat "$drain_record" 2>/dev/null)" "$first_drain_sha " "drain, due: the record names the commit"
assert_contains "$(cat "$drain_record" 2>/dev/null)" " 4242 " "drain, due: the record names the process it signalled"
assert_empty "$(git -C "$HOST" status --porcelain --ignored)" "drain, due: nothing is written in the checkout"

# Two more deploys inside the drain time: one signal in all, no forced end.
dev_change web/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
assert_contains "$DEPLOY_LOG" "apply: com.example.queue: drain: still open since " "drain, second deploy: the line says still open"
dev_change web/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
third_drain_sha="$(git -C "$HOST" rev-parse HEAD)"
assert_exit 0 "$DEPLOY_EXIT" "drain, third deploy: exits 0"
assert_contains "$DEPLOY_LOG" "apply: com.example.queue: drain: still open since " "drain, third deploy: the line says still open"
assert_contains "$DEPLOY_LOG" "it comes up on $third_drain_sha" "drain, third deploy: the line names the newer commit"
assert_eq "1" "$(signals com.example.queue)" "drain, three deploys: one signal in total"
assert_eq "0" "$(kicks com.example.queue)" "drain, three deploys: no forced end"
assert_eq "$first_drain_sha" "$(cut -d' ' -f1 "$drain_record")" "drain, three deploys: the record keeps the commit it started on"
assert_eq "$third_drain_sha" "$(cut -d' ' -f4 "$drain_record")" "drain, three deploys: the record names the newer commit"

# A drain older than drain.seconds is ended once, with the forced line.
read -r c _ p n < "$drain_record"
printf '%s %s %s %s\n' "$c" "$(( $(date +%s) - 900 ))" "$p" "$n" > "$drain_record"
: > "$LAUNCHCTL_CALLS_LOG"
dev_change web/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
assert_exit 0 "$DEPLOY_EXIT" "drain, too old: exits 0"
assert_eq "1" "$(kicks com.example.queue)" "drain, too old: one forced end"
assert_eq "0" "$(signals com.example.queue)" "drain, too old: no second signal"
assert_contains "$DEPLOY_LOG" "apply: com.example.queue: drain: forced after 9" "drain, too old: the line says forced"
assert_eq "1" "$([ -e "$drain_record" ] && echo 0 || echo 1)" "drain, too old: the record is removed"
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
assert_eq "1" "$(kicks com.example.queue)" "drain, too old: a deploy run again for the commit ends it no more"

# The job exits and launchd starts it again (a new pid): the record goes, and
# the next due deploy opens a new drain.
dev_change web/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none
assert_eq "1" "$(signals com.example.queue)" "drain, new drain: the next deploy signals"
: > "$LAUNCHCTL_CALLS_LOG"
dev_change web/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none DRAIN_PID=5151
assert_eq "1" "$(signals com.example.queue)" "drain, new pid: the drain closed, so the job is signalled for the new commit"
assert_contains "$(cat "$drain_record")" " 5151 " "drain, new pid: the new record names the new process"

# A drain job that is not running is started, not signalled.
apply_fixture "$DRAIN_JOB"
: > "$LAUNCHCTL_CALLS_LOG"
dev_change web/app.sh
run_deploy env PIERLESS_STATE_DIR="$APPLY_STATE" PIERLESS_INSTALL=none DRAIN_PID=
assert_exit 0 "$DEPLOY_EXIT" "drain, not running: exits 0"
assert_eq "1" "$(grep -c "^launchctl kickstart gui/[0-9]*/com.example.queue\$" "$LAUNCHCTL_CALLS_LOG")" "drain, not running: the job is started"
assert_eq "0" "$(signals com.example.queue)" "drain, not running: no signal"
assert_eq "0" "$(kicks com.example.queue)" "drain, not running: no kickstart -k"
assert_contains "$DEPLOY_LOG" "apply: com.example.queue: drain: started, it was not running" "drain, not running: the line says started"
assert_eq "1" "$([ -e "$APPLY_STATE/restarted/com.example.queue@drain" ] && echo 0 || echo 1)" "drain, not running: no drain record"

# apply read directly: the proof file closes a drain, and each failed
# launchctl call fails the step and keeps no marker.
drain_repo="$(new_tmpdir)/repo"
git init -q "$drain_repo"
git -C "$drain_repo" config user.email "t@example.com"
git -C "$drain_repo" config user.name "t"
mkdir -p "$drain_repo/.pierless" "$drain_repo/web"
printf '{"jobs": [%s]}\n' "$DRAIN_JOB" > "$drain_repo/.pierless/jobs.json"
# drain_commit — commits a change under web/ and prints the new commit.
drain_commit() {
  echo "change $RANDOM" >> "$drain_repo/web/app.sh"
  git -C "$drain_repo" add .pierless/jobs.json web/app.sh
  git -C "$drain_repo" commit -q -m change
  git -C "$drain_repo" rev-parse HEAD
}
d0="$(drain_commit)"; d1="$(drain_commit)"; d2="$(drain_commit)"
dmarks="$(new_tmpdir)/marks"
run_jobs apply "$drain_repo" "$d0" "$d1" "$dmarks"
assert_eq "com.example.queue: drain: signalled (SIGUSR2)" "$JOBS_OUT" "drain direct: signalled"
mkdir -p "$drain_repo/run"
echo "${d1:0:12}" > "$drain_repo/run/queue.commit"
run_jobs apply "$drain_repo" "$d1" "$d2" "$dmarks"
assert_eq "com.example.queue: drain: signalled (SIGUSR2)" "$JOBS_OUT" "drain direct, proof shows the commit: the drain closed, and the newer commit opens one"
assert_contains "$(cat "$dmarks/com.example.queue@drain")" "$d2 " "drain direct, proof shows the commit: the new record names the newer commit"
rm -f "$drain_repo/run/queue.commit"
DRAIN_PID=7777 run_jobs apply "$drain_repo" "$d1" "$d2" "$dmarks"
assert_eq "com.example.queue: left: restarted for this commit already" "$JOBS_OUT" "drain direct, run again after the job came back: no second signal for the commit"
assert_eq "1" "$([ -e "$dmarks/com.example.queue@drain" ] && echo 0 || echo 1)" "drain direct, the job came back: the record is removed"
dfail="$(new_tmpdir)/marks"
DRAIN_FAIL="kill" run_jobs apply "$drain_repo" "$d0" "$d1" "$dfail"
assert_exit 1 "$JOBS_EXIT" "drain direct, signal fails: exits 1"
assert_contains "$JOBS_OUT" "com.example.queue: failed: launchctl kill SIGUSR2: Could not signal service" "drain direct, signal fails: names the error"
assert_empty "$(ls "$dfail")" "drain direct, signal fails: no marker and no record"
DRAIN_PID="" DRAIN_FAIL=kickstart run_jobs apply "$drain_repo" "$d0" "$d1" "$dfail"
assert_exit 1 "$JOBS_EXIT" "drain direct, start fails: exits 1"
assert_contains "$JOBS_OUT" "com.example.queue: failed: launchctl kickstart: Could not start service" "drain direct, start fails: names the error"
assert_empty "$(ls "$dfail")" "drain direct, start fails: no marker"
run_jobs apply "$drain_repo" "$d0" "$d1" "$dfail"
read -r c _ p n < "$dfail/com.example.queue@drain"
printf '%s %s %s %s\n' "$c" 1000 "$p" "$n" > "$dfail/com.example.queue@drain"
DRAIN_FAIL=kickstart-k run_jobs apply "$drain_repo" "$d0" "$d1" "$dfail"
assert_exit 1 "$JOBS_EXIT" "drain direct, forced end fails: exits 1"
assert_contains "$JOBS_OUT" "com.example.queue: failed: launchctl kickstart -k: Could not kickstart service" "drain direct, forced end fails: names the error"
assert_eq "0" "$([ -e "$dfail/com.example.queue@drain" ] && echo 0 || echo 1)" "drain direct, forced end fails: the record stays, so the next deploy tries again"
blocked_drain="$(new_tmpdir)/file"
: > "$blocked_drain"
run_jobs apply "$drain_repo" "$d0" "$d1" "$blocked_drain/marks"
assert_contains "$JOBS_OUT" "com.example.queue: failed: cannot write its marker in $blocked_drain/marks, so it is not signalled" "drain direct, marker cannot be written: not signalled"

# The guide's handler examples run: each finishes its task in hand on the
# signal and exits 0.
# guide_block LANG — the guide's block of LANG under the handler heading.
guide_block() {
  awk -v lang="$1" '/^## A job that handles the signal/ { s = 1 } s && $0 == "```" lang { on = 1; next } on && /^```$/ { exit } on' "$GUIDE"
}
# drains_cleanly NAME CMD... — runs CMD, waits for its "up" line, sends
# USR2, and checks it finishes its task and exits 0.
drains_cleanly() {
  local name="$1" out pid ec
  shift
  out="$(new_tmpdir)/out"
  "$@" > "$out" 2>&1 &
  pid=$!
  until grep -q " up" "$out" || ! kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
  kill -USR2 "$pid"
  wait "$pid"
  ec=$?
  assert_exit 0 "$ec" "guide $name example: exits 0 after the signal"
  assert_contains "$(cat "$out")" "finished the task in hand" "guide $name example: finishes its task before it exits"
}
guide_sh="$(new_tmpdir)/worker.sh"
guide_block sh > "$guide_sh"
assert_contains "$(cat "$guide_sh")" "trap" "guide: the shell example is there"
drains_cleanly shell sh "$guide_sh"
if command -v node >/dev/null 2>&1; then
  guide_js="$(new_tmpdir)/worker.js"
  guide_block js > "$guide_js"
  assert_contains "$(cat "$guide_js")" "SIGUSR2" "guide: the Node example is there"
  drains_cleanly Node node "$guide_js"
else
  skip "guide Node example: node not on PATH"
fi
unset DRAIN_PID DRAIN_FAIL
unstub_bin launchctl

# --- the schema and the guide ----------------------------------------------
if ! command -v python3 >/dev/null 2>&1; then
  skip "schema: python3 not on PATH"
  test_summary_and_exit
  exit $?
fi

# schema_check JSON — prints "valid" or the first schema error. A small
# validator for the keywords docs/jobs.schema.json uses; any other keyword
# is an error, so the schema cannot pass by being misread.
schema_check() {
  python3 - "$SCHEMA" "$1" <<'PY'
import json, re, sys
schema = json.load(open(sys.argv[1]))
doc = json.loads(sys.argv[2])
NOTES = {"$schema", "$id", "title", "description", "$defs"}
TYPES = {"object": dict, "array": list, "string": str, "boolean": bool}

def resolve(ref):
    node = schema
    for part in ref.lstrip("#/").split("/"):
        node = node[part]
    return node

def errors(s, v, at):
    for key in s:
        if key in NOTES or key in ("then", "else"):
            continue
        val = s[key]
        if key == "$ref":
            yield from errors(resolve(val), v, at)
        elif key == "type":
            if val == "integer":
                ok = isinstance(v, int) and not isinstance(v, bool)
            else:
                ok = isinstance(v, TYPES[val]) and not (val != "boolean" and isinstance(v, bool))
            if not ok:
                yield "%s: not %s" % (at, val)
                return
        elif key == "properties":
            if isinstance(v, dict):
                for k, sub in val.items():
                    if k in v:
                        yield from errors(sub, v[k], at + "/" + k)
        elif key == "additionalProperties":
            if isinstance(v, dict) and val is False:
                for k in v:
                    if k not in s.get("properties", {}):
                        yield "%s: unknown field %s" % (at, k)
        elif key == "required":
            if isinstance(v, dict):
                for k in val:
                    if k not in v:
                        yield "%s: %s is required" % (at, k)
        elif key == "items":
            if isinstance(v, list):
                for i, item in enumerate(v):
                    yield from errors(val, item, "%s/%d" % (at, i))
        elif key == "minItems":
            if isinstance(v, list) and len(v) < val:
                yield "%s: fewer than %d items" % (at, val)
        elif key == "minLength":
            if isinstance(v, str) and len(v) < val:
                yield "%s: shorter than %d" % (at, val)
        elif key == "minimum":
            if isinstance(v, (int, float)) and v < val:
                yield "%s: below %s" % (at, val)
        elif key == "pattern":
            if isinstance(v, str) and not re.search(val, v):
                yield "%s: does not match %s" % (at, val)
        elif key == "enum":
            if v not in val:
                yield "%s: not one of %s" % (at, val)
        elif key == "const":
            if v != val:
                yield "%s: not %s" % (at, val)
        elif key == "oneOf":
            n = sum(1 for sub in val if not list(errors(sub, v, at)))
            if n != 1:
                yield "%s: matches %d of oneOf" % (at, n)
        elif key == "not":
            if not list(errors(val, v, at)):
                yield "%s: matches a not" % at
        elif key == "if":
            branch = "then" if not list(errors(val, v, at)) else "else"
            if branch in s:
                yield from errors(s[branch], v, at)
        else:
            raise SystemExit("unknown schema keyword: " + key)

found = list(errors(schema, doc, ""))
print(found[0] if found else "valid")
PY
}

assert_eq "valid" "$(schema_check "$(guide_example)")" "schema: the guide's example passes"
assert_contains "$(schema_check '{"jobs": [{'"$JOB_OK"', "restart": "now"}]}')" "unknown field restart" "schema: an unknown field fails"
assert_contains "$(schema_check '{"jobs": [{"label": "a", "paths": ["../x"], "mode": "restart", "proof": {"file": "f", "seconds": 1}}]}')" "does not match" "schema: a path outside the repository fails"
assert_contains "$(schema_check '{"jobs": [{"label": "a", "paths": ["x"], "mode": "drain", "proof": {"file": "f", "seconds": 1}}]}')" "drain is required" "schema: drain with no drain object fails"
assert_contains "$(schema_check '{"jobs": [{"label": "a", "paths": ["x"], "mode": "drain", "drain": {"seconds": 5}, "proof": {"file": "f", "seconds": 1}}]}')" "signal is required" "schema: drain with no signal fails"
assert_contains "$(schema_check '{"jobs": [{"label": "a", "paths": ["x"], "mode": "restart", "drain": {"signal": "TERM", "seconds": 5}, "proof": {"file": "f", "seconds": 1}}]}')" "matches a not" "schema: drain with mode restart fails"
assert_contains "$(schema_check '{"jobs": [{"label": "a", "paths": ["x"], "mode": "restart", "proof": {"file": "f", "command": "c", "seconds": 1}}]}')" "matches 2 of oneOf" "schema: a proof with file and command fails"
assert_contains "$(schema_check '{"jobs": [{"label": "a", "paths": ["x"], "mode": "restart", "proof": {"file": "f", "seconds": 0}}]}')" "below 1" "schema: zero seconds fails"

# --- nothing of a real system in the job file pieces -----------------------
for f in "$JOBS_SCRIPT" "$SCHEMA" "$GUIDE" "$HERE/jobs.test.sh"; do
  assert_not_contains "$(grep -o 'com\.[a-z]*\.' "$f" | sort -u | grep -v '^com\.example\.$')" "com." "$(basename "$f"): every label is a com.example one"
done

test_summary_and_exit
