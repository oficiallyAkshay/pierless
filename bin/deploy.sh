#!/bin/bash
# bin/deploy.sh — fast-forward PIERLESS_REPO from its origin remote, run the
# configured hooks, exit non-zero on anything that needs a human. Safe to run
# by hand, from cron, or from the pierless GitHub Action; idempotent, and
# never rewrites history — refuse, never force.
#
# Env (all PIERLESS_*; everything optional except REPO):
#   PIERLESS_REPO            required. Path to the git checkout to deploy.
#   PIERLESS_BRANCH          default main. Branch to track and fast-forward to.
#   PIERLESS_LOG             default $HOME/.pierless/deploy.log
#   PIERLESS_RUNNER_LOG      the runner's launchd log; the installer sets it in
#                             the runner's .env. Unset leaves it alone.
#                             This log and PIERLESS_LOG, once past 5 MB, are
#                             copied to <log>.1 (the one old copy) and emptied.
#   PIERLESS_LOCK_DIR        default $HOME/.pierless/lock
#   PIERLESS_STATE_DIR       default $HOME/.pierless. Holds last-hooked-sha,
#                             the SHA whose hooks + prune last finished (see
#                             "Hook idempotency" below).
#   PIERLESS_INSTALL         newline "glob=command" pairs; command runs in the
#                             directory of each changed file whose basename
#                             matches glob. Default: package.json and
#                             package-lock.json => npm install --no-audit
#                             --no-fund. Literal "none" disables.
#   PIERLESS_SERVICES_DIR    repo-relative folder of launchd plists; unset
#                             skips daemon load/unload entirely. Before a
#                             plist is bootstrapped its StandardOutPath and
#                             StandardErrorPath directories are created.
#   PIERLESS_KICK            space-separated launchd labels to kickstart -k
#                             after any pull that moved HEAD, and again on a
#                             run that resumes unfinished hooks; unset skips.
#   PIERLESS_JOBS_OFF        space-separated labels of the job file this Mac
#                             never restarts, or "all" (see docs/jobs.md).
#   PIERLESS_PRUNE_WORKTREES true (default) or false.
#   PIERLESS_SELF_LABEL      default the runner's label. A plist named for this
#                             label is never loaded/unloaded from in here.
#   PIERLESS_UNLOAD_WAIT     default 10. Seconds a changed plist's reload
#                             waits, after its bootout, for launchd to stop
#                             listing the label before bootstrapping it.
#   PIERLESS_ON_PARK         command run once, after a deploy that parked
#                             edits and then actually fast-forwarded. Gets
#                             PIERLESS_PARKED_FILES (newline list),
#                             PIERLESS_STASH_NAME, and PIERLESS_RUN_URL
#                             (copied from this script's own env if set,
#                             else empty). Unset means no command.
#   PIERLESS_RUN_URL         optional; not used directly, only forwarded to
#                             PIERLESS_ON_PARK when it runs.
#   PIERLESS_TRIGGER         default manual. Logged only.
#   PIERLESS_STDOUT          "1" mirrors every log line to stdout too.
#   PIERLESS_DEBUG           "1" logs every decision, one line each.
#   PIERLESS_LOCK_WAIT_LIMIT default 600, and PIERLESS_LOCK_POLL default 5:
#                             seconds to wait for a held lock, and between
#                             checks. For tests; leave them unset.
#   PIERLESS_DRY_RUN         "1" (or the --dry-run argument) changes nothing:
#                             no fetch, lock, stash, hook, launchctl call or
#                             log file. Prints one "plan:" line per step to
#                             stdout and exits 0. The remote is read with
#                             git ls-remote; if its commit is not already in
#                             the checkout, behind/ahead print as unknown.
#
# GITHUB_OUTPUT (when set) gets: log_path and state_dir (the paths this run
# uses, so the action never works them out again), deployed=true|false,
# commits=N, and, when a deploy moved the checkout, from_sha and to_sha.
#
# Defaults shared with the other scripts and action.yml are in bin/defaults.sh.
#
# Exit codes: 0 up to date or deployed clean; 2 a hook failed (every other
# hook and the prune still ran first); 3 lock held by a live owner past
# 600s; 4 refused — diverged, a fast-forward that should have worked
# didn't (parked edits, if any, are popped straight back first), or the
# stash push itself failed; 5 fetch failed; 64 bad configuration (also
# when origin has no PIERLESS_BRANCH, and when the pulled checkout's job
# file, .pierless/jobs.json, is refused: no hook, reload or kickstart runs,
# and the next run tries again; see docs/jobs.md). After the hooks, the
# apply step restarts each job of that file whose code changed, once per
# commit, and the proof step waits for each to run the new commit; a failed
# restart or a job not proven exits 2 like a failed hook.
#
# Undo: with "undo": true in the job file, a job not proven puts the
# checkout back on its last good commit (PIERLESS_STATE_DIR/last-good-sha,
# the commit of the last deploy that finished clean), runs the hooks and
# restarts for it, and holds it there (PIERLESS_STATE_DIR/held) until
# origin/BRANCH moves past the failed commit. Only backwards, only on a clean
# checkout still on the failed commit; see docs/jobs.md, "Undo".
#
# Safety: never force-pushes, and resets only for the undo above. The working tree is left alone
# until we already know a fast-forward is about to happen — up to date,
# diverged, and a failed fetch never touch it. Only then, if the tree is
# dirty, is it stashed (never re-applied by this script — recover it
# yourself with the git stash command) — unless that fast-forward then
# fails, in which case the stash is popped straight back and nothing was
# deployed.
#
# Hook idempotency: the SHA whose hooks (install/services) and prune last
# finished running is kept at PIERLESS_STATE_DIR/last-hooked-sha, written
# only once they all finish (a first deploy with no marker pins the pre-pull
# SHA right after the pull, before any hook runs). When that marker is
# present and does not match current HEAD — even on a run that pulls
# nothing new — hooks and the kickstart run again for <marker>..HEAD
# instead of being skipped, so a crash between a fast-forward and its hooks
# finishing is caught up next run rather than silently skipped forever. A
# failed hook or kickstart leaves the marker where it was, so every later
# run retries and exits 2 until they pass.

set -uo pipefail

PIERLESS_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/defaults.sh
. "${PIERLESS_BIN}/defaults.sh"

ts() { date '+%Y-%m-%dT%H:%M:%S%z'; }

# --- Configuration ---------------------------------------------------------
DRY_RUN=0
[ "${PIERLESS_DRY_RUN:-}" = "1" ] && DRY_RUN=1
for arg in "$@"; do
  [ "${arg}" = "--dry-run" ] && DRY_RUN=1
done

# dry — true in a dry run. Every state-changing step below asks it first and
# logs a "plan:" line instead of acting.
dry() { [ "${DRY_RUN}" = "1" ]; }

if dry; then
  LOG=/dev/null
else
  LOG="${PIERLESS_LOG:-${PIERLESS_DEFAULT_DIR}/deploy.log}"
  mkdir -p "$(dirname "${LOG}")" 2>/dev/null || true
