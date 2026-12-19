#!/usr/bin/env bash
# tests/deploy-fixture.sh — shared by the tests/deploy*.test.sh files:
# git fixtures and the run_deploy harness for bin/deploy.sh. Sourced after
# tests/lib.sh; not a test file itself. No associative arrays, no `set -u`
# (see tests/lib.sh — bash 3.2 on macOS).

REPO_ROOT="$(cd "$HERE/.." && pwd)"
DEPLOY_SCRIPT="$REPO_ROOT/bin/deploy.sh"
require_script "$DEPLOY_SCRIPT"

DEPLOY_STDOUT=""
DEPLOY_STDERR=""
DEPLOY_EXIT=""
DEPLOY_GH_OUTPUT=""

git_quiet() {
  git "$@" >/dev/null 2>&1
}

# dead_pid — prints the pid of a process that has already exited.
dead_pid() {
  /bin/sleep 0 &
  local pid=$!
  wait "$pid"
  printf '%s\n' "$pid"
}

# new_fixture — sets ORIGIN, HOST, DEV globals to fresh repo paths with one
# commit on main already present in origin and pulled into host. The repos
# are built once and copied for each test (a copy costs a fraction of an
# init, clone, commit and push); each copy's clones point at its own
# origin. Under tests/run.sh, PIERLESS_TEST_SHARED_DIR holds one build for
# the whole run: the first deploy test file to claim it builds it, and the
# files running beside it wait for its link. Run alone, a file
# builds its own.
DEPLOY_FIXTURE_TEMPLATE=""
new_fixture() {
  local base
  [ -n "$DEPLOY_FIXTURE_TEMPLATE" ] || DEPLOY_FIXTURE_TEMPLATE="$(fixture_template)" || {
    echo "Bail out! the git fixture could not be built" >&2
    exit 1
  }
  base="$(new_tmpdir)"
  cp -R "$DEPLOY_FIXTURE_TEMPLATE/." "$base/"
  ORIGIN="$base/origin.git"
  HOST="$base/host"
  DEV="$base/dev"
  git -C "$DEV" remote set-url origin "$ORIGIN"
  git -C "$HOST" remote set-url origin "$ORIGIN"
}

# fixture_template — prints the folder of the built repos new_fixture
# copies, building it when no one has.
fixture_template() {
  local dir own tries=0
  if [ -z "${PIERLESS_TEST_SHARED_DIR:-}" ]; then
    dir="$(new_tmpdir)"
    build_fixture "$dir/repos" >&2 && printf '%s\n' "$dir/repos"
    return
  fi
  dir="$PIERLESS_TEST_SHARED_DIR/deploy-fixture"
  # The claim builds in a folder of its own and publishes it with one
  # symlink, which is atomic and never replaces another: should two files
  # ever both build, neither writes into the other's repos, and the first
  # link wins. Build output goes to stderr, never into the printed path.
  if mkdir "$dir" 2>/dev/null; then
    own="$(mktemp -d "$PIERLESS_TEST_SHARED_DIR/deploy-fixture-build.XXXXXX")" || return 1
    build_fixture "$own" >&2 || return 1
    ln -sn "$own" "$dir/repos" 2>/dev/null || true
  fi
  # /bin/sleep: a test's sleep stub must never shorten this wait.
  until [ -L "$dir/repos" ]; do
    tries=$((tries + 1))
    [ "$tries" -gt 600 ] && { echo "fixture build never finished: $dir" >&2; return 1; }
    /bin/sleep 0.1
  done
  printf '%s\n' "$dir/repos"
}

# build_fixture BASE — the repos new_fixture copies, built under BASE.
build_fixture() {
  local base="$1"
  ORIGIN="$base/origin.git"
  HOST="$base/host"
  DEV="$base/dev"

  git init --bare -q "$ORIGIN"
  git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main

  git clone -q "$ORIGIN" "$DEV"
  (
    cd "$DEV" || exit 1
    git checkout -q -b main 2>/dev/null || git checkout -q main
    git config user.email "dev@example.com"
    git config user.name "dev"
    echo '{"name":"fixture"}' > package.json
    echo "hello" > README.md
    git add package.json README.md
    git commit -q -m "initial commit"
    git push -q origin main
  )

  git clone -q "$ORIGIN" "$HOST"
  (
    cd "$HOST" || exit 1
    git config user.email "host@example.com"
    git config user.name "host"
  )
}

