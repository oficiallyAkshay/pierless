#!/usr/bin/env bash
# bin/jobs.sh — reads a consumer repository's job file, .pierless/jobs.json:
# which launchd job runs which code, how it is restarted, and how Pierless
# reads the commit it runs. docs/jobs.md is the guide, docs/jobs.schema.json
# the schema.
#
# usage:
#   jobs.sh check REPO [COMMIT]   read the file in REPO's working tree (or at
#                                 COMMIT) and print one line per job
#   jobs.sh plan REPO OLD NEW     print what a deploy from OLD to NEW would do
#                                 to each job; changes nothing
#   jobs.sh apply REPO OLD NEW MARKS
#                                 the apply step of a deploy from OLD to NEW
#                                 (the checkout's HEAD): restarts each due
#                                 job in restart mode once for NEW, with
#                                 launchctl kickstart -k, sends each due job
#                                 in drain mode its signal, and prints one
#                                 line per job. MARKS is the marker folder,
#                                 outside every checkout. Exits 1 when a
#                                 launchctl call failed.
#   jobs.sh prove REPO NEW MARKS RESULT
#                                 the proof step, run after apply: waits for
#                                 each job apply restarted for NEW to run
#                                 NEW, prints one line per job and a summary,
#                                 and writes the same as JSON to RESULT.
#                                 Exits 1 when a job is not proven.
#   jobs.sh undo REPO COMMIT      exits 0 when the job file at COMMIT has
#                                 "undo": true, else 1
#
# A missing file means "no apply step": check prints nothing and exits 0. A
# file that is not valid JSON, names an unknown field, repeats a label, has
# a path that leaves the repository, or is otherwise wrong is refused: the
# reason, with the job it is about, goes to stderr and the exit code is 64.
#
# PIERLESS_JOBS_OFF  space-separated labels this Mac never restarts, or
#                    "all". plan prints "leave: switched off" for them.
# PIERLESS_SERVICES_DIR  the repository's folder of launchd plists. apply
#                    counts a change to <label>.plist there as due, and
#                    leaves the restart to the reload the deploy already did.
# PIERLESS_PROOF_WAIT  seconds prove waits for a job with no proof check
#                    (default 30); PIERLESS_PROOF_SETTLE the seconds such a
#                    job must stay up (default 5); PIERLESS_PROOF_POLL the
#                    seconds between two reads (default 1).
#
# The file is parsed by the awk program below (awk ships with macOS), so
# reading it needs no new tool. Strings may not hold \n, \t or \u escapes:
# no label or path needs one.

set -uo pipefail

JOBS_FILE=".pierless/jobs.json"
US=$'\037'   # field separator of a job record
RS_PATHS=$'\036'   # separator of the paths inside a record
MARKER_DAYS=30     # apply removes restart markers older than this

usage() {
  cat <<'USAGE'
usage: jobs.sh check REPO [COMMIT]
       jobs.sh plan REPO OLD NEW
       jobs.sh apply REPO OLD NEW MARKS
       jobs.sh prove REPO NEW MARKS RESULT
       jobs.sh undo REPO COMMIT
USAGE
}

refuse() {
  echo "pierless: ${JOBS_FILE} refused — $*" >&2
  exit 64
}