fi
PIERLESS_STATE_DIR="${PIERLESS_STATE_DIR:-${PIERLESS_DEFAULT_DIR}}"
if ! dry && [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'log_path=%s\nstate_dir=%s\n' "${LOG}" "${PIERLESS_STATE_DIR}" >> "${GITHUB_OUTPUT}"
fi

log() {
  local line
  line="[$(ts)] $*"
  if dry; then
    echo "${line}"
    return 0
  fi
  echo "${line}" >> "${LOG}"
  [ "${PIERLESS_STDOUT:-}" = "1" ] && echo "${line}"
  return 0
}

debug() {
  [ "${PIERLESS_DEBUG:-}" = "1" ] && log "debug: $*"
  return 0
}

# refuse MESSAGE — a bad-configuration stop. The line goes to stderr and to
# the log, so the action's alert quotes it, not an earlier run's last line.
refuse() {
  local line
  line="[$(ts)] $*"
  dry || echo "${line}" 2>/dev/null >> "${LOG}"
  echo "${line}" >&2
  exit 64
}

REPO="${PIERLESS_REPO:-}"
[ -z "${REPO}" ] && refuse "PIERLESS_REPO is not set — refusing to guess a checkout"
git -C "${REPO}" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || refuse "PIERLESS_REPO=${REPO} is not a git checkout"

PIERLESS_TRIGGER="${PIERLESS_TRIGGER:-manual}"
log "trigger=${PIERLESS_TRIGGER} repo=${REPO}"

LOCK_DIR="${PIERLESS_LOCK_DIR:-${PIERLESS_DEFAULT_DIR}/lock}"
PIERLESS_SELF_LABEL="${PIERLESS_SELF_LABEL:-${PIERLESS_RUNNER_LABEL}}"
PIERLESS_UNLOAD_WAIT="${PIERLESS_UNLOAD_WAIT:-10}"
PIERLESS_PRUNE_WORKTREES="${PIERLESS_PRUNE_WORKTREES:-true}"
BRANCH="${PIERLESS_BRANCH:-main}"

HOOK_MARKER_FILE="${PIERLESS_STATE_DIR}/last-hooked-sha"
GOOD_FILE="${PIERLESS_STATE_DIR}/last-good-sha"
HELD_FILE="${PIERLESS_STATE_DIR}/held"
LAST_HOOKED_SHA=""
if [ -f "${HOOK_MARKER_FILE}" ]; then
  LAST_HOOKED_SHA="$(tr -d '[:space:]' < "${HOOK_MARKER_FILE}" 2>/dev/null || true)"
fi

write_output() {
  local deployed="$1" commits="$2" from_sha="${3:-}" to_sha="${4:-}"
  dry && return
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf 'deployed=%s\ncommits=%s\n' "${deployed}" "${commits}" >> "${GITHUB_OUTPUT}"
    if [ -n "${from_sha}" ]; then
      printf 'from_sha=%s\nto_sha=%s\n' "${from_sha}" "${to_sha}" >> "${GITHUB_OUTPUT}"
    fi
  fi
}

# --- Hook + prune helpers ---------------------------------------------
# Defined ahead of the lock/fetch/compare flow below because both the
# "up to date but hooks never finished" path and the normal "behind, pull
# it" path call into these.

HOOK_FAILED=0

# write_marker SHA [FILE] — records the SHA whose hooks + prune just
# finished (or SHA in FILE), via a temp-file-then-rename so a crash
# mid-write never leaves a half-written marker that would be read back as a
# valid (wrong) SHA.
write_marker() {
  local sha="$1" file="${2:-${HOOK_MARKER_FILE}}"
  if dry; then log "plan: record hook marker ${sha}"; return; fi
  mkdir -p "${PIERLESS_STATE_DIR}" 2>/dev/null || true
  if printf '%s\n' "${sha}" > "${file}.tmp" 2>/dev/null \
     && mv -f "${file}.tmp" "${file}" 2>/dev/null; then
    debug "marker: recorded ${sha} in ${file}"
  else
    log "marker: failed to write ${file}"
  fi
}

# deployed_clean SHA — a deploy of SHA finished with every hook passed and
# every restarted job proven: SHA is the hook marker and the last good
# commit, the one an undo goes back to (advance_good).
deployed_clean() {
  write_marker "$1"
  advance_good "$1"
}

# advance_good SHA — records SHA as the last good commit, unless a drain is
# still open for SHA or an older commit of it (a record in the drains
# folder, see bin/jobs.sh): that commit is not proven yet.
advance_good() {
  local rec commit
  for rec in "${PIERLESS_STATE_DIR}/drains"/*@drain; do
    [ -f "${rec}" ] && read -r commit _ < "${rec}" \
      && git merge-base --is-ancestor "${commit}" "$1" 2>/dev/null && return 0
  done
  write_marker "$1" "${GOOD_FILE}"
}

run_install_hooks() {
  local pre="$1" changed="$2"
  local spec="${PIERLESS_INSTALL:-}"
  if [ -z "${spec}" ]; then
    spec=$'package.json=npm install --no-audit --no-fund\npackage-lock.json=npm install --no-audit --no-fund'
  fi
  if [ "${spec}" = "none" ]; then
    debug "PIERLESS_INSTALL=none, skipping install hooks"
    return
  fi

  local combos=""
  local line glob command bname dir
  while IFS= read -r line; do
    [ -z "${line}" ] && continue
    glob="${line%%=*}"
    command="${line#*=}"
    [ -z "${glob}" ] && continue
    while IFS= read -r f; do
      [ -z "${f}" ] && continue
      bname="$(basename "${f}")"
      case "${bname}" in
        ${glob}) : ;;
        *) continue ;;
      esac
      dir="$(dirname "${f}")"
      combos="${combos}${dir}"$'\t'"${command}"$'\n'
    done <<< "${changed}"; :
  done <<< "${spec}"; :

  [ -z "${combos}" ] && return

  local seen_combo target
  seen_combo="$(printf '%s' "${combos}" | sort -u)"
  while IFS=$'\t' read -r dir command; do
    [ -z "${dir}" ] && continue
    target="${REPO}/${dir}"
    target="${target%/.}"
    if [ ! -d "${target}" ]; then
      log "hook: skip install — ${target} is not a directory"
      continue
    fi
    if dry; then log "plan: hook: install in ${target}: ${command}"; continue; fi
    log "hook: install in ${target}: ${command}"
    if ! (cd "${target}" && eval "${command}" >> "${LOG}" 2>&1); then
      log "hook: install FAILED in ${target}"
      HOOK_FAILED=1
    fi
  done <<< "${seen_combo}"; :
}

# extract_plist_value PLIST KEY — prints the string value of KEY inside
# PLIST. plutil (present on every macOS this targets) does the real
# extraction; a plain grep of the <string> line right after the <key>
# line covers a box or CI runner without plutil on PATH, or a plist
# fragment plutil can't parse as a whole document.
extract_plist_value() {
  local plist="$1" key="$2" val=""
  # Trust plutil only when it exits 0. On macOS 14 a missing key or an
  # unparseable file prints the error text on STDOUT, exactly where the
  # value would go, so "non-empty output" is not "a value" — only the
  # exit status says whether the text is one.
  if command -v plutil >/dev/null 2>&1; then
    if ! val="$(plutil -extract "${key}" raw -o - "${plist}" 2>/dev/null)"; then
      val=""
    fi
  fi
  if [ -z "${val}" ]; then
    val="$(grep -A1 "<key>${key}</key>" "${plist}" 2>/dev/null | sed -n 's/.*<string>\(.*\)<\/string>.*/\1/p' | head -n1)"
  fi
  printf '%s' "${val}"
}

# wait_until_unloaded lives in bin/launchd-wait.sh, shared with
# bin/install-runner.sh. A label still listed after PIERLESS_UNLOAD_WAIT
# seconds is bootstrapped anyway, and the bootstrap's own result decides.
# shellcheck source=bin/launchd-wait.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/launchd-wait.sh"

# ensure_plist_log_dirs PLIST — creates the parent directories of a
# plist's StandardOutPath/StandardErrorPath before it is bootstrapped, so
# launchd doesn't silently drop a daemon's first output because the
# directory never existed.
ensure_plist_log_dirs() {
  local plist="$1" key val
  for key in StandardOutPath StandardErrorPath; do
    val="$(extract_plist_value "${plist}" "${key}")"
    if [ -n "${val}" ]; then
      mkdir -p "$(dirname "${val}")" 2>/dev/null || true
    fi
  done
}

run_service_hooks() {
  local pre="$1" head="${2:-HEAD}"
  local dir="${PIERLESS_SERVICES_DIR:-}"
  if [ -z "${dir}" ]; then
    debug "PIERLESS_SERVICES_DIR unset, skipping daemon load/unload"
    return
  fi

  local dir_escaped
  dir_escaped=$(printf '%s' "${dir}" | sed 's/[.[\*^$/]/\\&/g')
  local plist_changes
  plist_changes=$(git diff --name-only --no-renames "${pre}" "${head}" 2>>"${LOG}" | grep -E "^${dir_escaped}/[^/]+\\.plist\$" || true)
  [ -z "${plist_changes}" ] && { debug "no plist changes under ${dir}"; return; }
  if dry; then
    log "plan: hook: plist changes, launchctl would load or unload: $(echo "${plist_changes}" | tr '\n' ' ')"
    return
  fi

  log "hook: plist changes: $(echo "${plist_changes}" | tr '\n' ' ')"
  local target_dir="${HOME}/Library/LaunchAgents"
  mkdir -p "${target_dir}" 2>/dev/null || true

  local fname label uid src
  uid="$(id -u)"
  while IFS= read -r plist_path; do
    [ -z "${plist_path}" ] && continue
    fname="$(basename "${plist_path}")"
    label="${fname%.plist}"
    if [ "${label}" = "${PIERLESS_SELF_LABEL}" ]; then
      log "hook: ${fname} changed — the runner's own definition is never reloaded from inside a deploy; reload it by hand"
      continue
    fi
    src="${REPO}/${plist_path}"
    if [ -f "${src}" ]; then
      log "hook: loading ${fname}"
      launchctl bootout "gui/${uid}/${label}" >> "${LOG}" 2>&1 || true
      if ! wait_until_unloaded "gui/${uid}/${label}" "${PIERLESS_UNLOAD_WAIT}"; then
        log "hook: gui/${uid}/${label} still listed ${UNLOAD_WAITED}s after bootout — bootstrapping anyway"
      elif [ "${UNLOAD_WAITED}" -gt 0 ]; then
        debug "gui/${uid}/${label} unloaded after ${UNLOAD_WAITED}s"
      fi
      ensure_plist_log_dirs "${src}"
      cp "${src}" "${target_dir}/${fname}"
      if ! launchctl bootstrap "gui/${uid}" "${target_dir}/${fname}" >> "${LOG}" 2>&1; then
        log "hook: launchctl bootstrap FAILED for ${label}"
        HOOK_FAILED=1
      fi
    else
      log "hook: ${fname} gone (removed or renamed to .disabled) — unloading ${label}"
      launchctl bootout "gui/${uid}/${label}" >> "${LOG}" 2>&1 || true
      rm -f "${target_dir}/${fname}"
    fi
  done <<< "${plist_changes}"; :
}

run_kick() {
  local labels="${PIERLESS_KICK:-}"
  [ -z "${labels}" ] && { debug "PIERLESS_KICK unset, skipping kickstart"; return; }
  if dry; then log "plan: hook: kickstart -k ${labels}"; return; fi
  local uid label
  uid="$(id -u)"
  for label in ${labels}; do
    log "hook: kickstart -k ${label}"
    if ! launchctl kickstart -k "gui/${uid}/${label}" >> "${LOG}" 2>&1; then
      log "hook: kickstart FAILED for ${label}"
      HOOK_FAILED=1
    fi
  done
}

# check_jobs — reads the pulled checkout's job file before any hook or
# restart (bin/jobs.sh). A missing file passes silently. A refused one
# sets JOBS_REFUSED to its reason and returns non-zero.
JOBS_REFUSED=""
check_jobs() {
  JOBS_REFUSED="$(bash "${PIERLESS_BIN}/jobs.sh" check "${REPO}" 2>&1 >/dev/null)" && return 0
  JOBS_REFUSED="${JOBS_REFUSED:-pierless: bin/jobs.sh failed with no reason}"
  return 1
}

# apply_jobs PRE HEAD [MARKS RESULT PREFIX] — the apply step (bin/jobs.sh
# apply): restarts each job of the job file whose code changed between PRE
# and HEAD, once for HEAD. Its markers sit in MARKS (default
# PIERLESS_STATE_DIR/restarted), outside the checkout. One log line per job;
# a failed restart fails the deploy like a failed hook, and its line names
# the job and the launchctl error. Then the proof step (bin/jobs.sh prove)
# waits for each restarted job to run HEAD, logs one "proof:" line per job
# and a summary, and writes the same to RESULT (default
# PIERLESS_STATE_DIR/proof.json); a job not proven fails the deploy too, and
# NOT_PROVEN lists its label and BLAMED the commit it failed for: HEAD, or
# for a closed drain the commit the drain was for ("; drained for <commit>").
# DRAINS_PROVEN lists the commits of the closed drains that were proven.
# PREFIX goes in front of each log line.
NOT_PROVEN=""
BLAMED=""
DRAINS_PROVEN=""
apply_jobs() {
  local out rc=0 line marks="${3:-${PIERLESS_STATE_DIR}/restarted}" result="${4:-${PIERLESS_STATE_DIR}/proof.json}" prefix="${5:-}" blame
  NOT_PROVEN="" BLAMED="" DRAINS_PROVEN=""
  out="$(bash "${PIERLESS_BIN}/jobs.sh" apply "${REPO}" "$1" "$2" "${marks}" 2>&1)" || rc=$?
  while IFS= read -r line; do
    [ -n "${line}" ] && log "${prefix}apply: ${line}"
  done <<< "${out}"; :
  [ "${rc}" -eq 0 ] || HOOK_FAILED=1
  rc=0
  out="$(bash "${PIERLESS_BIN}/jobs.sh" prove "${REPO}" "$2" "${marks}" "${result}" 2>&1)" || rc=$?
  while IFS= read -r line; do
    [ -n "${line}" ] && log "${prefix}proof: ${line}"
    blame="$2"
    case "${line}" in *"; drained for "*) blame="${line##*; drained for }" ;; esac
    case "${line}" in
      *": not proven: "*)
        NOT_PROVEN="${NOT_PROVEN:+${NOT_PROVEN} }${line%%: not proven: *}"
        BLAMED="${BLAMED:+${BLAMED} }${blame}" ;;
      *"; drained for "*) DRAINS_PROVEN="${DRAINS_PROVEN:+${DRAINS_PROVEN} }${blame}" ;;
    esac
  done <<< "${out}"; :
  [ "${rc}" -eq 0 ] || HOOK_FAILED=1
}

