#!/usr/bin/env bash
# Deterministic checks for an agent's done-claim. The Verify
# Before Trusting rule says a subagent's "done" is not proof; this is that rule
# as a closed set of checks, so it is applied the same way every time instead of
# by hand. The idea is Bondsmith's "hard bonds for soft claims": a claim counts
# only once the checks confirm it.
#
# Usage:
#   verify-claim.sh [--repo owner/repo] pr <url|owner/repo#N|N|branch>
#   verify-claim.sh [--repo owner/repo] merged <url|owner/repo#N|N>
#   verify-claim.sh tests <local-repo-path> <sha|branch>
#   verify-claim.sh [--repo owner/repo] resolution <url|owner/repo#N|N>
#   verify-claim.sh [--repo owner/repo] closed <url|owner/repo#N|N>
#   verify-claim.sh pushed <owner/repo>@<sha>
#
# N may be written #N. A target that is none of these forms is a usage error
# (exit 2), never a "not found": a false ❌ on a claim that holds is the worst
# answer a verifier can give.
#
#   pr      the PR exists, its head has commits ahead of its base, and every
#           check is in the pass bucket. A job skipped by fail-fast, a pending
#           check, or no checks at all is not green. Opt-in:
#           VERIFY_CLAIM_PR_SKIP_OK, check names one per line, lets a skipped
#           check of exactly those names count as green; unset, every skip fails.
#   merged  `gh pr view` reports MERGED with a merge time. Never git ancestry:
#           a squash-merge is never an ancestor of the base.
#   tests   runs the repo's own test gate in a throwaway worktree of the
#           claimed commit. The first of these the commit has: `bash
#           scripts/check.sh` (the declared local gate); the package.json
#           `test` script with pnpm, after a frozen-lockfile install;
#           `bats tests/` when there is a tests/*.bats file; Python tests
#           (a tests/**/test*.py file), run with `pytest` when pytest.ini or
#           pyproject.toml is present, else `python3 -m unittest discover
#           tests`. With none of them it fails with "no
#           test runner detected", which is not a failed test: the caller
#           falls back to CI evidence. Runs hold a lock, so two
#           callers queue rather than run side by side (WSL2 OOMs on parallel
#           test runs). The run is bounded, because a root script like
#           argus's `pnpm -r run test` otherwise starts every package's vitest
#           at once and has stalled WSL2 on a full swap:
#           it waits until MemAvailable is at least VERIFY_CLAIM_MIN_AVAIL_MB
#           (2000) and `some avg60` of /proc/pressure/memory is at most
#           VERIFY_CLAIM_MAX_PSI (10), for up to VERIFY_CLAIM_WAIT_SECS (600),
#           then fails without starting; the child gets one workspace package
#           and one vitest worker at a time and a
#           VERIFY_CLAIM_NODE_HEAP_MB (1536) heap cap; and it is killed after
#           VERIFY_CLAIM_TEST_TIMEOUT_SECS (3600) and fails. A refusal or a
#           timeout is a failed claim, never a pass. A repo with CI on the SHA
#           should be checked with `pushed` instead, which re-runs nothing.
#   resolution  the issue is still open and has a Resolution comment that is
#           current: it names the issue's newest PR or is newer than that PR's
#           creation, so an earlier slot's Resolution never passes. What a
#           slot worker checks before it reports, because only the orchestrator
#           closes a slot issue. `merged` and `pushed` look
#           at the PR or the SHA and never at the issue, so an open issue does
#           not fail them.
#   closed  the issue is closed and has a Resolution comment, per the closeout
#           convention. The orchestrator's last step after it closes; a worker
#           never runs it on its own issue.
#
#   pushed  a close with no PR (a trunk repo). The SHA is an
#           ancestor of the remote `main` (valid on trunk: a direct push is
#           never squashed); every workflow run triggered by a push of that
#           SHA concluded `success` (a skipped, pending or cancelled run, or
#           no run at all, fails; a commit carrying the skip-CI marker has no
#           run, and the message says so); and no later commit on `main`
#           says `This reverts commit <sha>`. The target is always
#           owner/repo@sha, 7 to 40 hex characters; `--repo` is not used.
#           Opt-in: VERIFY_CLAIM_SKIP_OK, workflow paths one per line, lets a
#           completed `skipped` run of exactly those workflows pass (at least
#           one other run must still succeed). Unset, every skip fails.
#           repo-readiness.sh point 4 sets it to the README guard's path,
#           whose web-flow push skip a PR-flow repo always shows.
#           An owner waiver on the SHA, in envs/wsl2/afk/trunk-waivers.txt
#           (TRUNK_WAIVERS_FILE overrides it), clears its red runs and is named
#           in the verdict, as scripts/trunk-health.sh judges it;
#           a run still queued or running is not waived, and neither is a revert
#           on main.
#
# Prints one line: ✅ and exit 0 when the claim holds, ❌ and the reason and
# exit 1 when it does not. Exit 2 is a usage error. Exit 3 is a failed gh read
# (rate limit, auth, network or 5xx, rather than a missing PR, issue or commit).
#
# Called on demand by the skills that take in subagent results, not from a
# hook: most subagents never claim a PR, and a hook would have to guess the
# target from free text.
set -uo pipefail
# The loop's own gh calls use its second token when there is one. The file
# belongs to agent-loop, so a checkout of this repo alone runs with the caller's own gh login.
# shellcheck source=/dev/null
[ ! -f "$(dirname "${BASH_SOURCE[0]}")/gh-loop-env.sh" ] || source "$(dirname "${BASH_SOURCE[0]}")/gh-loop-env.sh"
# shellcheck source=/dev/null
_HOOK_LOG_SH="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/hook-log.sh"
[ ! -f "$_HOOK_LOG_SH" ] || source "$_HOOK_LOG_SH"
if declare -F hook_log_now_ms >/dev/null 2>&1; then
  VERIFY_CLAIM_START_MS=$(hook_log_now_ms 2>/dev/null || echo 0)
