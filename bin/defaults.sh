# shellcheck shell=bash
# bin/defaults.sh — the defaults every pierless script and action.yml share.
# Sourced, never run. A value typed here is typed nowhere else.

# The folder that holds the deploy log, the lock, the markers and the runner.
export PIERLESS_DEFAULT_DIR="${HOME:-$PWD}/.pierless"
# The runner's launchd label.
export PIERLESS_RUNNER_LABEL="pierless.runner"
# A log past this many bytes keeps one old copy and starts a new file.
export PIERLESS_LOG_MAX_BYTES=5242880