# revert_line GOOD BAD — the git revert command that undoes, in the
# repository, every commit after GOOD up to BAD: one range, or, when the
# range holds a merge, one revert per commit of BAD's first-parent line
# (a merge with -m 1), newest first.
revert_line() {
  local c cmd=""
  if [ -z "$(git rev-list --merges "$1..$2" 2>/dev/null)" ]; then
    printf 'git revert --no-edit %s..%s' "$1" "$2"
    return
  fi
  for c in $(git rev-list --first-parent "$1..$2"); do
    if [ -n "$(git rev-list --no-walk --merges "${c}")" ]; then
      cmd="${cmd:+${cmd} && }git revert --no-edit -m 1 ${c}"
    else
      cmd="${cmd:+${cmd} && }git revert --no-edit ${c}"
    fi
  done
  printf '%s' "${cmd}"
}

# undo BAD — runs after a proof step that left NOT_PROVEN set, when the job
# file at BAD has "undo": true. First a closed drain proven on this run moves
# the last good commit to the commit it drained for (advance_good). The
# commit to undo, TO, is the newest of BLAMED: BAD, or only the commit an
# older drain was for. Puts the checkout back on the last good commit,
# runs the hooks and the apply and proof steps from BAD to it (their
# markers in PIERLESS_STATE_DIR/undo-restarted, the result in
# undo-proof.json), and, when TO is BAD, holds it there (HELD_FILE: "BAD
# GOOD"). It refuses, and changes nothing, with no last good commit, a last
# good commit that is not an older commit of each blamed one, a checkout
# that is no longer on BAD of origin/BRANCH, or edits in the checkout. Logs
# one UNDO block and sets UNDO_EXIT, the run's last line; does nothing
# (UNDO_EXIT empty) when the undo is off.
UNDO_EXIT=""
undo() {
  local bad="$1" good="" why="" failed="${NOT_PROVEN}" blamed=() revert="" changed c to=""
  for c in ${DRAINS_PROVEN}; do
    [ -f "${GOOD_FILE}" ] && git merge-base --is-ancestor "$(tr -d '[:space:]' < "${GOOD_FILE}")" "${c}" 2>/dev/null \
      && advance_good "${c}"
  done
  [ -n "${failed}" ] || return 0
  bash "${PIERLESS_BIN}/jobs.sh" undo "${REPO}" "${bad}" 2>/dev/null || return 0
  # TO is the newest blamed commit: BAD for a commit not on BAD's line, and
  # for two blamed commits on lines of their own.
  for c in ${BLAMED}; do
    git merge-base --is-ancestor "${c}" "${bad}" 2>/dev/null || c="${bad}"
    blamed[${#blamed[@]}]="${c}"
  done
  to="$(git merge-base --independent "${blamed[@]}")"
  case "${to}" in *[[:space:]]*) to="${bad}" ;; esac
  [ -f "${GOOD_FILE}" ] && good="$(tr -d '[:space:]' < "${GOOD_FILE}" 2>/dev/null)"
  [ -n "${good}" ] || why="no last good commit is recorded for this checkout (its first deploy)"
  for c in "${blamed[@]}"; do
    if [ -z "${why}" ] && { [ "${good}" = "${c}" ] || ! git merge-base --is-ancestor "${good}" "${c}" 2>/dev/null; }; then
      why="the last good commit ${good} is not an older commit of ${c}"
    fi
  done
  if [ -z "${why}" ]; then
    revert="$(revert_line "${good}" "${to}")"
    if [ "$(git symbolic-ref --short -q HEAD)" != "${BRANCH}" ] || [ "$(git rev-parse HEAD)" != "${bad}" ] \
       || [ "$(git rev-parse "origin/${BRANCH}")" != "${bad}" ]; then
      why="the checkout has diverged: it is no longer on ${bad} of origin/${BRANCH}"
    elif [ -n "$(git status --porcelain 2>/dev/null)" ]; then
      why="the checkout has uncommitted edits that Pierless did not stash"
    fi
  fi
  if [ "${to}" = "${bad}" ]; then
    log "UNDO: ${bad} failed its proof; not proven: ${failed}"
  else
    log "UNDO: ${to} failed its proof, when its drain closed on ${bad}; not proven: ${failed}"
  fi
  if [ -z "${why}" ] && ! git reset --hard --quiet "${good}" >> "${LOG}" 2>&1; then
    why="git reset to ${good} failed"
  fi
  if [ -n "${why}" ]; then
    log "UNDO: no undo, ${why}; the checkout stays on ${bad}"
    [ -n "${revert}" ] && log "UNDO: revert it in the repository: ${revert}"
    UNDO_EXIT="EXIT 2: jobs not proven on ${to} (${failed}), and no undo: ${why}"
    return 0
  fi
  [ "${to}" = "${bad}" ] && write_marker "${bad} ${good}" "${HELD_FILE}"
  HOOK_FAILED=0
  changed=$(git diff --name-only "${bad}" "${good}" 2>>"${LOG}")
  run_install_hooks "${bad}" "${changed}"
  run_service_hooks "${bad}" "${good}"
  run_kick
  rm -rf "${PIERLESS_STATE_DIR}/undo-restarted"
  apply_jobs "${bad}" "${good}" "${PIERLESS_STATE_DIR}/undo-restarted" "${PIERLESS_STATE_DIR}/undo-proof.json" "undo "
  if [ "${HOOK_FAILED}" -eq 0 ]; then
    write_marker "${good}"
    log "UNDO: the checkout is on ${good}, the last good commit; its hooks passed and its jobs are proven"
    [ "${to}" = "${bad}" ] && log "UNDO: held: a later deploy of ${bad} does nothing; a newer commit deploys as usual"
    log "UNDO: revert it in the repository: ${revert}"
    UNDO_EXIT="EXIT 2: ${to} undone (not proven: ${failed}); the checkout is on ${good}; revert it: ${revert}"
  else
    log "UNDO: FAILED, the undo is not proven either on ${good}: ${NOT_PROVEN:-a hook or restart failed}; nothing more is changed"
    log "UNDO: revert it in the repository: ${revert}"
    UNDO_EXIT="EXIT 2: ${to} not proven (${failed}), and the undo to ${good} not proven either (${NOT_PROVEN:-a hook or restart failed}); revert it: ${revert}"
  fi
  HOOK_FAILED=1
}

# held TARGET — true when an undo holds the checkout and TARGET (the tip of
# origin/BRANCH) is still the commit it undid: logs why nothing is
# deployed. A TARGET that moved clears the hold.
held() {
  local bad good
  [ -f "${HELD_FILE}" ] || return 1
  read -r bad good < "${HELD_FILE}" || true
  if [ "$1" = "${bad}" ]; then
    log "HELD: the checkout stays on ${good}, the last good commit: ${bad} was undone; a newer commit on origin/${BRANCH} clears the hold"
    return 0
  fi
  if dry; then
    log "plan: clear the hold: origin/${BRANCH} is no longer ${bad}"
  else
    rm -f "${HELD_FILE}"
    log "hold cleared: origin/${BRANCH} is no longer ${bad}"
  fi
  return 1
}

# refuse_jobs DEPLOYED COMMITS [FROM TO] — ends a run whose job file was
# refused. The reason is the last log line, so the action's alert quotes it.
refuse_jobs() {
  log "EXIT 64: ${JOBS_REFUSED} — no hook, reload or kickstart ran; fix the file and merge again"
  write_output "$@"
  exit 64
}

prune_worktrees() {
  if [ "${PIERLESS_PRUNE_WORKTREES}" != "true" ]; then
    debug "PIERLESS_PRUNE_WORKTREES=${PIERLESS_PRUNE_WORKTREES}, skipping prune"
    return
  fi
  if dry; then log "plan: prune worktrees whose pull request merged"; return; fi
  if ! command -v gh >/dev/null 2>&1; then
    log "worktree prune SKIPPED — gh not on PATH, cannot confirm a branch's PR merged"
    return
  fi
  local pruned=0 skipped=0 merged="" merged_read=0
  local wt br wt_base lock_file merged_pr merged_jq tip
  while IFS= read -r line; do
    case "${line}" in
      worktree*) wt="${line#worktree }" ;;
      branch*)
        br="${line#branch refs/heads/}"
        if [ "${wt}" = "${REPO}" ] || [ "${br}" = "${BRANCH}" ]; then
          wt=""; br=""; continue
        fi
        if ! git -C "${REPO}" rev-parse --verify --quiet "refs/remotes/origin/${br}" >/dev/null 2>&1; then
          wt_base=$(basename "${wt}")
          lock_file="${REPO}/.git/worktrees/${wt_base}/locked"
          if [ -f "${lock_file}" ]; then
            log "worktree SKIP ${wt} (${br}) — locked by an active session"
            skipped=$((skipped + 1))
          elif [ -d "${wt}" ] && (cd "${wt}" && [ -z "$(git status --porcelain 2>/dev/null)" ]); then
            # Only a merged PR whose head is this branch's tip counts: a reused name has other heads.
            tip=$(git -C "${REPO}" rev-parse "refs/heads/${br}")
            # One lookup per run, read only once a worktree needs it. A merged
            # branch loses its origin ref at the merge, and that merge's own
            # deploy prunes it, so the newest merged pull requests suffice.
            if [ "${merged_read}" = 0 ]; then
              merged_read=1
              merged_jq='.[] | "\(.number) \(.headRefName) \(.headRefOid)"'
              if ! merged=$(gh pr list --state merged --limit 200 --json number,headRefName,headRefOid --jq "${merged_jq}" 2>>"${LOG}" < /dev/null); then
                log "worktree prune: gh pr list failed — keeping every worktree"
                merged=""
              fi
            fi
            merged_pr=$(printf '%s\n' "${merged}" | awk -v b="${br}" -v t="${tip}" '$2 == b && $3 == t { print $1; exit }')
            if [ -z "${merged_pr}" ]; then
              log "worktree SKIP ${wt} (${br}) — clean but no merged PR found, keeping"
              skipped=$((skipped + 1))
            elif git -C "${REPO}" worktree remove "${wt}" >> "${LOG}" 2>&1 \
               && git -C "${REPO}" branch -D "${br}" >> "${LOG}" 2>&1; then
              log "worktree PRUNED ${wt} (${br}, merged PR #${merged_pr})"
              pruned=$((pruned + 1))
            else
              log "worktree PRUNE FAILED ${wt} (${br})"
              skipped=$((skipped + 1))
            fi
          else
            log "worktree SKIP ${wt} (${br}) — dirty or missing"
            skipped=$((skipped + 1))
          fi
        fi
        wt=""; br=""
        ;;
    esac
  done < <(git -C "${REPO}" worktree list --porcelain); :
  [ "${pruned}" -gt 0 ] || [ "${skipped}" -gt 0 ] && log "worktree cleanup: pruned=${pruned} skipped=${skipped}"
  return 0
}