else
  VERIFY_CLAIM_START_MS=0
fi

GH_BIN="${GH_BIN:-gh}"
PNPM_BIN="${PNPM_BIN:-pnpm}"
BATS_BIN="${BATS_BIN:-bats}"
PYTHON_BIN="${PYTHON_BIN:-python3}"
PYTEST_BIN="${PYTEST_BIN:-pytest}"
WORKTREE_ROOT="${VERIFY_CLAIM_WORKTREE_ROOT:-$HOME/.t3/worktrees}"
LOCK_FILE="${VERIFY_CLAIM_LOCK:-$HOME/.cache/verify-claim.lock}"
# `tests` bounds: the memory gate, the child's heap cap and
# worker count, and a wall-clock limit. Each is an env var so a host can tune it.
MIN_AVAIL_MB="${VERIFY_CLAIM_MIN_AVAIL_MB:-2000}"
MAX_PSI="${VERIFY_CLAIM_MAX_PSI:-10}"
WAIT_SECS="${VERIFY_CLAIM_WAIT_SECS:-600}"
POLL_SECS="${VERIFY_CLAIM_POLL_SECS:-15}"
NODE_HEAP_MB="${VERIFY_CLAIM_NODE_HEAP_MB:-1536}"
TEST_TIMEOUT_SECS="${VERIFY_CLAIM_TEST_TIMEOUT_SECS:-3600}"
MEMINFO_FILE="${VERIFY_CLAIM_MEMINFO:-/proc/meminfo}"
PSI_FILE="${VERIFY_CLAIM_PSI_FILE:-/proc/pressure/memory}"

usage() {
  hook_log_decision "verify-claim" "${CLAIM:-unknown}" "error" "usage_error" "${VERIFY_CLAIM_START_MS:-0}" 2>/dev/null || true
  sed -n 's/^#   verify-claim.sh/usage: verify-claim.sh/p' "${BASH_SOURCE[0]}" >&2
  exit 2
}

pass() {
  hook_log_decision "verify-claim" "${CLAIM:-unknown}" "allow" "pass" "${VERIFY_CLAIM_START_MS:-0}" 2>/dev/null || true
  echo "✅ $*"
  exit 0
}

