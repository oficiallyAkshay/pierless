#!/usr/bin/env bash
# tests/examples.test.sh — the Slack failure example must send valid JSON
# even when the reason holds a backslash, a quote, a newline or a tab, and
# the deploy example must name only absolute paths and no sample label.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
. "$HERE/lib.sh"

tmp="$(new_tmpdir)"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<STUB
#!/usr/bin/env bash
while [ "\$#" -gt 0 ]; do
  if [ "\$1" = "-d" ]; then printf '%s' "\$2" > "$tmp/body"; fi
  shift
done
STUB
chmod +x "$tmp/bin/curl"

send() {
  rm -f "$tmp/body"
  PATH="$tmp/bin:$PATH" SLACK_WEBHOOK_URL="https://hooks.invalid/x" \
    PIERLESS_EXIT_CODE=1 PIERLESS_REASON="$1" PIERLESS_RUN_URL="run" \
    bash "$HERE/../examples/on-failure-slack.sh"
}
valid_json() { python3 -c 'import json,sys; json.loads(sys.stdin.read())' < "$tmp/body"; }

send 'plain reason'
valid_json; assert_true "$?" "plain reason: body is valid JSON"
send 'path C:\temp\new "quoted"'
valid_json; assert_true "$?" "backslash and quote: body is valid JSON"
send $'two\nlines'
valid_json; assert_true "$?" "newline: body is valid JSON"
send $'tab\there'
valid_json; assert_true "$?" "tab: body is valid JSON"
send 'ends with backslash\'
valid_json; assert_true "$?" "trailing backslash: body is valid JSON"

# The deploy example must work once copied: nothing is checked out in the
# runner's work folder, so every path it names is absolute.
value() { sed -n "s/^ *$1: *\([^ ]*\).*/\1/p" "$HERE/../examples/deploy.yml" | tr -d "\"'"; }
for key in repo on_failure on_recovery; do
  case "$(value "$key")" in
    /*) pass "deploy example: $key is an absolute path" ;;
    *) fail "deploy example: $key is an absolute path (got [$(value "$key")])" ;;
  esac
done
assert_not_contains "$(value kick)" "com.example" "deploy example: kick names no sample label"
# A hung deploy must end, so the failure command can alert on it.
case "$(value timeout-minutes)" in
  [1-9]*) pass "deploy example: the deploy job sets timeout-minutes" ;;
  *) fail "deploy example: the deploy job sets timeout-minutes (got [$(value timeout-minutes)])" ;;
esac

# A moved tag must not change the code a copied example runs: the action is
# pinned to a full commit, with its release tag beside it for Dependabot.
grep -Eq '^ *- uses: oficiallyAkshay/pierless@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' "$HERE/../examples/deploy.yml"
assert_true "$?" "deploy example: action pinned to a full commit with its release tag"

# The README and the example pin the newest release, so a reader who copies
# either gets the latest fixes. After each release this fails until both
# pins move to it. The newest tag is the newest v1.Y.Z tag not on HEAD, so
# the release commit itself, which cannot name its own commit, still passes.
REPO="$HERE/.."
newest="$(git -C "$REPO" tag --list --sort=-version:refname 'v1.*' \
  | grep -E '^v1\.[0-9]+\.[0-9]+$' \
  | grep -vxF -f <(git -C "$REPO" tag --points-at HEAD; echo ' ') | head -n 1)"
if [ -z "$newest" ]; then
  fail "pins: the checkout has a v1.Y.Z release tag to compare with (none; fetch the tags)"
else
  newest_sha="$(git -C "$REPO" rev-parse "${newest}^{commit}")"
  for f in README.md examples/deploy.yml; do
    pin="$(grep -oE 'oficiallyAkshay/pierless@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+' "$REPO/$f" | head -n 1)"
    assert_eq "oficiallyAkshay/pierless@${newest_sha} # ${newest}" "$pin" "pins: $f pins the newest release, $newest, by its commit"
  done
fi

test_summary_and_exit