# decide TARGET — the one deploy verdict for the real run and the dry run;
# changes nothing. A checkout on another branch with no remote copy (a
# squash-merged or never-pushed branch) heals first: HEAL=1, compared as
# ${BRANCH}. The dry run asks the remote, not its unpruned ref; a failed ask
# leaves VERDICT unknown. Sets VERDICT (unknown, uptodate, resume, ahead,
# diverged, behind), HEAL, CURRENT_BRANCH, CURRENT_SHA, BEHIND, AHEAD, RESUME_PRE.
decide() {
  local target="$1" rc=0
  HEAL=0; VERDICT=unknown; RESUME_PRE=""
  CURRENT_BRANCH=$(git symbolic-ref --short -q HEAD || echo "")
  if [ -n "${CURRENT_BRANCH}" ] && [ "${CURRENT_BRANCH}" != "${BRANCH}" ]; then
    if dry; then
      git ls-remote --exit-code origin "refs/heads/${CURRENT_BRANCH}" >/dev/null 2>&1 || rc=$?
    else
      git rev-parse --verify --quiet "refs/remotes/origin/${CURRENT_BRANCH}" >/dev/null 2>&1 || rc=2
    fi
    [ "${rc}" = 0 ] || [ "${rc}" = 2 ] || return 0
    [ "${rc}" = 2 ] && HEAL=1
  fi
  CURRENT_SHA=$(git rev-parse --verify --quiet HEAD)
  # A checkout of a missing local ${BRANCH} creates it at the remote tip.
  [ "${HEAL}" = 1 ] && CURRENT_SHA=$(git rev-parse --verify --quiet "refs/heads/${BRANCH}" || git rev-parse "${target}")
  BEHIND=$(git rev-list --count "${CURRENT_SHA:-HEAD}..${target}" 2>/dev/null || echo "?")
  AHEAD=$(git rev-list --count "${target}..${CURRENT_SHA:-HEAD}" 2>/dev/null || echo "?")
  if [ "${BEHIND}" = "0" ] && [ "${AHEAD}" = "0" ]; then
    VERDICT=uptodate
    # A run that crashed before its hooks finished left an older marker.
    if [ -n "${LAST_HOOKED_SHA}" ] && [ "${LAST_HOOKED_SHA}" != "${CURRENT_SHA}" ] \
       && git rev-parse --verify --quiet "${LAST_HOOKED_SHA}" >/dev/null 2>&1; then
      RESUME_PRE="${LAST_HOOKED_SHA}"; VERDICT=resume
    fi
  elif [ "${BEHIND}" = "0" ]; then
    VERDICT=ahead
  elif [ "${AHEAD}" != "0" ]; then
    VERDICT=diverged
  else
    VERDICT=behind
  fi
}