fail() {
  hook_log_decision "verify-claim" "${CLAIM:-unknown}" "block" "fail" "${VERIFY_CLAIM_START_MS:-0}" 2>/dev/null || true
  echo "❌ $*"
  exit 1
}

read_fail() {
  hook_log_decision "verify-claim" "${CLAIM:-unknown}" "error" "read_error" "${VERIFY_CLAIM_START_MS:-0}" 2>/dev/null || true
  echo "❌ $*"
  exit 3
}

# First non-empty line of a command's stderr, for a reason that fits on the one line.
first_line() {
  awk 'NF { sub(/\r$/, ""); print; exit }' <<<"$1"
}

# Runs $GH_BIN with args, leaving stdout in GH_OUT, full stderr in GH_ERR and
# the first non-empty stderr line in GH_REASON. Returns gh's exit status.
gh_read() {
  local err rc=0
  err=$(mktemp)
  GH_OUT=$("$GH_BIN" "$@" 2>"$err") || rc=$?
  GH_ERR=$(cat "$err")
  GH_REASON=$(first_line "$GH_ERR")
  rm -f "$err"
  return "$rc"
}

# True when gh's stderr confirms the resource is missing rather than a refused
# or broken read (rate limit, auth, 5xx, network or empty stderr).
is_gh_not_found() {
  grep -qiE 'no pull requests? found|could not resolve to (a pullrequest|an issue)|no commit found for sha|http 404|^gh: not found' <<<"$1"
}

# Reports a failed gh read: exit 1 when gh confirmed the resource is missing,
# exit 3 when the read itself failed.
fail_or_read_fail() {
  local prefix="$1" missing_msg="$2" read_msg="$3"
  local suffix="${GH_REASON:+ ($GH_REASON)}"
  if is_gh_not_found "$GH_ERR"; then
    fail "${prefix}: ${missing_msg}${suffix}"
  fi
  read_fail "${prefix}: ${read_msg}${suffix}"
}

REPO_ARGS=()
if [ "${1:-}" = "--repo" ]; then
  [ -n "${2:-}" ] || usage
  REPO_ARGS=(--repo "$2")
  shift 2
fi