# parse_jobs — reads the job file on stdin. Prints "undo<US>true|false",
# then one record per job
# (label, mode, signal, drain seconds, proof kind, proof value, proof
# seconds, off, paths; fields split by US, paths by RS_PATHS), or one line
# "refused<US><reason>" and exits 1.
parse_jobs() {
  awk -f /dev/fd/3 3<<'AWK'
function fail(msg) { print "refused\037" msg; exit 1 }
function line_at(p,   t) { t = substr(text, 1, p - 1); return gsub(/\n/, "", t) + 1 }
function bad_json(msg) { fail("the file is not valid JSON: " msg " at line " line_at(pos)) }
function ws(   c) {
  while (pos <= n) {
    c = substr(text, pos, 1)
    if (c == " " || c == "\t" || c == "\n" || c == "\r") pos++
    else break
  }
}
function parse_string(   s, c, e) {
  pos++
  s = ""
  while (pos <= n) {
    c = substr(text, pos, 1)
    if (c == "\"") { pos++; return s }
    if (c == "\\") {
      e = substr(text, pos + 1, 1)
      if (e == "\"" || e == "\\" || e == "/") { s = s e; pos += 2; continue }
      bad_json("a string holds the escape \\" e ", which a job file does not use")
    }
    if (c == "\n" || c == "\t" || c == "\r" || c == "\036" || c == "\037") bad_json("a string holds a control character")
    s = s c
    pos++
  }
  bad_json("a string never ends")
}
function parse_value(path,   c) {
  ws()
  if (pos > n) bad_json("the file ends too early")
  c = substr(text, pos, 1)
  if (c == "{") { parse_object(path); return }
  if (c == "[") { parse_array(path); return }
  if (c == "\"") { T[path] = "string"; V[path] = parse_string(); return }
  if (substr(text, pos, 4) == "true") { pos += 4; T[path] = "boolean"; V[path] = "true"; return }
  if (substr(text, pos, 5) == "false") { pos += 5; T[path] = "boolean"; V[path] = "false"; return }
  if (substr(text, pos, 4) == "null") { pos += 4; T[path] = "null"; V[path] = ""; return }
  if (match(substr(text, pos), /^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?/)) {
    T[path] = "number"; V[path] = substr(text, pos, RLENGTH); pos += RLENGTH; return
  }
  bad_json("unexpected \"" c "\"")
}
function parse_object(path,   key, c) {
  pos++
  T[path] = "object"; K[path] = "\034"
  ws()
  if (substr(text, pos, 1) == "}") { pos++; return }
  while (1) {
    ws()
    if (substr(text, pos, 1) != "\"") bad_json("a key must be a string")
    key = parse_string()
    if (index(K[path], "\034" key "\034")) fail(where_of(path) "repeats the field \"" key "\"")
    K[path] = K[path] key "\034"
    ws()
    if (substr(text, pos, 1) != ":") bad_json("a key needs a colon after it")
    pos++
    parse_value(path "/" key)
    ws()
    c = substr(text, pos, 1)
    if (c == ",") { pos++; continue }
    if (c == "}") { pos++; return }
    bad_json("an object needs a comma or a closing brace")
  }
}
function parse_array(path,   i, c) {
  pos++
  T[path] = "array"; N[path] = 0
  ws()
  if (substr(text, pos, 1) == "]") { pos++; return }
  for (i = 0; 1; i++) {
    parse_value(path "/" i)
    N[path] = i + 1
    ws()
    c = substr(text, pos, 1)
    if (c == ",") { pos++; continue }
    if (c == "]") { pos++; return }
    bad_json("a list needs a comma or a closing bracket")
  }
}
# where_of PATH — names the job a path belongs to, for a refusal.
function where_of(path,   parts, j) {
  if (path !~ /^\/jobs\/[0-9]+/) return ""
  split(path, parts, "/")
  j = "/jobs/" parts[3]
  if (T[j "/label"] == "string") return "job " (parts[3] + 1) " (" V[j "/label"] "): "
  return "job " (parts[3] + 1) ": "
}
# unknown PATH ALLOWED — the first field of the object at PATH not in
# ALLOWED (names between \034), or "".
function unknown(path, allowed,   parts, i, m) {
  m = split(substr(K[path], 2), parts, "\034")
  for (i = 1; i <= m; i++) if (parts[i] != "" && !index(allowed, "\034" parts[i] "\034")) return parts[i]
  return ""
}
function seconds(path, name, w) {
  if (T[path] == "") fail(w name " is missing")
  if (T[path] != "number" || V[path] !~ /^[1-9][0-9]*$/) fail(w name " must be a whole number of seconds above 0")
  return V[path]
}
function leaves_repo(p) {
  return p ~ /^[\/~]/ || p == ".." || p ~ /^\.\.\// || p ~ /\/\.\.\// || p ~ /\/\.\.$/
}
function off_of(p, w) {
  if (T[p "/off"] != "" && T[p "/off"] != "boolean") fail(w "off must be true or false")
  return (V[p "/off"] == "true") ? "true" : "false"
}
function check_job(i,   p, w, u, label, j, m, path, mode, kind) {
  p = "/jobs/" i
  w = where_of(p)
  if (T[p] != "object") fail("job " (i + 1) ": must be an object")
  u = unknown(p, "\034label\034paths\034mode\034drain\034proof\034off\034")
  if (u != "") fail(w "unknown field \"" u "\"")
  if (T[p "/label"] != "string" || V[p "/label"] == "") fail(w "label must be a launchd label (a non-empty string)")
  label = V[p "/label"]
  if (label !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) fail(w "label may hold only letters, digits, dots, dashes and underscores")
  if (label in SEEN) fail(w "repeats the label of job " SEEN[label])
  SEEN[label] = i + 1
  if (T[p "/paths"] != "array" || N[p "/paths"] < 1) fail(w "paths must be a list of at least one folder or glob")
  PATHS[i] = ""
  for (j = 0; j < N[p "/paths"]; j++) {
    path = V[p "/paths/" j]
    if (T[p "/paths/" j] != "string" || path == "") fail(w "each path must be a non-empty string")
    if (leaves_repo(path)) fail(w "path \"" path "\" leaves the repository")
    PATHS[i] = PATHS[i] (j ? "\036" : "") path
  }
  mode = V[p "/mode"]
  if (T[p "/mode"] != "string" || (mode != "restart" && mode != "drain")) fail(w "mode must be \"restart\" or \"drain\"")
  SIG[i] = ""; DRAIN[i] = ""
  if (mode == "drain") {
    if (T[p "/drain"] != "object") fail(w "mode drain needs drain.signal and drain.seconds")
    u = unknown(p "/drain", "\034signal\034seconds\034")
    if (u != "") fail(w "unknown field \"drain." u "\"")
    if (T[p "/drain/signal"] == "") fail(w "mode drain needs drain.signal")
    if (T[p "/drain/signal"] != "string" || V[p "/drain/signal"] !~ /^(SIG)?[A-Z][A-Z0-9]*$/) fail(w "drain.signal must be a signal name such as TERM")
    SIG[i] = V[p "/drain/signal"]
    DRAIN[i] = seconds(p "/drain/seconds", "drain.seconds", w)
  } else if (T[p "/drain"] != "") fail(w "drain is set but mode is restart")
  KIND[i] = ""; PVAL[i] = ""; PSEC[i] = ""
  if (T[p "/proof"] == "") { OFF[i] = off_of(p, w); MODE[i] = mode; return }
  if (T[p "/proof"] != "object") fail(w "proof must be an object: give proof.file or proof.command, and proof.seconds")
  u = unknown(p "/proof", "\034file\034command\034seconds\034")
  if (u != "") fail(w "unknown field \"proof." u "\"")
  kind = ""
  if (T[p "/proof/file"] != "") kind = "file"
  if (T[p "/proof/command"] != "") {
    if (kind != "") fail(w "proof takes file or command, not both")
    kind = "command"
  }
  if (kind == "") fail(w "proof needs file or command")
  if (T[p "/proof/" kind] != "string" || V[p "/proof/" kind] == "") fail(w "proof." kind " must be a non-empty string")
  PSEC[i] = seconds(p "/proof/seconds", "proof.seconds", w)
  OFF[i] = off_of(p, w)
  MODE[i] = mode; KIND[i] = kind; PVAL[i] = V[p "/proof/" kind]
}
{ text = (NR > 1 ? text "\n" : "") $0 }
END {
  n = length(text)
  pos = 1
  ws()
  if (pos > n) fail("the file is empty")
  parse_value("")
  ws()
  if (pos <= n) bad_json("text follows the end of the top-level object")
  if (T[""] != "object") fail("the top level must be an object with a jobs list")
  u = unknown("", "\034$schema\034jobs\034undo\034")
  if (u != "") fail("unknown field \"" u "\" at the top level")
  if (T["/jobs"] != "array") fail("jobs must be a list")
  if (T["/undo"] != "" && T["/undo"] != "boolean") fail("undo must be true or false")
  for (i = 0; i < N["/jobs"]; i++) check_job(i)
  print "undo\037" (V["/undo"] == "true" ? "true" : "false")
  for (i = 0; i < N["/jobs"]; i++)
    print V["/jobs/" i "/label"] "\037" MODE[i] "\037" SIG[i] "\037" DRAIN[i] "\037" KIND[i] "\037" PVAL[i] "\037" PSEC[i] "\037" OFF[i] "\037" PATHS[i]
}
AWK
}