# --- Dry run: print the plan, change nothing -------------------------------
# No lock, no log file, no fetch (a fetch moves the remote-tracking refs):
# the remote tip is read with `git ls-remote`, which writes nothing. Counts
# need that commit in the local object store; when it is not there they
# print as unknown rather than fetching.
if dry; then
  cd "${REPO}" || { log "FATAL: cannot cd to ${REPO}"; exit 64; }
  export GIT_OPTIONAL_LOCKS=0   # git status must not refresh the index
  remote_rc=0
  remote_line=$(git ls-remote --exit-code origin "refs/heads/${BRANCH}" 2>/dev/null) || remote_rc=$?
  [ "${remote_rc}" = 2 ] && refuse "origin/${BRANCH} not found"
  REMOTE_SHA=$(printf '%s' "${remote_line}" | cut -f1)
  [ -n "${REMOTE_SHA}" ] && held "${REMOTE_SHA}" && exit 0
  PARKED_FILES="$(git status --porcelain 2>/dev/null | cut -c4-)"
  PARKED_COUNT=0
  [ -n "${PARKED_FILES}" ] && PARKED_COUNT=$(printf '%s\n' "${PARKED_FILES}" | grep -c .)
  names_joined="$(printf '%s' "${PARKED_FILES}" | tr '\n' ',' | sed 's/,$//' | sed 's/,/, /g')"

  VERDICT=unknown
  [ -n "${REMOTE_SHA}" ] && git cat-file -e "${REMOTE_SHA}^{commit}" 2>/dev/null && decide "${REMOTE_SHA}"
  if [ "${VERDICT}" = "unknown" ] || [ -z "${CURRENT_SHA}" ]; then
    log "plan: fetch not run (refs are never updated in a dry run)"
    log "plan: behind/ahead of origin/${BRANCH} unknown — the remote commit is not readable without a fetch"
    if [ "${PARKED_COUNT}" -gt 0 ]; then
      log "plan: park ${PARKED_COUNT} file(s) if behind: ${names_joined}"
    else
      log "plan: nothing to park, working tree clean"
    fi
    log "plan: hooks unknown — they depend on the remote commit"
    exit 0
  fi

  log "plan: fetch not run (refs are never updated in a dry run)"
  [ "${HEAL}" = "1" ] && log "plan: switch from ${CURRENT_BRANCH} to ${BRANCH} — its origin copy is gone, likely squash-merged"
  log "plan: behind ${BEHIND}, ahead ${AHEAD} of origin/${BRANCH} (${REMOTE_SHA})"

  DRY_PRE="${RESUME_PRE}"
  if [ "${VERDICT}" = "resume" ]; then
    log "plan: up to date, nothing to pull — hooks would resume from ${DRY_PRE}"
  elif [ "${VERDICT}" = "uptodate" ]; then
    log "plan: up to date, nothing to deploy"
    exit 0
  elif [ "${VERDICT}" = "ahead" ]; then
    log "plan: local has un-pushed commits — would not pull"
    exit 0
  elif [ "${VERDICT}" = "diverged" ]; then
    log "plan: diverged — fast-forward would be refused (exit 4)"
    exit 0
  else
    if [ "${PARKED_COUNT}" -gt 0 ]; then
      log "plan: park ${PARKED_COUNT} file(s): ${names_joined}"
    else
      log "plan: nothing to park, working tree clean"
    fi
    log "plan: fast-forward ${BEHIND} commit(s) to origin/${BRANCH}"
    DRY_PRE="${CURRENT_SHA}"
    [ -z "${LAST_HOOKED_SHA}" ] && write_marker "${CURRENT_SHA}"
    if [ -n "${LAST_HOOKED_SHA}" ] && [ "${LAST_HOOKED_SHA}" != "${REMOTE_SHA}" ] \
       && git rev-parse --verify --quiet "${LAST_HOOKED_SHA}" >/dev/null 2>&1; then
      DRY_PRE="${LAST_HOOKED_SHA}"
    fi
  fi

  CHANGED=$(git diff --name-only "${DRY_PRE}" "${REMOTE_SHA}" 2>/dev/null)
  run_install_hooks "${DRY_PRE}" "${CHANGED}"
  run_service_hooks "${DRY_PRE}" "${REMOTE_SHA}"
  run_kick
  prune_worktrees
  write_marker "${REMOTE_SHA}"
  if [ "${PARKED_COUNT}" -gt 0 ] && [ "${BEHIND}" != "0" ] && [ -n "${PIERLESS_ON_PARK:-}" ]; then
    log "plan: hook: run PIERLESS_ON_PARK"
  fi
  exit 0
