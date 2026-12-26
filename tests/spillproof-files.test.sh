#!/usr/bin/env bash
# tests/spillproof-files.test.sh — the files Spillproof's tree scan reads:
# every dotfile or unknown file type is named, with a reason, in
# .github/spillproof.json; no tool-state folder is committed; no workflow
# holds a bare email address.

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
cd "$REPO_ROOT" || exit 1

settings=".github/spillproof.json"
for f in .editorconfig .pre-commit-config.yaml .github/.markdownlint.jsonc templates/launchd.plist.tmpl; do
  if grep -q "\"glob\": \"$f\"" "$settings" 2>/dev/null; then
    pass "spillproof settings name $f"
  else
    fail "spillproof settings do not name $f"
  fi
done

if grep -q '"reason": "[^"]\{9,\}' "$settings" 2>/dev/null; then
  pass "spillproof settings give a reason"
else
  fail "spillproof settings give no reason"
fi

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
