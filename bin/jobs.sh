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
#
# A missing file means "no apply step": check prints nothing and exits 0. A
# file that is not valid JSON, names an unknown field, repeats a label, has
# a path that leaves the repository, or is otherwise wrong is refused: the
# reason, with the job it is about, goes to stderr and the exit code is 64.
#
# PIERLESS_JOBS_OFF  space-separated labels this Mac never restarts, or
#                    "all". plan prints "leave: switched off" for them.
#
# The file is parsed by the awk program below (awk ships with macOS), so
# reading it needs no new tool. Strings may not hold \n, \t or \u escapes:
# no label or path needs one.

set -uo pipefail

JOBS_FILE=".pierless/jobs.json"
US=$'\037'   # field separator of a job record
RS_PATHS=$'\036'   # separator of the paths inside a record

usage() {
  cat <<'USAGE'
usage: jobs.sh check REPO [COMMIT]
       jobs.sh plan REPO OLD NEW
USAGE
}

refuse() {
  echo "pierless: ${JOBS_FILE} refused — $*" >&2
  exit 64
}

# parse_jobs — reads the job file on stdin. Prints one record per job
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
  if (T[p "/proof"] != "object") fail(w "proof is missing: give proof.file or proof.command, and proof.seconds")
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
  if (T[p "/off"] != "" && T[p "/off"] != "boolean") fail(w "off must be true or false")
  OFF[i] = (V[p "/off"] == "true") ? "true" : "false"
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
  u = unknown("", "\034$schema\034jobs\034")
  if (u != "") fail("unknown field \"" u "\" at the top level")
  if (T["/jobs"] != "array") fail("jobs must be a list")
  for (i = 0; i < N["/jobs"]; i++) check_job(i)
  for (i = 0; i < N["/jobs"]; i++)
    print V["/jobs/" i "/label"] "\037" MODE[i] "\037" SIG[i] "\037" DRAIN[i] "\037" KIND[i] "\037" PVAL[i] "\037" PSEC[i] "\037" OFF[i] "\037" PATHS[i]
}
AWK
}

# read_jobs REPO [COMMIT] — sets JOBS to the records of the job file, or to
# "" when there is none; refuses (exit 64) a file that is wrong.
read_jobs() {
  local repo="$1" commit="${2:-}" out
  JOBS=""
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
  JOBS="${out}"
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
    printf '%s\tmode=%s\tsignal=%s\tdrain_seconds=%s\tproof_%s=%s\tproof_seconds=%s\toff=%s\tpaths=%s\n' "${label}" "${mode}" "${signal}" "${drain}" "${kind}" "${value}" "${proof}" "${off}" "${paths//${RS_PATHS}/,}"
  done <<< "${JOBS}"; :
}

cmd_plan() {
  [ $# -eq 3 ] || { usage >&2; exit 64; }
  local repo="$1" old="$2" new="$3" changed off_list label mode signal drain kind value proof off paths
  git -C "${repo}" rev-parse --verify --quiet "${old}^{commit}" >/dev/null \
    || { echo "pierless: ${old} is not a commit in ${repo}" >&2; exit 64; }
  read_jobs "${repo}" "${new}"
  if [ -z "${JOBS}" ]; then
    echo "no ${JOBS_FILE} at ${new}: no apply step"
    return 0
  fi
  changed="$(git -C "${repo}" diff --name-only --no-renames "${old}" "${new}")"
  off_list=" ${PIERLESS_JOBS_OFF:-} "
  while IFS="${US}" read -r label mode signal drain kind value proof off paths; do
    if [ "${off}" = "true" ]; then
      echo "${label}: leave: off in the file"
    elif [ "${off_list}" != "${off_list/ all /}" ] || [ "${off_list}" != "${off_list/ ${label} /}" ]; then
      echo "${label}: leave: switched off"
    elif ! job_changed "${paths}" "${changed}"; then
      echo "${label}: leave: no change under its paths"
    elif [ "${mode}" = "drain" ]; then
      echo "${label}: drain (${signal}, up to ${drain}s)"
    else
      echo "${label}: restart"
    fi
  done <<< "${JOBS}"; :
}

[ $# -ge 1 ] || { usage >&2; exit 64; }
VERB="$1"
shift
case "${VERB}" in
  check) cmd_check "$@" ;;
  plan) cmd_plan "$@" ;;
  --help|-h|help) usage ;;
  *) usage >&2; exit 64 ;;
esac