fi

# --- Cross-process lock ----------------------------------------------------
# mkdir is atomic even across processes, so its success/failure IS the lock.
# A held lock survives a SIGKILL or power loss with nothing left to release
# it, so a pid is written on acquisition: while waiting, a lock whose owner
# pid no longer exists (or whose dir predates any pid file by more than the
# 600s cap when no pid file was ever written) is stale, removed, and retried
# immediately rather than counted against the wait budget. A LIVE owner
# still makes us wait out the full 600s cap before we give up.
#
# Checking a lock stale and removing it are two steps, so two waiters could
# both see the same dead owner, and the slower one would then delete the
# faster one's NEW live lock. Removal therefore takes a second mkdir lock
# (LOCK_DIR.break) and checks staleness again while holding it: a waiter that
# loses the guard just waits, and one that wins sees the new owner is live.
#
# A missing parent makes every mkdir fail as if the lock were held: the
# default parent is created like the other state folders, and a custom one
# that is missing is refused at once, so a mistyped path is shown.
if [ -z "${PIERLESS_LOCK_DIR:-}" ]; then
  mkdir -p "$(dirname "${LOCK_DIR}")" 2>/dev/null || true
elif [ ! -d "$(dirname "${LOCK_DIR}")" ]; then
  refuse "PIERLESS_LOCK_DIR=${LOCK_DIR}: its parent folder $(dirname "${LOCK_DIR}") does not exist"
