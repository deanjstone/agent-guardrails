load test_helper.bash

# verify-claim.sh turns the Verify Before Trusting rule into a closed set of
# checks. gh and pnpm are stubs: each answers from a fixture
# file in $STUB, so no test reaches GitHub or installs a package.

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/verify-claim.sh"
  setup_fake_home
  STUB="$HOME/stub"
  mkdir -p "$STUB/bin"
  export PATH="$STUB/bin:$PATH"
  export VERIFY_CLAIM_WORKTREE_ROOT="$HOME/worktrees"
  # The owner waivers are off unless a test writes one: the default file is read from origin/main
  # of the checkout this script sits in, which a test must never depend on.
  export TRUNK_WAIVERS_FILE=""
  unset NODE_OPTIONS
  # The memory gate reads these fixtures, never the host's /proc, so a loaded
  # machine cannot fail the suite. Healthy by default; gate cases overwrite them.
  export VERIFY_CLAIM_MEMINFO="$STUB/meminfo"
  export VERIFY_CLAIM_PSI_FILE="$STUB/psi-memory"
  set_available_mb 4000
  set_psi_avg60 0.00

  cat >"$STUB/bin/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$STUB/gh-calls.txt"
answer() { [ -f "$STUB/\$1" ] && cat "$STUB/\$1"; [ -f "$STUB/\$1.err" ] && cat "$STUB/\$1.err" >&2; exit "\$(cat "$STUB/\$1.rc" 2>/dev/null || echo 0)"; }
case "\$1 \$2" in
  "pr view") answer pr-view ;;
  "pr checks") answer pr-checks ;;
  "pr list") answer pr-list ;;
  "issue view") answer issue-view ;;
  "api "*)
    case "\$2" in
      */actions/runs*) answer runs ;;
      */commits/*) answer commit ;;
      *) answer compare ;;
    esac ;;
esac
echo "unexpected gh call: \$*" >&2
exit 99
SH
  chmod +x "$STUB/bin/gh"

  # pnpm records each call and the directory it ran in. The test script's exit
  # status comes from $STUB/pnpm-test.rc.
  # When $STUB/pnpm-test.sleep exists, the test script hangs that many seconds.
  cat >"$STUB/bin/pnpm" <<SH
#!/usr/bin/env bash
echo "\$* @ \$PWD" >>"$STUB/pnpm-calls.txt"
if [ "\$1" = test ]; then
  printf 'NODE_OPTIONS=%s\nnpm_config_workspace_concurrency=%s\npnpm_config_workspace_concurrency=%s\nVITEST_MAX_WORKERS=%s\nVITEST_MAX_THREADS=%s\nVITEST_MAX_FORKS=%s\n' \
    "\${NODE_OPTIONS:-}" "\${npm_config_workspace_concurrency:-}" "\${pnpm_config_workspace_concurrency:-}" \
    "\${VITEST_MAX_WORKERS:-}" "\${VITEST_MAX_THREADS:-}" "\${VITEST_MAX_FORKS:-}" >"$STUB/pnpm-test-env.txt"
  [ -f "$STUB/pnpm-test.sleep" ] && sleep "\$(cat "$STUB/pnpm-test.sleep")"
  exit "\$(cat "$STUB/pnpm-test.rc" 2>/dev/null || echo 0)"
fi
exit 0
SH
  chmod +x "$STUB/bin/pnpm"

  # bats records each call and the directory it ran in. Its exit status comes
  # from $STUB/bats.rc.
  cat >"$STUB/bin/bats" <<SH
#!/usr/bin/env bash
echo "\$* @ \$PWD" >>"$STUB/bats-calls.txt"
exit "\$(cat "$STUB/bats.rc" 2>/dev/null || echo 0)"
SH
  chmod +x "$STUB/bin/bats"

  # python3 and pytest record each call and the directory they ran in. Their
  # exit status comes from $STUB/python3.rc and $STUB/pytest.rc.
  cat >"$STUB/bin/python3" <<SH
#!/usr/bin/env bash
echo "\$* @ \$PWD" >>"$STUB/python3-calls.txt"
exit "\$(cat "$STUB/python3.rc" 2>/dev/null || echo 0)"
SH
  chmod +x "$STUB/bin/python3"
  cat >"$STUB/bin/pytest" <<SH
#!/usr/bin/env bash
echo "\$* @ \$PWD" >>"$STUB/pytest-calls.txt"
exit "\$(cat "$STUB/pytest.rc" 2>/dev/null || echo 0)"
SH
  chmod +x "$STUB/bin/pytest"
}

teardown() {
  teardown_fake_home
}

# Writes a /proc/meminfo fixture with the given MemAvailable in MB.
set_available_mb() {
  printf 'MemTotal:        6068224 kB\nMemFree:          100000 kB\nMemAvailable:   %s kB\n' "$(($1 * 1024))" >"$STUB/meminfo"
}

# Writes a /proc/pressure/memory fixture with the given `some avg60`.
set_psi_avg60() {
  printf 'some avg10=0.00 avg60=%s avg300=0.05 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.05 total=1\n' "$1" >"$STUB/psi-memory"
}

pr_view() {
  printf '%s' "$1" >"$STUB/pr-view"
}

open_pr() {
  pr_view '{"number":7,"url":"https://github.com/o/r/pull/7","state":"OPEN","mergedAt":null,"headRefName":"feature/x","headRefOid":"abc123","baseRefName":"main"}'
}

ahead_by() {
  printf '{"ahead_by":%s,"status":"ahead"}' "$1" >"$STUB/compare"
}

checks() {
  printf '%s' "$1" >"$STUB/pr-checks"
}

# Clears every fixture and call log between the cases of a folded test.
reset_stub() {
  rm -f "$STUB"/pr-view "$STUB"/pr-view.err "$STUB"/pr-view.rc \
    "$STUB"/pr-checks "$STUB"/pr-checks.err "$STUB"/pr-checks.rc \
    "$STUB"/pr-list "$STUB"/pr-list.err "$STUB"/pr-list.rc \
    "$STUB"/compare "$STUB"/compare.err "$STUB"/compare.rc \
    "$STUB"/runs "$STUB"/runs.err "$STUB"/runs.rc \
    "$STUB"/commit "$STUB"/commit.err "$STUB"/commit.rc \
    "$STUB"/issue-view "$STUB"/issue-view.err "$STUB"/issue-view.rc \
    "$STUB"/gh-calls.txt
}

# Builds a local git repo with one commit, whose package.json has the given
# scripts object, and prints its path.
make_repo() {
  local dir="$HOME/repo"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email t@t
  git -C "$dir" config user.name t
  printf '{"name":"x","scripts":%s}\n' "$1" >"$dir/package.json"
  git -C "$dir" add package.json
  git -C "$dir" commit -q -m init
  echo "$dir"
}

# Commits a tests/ directory holding one .bats file to the repo make_repo built.
add_bats_suite() {
  mkdir -p "$1/tests"
  printf '@test "x" { true; }\n' >"$1/tests/x.bats"
  git -C "$1" add tests
  git -C "$1" commit -q -m "add bats suite"
}

# Commits scripts/check.sh to the repo make_repo built. It records the call and
# the directory it ran in; its exit status comes from $STUB/check.rc.
add_check_script() {
  mkdir -p "$1/scripts"
  cat >"$1/scripts/check.sh" <<SH
#!/usr/bin/env bash
echo "\$* @ \$PWD" >>"$STUB/check-calls.txt"
[ -f "$STUB/check.sleep" ] && sleep "\$(cat "$STUB/check.sleep")"
exit "\$(cat "$STUB/check.rc" 2>/dev/null || echo 0)"
SH
  git -C "$1" add scripts
  git -C "$1" commit -q -m "add check script"
}

# Commits a Python test file under tests/, plus any extra files named after the
# repo path (pyproject.toml, pytest.ini).
add_python_suite() {
  local repo="$1"
  shift
  mkdir -p "$repo/tests"
  printf 'import unittest\n' >"$repo/tests/test_x.py"
  local extra
  for extra in "$@"; do printf '[tool]\n' >"$repo/$extra"; done
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "add python suite"
}

# --- pr ---------------------------------------------------------------------

@test "pr: green when the branch is ahead and every check passed" {
  open_pr
  ahead_by 3
  checks '[{"name":"bats","bucket":"pass"},{"name":"lint","bucket":"pass"}]'
  run bash "$SCRIPT" pr https://github.com/o/r/pull/7
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅ pr #7"*"3 commit(s) ahead of main"*"2 check(s) passed"* ]]
  grep -q "api repos/o/r/compare/main...abc123" "$STUB/gh-calls.txt"
}

@test "pr: fails when no PR exists for the target" {
  printf 'no pull requests found for branch "feature/y"' >"$STUB/pr-view.err"
  echo 1 >"$STUB/pr-view.rc"
  run bash "$SCRIPT" pr feature/y
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pr feature/y: no pull request found (no pull requests found for branch \"feature/y\")" ]]
  [ "$(wc -l <<<"$output")" -eq 1 ]
}

@test "pr: a refused gh read exits 3 and reports the first stderr line" {
  printf 'GraphQL: API rate limit already exceeded\nsecond line ignored\n' >"$STUB/pr-view.err"
  echo 1 >"$STUB/pr-view.rc"
  run bash "$SCRIPT" pr 7
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ pr 7: could not read pull request (GraphQL: API rate limit already exceeded)" ]]
  [[ "$output" != *"no pull request found"* ]]
  [ "$(wc -l <<<"$output")" -eq 1 ]

  # A refused compare read exits 3 with the stderr line too.
  reset_stub
  open_pr
  printf 'gh: API rate limit exceeded (HTTP 403)\n' >"$STUB/compare.err"
  echo 1 >"$STUB/compare.rc"
  run bash "$SCRIPT" pr 7
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ pr #7: could not compare feature/x with main (gh: API rate limit exceeded (HTTP 403))" ]]

  # A refused pr checks read exits 3 instead of claiming no checks were reported.
  reset_stub
  open_pr
  ahead_by 1
  printf 'GraphQL: API rate limit already exceeded\n' >"$STUB/pr-checks.err"
  echo 1 >"$STUB/pr-checks.rc"
  run bash "$SCRIPT" pr 7
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ pr #7: could not read checks (GraphQL: API rate limit already exceeded)" ]]
  [[ "$output" != *"no checks reported"* ]]
}

@test "pr: a skipped check counts as green only when the caller names it" {
  reset_stub
  open_pr
  ahead_by 1
  checks '[{"name":"build","bucket":"pass"},{"name":"deploy","bucket":"skipping"}]'
  run bash "$SCRIPT" pr 7
  [ "$status" -ne 0 ]
  [[ "$output" == *"deploy (skipping)"* ]]

  VERIFY_CLAIM_PR_SKIP_OK=$'deploy\n' run bash "$SCRIPT" pr 7
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 check(s) passed"* ]]
}

@test "pr: a listed skip never covers a failed, cancelled or pending check" {
  reset_stub
  open_pr
  ahead_by 1
  checks '[{"name":"deploy","bucket":"fail"},{"name":"lint","bucket":"skipping"}]'
  echo 1 >"$STUB/pr-checks.rc"
  VERIFY_CLAIM_PR_SKIP_OK=$'deploy\nlint' run bash "$SCRIPT" pr 7
  [ "$status" -ne 0 ]
  [[ "$output" == "❌ pr #7: check(s) not green: deploy (fail)" ]]

  reset_stub
  open_pr
  ahead_by 1
  checks '[{"name":"build","bucket":"pass"},{"name":"deploy","bucket":"cancel"}]'
  echo 1 >"$STUB/pr-checks.rc"
  VERIFY_CLAIM_PR_SKIP_OK=deploy run bash "$SCRIPT" pr 7
  [ "$status" -ne 0 ]
  [[ "$output" == *"deploy (cancel)"* ]]

  reset_stub
  open_pr
  ahead_by 1
  checks '[{"name":"build","bucket":"pass"},{"name":"deploy","bucket":"pending"}]'
  echo 8 >"$STUB/pr-checks.rc"
  VERIFY_CLAIM_PR_SKIP_OK=deploy run bash "$SCRIPT" pr 7
  [ "$status" -ne 0 ]
  [[ "$output" == *"deploy (pending)"* ]]
}

@test "pr: fails when the branch has no commits ahead of its base" {
  open_pr
  ahead_by 0
  checks '[{"name":"bats","bucket":"pass"}]'
  run bash "$SCRIPT" pr 7
  [ "$status" -ne 0 ]
  [[ "$output" == "❌ pr #7: feature/x has no commits ahead of main" ]]
}

@test "pr: red, fail-fast skipped and pending checks are not green, each named" {
  reset_stub
  open_pr
  ahead_by 1
  checks '[{"name":"bats","bucket":"fail"},{"name":"lint","bucket":"pass"}]'
  echo 1 >"$STUB/pr-checks.rc"
  run bash "$SCRIPT" pr 7
  [ "$status" -ne 0 ]
  [[ "$output" == "❌ pr #7: check(s) not green: bats (fail)" ]]

  # A job skipped by fail-fast is a failure, not a pass.
  reset_stub
  open_pr
  ahead_by 1
  checks '[{"name":"build","bucket":"pass"},{"name":"deploy","bucket":"skipping"}]'
  run bash "$SCRIPT" pr 7
  [ "$status" -ne 0 ]
  [[ "$output" == *"deploy (skipping)"* ]]

  reset_stub
  open_pr
  ahead_by 1
  checks '[{"name":"bats","bucket":"pending"}]'
  echo 8 >"$STUB/pr-checks.rc"
  run bash "$SCRIPT" pr 7
  [ "$status" -ne 0 ]
  [[ "$output" == *"bats (pending)"* ]]
}

@test "pr: no checks reported at all is a failure" {
  open_pr
  ahead_by 1
  printf "no checks reported on the 'feature/x' branch" >"$STUB/pr-checks.err"
  echo 1 >"$STUB/pr-checks.rc"
  run bash "$SCRIPT" pr 7
  [ "$status" -ne 0 ]
  [[ "$output" == "❌ pr #7: no checks reported"* ]]
}

@test "--repo is passed through to gh" {
  open_pr
  ahead_by 1
  checks '[{"name":"bats","bucket":"pass"}]'
  run bash "$SCRIPT" --repo o/r pr 7
  [ "$status" -eq 0 ]
  grep -q "pr view 7 --repo o/r" "$STUB/gh-calls.txt"
}

# --- merged -----------------------------------------------------------------

@test "merged: green only when the PR state is MERGED with a merge time" {
  pr_view '{"number":7,"url":"https://github.com/o/r/pull/7","state":"MERGED","mergedAt":"2026-10-14T01:00:00Z"}'
  run bash "$SCRIPT" merged 7
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ merged #7: merged at 2026-10-14T01:00:00Z" ]]

  # An open PR is not merged.
  open_pr
  run bash "$SCRIPT" merged 7
  [ "$status" -ne 0 ]
  [[ "$output" == "❌ merged #7: state is OPEN, not MERGED" ]]

  # Nor is a closed-unmerged one.
  pr_view '{"number":7,"url":"https://github.com/o/r/pull/7","state":"CLOSED","mergedAt":null}'
  run bash "$SCRIPT" merged 7
  [ "$status" -ne 0 ]
  [[ "$output" == *"state is CLOSED, not MERGED"* ]]
}

@test "merged: a refused gh read exits 3 with the first stderr line, missing PR exits 1 with stderr" {
  printf 'GraphQL: API rate limit already exceeded\ntry again later\n' >"$STUB/pr-view.err"
  echo 1 >"$STUB/pr-view.rc"
  run bash "$SCRIPT" merged o/r#7
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ merged 7: could not read pull request (GraphQL: API rate limit already exceeded)" ]]
  [[ "$output" != *"no pull request found"* ]]
  [ "$(wc -l <<<"$output")" -eq 1 ]

  # A genuine missing PR still reports not found and appends gh's first stderr line.
  reset_stub
  printf 'GraphQL: Could not resolve to a PullRequest with the number of 7.\n' >"$STUB/pr-view.err"
  echo 1 >"$STUB/pr-view.rc"
  run bash "$SCRIPT" merged o/r#7
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ merged 7: no pull request found (GraphQL: Could not resolve to a PullRequest with the number of 7.)" ]]
}

# --- tests ------------------------------------------------------------------

@test "tests: green when pnpm test exits 0 in a throwaway worktree of the commit" {
  repo="$(make_repo '{"test":"vitest run"}')"
  sha="$(git -C "$repo" rev-parse HEAD)"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ tests ${sha:0:12}: pnpm test passed" ]]
  grep -q "^test @ $VERIFY_CLAIM_WORKTREE_ROOT/repo/verify-claim-${sha:0:12}-" "$STUB/pnpm-calls.txt"
  # The worktree is removed afterwards, and the source checkout is untouched.
  [ -z "$(ls -A "$VERIFY_CLAIM_WORKTREE_ROOT/repo" 2>/dev/null)" ]
  [ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ]
  # Dependencies are installed from the lockfile before the run.
  [ "$(head -1 "$STUB/pnpm-calls.txt" | cut -d' ' -f1-2)" = "install --frozen-lockfile" ]
}

@test "tests: a failing test script fails the claim" {
  repo="$(make_repo '{"test":"vitest run"}')"
  echo 1 >"$STUB/pnpm-test.rc"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -ne 0 ]
  [[ "$output" == *"❌ tests "*": pnpm test exited 1" ]]
  [ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ]
}

@test "tests: no runner at all says so and runs nothing" {
  repo="$(make_repo '{"build":"tsc"}')"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ tests "*": no test runner detected (looked for scripts/check.sh, a package.json test script, tests/*.bats, Python tests)" ]]
  [ ! -f "$STUB/pnpm-calls.txt" ]
  [ ! -f "$STUB/bats-calls.txt" ]
  [ ! -f "$STUB/python3-calls.txt" ]
  [ ! -f "$STUB/pytest-calls.txt" ]
}

@test "tests: scripts/check.sh is the repo's own gate and runs in a throwaway worktree" {
  repo="$(make_repo '{"build":"tsc"}')"
  add_check_script "$repo"
  sha="$(git -C "$repo" rev-parse HEAD)"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ tests ${sha:0:12}: scripts/check.sh passed" ]]
  grep -q "^ @ $VERIFY_CLAIM_WORKTREE_ROOT/repo/verify-claim-${sha:0:12}-" "$STUB/check-calls.txt"
  [ ! -f "$STUB/pnpm-calls.txt" ]
  [ -z "$(ls -A "$VERIFY_CLAIM_WORKTREE_ROOT/repo" 2>/dev/null)" ]
  [ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ]
}

@test "tests: a failing scripts/check.sh fails the claim" {
  repo="$(make_repo '{"build":"tsc"}')"
  add_check_script "$repo"
  echo 3 >"$STUB/check.rc"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ tests "*": scripts/check.sh exited 3" ]]
  [ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ]
}

@test "tests: scripts/check.sh wins over a test script, a bats suite and Python tests" {
  repo="$(make_repo '{"test":"vitest run"}')"
  add_bats_suite "$repo"
  add_python_suite "$repo"
  add_check_script "$repo"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [[ "$output" == *": scripts/check.sh passed" ]]
  [ ! -f "$STUB/pnpm-calls.txt" ]
  [ ! -f "$STUB/bats-calls.txt" ]
  [ ! -f "$STUB/python3-calls.txt" ]
}

@test "tests: Python tests with no pytest config run unittest discover" {
  repo="$(make_repo '{}')"
  git -C "$repo" rm -q package.json
  git -C "$repo" commit -q -m "drop package.json"
  add_python_suite "$repo"
  sha="$(git -C "$repo" rev-parse HEAD)"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ tests ${sha:0:12}: python3 -m unittest discover tests passed" ]]
  grep -q "^-m unittest discover tests @ $VERIFY_CLAIM_WORKTREE_ROOT/repo/verify-claim-${sha:0:12}-" "$STUB/python3-calls.txt"
  [ ! -f "$STUB/pytest-calls.txt" ]
  [ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ]
}

@test "tests: Python tests with pyproject.toml or pytest.ini run pytest" {
  repo="$(make_repo '{}')"
  add_python_suite "$repo" pyproject.toml
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [[ "$output" == *": pytest passed" ]]
  [ -f "$STUB/pytest-calls.txt" ]
  [ ! -f "$STUB/python3-calls.txt" ]

  rm -rf "$HOME/repo" "$STUB/pytest-calls.txt"
  repo="$(make_repo '{}')"
  add_python_suite "$repo" pytest.ini
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [ -f "$STUB/pytest-calls.txt" ]
}

@test "tests: a failing Python suite fails the claim" {
  repo="$(make_repo '{}')"
  add_python_suite "$repo"
  echo 1 >"$STUB/python3.rc"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ tests "*": python3 -m unittest discover tests exited 1" ]]

  rm -rf "$HOME/repo"
  repo="$(make_repo '{}')"
  add_python_suite "$repo" pytest.ini
  echo 2 >"$STUB/pytest.rc"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ tests "*": pytest exited 2" ]]
}

@test "tests: a bats suite wins over Python tests, a pyproject.toml alone is not a suite" {
  repo="$(make_repo '{}')"
  add_bats_suite "$repo"
  add_python_suite "$repo"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [[ "$output" == *": bats tests/ passed" ]]
  [ ! -f "$STUB/python3-calls.txt" ]

  rm -rf "$HOME/repo"
  repo="$(make_repo '{}')"
  printf '[tool]\n' >"$repo/pyproject.toml"
  git -C "$repo" add pyproject.toml
  git -C "$repo" commit -q -m "add pyproject"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"no test runner detected"* ]]
}

@test "tests: no test script, or no package.json at all, but a bats suite runs bats tests/ in a throwaway worktree" {
  repo="$(make_repo '{"build":"tsc"}')"
  add_bats_suite "$repo"
  sha="$(git -C "$repo" rev-parse HEAD)"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ tests ${sha:0:12}: bats tests/ passed" ]]
  grep -q "^tests/ @ $VERIFY_CLAIM_WORKTREE_ROOT/repo/verify-claim-${sha:0:12}-" "$STUB/bats-calls.txt"
  [ ! -f "$STUB/pnpm-calls.txt" ]
  [ -z "$(ls -A "$VERIFY_CLAIM_WORKTREE_ROOT/repo" 2>/dev/null)" ]
  [ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ]

  # A repo with no package.json at all falls back to its bats suite too.
  rm -rf "$HOME/repo"
  repo="$(make_repo '{}')"
  git -C "$repo" rm -q package.json
  git -C "$repo" commit -q -m "drop package.json"
  add_bats_suite "$repo"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [[ "$output" == *": bats tests/ passed" ]]
}

@test "tests: a failing bats suite fails the claim" {
  repo="$(make_repo '{"build":"tsc"}')"
  add_bats_suite "$repo"
  echo 1 >"$STUB/bats.rc"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -ne 0 ]
  [[ "$output" == *"❌ tests "*": bats tests/ exited 1" ]]
  [ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ]
}

@test "tests: a declared test script wins over a bats suite" {
  repo="$(make_repo '{"test":"vitest run"}')"
  add_bats_suite "$repo"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  [[ "$output" == *": pnpm test passed" ]]
  [ ! -f "$STUB/bats-calls.txt" ]
}

@test "tests: an unknown ref fails with a reason" {
  repo="$(make_repo '{"test":"x"}')"
  run bash "$SCRIPT" tests "$repo" no-such-branch
  [ "$status" -ne 0 ]
  [[ "$output" == "❌ tests no-such-branch: not a commit in $repo" ]]
}

# Argus's root test script is `pnpm -r run test`: unbounded, every package's
# vitest at once. It took WSL2 to a full-swap stall three times.
@test "tests: the child runs single-worker with a heap cap" {
  repo="$(make_repo '{"test":"pnpm -r run test"}')"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  grep -qx 'NODE_OPTIONS=--max-old-space-size=1536' "$STUB/pnpm-test-env.txt"
  grep -qx 'npm_config_workspace_concurrency=1' "$STUB/pnpm-test-env.txt"
  grep -qx 'pnpm_config_workspace_concurrency=1' "$STUB/pnpm-test-env.txt"
  grep -qx 'VITEST_MAX_WORKERS=1' "$STUB/pnpm-test-env.txt"
  grep -qx 'VITEST_MAX_THREADS=1' "$STUB/pnpm-test-env.txt"
  grep -qx 'VITEST_MAX_FORKS=1' "$STUB/pnpm-test-env.txt"
}

@test "tests: the heap cap is configurable and keeps the caller's other node options" {
  repo="$(make_repo '{"test":"x"}')"
  NODE_OPTIONS="--trace-warnings" VERIFY_CLAIM_NODE_HEAP_MB=1024 run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
  grep -qx 'NODE_OPTIONS=--trace-warnings --max-old-space-size=1024' "$STUB/pnpm-test-env.txt"
}

@test "tests: refuses to start when available memory is under the floor" {
  repo="$(make_repo '{"test":"x"}')"
  set_available_mb 1500
  VERIFY_CLAIM_WAIT_SECS=0 run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ tests "*": not started, memory available 1500 MB is under 2000 MB"* ]]
  [[ "$output" == *"VERIFY_CLAIM_MIN_AVAIL_MB"* ]]
  [ ! -f "$STUB/pnpm-calls.txt" ]
  [ -z "$(ls -A "$VERIFY_CLAIM_WORKTREE_ROOT" 2>/dev/null)" ]
}

@test "tests: refuses to start under memory pressure" {
  repo="$(make_repo '{"test":"x"}')"
  set_psi_avg60 42.50
  VERIFY_CLAIM_WAIT_SECS=0 run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ tests "*": not started, memory pressure some avg60 42.50 is over 10"* ]]
  [[ "$output" == *"VERIFY_CLAIM_MAX_PSI"* ]]
  [ ! -f "$STUB/pnpm-calls.txt" ]
}

@test "tests: a bats-suite run is gated too" {
  repo="$(make_repo '{"build":"tsc"}')"
  add_bats_suite "$repo"
  set_available_mb 100
  VERIFY_CLAIM_WAIT_SECS=0 run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"not started, memory available 100 MB"* ]]
  [ ! -f "$STUB/bats-calls.txt" ]
}

@test "tests: the check.sh and Python runs are memory-gated too" {
  repo="$(make_repo '{}')"
  add_check_script "$repo"
  set_available_mb 100
  VERIFY_CLAIM_WAIT_SECS=0 run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"not started, memory available 100 MB"* ]]
  [ ! -f "$STUB/check-calls.txt" ]

  rm -rf "$HOME/repo"
  repo="$(make_repo '{}')"
  add_python_suite "$repo"
  VERIFY_CLAIM_WAIT_SECS=0 run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"not started, memory available 100 MB"* ]]
  [ ! -f "$STUB/python3-calls.txt" ]
}

@test "tests: waits for memory to recover, then runs" {
  repo="$(make_repo '{"test":"x"}')"
  set_available_mb 500
  (sleep 2 && set_available_mb 4000) &
  VERIFY_CLAIM_WAIT_SECS=20 VERIFY_CLAIM_POLL_SECS=1 run bash "$SCRIPT" tests "$repo" main
  wait
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅ tests "*": pnpm test passed" ]]
}

@test "tests: a host with no pressure file is gated on available memory alone" {
  repo="$(make_repo '{"test":"x"}')"
  rm -f "$STUB/psi-memory"
  run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 0 ]
}

@test "tests: a run past the time limit is killed and fails the claim" {
  repo="$(make_repo '{"test":"x"}')"
  echo 30 >"$STUB/pnpm-test.sleep"
  start=$SECONDS
  VERIFY_CLAIM_TEST_TIMEOUT_SECS=1 run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ tests "*": pnpm test timed out after 1s"* ]]
  [[ "$output" == *"VERIFY_CLAIM_TEST_TIMEOUT_SECS"* ]]
  [ $((SECONDS - start)) -lt 20 ]
  [ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ]
}

@test "tests: a scripts/check.sh past the time limit is killed and fails the claim" {
  repo="$(make_repo '{}')"
  add_check_script "$repo"
  echo 30 >"$STUB/check.sleep"
  start=$SECONDS
  VERIFY_CLAIM_TEST_TIMEOUT_SECS=1 run bash "$SCRIPT" tests "$repo" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ tests "*": scripts/check.sh timed out after 1s"* ]]
  [ $((SECONDS - start)) -lt 20 ]
  [ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ]
}

# --- closed -----------------------------------------------------------------

@test "closed: green only when closed with a Resolution comment" {
  printf '%s' '{"number":5,"state":"CLOSED","comments":[{"body":"looks good"},{"body":"## Resolution\nShipped in #6."}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" closed 5
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ closed #5: closed, with a Resolution comment" ]]

  # An open issue fails.
  printf '%s' '{"number":5,"state":"OPEN","comments":[{"body":"## Resolution\nx"}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" closed 5
  [ "$status" -ne 0 ]
  [[ "$output" == "❌ closed #5: state is OPEN" ]]

  # So does closed without a Resolution comment.
  printf '%s' '{"number":5,"state":"CLOSED","comments":[{"body":"Closes via #6, no Resolution here"}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" closed 5
  [ "$status" -ne 0 ]
  [[ "$output" == "❌ closed #5: closed without a Resolution comment" ]]
}

@test "closed: a refused gh read exits 3 with the first stderr line, missing issue exits 1 with stderr" {
  printf 'GraphQL: API rate limit already exceeded\n' >"$STUB/issue-view.err"
  echo 1 >"$STUB/issue-view.rc"
  run bash "$SCRIPT" closed 5
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ closed 5: could not read issue (GraphQL: API rate limit already exceeded)" ]]
  [[ "$output" != *"no issue found"* ]]
  [ "$(wc -l <<<"$output")" -eq 1 ]

  reset_stub
  printf 'GraphQL: Could not resolve to an issue or pull request with the number of 5.\n' >"$STUB/issue-view.err"
  echo 1 >"$STUB/issue-view.rc"
  run bash "$SCRIPT" closed 5
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ closed 5: no issue found (GraphQL: Could not resolve to an issue or pull request with the number of 5.)" ]]
}

# --- resolution -------------------------------------------------------------
# A slot worker leaves its issue open with a Resolution comment; the orchestrator
# closes it after verifying. `resolution` is the worker's
# check, `closed` the orchestrator's last step.

@test "resolution: green only when the issue is open and has a Resolution comment" {
  printf '%s' '{"number":5,"state":"OPEN","comments":[{"body":"looks good"},{"body":"## Resolution\nShipped in #6."}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" resolution 5
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ resolution #5: open, with a Resolution comment" ]]

  # A heading further down a comment counts too.
  printf '%s' '{"number":5,"state":"OPEN","comments":[{"body":"Summary\n\n## Resolution\nShipped."}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" resolution 5
  [ "$status" -eq 0 ]

  # A closed issue fails: a worker never closes.
  printf '%s' '{"number":5,"state":"CLOSED","comments":[{"body":"## Resolution\nx"}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" resolution 5
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ resolution #5: state is CLOSED, a worker leaves the issue open for the orchestrator" ]]

  # So does open without a Resolution comment.
  printf '%s' '{"number":5,"state":"OPEN","comments":[{"body":"working on it"}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" resolution 5
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ resolution #5: no Resolution comment on the issue" ]]

  # A missing issue fails with exit 1 and gh's stderr line.
  rm "$STUB/issue-view"
  printf 'GraphQL: Could not resolve to an issue or pull request with the number of 5.\n' >"$STUB/issue-view.err"
  echo 1 >"$STUB/issue-view.rc"
  run bash "$SCRIPT" resolution 5
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ resolution 5: no issue found (GraphQL: Could not resolve to an issue or pull request with the number of 5.)" ]]
}

@test "resolution: a stale Resolution from an earlier slot does not pass" {
  # The issue's Resolution was posted on 1 Jan, before PR 8 (opened 5 Jan) existed:
  # an earlier slot's comment, not this one's.
  printf '%s' '[{"number":8,"url":"https://github.com/o/r/pull/8","createdAt":"2026-01-05T10:00:00Z"}]' >"$STUB/pr-list"
  printf '%s' '{"number":5,"state":"OPEN","comments":[{"body":"## Resolution\nNot cleared.","createdAt":"2026-01-01T09:00:00Z"}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" resolution 5
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ resolution #5: the latest Resolution comment is older than PR #8 and does not name it" ]]

  # A Resolution newer than the PR passes.
  printf '%s' '{"number":5,"state":"OPEN","comments":[{"body":"## Resolution\nCleared in #8.","createdAt":"2026-01-06T09:00:00Z"}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" resolution 5
  [ "$status" -eq 0 ]

  # An older Resolution that names the PR passes too.
  printf '%s' '{"number":5,"state":"OPEN","comments":[{"body":"## Resolution\nPR #8 is the fix.","createdAt":"2026-01-02T09:00:00Z"}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" resolution 5
  [ "$status" -eq 0 ]
}

@test "resolution: a refused gh read exits 3 with the first stderr line" {
  printf 'GraphQL: API rate limit already exceeded\ndetails\n' >"$STUB/issue-view.err"
  echo 1 >"$STUB/issue-view.rc"
  run bash "$SCRIPT" resolution o/r#5
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ resolution 5: could not read issue (GraphQL: API rate limit already exceeded)" ]]
  [[ "$output" != *"no issue found"* ]]
  [ "$(wc -l <<<"$output")" -eq 1 ]

  # A failed gh read with no stderr still exits 3 instead of claiming no issue found.
  reset_stub
  echo 1 >"$STUB/issue-view.rc"
  run bash "$SCRIPT" resolution 5
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ resolution 5: could not read issue" ]]
}

@test "resolution: takes owner/repo#N and rejects an unparseable target" {
  printf '%s' '{"number":283,"state":"OPEN","comments":[{"body":"Resolution: done"}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" resolution acme/gadget#283
  [ "$status" -eq 0 ]
  grep -qx "issue view 283 --repo acme/gadget --json number,state,comments" "$STUB/gh-calls.txt"

  run bash "$SCRIPT" resolution 'gadget#283'
  [ "$status" -eq 2 ]
  [[ "$output" == *"can't parse"* ]]
}

@test "merged and pushed do not look at the issue, so an open issue never fails them" {
  pr_view '{"number":7,"url":"https://github.com/o/r/pull/7","state":"MERGED","mergedAt":"2026-10-14T01:00:00Z"}'
  run bash "$SCRIPT" merged o/r#7
  [ "$status" -eq 0 ]
  ! grep -q '^issue ' "$STUB/gh-calls.txt"
}

@test "usage lists the resolution claim" {
  run bash "$SCRIPT" nonsense x
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage: verify-claim.sh [--repo owner/repo] resolution <url|owner/repo#N|N>"* ]]
}

# --- pushed -----------------------------------------------------------------
# A close with no PR (a trunk repo): the SHA must be on main,
# every push-triggered run for it must be green, and nothing may revert it.

SHA=0123456789abcdef0123456789abcdef01234567

# main is `ahead` of the claimed SHA when the SHA is an ancestor. $1 is the list
# of commit messages after the SHA, as a JSON array of strings.
main_after() {
  jq -n --argjson msgs "$1" '{status: (if ($msgs|length) > 0 then "ahead" else "identical" end),
    ahead_by: ($msgs|length), total_commits: ($msgs|length),
    commits: [$msgs[] | {sha: "ffffffffffffffffffffffffffffffffffffffff", commit: {message: .}}]}' >"$STUB/compare"
}

runs() {
  printf '%s' "$1" >"$STUB/runs"
}

@test "pushed: green when the SHA is on main, every push run succeeded and nothing reverts it" {
  main_after '["feat: later work"]'
  runs '{"total_count":2,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"success"},{"name":"Design","status":"completed","conclusion":"success"}]}'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ pushed o/r@0123456789ab: on main, 2 push run(s) succeeded, no revert" ]]
  [ "$(wc -l <<<"$output")" -eq 1 ]
  grep -q "api repos/o/r/compare/${SHA}...main" "$STUB/gh-calls.txt"
  grep -q "repos/o/r/actions/runs?head_sha=${SHA}&event=push" "$STUB/gh-calls.txt"
}

@test "pushed: a short SHA is resolved to its full form before the compare and the runs lookup" {
  main_after '["feat: later work"]'
  runs '{"total_count":1,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"success"}]}'
  printf '{"sha":"%s","commit":{"message":"feat: add a thing"}}' "$SHA" >"$STUB/commit"
  run bash "$SCRIPT" pushed "o/r@${SHA:0:10}"
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ pushed o/r@0123456789: on main, 1 push run(s) succeeded, no revert" ]]
  grep -q "api repos/o/r/commits/${SHA:0:10}" "$STUB/gh-calls.txt"
  grep -q "api repos/o/r/compare/${SHA}...main" "$STUB/gh-calls.txt"
  grep -q "repos/o/r/actions/runs?head_sha=${SHA}&event=push" "$STUB/gh-calls.txt"
}

@test "pushed: a short SHA that cannot be resolved fails clearly" {
  main_after '[]'
  runs '{"total_count":1,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"success"}]}'
  printf 'gh: No commit found for SHA: %s (HTTP 422)\n' "${SHA:0:10}" >"$STUB/commit.err"
  echo 1 >"$STUB/commit.rc"
  run bash "$SCRIPT" pushed "o/r@${SHA:0:10}"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789: could not resolve the SHA in o/r to a full commit SHA (gh: No commit found for SHA: 0123456789 (HTTP 422))" ]]
  ! grep -q "compare/" "$STUB/gh-calls.txt"

  # An answer that is not a full SHA is no resolution either.
  rm -f "$STUB/commit.rc" "$STUB/commit.err"
  printf '{"message":"Not Found"}' >"$STUB/commit"
  run bash "$SCRIPT" pushed "o/r@${SHA:0:10}"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789: could not resolve the SHA in o/r to a full commit SHA" ]]
}

@test "pushed: refused gh reads exit 3 and append the first stderr line" {
  # Refused short-SHA lookup.
  printf 'gh: API rate limit exceeded (HTTP 403)\n' >"$STUB/commit.err"
  echo 1 >"$STUB/commit.rc"
  run bash "$SCRIPT" pushed "o/r@${SHA:0:10}"
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ pushed o/r@0123456789: could not resolve the SHA in o/r to a full commit SHA (gh: API rate limit exceeded (HTTP 403))" ]]

  # Refused compare read.
  reset_stub
  printf 'gh: API rate limit exceeded (HTTP 403)\n' >"$STUB/compare.err"
  echo 1 >"$STUB/compare.rc"
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: could not compare with main (gh: API rate limit exceeded (HTTP 403))" ]]

  # Refused workflow runs read.
  reset_stub
  main_after '[]'
  printf 'gh: API rate limit exceeded (HTTP 403)\n' >"$STUB/runs.err"
  echo 1 >"$STUB/runs.rc"
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 3 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: could not read the workflow runs (gh: API rate limit exceeded (HTTP 403))" ]]
}

@test "pushed: the SHA being main's own head passes" {
  main_after '[]'
  runs '{"total_count":1,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"success"}]}'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 0 ]
}

@test "pushed: a SHA that is not an ancestor of main fails" {
  printf '%s' '{"status":"diverged","ahead_by":3,"total_commits":3,"commits":[]}' >"$STUB/compare"
  runs '{"total_count":1,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"success"}]}'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: not an ancestor of main (compare says diverged)" ]]

  # A SHA ahead of main (compare status "behind") is not on main either.
  printf '%s' '{"status":"behind","ahead_by":0,"total_commits":0,"commits":[]}' >"$STUB/compare"
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not an ancestor of main (compare says behind)"* ]]

  # An unknown SHA: the compare call itself returns 404.
  rm -f "$STUB/compare"
  printf 'gh: Not Found (HTTP 404)\n' >"$STUB/compare.err"
  echo 1 >"$STUB/compare.rc"
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: could not compare with main"*"(gh: Not Found (HTTP 404))" ]]
}

@test "pushed: a red run fails and is named" {
  main_after '[]'
  runs '{"total_count":2,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"failure"},{"name":"Design","status":"completed","conclusion":"success"}]}'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: run(s) not green: CI (failure)" ]]
}

# An owner waiver on the SHA (envs/wsl2/afk/trunk-waivers.txt) clears its red runs the way
# scripts/trunk-health.sh judges it: the claim holds and the verdict names the
# waiver line, which is what close-verify.sh prints as evidence. A run still queued or running is
# not waived, and a waiver never covers a revert on main.
waivers() { # LINE...
  printf '%s\n' "$@" >"$STUB/waivers.txt"
  export TRUNK_WAIVERS_FILE="$STUB/waivers.txt"
}

@test "pushed: the same red run with no waiver still fails" {
  main_after '[]'
  runs '{"total_count":2,"workflow_runs":[{"name":"README guard","status":"completed","conclusion":"failure"},{"name":"Deploy","status":"completed","conclusion":"success"}]}'
  run bash "$SCRIPT" pushed "acme/lab@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed acme/lab@0123456789ab: run(s) not green: README guard (failure)" ]]
}

@test "pushed: a waiver for another SHA or another repo does not clear the red" {
  main_after '[]'
  runs '{"total_count":1,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"failure"}]}'
  waivers "o/r bbbbbbb owner waived a different head" "x/y ${SHA:0:7} owner waived this head in another repo"
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"run(s) not green: CI (failure)"* ]]
}

@test "pushed: a queued or running run on a waived SHA still fails" {
  main_after '[]'
  runs '{"total_count":2,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"failure"},{"name":"Lint","status":"in_progress","conclusion":null}]}'
  waivers "o/r ${SHA:0:7} owner waived the reds"
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"run(s) not green: CI (failure), Lint (in_progress)"* ]]
}

@test "pushed: pending, cancelled and skipped runs are not green" {
  main_after '[]'
  runs '{"total_count":2,"workflow_runs":[{"name":"CI","status":"in_progress","conclusion":null},{"name":"Design","status":"queued","conclusion":null}]}'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: run(s) not green: CI (in_progress), Design (queued)" ]]

  runs '{"total_count":2,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"cancelled"},{"name":"Design","status":"completed","conclusion":"skipped"}]}'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CI (cancelled), Design (skipped)"* ]]
}

# A repo still on the PR flow: the README guard skips the web-flow push a squash-merge makes. The caller opts in per workflow path; the default stays strict.
GUARD=.github/workflows/readme-guard.yml

@test "pushed: a skipped run counts only for a workflow path the caller lists" {
  main_after '[]'
  runs '{"total_count":2,"workflow_runs":[{"name":"CI","path":".github/workflows/ci.yml","status":"completed","conclusion":"success"},{"name":"README guard","path":".github/workflows/readme-guard.yml","status":"completed","conclusion":"skipped"}]}'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: run(s) not green: README guard (skipped)" ]]

  VERIFY_CLAIM_SKIP_OK="$GUARD" run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ pushed o/r@0123456789ab: on main, 1 push run(s) succeeded, no revert" ]]
}

@test "pushed: a listed skip never covers another workflow, a failure or a pending run" {
  main_after '[]'
  runs '{"total_count":2,"workflow_runs":[{"name":"CI","path":".github/workflows/ci.yml","status":"completed","conclusion":"success"},{"name":"Release","path":".github/workflows/release.yml","status":"completed","conclusion":"skipped"}]}'
  VERIFY_CLAIM_SKIP_OK="$GUARD" run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Release (skipped)"* ]]

  runs '{"total_count":2,"workflow_runs":[{"name":"CI","path":".github/workflows/ci.yml","status":"completed","conclusion":"failure"},{"name":"README guard","path":".github/workflows/readme-guard.yml","status":"completed","conclusion":"skipped"}]}'
  VERIFY_CLAIM_SKIP_OK="$GUARD" run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CI (failure)"* ]]

  runs '{"total_count":2,"workflow_runs":[{"name":"CI","path":".github/workflows/ci.yml","status":"completed","conclusion":"success"},{"name":"README guard","path":".github/workflows/readme-guard.yml","status":"in_progress","conclusion":null}]}'
  VERIFY_CLAIM_SKIP_OK="$GUARD" run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"README guard (in_progress)"* ]]
}

@test "pushed: with only listed skips and no success the claim still fails" {
  main_after '[]'
  runs '{"total_count":1,"workflow_runs":[{"name":"README guard","path":".github/workflows/readme-guard.yml","status":"completed","conclusion":"skipped"}]}'
  VERIFY_CLAIM_SKIP_OK="$GUARD" run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: no push run succeeded (only skipped: README guard)" ]]
}

@test "pushed: no push run at all fails" {
  main_after '[]'
  runs '{"total_count":0,"workflow_runs":[]}'
  printf '%s' '{"commit":{"message":"feat: add a thing"}}' >"$STUB/commit"
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: no push-triggered run for this SHA" ]]
}

@test "pushed: no run on a commit that carries the skip-CI marker says so" {
  main_after '[]'
  runs '{"total_count":0,"workflow_runs":[]}'
  printf '%s' '{"commit":{"message":"chore(release): 1.2.3 [skip ci]"}}' >"$STUB/commit"
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: no push-triggered run: the commit message carries the skip-CI marker, so CI never ran on it" ]]
}

@test "pushed: a later revert fails, matched on the full or the abbreviated SHA" {
  main_after "[\"feat: x\", \"Revert \\\"feat: y\\\"\n\nThis reverts commit ${SHA}.\"]"
  runs '{"total_count":1,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"success"}]}'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == "❌ pushed o/r@0123456789ab: reverted on main by ffffffffffff" ]]

  # The claim is written with a short SHA, the revert message with the full one.
  printf '{"sha":"%s"}' "$SHA" >"$STUB/commit"
  run bash "$SCRIPT" pushed "o/r@${SHA:0:7}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"reverted on main"* ]]

  # A revert of some other commit does not count.
  main_after '["Revert \"z\"\n\nThis reverts commit aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa."]'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 0 ]
}

@test "pushed: commits after the SHA that were not all returned fail rather than guess" {
  printf '%s' '{"status":"ahead","ahead_by":400,"total_commits":400,"commits":[{"sha":"f","commit":{"message":"x"}}]}' >"$STUB/compare"
  runs '{"total_count":1,"workflow_runs":[{"name":"CI","status":"completed","conclusion":"success"}]}'
  run bash "$SCRIPT" pushed "o/r@$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not read all 400 commits after it"* ]]
}

@test "pushed: an unparseable target is a usage error" {
  for target in "$SHA" 'o/r' 'o/r@' 'o/r@xyz' 'o/r@abc' 'r@0123456789abcdef' 'o/r#5'; do
    run bash "$SCRIPT" pushed "$target"
    [ "$status" -eq 2 ] || { echo "case: pushed $target" >&2; return 1; }
    [[ "$output" == *"can't parse"* ]]
  done
  [ ! -f "$STUB/gh-calls.txt" ]
  run bash "$SCRIPT" pushed
  [ "$status" -eq 2 ]
}

@test "usage lists the pushed claim" {
  run bash "$SCRIPT" pushed
  [[ "$output" == *"usage: verify-claim.sh pushed <owner/repo>@<sha>"* ]]
}

# --- usage ------------------------------------------------------------------

@test "an unknown claim is a usage error" {
  run bash "$SCRIPT" deployed 7
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage:"* ]]
}

# --- target forms -----------------------------------------------------------
# Agents write owner/repo#N; it must resolve, not fall through to "not found".

@test "owner/repo#N is split into --repo and the number for closed, merged and pr" {
  printf '%s' '{"number":283,"state":"CLOSED","comments":[{"body":"## Resolution\nDone."}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" closed acme/gadget#283
  [ "$status" -eq 0 ]
  [[ "$output" == "✅ closed #283: closed, with a Resolution comment" ]]
  grep -qx "issue view 283 --repo acme/gadget --json number,state,comments" "$STUB/gh-calls.txt"

  reset_stub
  pr_view '{"number":7,"url":"https://github.com/o/r/pull/7","state":"MERGED","mergedAt":"2026-10-14T01:00:00Z"}'
  run bash "$SCRIPT" merged o/r#7
  [ "$status" -eq 0 ]
  grep -q "^pr view 7 --repo o/r " "$STUB/gh-calls.txt"

  reset_stub
  open_pr
  ahead_by 1
  checks '[{"name":"bats","bucket":"pass"}]'
  run bash "$SCRIPT" pr o/r#7
  [ "$status" -eq 0 ]
  grep -q "^pr view 7 --repo o/r " "$STUB/gh-calls.txt"
}

@test "#N and a bare number are both accepted" {
  printf '%s' '{"number":5,"state":"CLOSED","comments":[{"body":"Resolution: x"}]}' >"$STUB/issue-view"
  run bash "$SCRIPT" closed '#5'
  [ "$status" -eq 0 ]
  grep -qx "issue view 5 --json number,state,comments" "$STUB/gh-calls.txt"
}

@test "an unparseable target is a usage error, never a not-found or a branch" {
  for target in 'gadget#283' 'o/r#x' 'a/b/c#1' 'feature/x'; do
    run bash "$SCRIPT" closed "$target"
    [ "$status" -eq 2 ] || { echo "case: closed $target" >&2; return 1; }
    [[ "$output" == *"can't parse"* ]]
    [[ "$output" != *"no issue found"* ]]
  done
  [ ! -f "$STUB/gh-calls.txt" ]

  # A target with # that is not owner/repo#N is a usage error for pr, not a branch.
  run bash "$SCRIPT" pr 'gadget#283'
  [ "$status" -eq 2 ]
  [[ "$output" == *"can't parse"* ]]

  # owner/repo#N that disagrees with --repo is a usage error.
  run bash "$SCRIPT" --repo o/other closed o/r#5
  [ "$status" -eq 2 ]
  [[ "$output" == *"can't parse"*"--repo"* ]]
}