push_commit_from_dev() {
  local msg="$1"
  (
    cd "$DEV" || exit 1
    git pull -q origin main
    echo "$msg" >> README.md
    git add README.md
    git commit -q -m "$msg"
    git push -q origin main
  )
}

run_deploy() {
  # args after HOST override: any PIERLESS_* env assignments as KEY=VALUE
  local out err ec
  local log lockdir ghoutput statedir
  log="$(mktemp)"
  lockdir="$(new_tmpdir)"
  statedir="$(new_tmpdir)/state"
  ghoutput="$(mktemp)"
  out="$(mktemp)"; err="$(mktemp)"

  ( cd "$HOST" && \
    PIERLESS_REPO="$HOST" \
    PIERLESS_LOG="$log" \
    PIERLESS_LOCK_DIR="$lockdir/lock" \
    PIERLESS_STATE_DIR="$statedir" \
    PIERLESS_UNLOAD_WAIT=0 \
    GITHUB_OUTPUT="$ghoutput" \
    "$@" \
    bash "$DEPLOY_SCRIPT" ${DEPLOY_ARGS:-} ) >"$out" 2>"$err"
  ec=$?
  DEPLOY_STATE_DIR="$statedir"
  DEPLOY_LOCK_DIR="$lockdir/lock"

  DEPLOY_STDOUT="$(cat "$out")"
  DEPLOY_STDERR="$(cat "$err")"
  DEPLOY_EXIT="$ec"
  DEPLOY_LOG="$(cat "$log" 2>/dev/null || true)"
  DEPLOY_GH_OUTPUT="$(cat "$ghoutput" 2>/dev/null || true)"
  rm -f "$out" "$err"
}

gh_output_value() {
  # gh_output_value KEY — reads KEY=value from DEPLOY_GH_OUTPUT.
  printf '%s\n' "$DEPLOY_GH_OUTPUT" | sed -n "s/^$1=//p" | tail -n1
}

# bindir_without NAME... — builds a PATH dir containing symlinks for the
# common external commands bin/deploy.sh or this harness shells out to,
# excluding the given NAME(s). Same rationale as the "no gh" case above:
# a hardcoded low-level PATH (e.g. /usr/bin:/bin) isn't reliable across
# hosts — plutil lives at /usr/bin on a Mac and doesn't exist at all on
# ubuntu-latest, so build the allowlist from whatever's actually on PATH
# right now and just leave the excluded name(s) out of it.
bindir_without() {
  local exclude=" $* "
  local dir tool tool_path
  dir="$(new_tmpdir)/bin-without"
  mkdir -p "$dir"
  for tool in bash git date mkdir rm cat grep sed sort tr basename dirname \
              id sleep kill printf cp mv cut head stat gh env true false; do
    case "$exclude" in
      *" $tool "*) continue ;;
    esac
    tool_path="$(command -v "$tool" 2>/dev/null || true)"
    [ -n "$tool_path" ] && ln -s "$tool_path" "$dir/$tool"
  done
  printf '%s\n' "$dir"
}

# fake_git_failing PATTERN — writes a `git` wrapper into a fresh temp dir
# that exits 1 when its full argument list (as "$*") matches the given
# case-glob PATTERN (e.g. 'stash push*', or 'merge --ff-only*|stash pop'
# to fail on either), and otherwise execs the real git untouched. Only
# ever put on PATH for the one run_deploy call that needs it — everything
# else in a test (fixture setup, assertions afterward) keeps using the
# real git directly.
fake_git_failing() {
  local pattern="$1" dir real_git esc_pattern
  # Case patterns are single words — an unescaped space would split
  # "checkout main" into two tokens and break the parse, so literal
  # spaces are escaped here while "*" and the "|" alternation stay bare.
  esc_pattern="$(printf '%s' "$pattern" | sed 's/ /\\ /g')"
  dir="$(new_tmpdir)/fake-git-bin"
  mkdir -p "$dir"
  real_git="$(command -v git)"
  cat > "$dir/git" <<EOF
#!/usr/bin/env bash
case "\$*" in
  $esc_pattern) exit 1 ;;
esac
exec "$real_git" "\$@"
EOF
  chmod +x "$dir/git"
  printf '%s\n' "$dir"
}