fi
LOCK_PID_FILE="${LOCK_DIR}/pid"
LOCK_BREAK_DIR="${LOCK_DIR}.break"
LOCK_ACQUIRED=0
LOCK_WAITED=0
LOCK_WAIT_LIMIT="${PIERLESS_LOCK_WAIT_LIMIT:-600}"
LOCK_POLL="${PIERLESS_LOCK_POLL:-5}"
STALE_MSG=""
# lock_is_stale — 0 and sets STALE_MSG when the lock's owner is gone.
lock_is_stale() {
  local owner_pid age
  if [ -f "${LOCK_PID_FILE}" ]; then
    owner_pid="$(cat "${LOCK_PID_FILE}" 2>/dev/null || true)"
    if [ -n "${owner_pid}" ] && ! kill -0 "${owner_pid}" 2>/dev/null; then
      STALE_MSG="stale lock from pid ${owner_pid} removed"
      return 0
    fi
  elif [ -e "${LOCK_DIR}" ]; then
    age="$(dir_age "${LOCK_DIR}")"
    if [ -n "${age}" ] && [ "${age}" -ge 600 ]; then
      STALE_MSG="stale lock with no pid file removed"
      return 0
    fi
  fi
  return 1
}
# dir_age DIR — prints seconds since DIR's mtime; prints nothing when unknown.
# GNU stat first: on Linux `stat -f %m` is the filesystem's mount point, not an
# mtime, and BSD stat rejects -c, so each form fails cleanly on the other
# platform. A non-numeric answer is treated as unknown, never aged.
dir_age() {
  local mtime
  mtime="$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo "")"
  case "${mtime}" in *[!0-9]*|"") return 0 ;; esac
  echo $(( $(date +%s) - mtime ))
}
until mkdir "${LOCK_DIR}" 2>/dev/null; do
  if lock_is_stale; then
    # The guard is held for milliseconds, and its holder writes its pid into
    # it. A guard whose holder is dead, or one still without a pid after 5
    # real seconds (its age, not our wait count: a stubbed sleep must not
    # make a guard that was just created look old), belongs to a deploy killed
    # inside that window; it would block every later removal, so it is
    # cleared. The owner re-check and the pid check under the guard still
    # protect a live lock if two waiters clear it together.
    guard_pid="$(cat "${LOCK_BREAK_DIR}/pid" 2>/dev/null || true)"
    guard_age="$(dir_age "${LOCK_BREAK_DIR}")"
    debug "break guard seen: pid=${guard_pid:-none} age=${guard_age:-unknown} self=$$"
    if [ -d "${LOCK_BREAK_DIR}" ] && {
         { [ -n "${guard_pid}" ] && ! kill -0 "${guard_pid}" 2>/dev/null; } ||
         { [ -z "${guard_pid}" ] && [ -n "${guard_age}" ] && [ "${guard_age}" -ge 5 ]; }; }; then
      log "stale break guard removed"
      rm -rf "${LOCK_BREAK_DIR}" 2>/dev/null || true
    fi
  fi
  if lock_is_stale && mkdir "${LOCK_BREAK_DIR}" 2>/dev/null; then
    echo "$$" > "${LOCK_BREAK_DIR}/pid" 2>/dev/null || true
    # Our pid must still be in the guard: if another waiter cleared our guard
    # and made its own, that waiter removes the lock, not us.
    guard_pid="$(cat "${LOCK_BREAK_DIR}/pid" 2>/dev/null || true)"
    debug "break guard taken: pid read=${guard_pid:-none} self=$$"
    if lock_is_stale && [ "${guard_pid}" = "$$" ]; then
      log "${STALE_MSG}"
      rm -rf "${LOCK_DIR}" 2>/dev/null || true
    fi
    # Release the guard only while it still holds our pid. A waiter that lost it
    # must leave the new holder's guard alone: removing it lets a third taker in
    # while the holder's removal of the lock is still running.
    if [ "$(cat "${LOCK_BREAK_DIR}/pid" 2>/dev/null || true)" = "$$" ]; then
      rm -rf "${LOCK_BREAK_DIR}" 2>/dev/null || true
    fi
    continue
  fi
  if [ "${LOCK_WAITED}" -ge "${LOCK_WAIT_LIMIT}" ]; then
    log "another deploy has held the lock for 10 minutes — refusing"
    exit 3
  fi
  sleep "${LOCK_POLL}"
  LOCK_WAITED=$((LOCK_WAITED + LOCK_POLL))
done
LOCK_ACQUIRED=1
echo "$$" > "${LOCK_PID_FILE}"

# rotate_log FILE — a FILE past PIERLESS_LOG_MAX_BYTES is copied over FILE.1
# and emptied. Emptied, not moved: launchd keeps the runner's log open and
# would go on writing to the moved file. Run under the lock, so two deploys
# never rotate one file at once.
rotate_log() {
  local size
  [ -f "$1" ] || return 0
  # GNU stat first, as in dir_age.
  size="$(stat -c %s "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null || echo 0)"
  case "${size}" in *[!0-9]*|"") return 0 ;; esac
  [ "${size}" -gt "${PIERLESS_LOG_MAX_BYTES}" ] || return 0
  cp -f "$1" "$1.1" 2>/dev/null && : > "$1"
  log "log: $1 passed ${PIERLESS_LOG_MAX_BYTES} bytes — old copy kept at $1.1"
}
rotate_log "${LOG}"
[ -n "${PIERLESS_RUNNER_LOG:-}" ] && rotate_log "${PIERLESS_RUNNER_LOG}"
[ "${LOCK_WAITED}" -gt 0 ] && log "lock waited ${LOCK_WAITED}s"
debug "lock acquired at ${LOCK_DIR}"

release_lock() {
  if [ "${LOCK_ACQUIRED:-0}" -eq 1 ]; then
    rm -rf "${LOCK_DIR}" 2>/dev/null || true
  fi
}
trap release_lock EXIT

cd "${REPO}" || { log "FATAL: cannot cd to ${REPO}"; exit 64; }

# --- Fetch -------------------------------------------------------------
# Nothing above this point touches the working tree, and nothing below it
# does either until we know — from the compare, right after this — that a
# fast-forward is actually about to happen.
# lost_ref_race STDERR — true when every ref git refused to update was
# refused only because another fetch into this same repo had already moved
# it forward ("cannot lock ref '<ref>': is at <found> but expected
# <expected>", with <expected> an ancestor of <found>). Any other error, or
# a ref that moved anywhere but forward, is false.
lost_ref_race() {
  local pairs found expected
  pairs="$(printf '%s\n' "$1" | sed -n "s/.*cannot lock ref '[^']*': is at \([0-9a-f]\{7,\}\) but expected \([0-9a-f]\{7,\}\).*/\1 \2/p")"
  [ -n "${pairs}" ] || return 1
  while read -r found expected; do
    git merge-base --is-ancestor "${expected}" "${found}" 2>/dev/null || return 1
  done <<< "${pairs}"; :
  return 0
}

fetch_err="$(git fetch --prune origin --quiet 2>&1)"
fetch_ec=$?
[ -n "${fetch_err}" ] && printf '%s\n' "${fetch_err}" >> "${LOG}"
if [ "${fetch_ec}" -ne 0 ]; then
  if lost_ref_race "${fetch_err}" && git fetch --prune origin --quiet 2>> "${LOG}"; then
    log "fetch: another fetch moved a ref first — fetched again"
  else
    log "FETCH FAILED: git fetch --prune origin"
    write_output false 0
    exit 5
  fi
fi
debug "fetch --prune origin OK"
git rev-parse --verify --quiet "refs/remotes/origin/${BRANCH}" >/dev/null \
  || refuse "origin/${BRANCH} not found"

if held "$(git rev-parse "origin/${BRANCH}")"; then
  write_output false 0
  exit 0
