#!/usr/bin/env bash
# tests/release.test.sh — scripts/release/next-tag.sh: the version
# release.yml publishes for a commit, run against throwaway repos with
# real tags. An empty answer means no release is due.

set -o pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$HERE/lib.sh"

REPO_ROOT="$(cd "$HERE/.." && pwd)"
NEXT_TAG="$REPO_ROOT/scripts/release/next-tag.sh"
require_script "$NEXT_TAG"

# repo_at TAG — a new repo whose one commit carries TAG; prints its path.
repo_at() {
  local d
  d="$(new_tmpdir)"
  git -C "$d" init -q
  git -C "$d" config user.name t
  git -C "$d" config user.email t@example.test
  git -C "$d" config commit.gpgsign false
  git -C "$d" config tag.gpgsign false
  mkdir -p "$d/bin" "$d/docs" "$d/tests" "$d/.github/workflows"
  : > "$d/bin/deploy.sh"
  git -C "$d" add -A
  git -C "$d" commit -q -m first
  git -C "$d" tag "$1"
  printf '%s\n' "$d"
}

# change REPO PATH — commits one new line in PATH.
change() {
  mkdir -p "$(dirname "$1/$2")"
  echo "line $RANDOM" >> "$1/$2"
  git -C "$1" add -A
  git -C "$1" commit -q -m "change $2"
}

next_tag() { (cd "$1" && bash "$NEXT_TAG"); }

r="$(repo_at v1.0.1)"
change "$r" bin/deploy.sh
assert_eq "v1.0.2" "$(next_tag "$r")" "release: a bin/ change since v1.0.1 is v1.0.2"

r="$(repo_at v1.0.1)"
change "$r" action.yml
assert_eq "v1.0.2" "$(next_tag "$r")" "release: an action.yml change is a release"

r="$(repo_at v1.0.1)"
change "$r" docs/architecture.md
change "$r" tests/deploy.test.sh
change "$r" CHANGELOG.md
change "$r" README.md
assert_empty "$(next_tag "$r")" "release: a change only to docs, tests, README and CHANGELOG.md is no release"

r="$(repo_at v1.0.1)"
change "$r" .github/workflows/ci.yml
assert_empty "$(next_tag "$r")" "release: a .github/-only change (a Dependabot bump) is no release"

r="$(repo_at v1.0.1)"
change "$r" bin/deploy.sh
git -C "$r" tag v1.0.4
assert_eq "v1.0.4" "$(next_tag "$r")" "release: a HEAD that holds v1.0.4 gets v1.0.4 back"

r="$(repo_at v1.0.1)"
change "$r" bin/deploy.sh
git -C "$r" tag v1
assert_eq "v1.0.2" "$(next_tag "$r")" "release: the floating v1 tag on HEAD is never the answer"

r="$(repo_at v1.0.1)"
mkdir -p "$r/examples"
printf '      - uses: oficiallyAkshay/pierless@%s # v1.0.0\n' "$(printf 'a%.0s' {1..40})" > "$r/examples/deploy.yml"
git -C "$r" add -A
git -C "$r" commit -q -m "add example"
git -C "$r" tag v1.0.2
sed -e "s/@a*/@$(printf 'b%.0s' {1..40})/" -e 's/v1\.0\.0/v1.0.2/' "$r/examples/deploy.yml" > "$r/examples/deploy.yml.new"
mv "$r/examples/deploy.yml.new" "$r/examples/deploy.yml"
git -C "$r" commit -q -am "bump the pin"
assert_empty "$(next_tag "$r")" "release: a change that only moves the example's pin to the newest release is no release"
change "$r" examples/deploy.yml
assert_eq "v1.0.3" "$(next_tag "$r")" "release: any other examples/ change beside a pin bump is still a release"

r="$(repo_at v1.0.9)"
git -C "$r" tag v1.0.10 HEAD
change "$r" bin/deploy.sh
git -C "$r" tag v2.0.0
assert_eq "v1.0.11" "$(next_tag "$r")" "release: tags sort by version, v1.0.10 after v1.0.9, a v2 tag ignored"

test_summary_and_exit
