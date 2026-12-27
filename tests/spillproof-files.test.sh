#!/usr/bin/env bash
# tests/spillproof-files.test.sh — the tree holds no file Spillproof refuses
# (no dotfile or unknown file type), no per-repo Spillproof settings file,
# no tool-state folder, and no workflow holds a bare email address.

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
cd "$REPO_ROOT" || exit 1

# No per-repo exception: Spillproof's tree scan finds nothing, because no
# dotfile, unknown file type or settings file is committed.
if [ -e .github/spillproof.json ]; then
  fail "a per-repo Spillproof settings file is committed"
else
  pass "no per-repo Spillproof settings file"
fi
for f in .editorconfig .github/.markdownlint.jsonc templates/launchd.plist.tmpl; do
  if [ -e "$f" ]; then fail "$f is a file Spillproof's tree scan refuses"; else pass "no $f"; fi
done

if [ -e .ossemble ]; then
  fail "a .ossemble tool-state folder is committed"
else
  pass "no .ossemble tool-state folder"
fi

if grep -nE '[A-Za-z0-9._+-]+@[A-Za-z0-9-]+\.(com|org|net)\b' .github/workflows/*.yml | grep -v 'users.noreply.github.com' >/dev/null; then
  fail "a workflow holds a bare email address"
else
  pass "workflows hold only noreply addresses"
fi

test_summary_and_exit