CLAIM="${1:-}"
[ $# -ge 2 ] || usage
shift

# Normalises a pr/merged/closed target into TARGET, moving the repo of an
# owner/repo#N shorthand into REPO_ARGS. Anything unrecognised exits 2; for
# `pr` only, a target with no # is taken as a branch name.
parse_target() {
  local claim="$1" target="$2"
  if [[ "$target" =~ ^https?://[^/]+/[^/]+/[^/]+/(pull|issues)/[0-9]+/?$ ]]; then
    TARGET="$target"
  elif [[ "$target" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)$ ]]; then
    if [ "${#REPO_ARGS[@]}" -gt 0 ] && [ "${REPO_ARGS[1]}" != "${BASH_REMATCH[1]}" ]; then
      unparseable "$claim" "$target" "it names ${BASH_REMATCH[1]} but --repo is ${REPO_ARGS[1]}"
    fi
    REPO_ARGS=(--repo "${BASH_REMATCH[1]}")
    TARGET="${BASH_REMATCH[2]}"
  elif [[ "$target" =~ ^#?([0-9]+)$ ]]; then
    TARGET="${BASH_REMATCH[1]}"
  elif [ "$claim" = "pr" ] && [[ "$target" != *"#"* ]] && [ -n "$target" ]; then
    TARGET="$target"
  else
    local forms="N, #N, owner/repo#N or a URL"
    [ "$claim" = "pr" ] && forms="N, #N, owner/repo#N, a URL or a branch"
    unparseable "$claim" "$target" "use ${forms}"
  fi
}

unparseable() {
  echo "❌ $1 $2: can't parse the target; $3"
  usage
}

claim_pr() {
  local target="$1" view number url head head_oid base slug ahead checks_json skip_ok_json not_green total
  gh_read pr view "$target" "${REPO_ARGS[@]}" --json number,url,state,headRefName,headRefOid,baseRefName \
    || fail_or_read_fail "pr ${target}" "no pull request found" "could not read pull request"
  view="$GH_OUT"
  number=$(jq -r '.number' <<<"$view")
  url=$(jq -r '.url' <<<"$view")
  head=$(jq -r '.headRefName' <<<"$view")
  head_oid=$(jq -r '.headRefOid' <<<"$view")
  base=$(jq -r '.baseRefName' <<<"$view")
  slug=$(sed -E 's#^https?://[^/]+/([^/]+/[^/]+)/pull/.*#\1#' <<<"$url")

  gh_read api "repos/${slug}/compare/${base}...${head_oid}" \
    || fail_or_read_fail "pr #${number}" "could not compare ${head} with ${base}" "could not compare ${head} with ${base}"
  ahead=$(jq -r '.ahead_by // empty' 2>/dev/null <<<"$GH_OUT")
  [[ "$ahead" =~ ^[0-9]+$ ]] || fail "pr #${number}: could not compare ${head} with ${base}"
  [ "$ahead" -gt 0 ] || fail "pr #${number}: ${head} has no commits ahead of ${base}"

  # gh exits non-zero when a check failed (1) or is pending (8) but still
  # prints the JSON, so the output is judged, not the exit status.
  gh_read pr checks "$number" --repo "$slug" --json name,bucket || true
  checks_json="$GH_OUT"
  if ! jq -e 'type == "array" and length > 0' >/dev/null 2>&1 <<<"$checks_json"; then
    if jq -e 'type == "array"' >/dev/null 2>&1 <<<"$checks_json" \
      || grep -qi 'no checks reported' <<<"$GH_ERR"; then
      fail "pr #${number}: no checks reported${GH_REASON:+ ($GH_REASON)}"
    fi
    read_fail "pr #${number}: could not read checks${GH_REASON:+ ($GH_REASON)}"
  fi
  # VERIFY_CLAIM_PR_SKIP_OK: check names (newline-separated) whose `skipping`
  # bucket is by design. Only a skipped check named here is green; a failed,
  # cancelled or pending check stays not green whatever the list says.
  skip_ok_json=$(jq -Rsc 'split("\n") | map(select(. != ""))' <<<"${VERIFY_CLAIM_PR_SKIP_OK:-}")
  not_green=$(jq -r --argjson ok "$skip_ok_json" '[.[] | select((.bucket == "pass") | not) | select((.bucket == "skipping" and (.name as $n | $ok | index($n))) | not) | "\(.name) (\(.bucket))"] | join(", ")' <<<"$checks_json")
  [ -z "$not_green" ] || fail "pr #${number}: check(s) not green: ${not_green}"
  total=$(jq 'length' <<<"$checks_json")
  pass "pr #${number}: ${ahead} commit(s) ahead of ${base}, ${total} check(s) passed"
}

claim_merged() {
  local target="$1" view state merged_at number
  gh_read pr view "$target" "${REPO_ARGS[@]}" --json number,state,mergedAt \
    || fail_or_read_fail "merged ${target}" "no pull request found" "could not read pull request"
  view="$GH_OUT"
  number=$(jq -r '.number' <<<"$view")
  state=$(jq -r '.state' <<<"$view")
  merged_at=$(jq -r '.mergedAt // empty' <<<"$view")
  [ "$state" = "MERGED" ] || fail "merged #${number}: state is ${state}, not MERGED"
  [ -n "$merged_at" ] || fail "merged #${number}: state is MERGED but no merge time is recorded"
  pass "merged #${number}: merged at ${merged_at}"
}

# Prints the machine's available memory in MB, or nothing when unreadable.
available_mb() {
  awk '/^MemAvailable:/ { printf "%d", $2 / 1024; exit }' "$MEMINFO_FILE" 2>/dev/null
}

# Prints `some avg60` of the memory pressure file, or nothing when the host has
# none (no PSI): then only available memory gates.
memory_pressure() {
  [ -r "$PSI_FILE" ] || return 0
  awk '$1 == "some" { for (i = 2; i <= NF; i++) if ($i ~ /^avg60=/) { sub(/^avg60=/, "", $i); print $i; exit } }' "$PSI_FILE" 2>/dev/null
}

# Why the host cannot take a test run right now, or nothing when it can.
memory_blocker() {
  local avail psi
  avail=$(available_mb)
  if [[ "$avail" =~ ^[0-9]+$ ]] && [ "$avail" -lt "$MIN_AVAIL_MB" ]; then
    echo "memory available ${avail} MB is under ${MIN_AVAIL_MB} MB (VERIFY_CLAIM_MIN_AVAIL_MB)"
    return
  fi
  psi=$(memory_pressure)
  if [[ "$psi" =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v v="$psi" -v m="$MAX_PSI" 'BEGIN { exit !(v > m) }'; then
    echo "memory pressure some avg60 ${psi} is over ${MAX_PSI} (VERIFY_CLAIM_MAX_PSI)"
  fi
}

# Waits up to WAIT_SECS for the host to have room, then fails the claim without
# starting anything. Runs under the lock, so a queued caller checks after its turn.
wait_for_memory() {
  local short="$1" deadline=$((SECONDS + WAIT_SECS)) blocker announced=0
  while :; do
    blocker=$(memory_blocker)
    [ -z "$blocker" ] && return 0
    if [ "$SECONDS" -ge "$deadline" ]; then
      fail "tests ${short}: not started, ${blocker}; waited ${WAIT_SECS}s (VERIFY_CLAIM_WAIT_SECS). Free memory and run it again"
    fi
    if [ "$announced" -eq 0 ]; then
      echo "waiting for memory: ${blocker}" >&2
      announced=1
    fi
    sleep "$POLL_SECS"
  done
}

# Prints the runner for the commit: the repo's declared local gate first, then
# the package.json test script, a bats suite, and Python tests. Nothing when none.
detect_runner() {
  local repo="$1" sha="$2" files script
  files=$(git -C "$repo" ls-tree -r --name-only "$sha" 2>/dev/null)
  if grep -qx 'scripts/check\.sh' <<<"$files"; then
    echo check
    return
  fi
  script=$(git -C "$repo" show "${sha}:package.json" 2>/dev/null | jq -r '.scripts.test // empty' 2>/dev/null)
  if [ -n "$script" ]; then
    echo pnpm
  elif grep -q '^tests/.*\.bats$' <<<"$files"; then
    echo bats
  elif grep -qE '^tests/(.*/)?test[^/]*\.py$' <<<"$files"; then
    if grep -qxE 'pytest\.ini|pyproject\.toml' <<<"$files"; then
      echo pytest
    else
      echo unittest
    fi
  fi
}

claim_tests() {
  local repo="$1" ref="${2:-}" sha short worktree script status runner label
  [ -n "$ref" ] || usage
  sha=$(git -C "$repo" rev-parse --verify --quiet "${ref}^{commit}" 2>/dev/null) \
    || fail "tests ${ref}: not a commit in ${repo}"
  short="${sha:0:12}"

  runner=$(detect_runner "$repo" "$sha")
  case "$runner" in
    check) label="scripts/check.sh" ;;
    pnpm) label="pnpm test" ;;
    bats) label="bats tests/" ;;
    pytest) label="pytest" ;;
    unittest) label="python3 -m unittest discover tests" ;;
    *) fail "tests ${short}: no test runner detected (looked for scripts/check.sh, a package.json test script, tests/*.bats, Python tests)" ;;
  esac

  mkdir -p "$(dirname "$LOCK_FILE")"
  exec 9>"$LOCK_FILE"
  flock 9
  wait_for_memory "$short"

  worktree="${WORKTREE_ROOT}/$(basename "$(git -C "$repo" rev-parse --show-toplevel)")/verify-claim-${short}-$$"
  mkdir -p "$(dirname "$worktree")"
  git -C "$repo" worktree add --quiet --detach "$worktree" "$sha" >/dev/null 2>&1 \
    || fail "tests ${short}: could not create a worktree at ${worktree}"
  # shellcheck disable=SC2064  # expand now: the trap must remove this run's worktree
  trap "git -C '$repo' worktree remove --force '$worktree' >/dev/null 2>&1" EXIT

  # One workspace package and one vitest worker at a time, heap capped: the
  # claim still runs the whole suite, only serially. Both spellings of the pnpm
  # setting are set, as pnpm versions read either prefix.
  export NODE_OPTIONS="${NODE_OPTIONS:+${NODE_OPTIONS} }--max-old-space-size=${NODE_HEAP_MB}"
  export npm_config_workspace_concurrency=1 pnpm_config_workspace_concurrency=1
  export VITEST_MAX_WORKERS=1 VITEST_MAX_THREADS=1 VITEST_MAX_FORKS=1

  if [ "$runner" = pnpm ]; then
    if ! (builtin cd "$worktree" && CI=true "$PNPM_BIN" install --frozen-lockfile >&2); then
      fail "tests ${short}: pnpm install --frozen-lockfile failed"
    fi
    (builtin cd "$worktree" && timeout --kill-after=30 "${TEST_TIMEOUT_SECS}s" "$PNPM_BIN" test >&2)
  else
    local -a command
    case "$runner" in
      check) command=(bash scripts/check.sh) ;;
      pytest) command=("$PYTEST_BIN") ;;
      unittest) command=("$PYTHON_BIN" -m unittest discover tests) ;;
      *) command=("$BATS_BIN" tests/) ;;
    esac
    (builtin cd "$worktree" && timeout --kill-after=30 "${TEST_TIMEOUT_SECS}s" "${command[@]}" >&2)
  fi
  status=$?
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    fail "tests ${short}: ${label} timed out after ${TEST_TIMEOUT_SECS}s and was killed (VERIFY_CLAIM_TEST_TIMEOUT_SECS)"
  fi
  [ "$status" -eq 0 ] || fail "tests ${short}: ${label} exited ${status}"
  pass "tests ${short}: ${label} passed"
}

