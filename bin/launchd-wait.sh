#!/usr/bin/env bash
# bin/launchd-wait.sh — sourced by bin/deploy.sh and bin/install-runner.sh;
# not run on its own.
#
# wait_until_unloaded TARGET LIMIT — after a bootout, waits up to LIMIT
# seconds for launchd to stop listing TARGET (gui/<uid>/<label>). A running
# KeepAlive job is still unloading when bootout returns, and a bootstrap in
# that window fails with "Bootstrap failed: 5". A label that was never
# loaded is gone already, so this returns at once. Returns 0 once TARGET is
# gone, 1 when it is still listed after LIMIT seconds. UNLOAD_WAITED holds
# the seconds waited, for the caller's log line.
wait_until_unloaded() {
  local target="$1" limit="$2"
  UNLOAD_WAITED=0
  while launchctl print "${target}" >/dev/null 2>&1; do
    if [ "${UNLOAD_WAITED}" -ge "${limit}" ]; then
      return 1
    fi
    sleep 1
    UNLOAD_WAITED=$((UNLOAD_WAITED + 1))
  done
  return 0
}