fi

# --- Decide BEFORE touching anything whether a pull is needed, then heal -
decide "origin/${BRANCH}"
debug "behind=${BEHIND} ahead=${AHEAD} verdict=${VERDICT}"
if [ "${HEAL}" = "1" ]; then
  log "SELF-HEAL: HEAD on ${CURRENT_BRANCH} (origin ref gone, likely squash-merged) — switching to ${BRANCH}"
  # The branch is kept: no remote copy also matches a branch never pushed.
  if ! git checkout "${BRANCH}" >> "${LOG}" 2>&1; then
    log "SELF-HEAL FAILED: could not checkout ${BRANCH} from ${CURRENT_BRANCH}"
    write_output false 0
    exit 4
  fi
fi

if [ "${VERDICT}" = "uptodate" ]; then
  # Up to date: no fast-forward, so the working tree is never touched.
  log "up to date, nothing to deploy"
  write_output false 0
  exit 0
fi
if [ "${VERDICT}" = "resume" ]; then
  log "up to date, nothing new to pull — hooks never finished last time"
  log "hooks: resuming from ${RESUME_PRE}"
  check_jobs || refuse_jobs false 0
  CHANGED=$(git diff --name-only "${RESUME_PRE}" HEAD 2>>"${LOG}")
  run_install_hooks "${RESUME_PRE}" "${CHANGED}"
  run_service_hooks "${RESUME_PRE}"
  run_kick
  apply_jobs "${RESUME_PRE}" "${CURRENT_SHA}"
  prune_worktrees
  undo "${CURRENT_SHA}"
  if [ "${HOOK_FAILED}" -eq 1 ]; then
    log "${UNDO_EXIT:-EXIT 2: a hook failed — see FAILED lines above (every remaining hook and the prune still ran)}"
    write_output false 0
    exit 2
  fi
  deployed_clean "${CURRENT_SHA}"
  # The resumed hooks finished: report a deploy so on_recovery can fire.
  write_output true 0
  exit 0
fi

if [ "${VERDICT}" = "ahead" ]; then
  log "AHEAD ${AHEAD} (local has un-pushed commits — not pulling)"
  write_output false 0
  exit 0
fi

if [ "${VERDICT}" = "diverged" ]; then
  log "DIVERGED: ahead ${AHEAD}, behind ${BEHIND} of origin/${BRANCH} — fast-forward refused, needs a hand"
  write_output false 0
  exit 4
fi

# --- Behind only: a fast-forward is happening. Park a dirty tree now, --
# --- never before this point. --------------------------------------
PRE_MERGE_SHA="${CURRENT_SHA}"
PARKED_COUNT=0
PARKED_FILES=""
STASH_MSG=""
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  PARKED_FILES="$(git status --porcelain 2>/dev/null | cut -c4-)"
  PARKED_COUNT=$(printf '%s\n' "${PARKED_FILES}" | grep -c .)
  STASH_MSG="pierless park $(ts)"
  if git stash push --include-untracked -m "${STASH_MSG}" >> "${LOG}" 2>&1; then
    debug "parked ${PARKED_COUNT} file(s) ahead of the fast-forward — stash=\"${STASH_MSG}\""
  else
    log "PARK FAILED: git stash push failed — deploy blocked, needs a hand on the box"
    write_output false 0
    exit 4
  fi
else
  debug "working tree clean, nothing to park"
fi

if git merge --ff-only "origin/${BRANCH}" >> "${LOG}" 2>&1; then
  NEW_HEAD=$(git rev-parse HEAD)
  log "PULLED ${BEHIND} commit(s) PIERLESS_FROM_SHA=${PRE_MERGE_SHA} PIERLESS_TO_SHA=${NEW_HEAD}"

  HOOK_RANGE_PRE="${PRE_MERGE_SHA}"
  if [ -n "${LAST_HOOKED_SHA}" ] && [ "${LAST_HOOKED_SHA}" != "${NEW_HEAD}" ] \
     && git rev-parse --verify --quiet "${LAST_HOOKED_SHA}" >/dev/null 2>&1; then
    HOOK_RANGE_PRE="${LAST_HOOKED_SHA}"
    log "hooks: resuming from ${LAST_HOOKED_SHA}"
  elif [ -z "${LAST_HOOKED_SHA}" ]; then
    # No marker yet: pin the pre-pull SHA before any hook runs, so a run
    # killed or failed inside the hooks is resumed, not read as up to date.
    write_marker "${PRE_MERGE_SHA}"
  fi

  if check_jobs; then
    CHANGED=$(git diff --name-only "${HOOK_RANGE_PRE}" HEAD 2>>"${LOG}")
    run_install_hooks "${HOOK_RANGE_PRE}" "${CHANGED}"
    run_service_hooks "${HOOK_RANGE_PRE}"
    run_kick
    apply_jobs "${HOOK_RANGE_PRE}" "${NEW_HEAD}"
    prune_worktrees
    [ "${HOOK_FAILED}" -eq 0 ] && deployed_clean "${NEW_HEAD}"
  fi

  if [ "${PARKED_COUNT}" -gt 0 ]; then
    names_joined="$(printf '%s' "${PARKED_FILES}" | tr '\n' ',' | sed 's/,$//' | sed 's/,/, /g')"
    log "PARKED ${PARKED_COUNT} file(s): ${names_joined} — stash=\"${STASH_MSG}\" (left in the stash; this script never restores it)"
    if [ -n "${PIERLESS_ON_PARK:-}" ]; then
      log "hook: running PIERLESS_ON_PARK"
      if ! ( export PIERLESS_PARKED_FILES="${PARKED_FILES}"
             export PIERLESS_STASH_NAME="${STASH_MSG}"
             export PIERLESS_RUN_URL="${PIERLESS_RUN_URL:-}"
             eval "${PIERLESS_ON_PARK}" ) >> "${LOG}" 2>&1; then
        log "hook: PIERLESS_ON_PARK command failed (non-fatal)"
      fi
    fi
  fi

  [ -n "${JOBS_REFUSED}" ] && refuse_jobs true "${BEHIND}" "${PRE_MERGE_SHA}" "${NEW_HEAD}"
  undo "${NEW_HEAD}"
  if [ "${HOOK_FAILED}" -eq 1 ]; then
    log "${UNDO_EXIT:-EXIT 2: a hook failed — see FAILED lines above (every remaining hook and the prune still ran)}"
    write_output true "${BEHIND}" "${PRE_MERGE_SHA}" "${NEW_HEAD}"
    exit 2
  fi
  write_output true "${BEHIND}" "${PRE_MERGE_SHA}" "${NEW_HEAD}"
  exit 0
else
  log "MERGE FAILED despite behind-only check — fast-forward should have worked"
  if [ "${PARKED_COUNT}" -gt 0 ]; then
    if git stash pop >> "${LOG}" 2>&1; then
      log "RESTORED parked edits — no deploy happened"
    else
      log "RESTORE FAILED: git stash pop failed — parked edits remain in stash=\"${STASH_MSG}\", needs a hand on the box"
    fi
  fi
  write_output false 0
  exit 4
fi
