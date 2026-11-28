#!/usr/bin/env bash
# bin/status.sh — one-shot health read of the runner and the last deploy.
#
# Prints: launchd state and pid, GitHub-side runner status (when --repo is
# given or the runner dir's own registration is readable), the tail of the
# deploy log (default $HOME/.pierless/deploy.log, as deploy.sh), the
# last-failed marker, and whether hooks finished for HEAD. It shows no gate
# refusals: the runner writes the gate's output only to the job's log on
# GitHub (the "Set up runner" step), never to a _diag log on this Mac. The
# same at actions/runner v2.337.0 and v2.338.2:
#   https://github.com/actions/runner/blob/v2.337.0/src/Runner.Worker/Handlers/OutputManager.cs
#   https://github.com/actions/runner/blob/v2.338.2/src/Runner.Worker/Handlers/OutputManager.cs
#     every hook stdout and stderr line: "_executionContext.Output(line);"
#   src/Runner.Worker/ExecutionContext.cs Write(): "_logger.Write(msg);" and
#     "_jobServerQueue.QueueWebConsoleLine(_record.Id, msg, totalLines);",
#     with no Trace call, so not even Worker_*.log gets the line
#   src/Runner.Listener/JobDispatcher.cs: worker output reaches Runner_*.log
#     only "if (!TaskResultUtil.IsValidReturnCode(returnCode))", a crash.
#
# Usage: status.sh [--repo <owner/name>] [--runner-dir <path>]

set -euo pipefail

LABEL="pierless.runner"
REPO_SLUG=""
RUNNER_DIR="${HOME:-$PWD}/.pierless/runner"

usage() {
  cat <<'USAGE'
usage: status.sh [--repo <owner/name>] [--runner-dir <path>]
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO_SLUG="$2"; shift 2 ;;
    --runner-dir) RUNNER_DIR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "status.sh: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

echo "== launchd =="
if PRINT_OUT="$(launchctl print "gui/$(id -u)/${LABEL}" 2>/dev/null)"; then
  echo "${PRINT_OUT}" | grep -E 'state|pid' || echo "loaded, but no state/pid line found"
else
  echo "${LABEL} is not loaded"
fi

echo "== GitHub =="
if [ -z "${REPO_SLUG}" ] && [ -f "${RUNNER_DIR}/.runner" ]; then
  REPO_SLUG="$(sed -n 's#.*"gitHubUrl": *"https://github.com/\([^"]*\)".*#\1#p' "${RUNNER_DIR}/.runner" 2>/dev/null || true)"
fi
if [ -n "${REPO_SLUG}" ]; then
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    gh api "repos/${REPO_SLUG}/actions/runners" --jq '.runners[] | "\(.name): \(.status) (busy=\(.busy))"' 2>/dev/null || echo "could not read runner status from GitHub for ${REPO_SLUG}"
  else
    echo "gh not authenticated — skipping GitHub-side status"
  fi
else
  echo "no --repo given and no readable ${RUNNER_DIR}/.runner — skipping GitHub-side status"
fi

echo "== deploy log =="
LOG_PATH="${PIERLESS_LOG:-${HOME:-$PWD}/.pierless/deploy.log}"
if [ -f "${LOG_PATH}" ]; then
  tail -n 3 "${LOG_PATH}"
else
  echo "no log at ${LOG_PATH}"
fi

# Same state folder and marker names as bin/deploy.sh and action.yml.
STATE_DIR="${PIERLESS_STATE_DIR:-${HOME:-$PWD}/.pierless}"

echo "== last failed =="
if [ -s "${STATE_DIR}/last-failed" ]; then
  cat "${STATE_DIR}/last-failed"
else
  echo "none"
fi

echo "== hooks =="
HOOKED_SHA=""
if [ -f "${STATE_DIR}/last-hooked-sha" ]; then
  HOOKED_SHA="$(tr -d '[:space:]' < "${STATE_DIR}/last-hooked-sha" 2>/dev/null || true)"
fi
HEAD_SHA=""
if [ -n "${PIERLESS_REPO:-}" ]; then
  HEAD_SHA="$(git -C "${PIERLESS_REPO}" rev-parse HEAD 2>/dev/null || true)"
fi
if [ -z "${HOOKED_SHA}" ]; then
  echo "hooks: no last-hooked-sha marker at ${STATE_DIR}/last-hooked-sha"
elif [ -z "${HEAD_SHA}" ]; then
  echo "hooks: last hooked ${HOOKED_SHA}, HEAD unknown (set PIERLESS_REPO)"
elif [ "${HOOKED_SHA}" = "${HEAD_SHA}" ]; then
  echo "hooks: match, finished for HEAD ${HEAD_SHA}"
else
  echo "hooks: differ, last hooked ${HOOKED_SHA} but HEAD is ${HEAD_SHA}"
fi
