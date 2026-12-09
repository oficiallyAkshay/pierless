#!/usr/bin/env bash
# scripts/release/next-tag.sh — prints the v1.Y.Z tag release.yml publishes
# for HEAD, or nothing when no release is due.
#
# A HEAD that already holds a v1.Y.Z tag gets that tag back, so a re-run, or
# the run a pushed tag starts, finds the release it made and changes
# nothing. Otherwise HEAD is compared with the newest v1.Y.Z tag, not with
# the pushed commits, so a fix never waits on a later merge: a change to
# what a consumer's `uses:` runs (action.yml, bin/, templates/) or copies
# (examples/) is due the next patch number; docs, tests, CI and the
# changelog alone are not. A line that only moves this action's own pin
# (`oficiallyAkshay/pierless@<commit>`) is no release either: the pin is
# bumped after each release, and a bump that released again would leave
# the pin one release behind for ever.
set -euo pipefail

newest_v1() { grep -E -m 1 '^v1\.[0-9]+\.[0-9]+$' || true; }

at_head="$(git tag --points-at HEAD --sort=-version:refname | newest_v1)"
if [ -n "$at_head" ]; then
  printf '%s\n' "$at_head"
  exit 0
fi

newest="$(git tag --list --sort=-version:refname | newest_v1)"
if [ -z "$newest" ]; then
  echo v1.0.0
  exit 0
fi

if [ -n "$(git diff --name-only -I 'oficiallyAkshay/pierless@[0-9a-f]{40}' "$newest" HEAD -- action.yml bin templates examples)" ]; then
  patch="${newest##*.}"
  printf '%s.%s\n' "${newest%.*}" "$((patch + 1))"
fi