# A Resolution comment: a heading or bold label, or a line that starts with the word.
RESOLUTION_COMMENT='(^|\n)\s*(#+\s*|\*\*)?Resolution\b'

claim_resolution() {
  local target="$1" view number state
  gh_read issue view "$target" "${REPO_ARGS[@]}" --json number,state,comments \
    || fail_or_read_fail "resolution ${target}" "no issue found" "could not read issue"
  view="$GH_OUT"
  number=$(jq -r '.number' <<<"$view")
  state=$(jq -r '.state' <<<"$view")
  [ "$state" = "OPEN" ] || fail "resolution #${number}: state is ${state}, a worker leaves the issue open for the orchestrator"
  jq -e --arg re "$RESOLUTION_COMMENT" '[.comments[].body | test($re; "i")] | any' >/dev/null <<<"$view" \
    || fail "resolution #${number}: no Resolution comment on the issue"

  # A Resolution from an earlier slot must not pass for this one. The issue's
  # newest PR is the slot's PR; the newest Resolution must name it or be newer than it.
  gh_read pr list "${REPO_ARGS[@]}" --search "Refs #${number}" --state all --json number,url,createdAt \
    || read_fail "resolution #${number}: could not list the PRs that reference it${GH_REASON:+ ($GH_REASON)}"
  latest_pr=$(jq -c 'if length == 0 then empty else max_by(.createdAt) end' <<<"${GH_OUT:-[]}")
  if [ -n "$latest_pr" ]; then
    stale=$(jq -r --arg re "$RESOLUTION_COMMENT" --argjson pr "$latest_pr" '
      [.comments[] | select(.body | test($re; "i"))] | max_by(.createdAt) as $res
      | if ($res.body | test("#\($pr.number)\\b") or contains($pr.url)) or ($res.createdAt >= $pr.createdAt)
        then empty else "\($pr.number)" end' <<<"$view")
    [ -z "$stale" ] || fail "resolution #${number}: the latest Resolution comment is older than PR #${stale} and does not name it"
  fi
  pass "resolution #${number}: open, with a Resolution comment"
}

claim_closed() {
  local target="$1" view number state
  gh_read issue view "$target" "${REPO_ARGS[@]}" --json number,state,comments \
    || fail_or_read_fail "closed ${target}" "no issue found" "could not read issue"
  view="$GH_OUT"
  number=$(jq -r '.number' <<<"$view")
  state=$(jq -r '.state' <<<"$view")
  [ "$state" = "CLOSED" ] || fail "closed #${number}: state is ${state}"
  jq -e '[.comments[].body | test("(^|\\n)\\s*(#+\\s*|\\*\\*)?Resolution\\b"; "i")] | any' >/dev/null <<<"$view" \
    || fail "closed #${number}: closed without a Resolution comment"
  pass "closed #${number}: closed, with a Resolution comment"
}

# Everything the claim needs comes from three read-only API calls: the compare
# of the SHA against main (ancestry plus the commits after it), the push-event
# runs for the SHA, and, only when there is no run, the commit's own message.
claim_pushed() {
  local target="$1" slug sha short compare_json relation total returned
  local revert_by runs_json run_count not_green message skip_ok_json skipped_ok
  if [[ "$target" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)@([0-9a-fA-F]{7,40})$ ]]; then
    slug="${BASH_REMATCH[1]}"
    sha=$(tr 'A-F' 'a-f' <<<"${BASH_REMATCH[2]}")
  else
    unparseable pushed "$target" "use owner/repo@sha, with a 7 to 40 character hex sha"
  fi
  short="${sha:0:12}"

  # The runs lookup compares head_sha exactly, so a short SHA never matches.
  if [ "${#sha}" -lt 40 ]; then
    gh_read api "repos/${slug}/commits/${sha}" \
      || fail_or_read_fail "pushed ${slug}@${short}" \
        "could not resolve the SHA in ${slug} to a full commit SHA" \
        "could not resolve the SHA in ${slug} to a full commit SHA"
    sha=$(jq -r '.sha // empty' 2>/dev/null <<<"$GH_OUT")
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] \
      || fail "pushed ${slug}@${short}: could not resolve the SHA in ${slug} to a full commit SHA"
  fi

  gh_read api "repos/${slug}/compare/${sha}...main" \
    || fail_or_read_fail "pushed ${slug}@${short}" \
      "could not compare with main (is the SHA pushed to ${slug}?)" \
      "could not compare with main"
  compare_json="$GH_OUT"
  if ! jq -e 'type == "object" and has("status")' >/dev/null 2>&1 <<<"$compare_json"; then
    fail "pushed ${slug}@${short}: could not compare with main (is the SHA pushed to ${slug}?)"
  fi
  relation=$(jq -r '.status' <<<"$compare_json")
  case "$relation" in
    ahead | identical) ;;
    *) fail "pushed ${slug}@${short}: not an ancestor of main (compare says ${relation})" ;;
  esac

  total=$(jq -r '.total_commits // .ahead_by // 0' <<<"$compare_json")
  returned=$(jq -r '(.commits // []) | length' <<<"$compare_json")
  [ "$returned" -ge "$total" ] \
    || fail "pushed ${slug}@${short}: could not read all ${total} commits after it (the API returned ${returned}), so a revert can't be ruled out"

  gh_read api "repos/${slug}/actions/runs?head_sha=${sha}&event=push&per_page=100" \
    || fail_or_read_fail "pushed ${slug}@${short}" \
      "could not read the workflow runs" \
      "could not read the workflow runs"
  runs_json="$GH_OUT"
  jq -e 'type == "object" and (.workflow_runs | type == "array")' >/dev/null 2>&1 <<<"$runs_json" \
    || fail "pushed ${slug}@${short}: could not read the workflow runs"
  run_count=$(jq '.workflow_runs | length' <<<"$runs_json")
  if [ "$run_count" -eq 0 ]; then
    if gh_read api "repos/${slug}/commits/${sha}"; then
      message=$(jq -r '.commit.message // empty' 2>/dev/null <<<"$GH_OUT")
    elif is_gh_not_found "$GH_ERR"; then
      message=""
    else
      read_fail "pushed ${slug}@${short}: could not read commit message${GH_REASON:+ ($GH_REASON)}"
    fi
    if grep -qiE '\[(skip ci|ci skip|no ci|skip actions|actions skip)\]|skip-checks: *true' <<<"$message"; then
      fail "pushed ${slug}@${short}: no push-triggered run: the commit message carries the skip-CI marker, so CI never ran on it"
    fi
    fail "pushed ${slug}@${short}: no push-triggered run for this SHA"
  fi
  # VERIFY_CLAIM_SKIP_OK: workflow paths (newline-separated) whose completed-but-skipped
  # run does not count against the claim; every other run must still succeed.
  skip_ok_json=$(jq -Rsc 'split("\n") | map(select(. != ""))' <<<"${VERIFY_CLAIM_SKIP_OK:-}")
  skipped_ok=$(jq -r --argjson ok "$skip_ok_json" '[.workflow_runs[]
    | select(.status == "completed" and .conclusion == "skipped" and ((.path // "") as $p | $ok | index($p)))
    | .name] | join(", ")' <<<"$runs_json")
  not_green=$(jq -r --argjson ok "$skip_ok_json" '[.workflow_runs[]
    | select((.status == "completed" and .conclusion == "skipped" and ((.path // "") as $p | $ok | index($p))) | not)
    | select(.status != "completed" or .conclusion != "success")
    | "\(.name) (\(if .status != "completed" then .status else .conclusion end))"] | join(", ")' <<<"$runs_json")
  # An owner waiver on the SHA clears its red runs, as scripts/trunk-health.sh judges it
  #: the waiver line is named in the verdict close-verify.sh prints. A run still
  # queued or running is not waived, and a revert on main is not either.
  waiver=""
  if [ -n "$not_green" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/waivers-lib.sh" ] \
    && [ "$(jq '[.workflow_runs[] | select(.status != "completed")] | length' <<<"$runs_json")" -eq 0 ]; then
    # shellcheck source=/dev/null
    source "$(dirname "${BASH_SOURCE[0]}")/waivers-lib.sh"
    waivers_load verify-claim "$slug"
    waiver=$(waiver_for "$sha") || waiver=""
  fi
  [ -z "$not_green" ] || [ -n "$waiver" ] || fail "pushed ${slug}@${short}: run(s) not green: ${not_green}"
  if [ -z "$waiver" ]; then
    run_count=$(jq '[.workflow_runs[] | select(.conclusion == "success")] | length' <<<"$runs_json")
    [ "$run_count" -gt 0 ] || fail "pushed ${slug}@${short}: no push run succeeded (only skipped: ${skipped_ok})"
  fi

  revert_by=$(jq -r --arg sha "$sha" '[.commits[]?
    | select([(.commit.message // "") | scan("This reverts commit ([0-9a-fA-F]{7,40})") | .[0] | ascii_downcase
        | . as $reverted | ($sha | startswith($reverted)) or ($reverted | startswith($sha))] | any)
    | .sha[0:12]] | first // empty' <<<"$compare_json")
  [ -z "$revert_by" ] || fail "pushed ${slug}@${short}: reverted on main by ${revert_by}"

  if [ -n "$waiver" ]; then
    pass "pushed ${slug}@${short}: on main, run(s) not green (${not_green}) waived by the owner (${waiver}), no revert"
  fi
  pass "pushed ${slug}@${short}: on main, ${run_count} push run(s) succeeded, no revert"
}

TARGET=""
case "$CLAIM" in
  pr | merged | resolution | closed) parse_target "$CLAIM" "$1" ;;
esac

case "$CLAIM" in
  pr) claim_pr "$TARGET" ;;
  merged) claim_merged "$TARGET" ;;
  tests) claim_tests "$@" ;;
  resolution) claim_resolution "$TARGET" ;;
  closed) claim_closed "$TARGET" ;;
  pushed) claim_pushed "$1" ;;
  *) usage ;;
esac