# read_jobs REPO [COMMIT] — sets JOBS to the records of the job file, or to
# "" when there is none, and UNDO to its undo setting (false when there is
# none); refuses (exit 64) a file that is wrong.
read_jobs() {
  local repo="$1" commit="${2:-}" out
  JOBS=""
  UNDO=false
  if [ -n "${commit}" ]; then
    git -C "${repo}" rev-parse --verify --quiet "${commit}^{commit}" >/dev/null \
      || { echo "pierless: ${commit} is not a commit in ${repo}" >&2; exit 64; }
    git -C "${repo}" cat-file -e "${commit}:${JOBS_FILE}" 2>/dev/null || return 0
    out="$(git -C "${repo}" show "${commit}:${JOBS_FILE}" | parse_jobs)" || refuse "${out#refused"${US}"}"
  else
    [ -e "${repo}/${JOBS_FILE}" ] || [ -L "${repo}/${JOBS_FILE}" ] || return 0
    [ -f "${repo}/${JOBS_FILE}" ] && [ -r "${repo}/${JOBS_FILE}" ] || refuse "the file cannot be read"
    out="$(parse_jobs < "${repo}/${JOBS_FILE}")" || refuse "${out#refused"${US}"}"
  fi
  UNDO="${out%%$'\n'*}"
  UNDO="${UNDO#undo"${US}"}"
  case "${out}" in *$'\n'*) JOBS="${out#*$'\n'}" ;; esac
}

# path_matches PATH FILE — true when FILE (repo-relative) is under the
# folder PATH, is PATH, or matches the glob PATH (a * also crosses folders).
path_matches() {
  local p="${1#./}" f="$2"
  p="${p%/}"
  case "${p}" in
    ""|.) return 0 ;;
    *[*?[]*)
      # shellcheck disable=SC2254
      case "${f}" in ${p}|${p}/*) return 0 ;; esac
      return 1 ;;
  esac
  [ "${f}" = "${p}" ] && return 0
  case "${f}" in "${p}"/*) return 0 ;; esac
  return 1
}

# job_changed PATHS CHANGED — true when a changed file is under one of PATHS.
job_changed() {
  local paths="$1" changed="$2" p f
  while IFS= read -r -d "${RS_PATHS}" p; do
    while IFS= read -r f; do
      [ -n "${f}" ] && path_matches "${p}" "${f}" && return 0
    done <<< "${changed}"; :
  done <<< "${paths}${RS_PATHS}"; :
  return 1
}

cmd_check() {
  [ $# -ge 1 ] || { usage >&2; exit 64; }
  local label mode signal drain kind value proof off paths
  read_jobs "$1" "${2:-}"
  [ -n "${JOBS}" ] || return 0
  while IFS="${US}" read -r label mode signal drain kind value proof off paths; do
    printf '%s\tmode=%s\tsignal=%s\tdrain_seconds=%s\tproof_%s=%s\tproof_seconds=%s\toff=%s\tpaths=%s\n' "${label}" "${mode}" "${signal}" "${drain}" "${kind:-none}" "${value}" "${proof}" "${off}" "${paths//${RS_PATHS}/,}"
  done <<< "${JOBS}"; :
}

# leave_reason OFF LABEL DUE — prints why a job is left alone (off in the
# file, switched off on this Mac, or not due), or nothing when it is due.
leave_reason() {
  local off_list=" ${PIERLESS_JOBS_OFF:-} "
  if [ "$1" = "true" ]; then
    echo "off in the file"
  elif [ "${off_list}" != "${off_list/ all /}" ] || [ "${off_list}" != "${off_list/ $2 /}" ]; then
    echo "switched off"
  elif [ "$3" != "due" ]; then
    echo "no change under its paths"
  fi
}

# check_commit REPO COMMIT — exits 64 when COMMIT is not a commit in REPO.
check_commit() {
  git -C "$1" rev-parse --verify --quiet "$2^{commit}" >/dev/null \
    || { echo "pierless: $2 is not a commit in $1" >&2; exit 64; }
}

cmd_plan() {
  [ $# -eq 3 ] || { usage >&2; exit 64; }
  local repo="$1" old="$2" new="$3" changed due reason label mode signal drain kind value proof off paths
  check_commit "${repo}" "${old}"
  read_jobs "${repo}" "${new}"
  if [ -z "${JOBS}" ]; then
    echo "no ${JOBS_FILE} at ${new}: no apply step"
    return 0
  fi
  changed="$(git -C "${repo}" diff --name-only --no-renames "${old}" "${new}")"
  while IFS="${US}" read -r label mode signal drain kind value proof off paths; do
    due=""
    job_changed "${paths}" "${changed}" && due=due
    reason="$(leave_reason "${off}" "${label}" "${due}")"
    if [ -n "${reason}" ]; then
      echo "${label}: leave: ${reason}"
    elif [ "${mode}" = "drain" ]; then
      echo "${label}: drain (${signal}, up to ${drain}s)"
    else
      echo "${label}: restart"
    fi
  done <<< "${JOBS}"; :
}

# prune_markers MARKS — removes the markers older than MARKER_DAYS. GNU stat
# first, as in bin/deploy.sh; a file whose age is unknown is kept.
prune_markers() {
  local now mark mtime
  now="$(date +%s)"
  for mark in "$1"/*@*; do
    mtime="$(stat -c %Y "${mark}" 2>/dev/null || stat -f %m "${mark}" 2>/dev/null)"
    case "${mtime}" in *[!0-9]*|"") continue ;; esac
    [ $((now - mtime)) -gt $((MARKER_DAYS * 86400)) ] && rm -f "${mark}"
  done
}

# stamp EPOCH — the time EPOCH in UTC: BSD date first, then GNU date.
stamp() {
  date -u -r "$1" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%d %H:%M UTC'
}

# drain_record MARKS LABEL — the path of LABEL's one drain record, in the
# drains folder beside MARKS (PIERLESS_STATE_DIR/drains for a deploy), so the
# deploy and its undo, each with its own marker folder, share it. A record
# an older Pierless left in MARKS is moved there.
drain_record() {
  local drains
  drains="$(dirname "$1")/drains"
  mkdir -p "${drains}" 2>/dev/null
  [ -f "$1/$2@drain" ] && [ ! -f "${drains}/$2@drain" ] && mv -f "$1/$2@drain" "${drains}/" 2>/dev/null
  echo "${drains}/$2@drain"
}

# drain_job LABEL SIGNAL SECONDS KIND VALUE REPO NEW MARKS INFO DUE — the
# apply step for one job in drain mode. INFO is its `launchctl print`
# output; its pid line says the job is running. A due running job gets
# SIGNAL and is not ended: it finishes its work, exits, and launchd starts
# it on the new code. Its record (drain_record) holds the commit the drain
# started for, its start time, the pid it signalled and the newest commit
# since. While that pid still runs and the proof file does not show the
# newest commit, a later deploy sends no second signal: it notes its commit
# and moves on, until the drain is older than SECONDS, when the job is
# ended with kickstart -k. A job that is not running is started. A drain
# that closed or was forced writes the marker for NEW, "restarted <epoch>
# <pid> <newest> <commit>", with the time it was seen to close, so prove
# reads the job from then and blames a failure on the commit the drain was
# for. With DUE empty (no change under its paths) only the open record is
# checked and nothing is signalled.
drain_job() {
  local label="$1" signal="SIG${2#SIG}" seconds="$3" kind="$4" value="$5" repo="$6" new="$7" marks="$8"
  local record pid shown="" commit started opid newest age err
  record="$(drain_record "${marks}" "${label}")"
  pid="$(printf '%s\n' "$9" | awk '$1 == "pid" && $2 == "=" { print $3; exit }')"
  if [ -f "${record}" ]; then
    read -r commit started opid newest < "${record}"
    [ "${kind}" = "file" ] && shown="$(head -n 1 "${repo}/${value}" 2>/dev/null | tr -d '[:space:]')"
    if [ -n "${pid}" ] && [ "${pid}" = "${opid}" ] && { [ ${#shown} -lt 7 ] || [ "${newest#"${shown}"}" = "${newest}" ]; }; then
      age=$(( $(date +%s) - started ))
      if [ "${age}" -le "${seconds}" ]; then
        printf '%s %s %s %s\n' "${commit}" "${started}" "${opid}" "${new}" > "${record}"
        : > "${marks}/${label}@${new}"
        echo "${label}: drain: still open since $(stamp "${started}"), it comes up on ${new}"
        return 0
      fi
      err="$(launchctl kickstart -k "gui/${uid}/${label}" 2>&1)" \
        || { echo "${label}: failed: launchctl kickstart -k: ${err//$'\n'/ }"; return 1; }
      rm -f "${record}"
      echo "restarted $(date +%s) ${opid} ${new} ${commit}" > "${marks}/${label}@${new}"
      echo "${label}: drain: forced after ${age}s"
      return 0
    fi
    # The job exited and came back, or reports the newest commit: closed.
    # A commit noted during the drain is now read by prove.
    rm -f "${record}"
    if [ -z "${10}" ]; then
      [ -s "${marks}/${label}@${new}" ] || echo "restarted $(date +%s) ${opid} ${newest} ${commit}" > "${marks}/${label}@${new}"
      echo "${label}: drain: closed, its proof is read"
      return 0
    fi
    [ -f "${marks}/${label}@${new}" ] && [ ! -s "${marks}/${label}@${new}" ] \
      && echo "restarted $(date +%s) ${opid} ${newest} ${commit}" > "${marks}/${label}@${new}"
  fi
  if [ -e "${marks}/${label}@${new}" ]; then
    echo "${label}: left: restarted for this commit already"
  elif ! : > "${marks}/${label}@${new}" 2>/dev/null; then
    echo "${label}: failed: cannot write its marker in ${marks}, so it is not signalled"
    return 1
  elif [ -z "${pid}" ]; then
    echo "restarted $(date +%s) " > "${marks}/${label}@${new}"
    err="$(launchctl kickstart "gui/${uid}/${label}" 2>&1)" \
      || { rm -f "${marks}/${label}@${new}"; echo "${label}: failed: launchctl kickstart: ${err//$'\n'/ }"; return 1; }
    echo "${label}: drain: started, it was not running"
  else
    err="$(launchctl kill "${signal}" "gui/${uid}/${label}" 2>&1)" \
      || { rm -f "${marks}/${label}@${new}"; echo "${label}: failed: launchctl kill ${signal}: ${err//$'\n'/ }"; return 1; }
    printf '%s %s %s %s\n' "${new}" "$(date +%s)" "${pid}" "${new}" > "${record}"
    echo "${label}: drain: signalled (${signal})"
  fi
}

# cmd_apply REPO OLD NEW MARKS — restarts each due job once for NEW.
# A job is due when a changed file is under its paths, or its own
# <label>.plist under PIERLESS_SERVICES_DIR changed (the deploy's reload
# already restarted it, so it is not restarted again). Before a restart the
# marker MARKS/<label>@<NEW> is written, so a deploy that runs again for NEW
# (a retry, a resumed deploy) leaves the job alone; a failed restart removes
# its marker, so the next run tries again. A job that is not loaded or is
# disabled is left alone: apply never loads or enables a job. A job in drain
# mode goes to drain_job, and so does one that is not due but has an open
# drain, to close it. The marker of a kickstart holds "restarted <epoch>
# <pid before it>", which prove reads. With no job
# file at OLD (the first deploy after the file appears) there is no earlier
# commit: nothing is restarted and every marker for NEW is written.
cmd_apply() {
  [ $# -eq 4 ] || { usage >&2; exit 64; }
  local repo="$1" old="$2" new="$3" marks="$4" changed due reason uid disabled="" err info failed=0
  local label mode signal drain kind value proof off paths definition services="${PIERLESS_SERVICES_DIR:-}"
  check_commit "${repo}" "${old}"
  read_jobs "${repo}" "${new}"
  [ -n "${JOBS}" ] || return 0
  mkdir -p "${marks}" 2>/dev/null
  prune_markers "${marks}"
  if ! git -C "${repo}" cat-file -e "${old}:${JOBS_FILE}" 2>/dev/null; then
    echo "first deploy with ${JOBS_FILE}: no earlier commit, so no job is restarted; markers are written for ${new}"
    while IFS="${US}" read -r label mode signal drain kind value proof off paths; do
      : > "${marks}/${label}@${new}" 2>/dev/null
      echo "${label}: left: first deploy with the job file"
    done <<< "${JOBS}"; :
    return 0
  fi
  changed="$(git -C "${repo}" diff --name-only --no-renames "${old}" "${new}")"
  uid="$(id -u)"
  while IFS="${US}" read -r label mode signal drain kind value proof off paths; do
    due="" definition=""
    if [ -n "${services}" ]; then
      case $'\n'"${changed}"$'\n' in *$'\n'"${services%/}/${label}.plist"$'\n'*) definition=changed ;; esac
    fi
    { [ -n "${definition}" ] || job_changed "${paths}" "${changed}"; } && due=due
    reason="$(leave_reason "${off}" "${label}" "${due}")"
    # A drain job that is not due still has its open drain checked.
    [ "${mode}" = "drain" ] && [ "${reason}" = "no change under its paths" ] \
      && [ -f "$(drain_record "${marks}" "${label}")" ] && reason=""
    if [ -n "${reason}" ]; then
      echo "${label}: left: ${reason}"
    elif [ "${mode}" != "drain" ] && [ -e "${marks}/${label}@${new}" ]; then
      echo "${label}: left: restarted for this commit already"
    elif [ -n "${definition}" ]; then
      : > "${marks}/${label}@${new}" 2>/dev/null
      echo "${label}: left: its definition file changed, and the reload restarted it"
    else
      [ -n "${disabled}" ] || disabled="$(launchctl print-disabled "gui/${uid}" 2>/dev/null)."
      case "${disabled}" in
        *"\"${label}\" => disabled"*|*"\"${label}\" => true"*)
          echo "${label}: left: switched off (disabled)"; continue ;;
      esac
      if ! info="$(launchctl print "gui/${uid}/${label}" 2>/dev/null)"; then
        echo "${label}: left: switched off (not loaded)"
        continue
      fi
      if [ "${mode}" = "drain" ]; then
        drain_job "${label}" "${signal}" "${drain}" "${kind}" "${value}" "${repo}" "${new}" "${marks}" "${info}" "${due}" || failed=1
        continue
      fi
      if ! echo "restarted $(date +%s) $(pid_of "${info}")" > "${marks}/${label}@${new}" 2>/dev/null; then
        echo "${label}: failed: cannot write its marker in ${marks}, so it is not restarted"
        failed=1
      elif err="$(launchctl kickstart -k "gui/${uid}/${label}" 2>&1)"; then
        echo "${label}: restarted"
      else
        rm -f "${marks}/${label}@${new}"
        echo "${label}: failed: launchctl kickstart -k: ${err//$'\n'/ }"
        failed=1
      fi
    fi
  done <<< "${JOBS}"; :
  return "${failed}"
}

# field NAME PRINT — the value of the first "NAME = value" line of
# `launchctl print` output, or nothing.
field() {
  local line
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "${line}" in "$1 = "*) echo "${line#"$1 = "}"; return ;; esac
  done <<< "$2"; :
}

# pid_of PRINT — the pid launchd reports for a job, or nothing.
pid_of() {
  local pid
  pid="$(field pid "$1")"
  case "${pid}" in ""|*[!0-9]*) ;; *) echo "${pid}" ;; esac
}

# read_proof KIND VALUE REPO — sets READ to what the proof check gives: the
# first line of the file (relative to REPO, or absolute, or under ~/), or
# the first line the command prints when run in REPO. Spaces are removed.
read_proof() {
  local path
  READ=""
  if [ "$1" = "file" ]; then
    case "$2" in
      \~/*) path="${HOME}/${2:2}" ;;
      /*) path="$2" ;;
      *) path="$3/$2" ;;
    esac
    if [ -f "${path}" ] && [ -r "${path}" ]; then IFS= read -r READ < "${path}" || :; fi
  else
    READ="$(cd "$3" && bash -c "$2" 2>/dev/null < /dev/null)"
    READ="${READ%%$'\n'*}"
  fi
  READ="${READ//[[:space:]]/}"
  READ="${READ:0:80}"
}

# json_text TEXT — TEXT as the inside of a JSON string.
json_text() {
  local s="${1//\\/\\\\}"
  printf '%s' "${s//\"/\\\"}" | tr -d '\000-\037'
}

RESULTS=""
# add_result LABEL RESULT PROOF READ LINE — keeps one job's result.
add_result() {
  RESULTS="${RESULTS}$1${US}$2${US}$3${US}$4${US}$5"$'\n'
}

# cmd_prove REPO NEW MARKS RESULT — the proof step. A job apply restarted
# for NEW (its marker MARKS/<label>@NEW holds "restarted <epoch> <pid>") is
# read until it shows NEW: its proof file or command gives the full NEW or
# a prefix of at least 7 characters. A job with no proof check must be
# running under a pid other than the one before the restart, and keep that
# pid for PIERLESS_PROOF_SETTLE seconds. Each job waits up to its own
# proof.seconds (PIERLESS_PROOF_WAIT with no proof check) from its restart;
# all jobs share one wait, and it ends as soon as the last is read. A
# drain-mode job with an open drain (its drain_record, and a marker for NEW)
# is reported draining and not read; apply hands its proof to a later run
# once the drain ends, with the newest commit it drained for as a fourth
# word of the marker (a proof that shows that commit proves the job too) and
# the commit the drain opened for as a fifth: a line for such a job other
# than NEW ends "; drained for <commit>", so the deploy blames that commit
# for a failure. A proven job's marker becomes "proven", so a later
# run for NEW does not read it again; a job not proven is read again on a
# later run. Prints one line per job and a summary, writes them as JSON to
# RESULT, and exits 1 when a job is not proven. Nothing to prove: no output.
cmd_prove() {
  [ $# -eq 4 ] || { usage >&2; exit 64; }
  local repo="$1" new="$2" marks="$3" result="$4" uid now pending="" rest word epoch oldpid expect drained deadline seen info pid
  local label mode signal drain kind value proof off paths result_word read line
  local wait="${PIERLESS_PROOF_WAIT:-30}" settle="${PIERLESS_PROOF_SETTLE:-5}" poll="${PIERLESS_PROOF_POLL:-1}"
  local n=0 proven=0 running=0 draining=0 failed=0 json="" sep="" ok
  check_commit "${repo}" "${new}"
  read_jobs "${repo}" "${new}"
  [ -n "${JOBS}" ] || return 0
  uid="$(id -u)"
  while IFS="${US}" read -r label mode signal drain kind value proof off paths; do
    if [ "${mode}" = "drain" ] && [ -f "$(drain_record "${marks}" "${label}")" ] && [ -f "${marks}/${label}@${new}" ]; then
      add_result "${label}" draining "${kind:-none}" "" "draining"
      continue
    fi
    [ -f "${marks}/${label}@${new}" ] || continue
    expect="" drained=""
    read -r word epoch oldpid expect drained < "${marks}/${label}@${new}" || :
    [ "${drained}" = "${new}" ] && drained=""
    [ "${word}" = "restarted" ] || continue
    case "${epoch}" in *[!0-9]*|"") epoch="$(date +%s)" ;; esac
    deadline=$((epoch + ${proof:-${wait}}))
    pending="${pending}${label}${US}${kind}${US}${value}${US}${deadline}${US}${oldpid}${US}${expect:-${new}}${US}${drained:+; drained for ${drained}}${US}"$'\n'
  done <<< "${JOBS}"; :
  while [ -n "${pending}" ]; do
    rest="" now="$(date +%s)"
    while IFS="${US}" read -r label kind value deadline oldpid expect drained seen; do
      [ -n "${label}" ] || continue
      if [ -n "${kind}" ]; then
        read_proof "${kind}" "${value}" "${repo}"
        [ "${new#"${READ}"}" != "${new}" ] && expect="${new}"
        if [ "${#READ}" -ge 7 ] && [ "${expect#"${READ}"}" != "${expect}" ]; then
          add_result "${label}" proven "${kind}" "${READ}" "proven ${expect}${drained}"
          echo "proven" > "${marks}/${label}@${new}" 2>/dev/null
          continue
        elif [ "${now}" -ge "${deadline}" ]; then
          add_result "${label}" "not proven" "${kind}" "${READ}" "not proven: ${READ:-nothing}, expected ${new}${drained}"
          continue
        fi
      else
        info="$(launchctl print "gui/${uid}/${label}" 2>/dev/null)"
        pid="$(pid_of "${info}")"
        if [ "$(field state "${info}")" = "running" ] && [ -n "${pid}" ] && [ "${pid}" != "${oldpid}" ]; then
          if [ "${seen%%:*}" != "${pid}" ]; then
            seen="${pid}:${now}"
          elif [ $((now - ${seen#*:})) -ge "${settle}" ]; then
            add_result "${label}" running none "pid ${pid}" "running (no commit proof)${drained}"
            echo "proven" > "${marks}/${label}@${new}" 2>/dev/null
            continue
          fi
        else
          seen=""
          if [ "${now}" -ge "${deadline}" ]; then
            if [ -n "${pid}" ] && [ "${pid}" = "${oldpid}" ]; then
              read="pid ${pid}, the same as before the restart"
            elif [ -n "${pid}" ]; then
              read="pid ${pid}, not running"
            else
              read="not running"
            fi
            add_result "${label}" "not proven" none "${read}" "not proven: ${read}, expected a new process${drained}"
            continue
          fi
        fi
      fi
      rest="${rest}${label}${US}${kind}${US}${value}${US}${deadline}${US}${oldpid}${US}${expect}${US}${drained}${US}${seen}"$'\n'
    done <<< "${pending}"; :
    pending="${rest}"
    [ -z "${pending}" ] || sleep "${poll}"
  done
  [ -n "${RESULTS}" ] || return 0
  # One line per job, in the order of the job file.
  while IFS="${US}" read -r label mode signal drain kind value proof off paths; do
    while IFS="${US}" read -r line result_word kind read value; do
      [ "${line}" = "${label}" ] || continue
      echo "${label}: ${value}"
      n=$((n + 1))
      case "${result_word}" in
        proven) proven=$((proven + 1)) ;;
        running) running=$((running + 1)); result_word="running (no commit proof)" ;;
        draining) draining=$((draining + 1)) ;;
        *) failed=$((failed + 1)) ;;
      esac
      json="${json}${sep}"$'\n'"    {\"label\": \"${label}\", \"result\": \"${result_word}\", \"proof\": \"${kind}\", \"read\": \"$(json_text "${read}")\"}"
      sep=","
    done <<< "${RESULTS}"; :
  done <<< "${JOBS}"; :
  echo "${n} job(s): ${proven} proven, ${running} running (no commit proof), ${draining} draining, ${failed} not proven"
  ok=true
  [ "${failed}" -eq 0 ] || ok=false
  json="$(printf '{\n  "commit": "%s",\n  "time": "%s",\n  "ok": %s,\n  "jobs": [%s\n  ]\n}' "${new}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${ok}" "${json}")"
  { mkdir -p "$(dirname "${result}")" && echo "${json}" > "${result}.tmp" && mv -f "${result}.tmp" "${result}"; } 2>/dev/null \
    || echo "cannot write the result file ${result}"
  [ "${failed}" -eq 0 ]
}

# cmd_undo REPO COMMIT — exits 0 when the job file at COMMIT turns the
# undo on (bin/deploy.sh puts a checkout whose jobs are not proven back on
# its last good commit), 1 when it is off or there is no job file.
cmd_undo() {
  [ $# -eq 2 ] || { usage >&2; exit 64; }
  read_jobs "$1" "$2"
  [ "${UNDO}" = true ]
}

[ $# -ge 1 ] || { usage >&2; exit 64; }
VERB="$1"
shift
case "${VERB}" in
  check) cmd_check "$@" ;;
  plan) cmd_plan "$@" ;;
  apply) cmd_apply "$@" ;;
  prove) cmd_prove "$@" ;;
  undo) cmd_undo "$@" ;;
  --help|-h|help) usage ;;
  *) usage >&2; exit 64 ;;
esac
