load test_helper.bash

# hooks/merge-gate.py: a Bash PreToolUse hook. It blocks `gh pr merge`
# unless the command says --rebase and every check on the PR head SHA concluded success or
# skipped, and blocks a force-push to main or deploy (and any plain force). A
# --force-with-lease to any other branch stays allowed. gh is a stub that answers
# `pr view` from $GH_PR_JSON and fails when it is unset.

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
  HOOK="$REPO_ROOT/hooks/merge-gate.py"
  REPO="$HOME/work/repo"
  mkdir -p "$REPO" "$HOME/bin"
  git -C "$REPO" init -q -b main
  echo hello >"$REPO/README.md"
  git -C "$REPO" add README.md
  git -C "$REPO" commit -q -m init
  git -C "$REPO" switch -q -c feat/x
  cat >"$HOME/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_CALLS:-/dev/null}"
[ -n "${GH_PR_JSON:-}" ] || exit 1
printf '%s' "$GH_PR_JSON"
SH
  chmod +x "$HOME/bin/gh"
  export PATH="$HOME/bin:$PATH"
  export GH_CALLS="$HOME/gh-calls"
  export MERGE_GATE_MERGE_COMMIT_REPO=acme/vault
}

teardown() {
  teardown_fake_home
}

# gate <command> [cwd]: the hook's verdict on a Bash command run in cwd (default: the repo on feat/x)
gate() {
  local payload
  payload="$(jq -nc --arg command "$1" --arg cwd "${2:-$REPO}" \
    '{tool_name:"Bash", cwd:$cwd, tool_input:{command:$command}}')"
  run python3 "$HOOK" <<<"$payload"
}

blocked() {
  [ "$status" -eq 2 ] || { echo "status=$status output=$output" >&2; return 1; }
  [[ "$output" == *"merge-gate"* ]]
}

allowed() {
  [ "$status" -eq 0 ] || { echo "status=$status output=$output" >&2; return 1; }
  [ -z "$output" ]
}

# checks <json array of rollup entries>: a PR whose head carries those checks
checks() {
  GH_PR_JSON="$(jq -nc --argjson rollup "$1" '{headRefOid:"abc123", statusCheckRollup:$rollup}')"
  export GH_PR_JSON
}

GREEN='[{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"docs","status":"COMPLETED","conclusion":"SKIPPED"},{"__typename":"StatusContext","context":"ci/legacy","state":"SUCCESS"}]'

# --- gh pr merge: the checks ------------------------------------------------

@test "every check success or skipped, with --rebase, is allowed" {
  checks "$GREEN"
  gate 'gh pr merge 12 --rebase --delete-branch'
  allowed
}

@test "the lookup names the PR, the repo and the head SHA fields" {
  checks "$GREEN"
  gate 'gh pr merge 12 -R acme/widgets --rebase'
  allowed
  grep -qF 'pr view 12' "$GH_CALLS"
  grep -qF -- '-R acme/widgets' "$GH_CALLS"
  grep -qF 'headRefOid' "$GH_CALLS"
  grep -qF 'statusCheckRollup' "$GH_CALLS"
}

@test "a PR URL or a bare merge of the current branch's PR is looked up the same way" {
  checks "$GREEN"
  gate 'gh pr merge https://github.com/acme/widgets/pull/12 --rebase'
  allowed
  gate 'gh pr merge --rebase'
  allowed
}

@test "a failed check blocks, naming it" {
  checks '[{"__typename":"CheckRun","name":"bats","status":"COMPLETED","conclusion":"FAILURE"}]'
  gate 'gh pr merge 12 --rebase'
  blocked
  [[ "$output" == *"bats"* ]]
  [[ "$output" == *"FAILURE"* ]]
}

@test "a queued, waiting or in-progress check blocks" {
  for state in QUEUED WAITING IN_PROGRESS PENDING REQUESTED; do
    checks "$(jq -nc --arg s "$state" '[{"__typename":"CheckRun","name":"slow","status":$s,"conclusion":""}]')"
    gate 'gh pr merge 12 --rebase'
    blocked
    [[ "$output" == *"slow"* ]]
  done
}

@test "one red or pending check among green ones blocks" {
  checks '[{"__typename":"CheckRun","name":"a","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"b","status":"IN_PROGRESS","conclusion":""}]'
  gate 'gh pr merge 12 --rebase'
  blocked
}

@test "cancelled, timed out, neutral and action-required conclusions block" {
  for conclusion in CANCELLED TIMED_OUT NEUTRAL ACTION_REQUIRED STALE STARTUP_FAILURE; do
    checks "$(jq -nc --arg c "$conclusion" '[{"__typename":"CheckRun","name":"j","status":"COMPLETED","conclusion":$c}]')"
    gate 'gh pr merge 12 --rebase'
    blocked
  done
}

# run <name> <status> <conclusion> <started> <completed> [workflow]: one CheckRun entry
run_entry() {
  jq -nc --arg n "$1" --arg s "$2" --arg c "$3" --arg st "$4" --arg co "$5" --arg w "${6:-Light checks}" \
    '{__typename:"CheckRun", name:$n, workflowName:$w, status:$s, conclusion:$c, startedAt:$st, completedAt:$co}'
}

@test "a cancelled run followed by a later success of the same check is allowed" {
  checks "$(jq -nc \
    --argjson a "$(run_entry 'README guard' COMPLETED CANCELLED 2026-11-29T23:16:15Z 2026-11-29T23:16:16Z)" \
    --argjson b "$(run_entry 'README guard' COMPLETED CANCELLED 2026-11-29T23:16:16Z 2026-11-29T23:16:17Z)" \
    --argjson c "$(run_entry 'README guard' COMPLETED SUCCESS 2026-11-29T23:16:17Z 2026-11-29T23:16:21Z)" \
    '[$a,$b,$c]')"
  gate 'gh pr merge 12 --rebase'
  allowed
}

@test "a cancelled run with no later success of the same check still blocks" {
  checks "$(jq -nc \
    --argjson a "$(run_entry 'README guard' COMPLETED CANCELLED 2026-11-29T23:16:15Z 2026-11-29T23:16:16Z)" \
    '[$a]')"
  gate 'gh pr merge 12 --rebase'
  blocked
  [[ "$output" == *"README guard"* ]]
  [[ "$output" == *"CANCELLED"* ]]
}

@test "a success that came before the cancelled run does not settle it" {
  checks "$(jq -nc \
    --argjson a "$(run_entry 'README guard' COMPLETED SUCCESS 2026-11-29T23:10:00Z 2026-11-29T23:10:05Z)" \
    --argjson b "$(run_entry 'README guard' COMPLETED CANCELLED 2026-11-29T23:16:15Z 2026-11-29T23:16:16Z)" \
    '[$a,$b]')"
  gate 'gh pr merge 12 --rebase'
  blocked
}

@test "a later success of a different check, or the same name in another workflow, does not settle a cancelled run" {
  checks "$(jq -nc \
    --argjson a "$(run_entry 'README guard' COMPLETED CANCELLED 2026-11-29T23:16:15Z 2026-11-29T23:16:16Z)" \
    --argjson b "$(run_entry 'lint' COMPLETED SUCCESS 2026-11-29T23:16:17Z 2026-11-29T23:16:21Z)" \
    '[$a,$b]')"
  gate 'gh pr merge 12 --rebase'
  blocked
  checks "$(jq -nc \
    --argjson a "$(run_entry 'guard' COMPLETED CANCELLED 2026-11-29T23:16:15Z 2026-11-29T23:16:16Z 'Light checks')" \
    --argjson b "$(run_entry 'guard' COMPLETED SUCCESS 2026-11-29T23:16:17Z 2026-11-29T23:16:21Z 'Lint')" \
    '[$a,$b]')"
  gate 'gh pr merge 12 --rebase'
  blocked
}

@test "a later failure or a later cancel after a success keeps blocking" {
  checks "$(jq -nc \
    --argjson a "$(run_entry 'bats' COMPLETED CANCELLED 2026-11-29T23:16:15Z 2026-11-29T23:16:16Z)" \
    --argjson b "$(run_entry 'bats' COMPLETED FAILURE 2026-11-29T23:16:17Z 2026-11-29T23:16:21Z)" \
    '[$a,$b]')"
  gate 'gh pr merge 12 --rebase'
  blocked
  [[ "$output" == *"FAILURE"* ]]
}

@test "a failed Bats run is not settled by a later success of the same check name" {
  checks "$(jq -nc \
    --argjson a "$(run_entry 'bats' COMPLETED FAILURE 2026-12-07T05:49:30Z 2026-12-07T05:50:02Z)" \
    --argjson b "$(run_entry 'bats' COMPLETED SUCCESS 2026-12-07T05:58:27Z 2026-12-07T05:58:35Z)" \
    '[$a,$b]')"
  gate 'gh pr merge 2074 --rebase'
  blocked
  [[ "$output" == *"FAILURE"* ]]
}

@test "a cancelled run with no timestamps is not settled by a success" {
  checks '[{"__typename":"CheckRun","name":"j","status":"COMPLETED","conclusion":"CANCELLED"},{"__typename":"CheckRun","name":"j","status":"COMPLETED","conclusion":"SUCCESS"}]'
  gate 'gh pr merge 12 --rebase'
  blocked
}

@test "only a cancelled conclusion is settled by a later success: a timed-out run still blocks" {
  checks "$(jq -nc \
    --argjson a "$(run_entry 'j' COMPLETED TIMED_OUT 2026-11-29T23:16:15Z 2026-11-29T23:16:16Z)" \
    --argjson b "$(run_entry 'j' COMPLETED SUCCESS 2026-11-29T23:16:17Z 2026-11-29T23:16:21Z)" \
    '[$a,$b]')"
  gate 'gh pr merge 12 --rebase'
  blocked
}

@test "a commit status that is pending, failed or errored blocks" {
  for state in PENDING FAILURE ERROR EXPECTED; do
    checks "$(jq -nc --arg s "$state" '[{"__typename":"StatusContext","context":"ci/legacy","state":$s}]')"
    gate 'gh pr merge 12 --rebase'
    blocked
    [[ "$output" == *"ci/legacy"* ]]
  done
}

@test "a PR with no checks yet blocks: checks that have not registered are not green" {
  checks '[]'
  gate 'gh pr merge 12 --rebase'
  blocked
  [[ "$output" == *"no checks"* ]]
}

@test "a conflicting PR blocks even when checks are green" {
  GH_PR_JSON="$(jq -nc --argjson rollup "$GREEN" '{headRefOid:"abc123", statusCheckRollup:$rollup, mergeable:"CONFLICTING", mergeStateStatus:"DIRTY", state:"OPEN"}')"
  export GH_PR_JSON
  gate 'gh pr merge 12 --rebase'
  blocked
  [[ "$output" == *"conflict"* ]]
}

@test "a closed or already-merged PR blocks" {
  GH_PR_JSON="$(jq -nc --argjson rollup "$GREEN" '{headRefOid:"abc123", statusCheckRollup:$rollup, mergeable:"MERGEABLE", state:"CLOSED"}')"
  export GH_PR_JSON
  gate 'gh pr merge 12 --rebase'
  blocked
  [[ "$output" == *"CLOSED"* ]]
}

@test "--check-merge mode prints headRefOid on pass and exits 1 on violation" {
  checks "$GREEN"
  run python3 "$HOOK" --check-merge --cwd "$REPO" -- 12 --rebase --delete-branch
  [ "$status" -eq 0 ]
  [ "$output" = "abc123" ]

  checks '[{"__typename":"CheckRun","name":"bats","status":"COMPLETED","conclusion":"FAILURE"}]'
  run python3 "$HOOK" --check-merge --cwd "$REPO" -- 12 --rebase --delete-branch
  [ "$status" -eq 1 ]
  [[ "$output" == *"merge-gate"* ]]
}

@test "a gh that fails, or returns something unreadable, blocks (fail closed)" {
  unset GH_PR_JSON
  gate 'gh pr merge 12 --rebase'
  blocked
  export GH_PR_JSON='not json'
  gate 'gh pr merge 12 --rebase'
  blocked
  export GH_PR_JSON='{"headRefOid":"abc"}'
  gate 'gh pr merge 12 --rebase'
  blocked
}

# --- gh pr merge: the method ------------------------------------------------

@test "merge without --rebase blocks, even with green checks" {
  checks "$GREEN"
  gate 'gh pr merge 12'
  blocked
  [[ "$output" == *"--rebase"* ]]
  gate 'gh pr merge 12 --squash --delete-branch'
  blocked
  gate 'gh pr merge 12 --merge'
  blocked
  gate 'gh pr merge 12 -s'
  blocked
}

@test "gh pr merge --help and -h are read-only and allowed, with no PR lookup" {
  unset GH_PR_JSON
  gate 'gh pr merge --help'
  allowed
  gate 'gh pr merge -h'
  allowed
  [ ! -e "$GH_CALLS" ]
}

@test "a help flag anywhere in gh pr merge makes it read-only, as gh does" {
  unset GH_PR_JSON
  gate 'gh pr merge 12 --help'
  allowed
  gate 'gh pr merge 12 --squash -h'
  allowed
  gate 'gh pr merge -rh'
  allowed
}

@test "a -h that is the value of a flag is not a help flag" {
  checks "$GREEN"
  gate 'gh pr merge 12 -R h --rebase'
  allowed
  gate 'gh pr merge 12 -Rh --squash'
  blocked
  [[ "$output" == *"--rebase"* ]]
}

@test "the short -r and a cluster such as -rd count as --rebase" {
  checks "$GREEN"
  gate 'gh pr merge 12 -r'
  allowed
  gate 'gh pr merge 12 -rd'
  allowed
}

# context_pr <rollup> [branch] [url] [extra_json]: a PR fixture with headRefName and url
context_pr() {
  local rollup="$1"
  local branch="${2:-memory-consolidation}"
  local url="${3:-https://github.com/acme/vault/pull/1}"
  local extra="${4-}"
  [ -n "$extra" ] || extra='{}'
  GH_PR_JSON="$(jq -nc \
    --argjson rollup "$rollup" \
    --arg branch "$branch" \
    --arg url "$url" \
    --argjson extra "$extra" \
    '{headRefOid:"abc123", headRefName:$branch, url:$url, isCrossRepository:false, statusCheckRollup:$rollup, mergeable:"MERGEABLE", mergeStateStatus:"CLEAN", state:"OPEN"} + $extra')"
  export GH_PR_JSON
}

@test "memory-consolidation in the configured repo is allowed with --merge or -m when checks are green" {
  context_pr "$GREEN"
  gate 'gh pr merge 1 -R acme/vault --merge'
  allowed
  grep -qF 'headRefName' "$GH_CALLS"
  grep -qF 'url' "$GH_CALLS"
  gate 'gh pr merge 1 -R acme/vault -m'
  allowed
  gate 'gh pr merge https://github.com/acme/vault/pull/1 --merge'
  allowed
}

@test "with no MERGE_GATE_MERGE_COMMIT_REPO there is no --merge exception at all" {
  unset MERGE_GATE_MERGE_COMMIT_REPO
  context_pr "$GREEN"
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked
  [[ "$output" == *"--rebase"* ]]
}

@test "an assignment inside the command does not set the exception: only the hook's own environment does" {
  unset MERGE_GATE_MERGE_COMMIT_REPO
  context_pr "$GREEN"
  gate 'MERGE_GATE_MERGE_COMMIT_REPO=acme/vault gh pr merge 1 -R acme/vault --merge'
  blocked
  [[ "$output" == *"--rebase"* ]]
}

@test "memory-consolidation --merge still requires green checks, OPEN state, no conflicts, and no bypass flags" {
  context_pr '[{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"FAILURE"}]'
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked
  [[ "$output" == *"FAILURE"* ]]

  context_pr '[{"__typename":"CheckRun","name":"lint","status":"IN_PROGRESS","conclusion":""}]'
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked

  context_pr '[]'
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked
  [[ "$output" == *"no checks"* ]]

  context_pr "$GREEN" "memory-consolidation" "https://github.com/acme/vault/pull/1" '{"mergeable":"CONFLICTING","mergeStateStatus":"DIRTY"}'
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked
  [[ "$output" == *"conflict"* ]]

  context_pr "$GREEN" "memory-consolidation" "https://github.com/acme/vault/pull/1" '{"state":"CLOSED"}'
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked
  [[ "$output" == *"CLOSED"* ]]

  context_pr "$GREEN"
  gate 'gh pr merge 1 -R acme/vault --merge --admin'
  blocked
  gate 'gh pr merge 1 -R acme/vault --merge --auto'
  blocked
}

@test "memory-consolidation --merge blocks --delete-branch and -d (branch is never deleted)" {
  context_pr "$GREEN"
  gate 'gh pr merge 1 -R acme/vault --merge --delete-branch'
  blocked
  [[ "$output" == *"never deleted"* ]]
  gate 'gh pr merge 1 -R acme/vault -md'
  blocked
  [[ "$output" == *"never deleted"* ]]
}

@test "--merge on any other branch in acme/vault blocks even with green checks" {
  for branch in feat/x inbox-ingest memory-consolidation-promotions memory-consolidation-2 main; do
    context_pr "$GREEN" "$branch" "https://github.com/acme/vault/pull/1"
    gate 'gh pr merge 1 -R acme/vault --merge'
    blocked
    [[ "$output" == *"--rebase"* ]]
  done
}

@test "--merge on memory-consolidation in any other repo or a cross-repo fork blocks" {
  for url in \
    "https://github.com/acme-hl/vault/pull/1" \
    "https://github.com/acme/tools/pull/1" \
    "https://github.com/other/vault/pull/1" \
    "https://evil.example/acme/vault/pull/1"; do
    context_pr "$GREEN" "memory-consolidation" "$url"
    gate 'gh pr merge 1 -R acme/vault --merge'
    blocked
    [[ "$output" == *"--rebase"* ]]
  done

  context_pr "$GREEN" "memory-consolidation" "https://github.com/acme/vault/pull/1" '{"isCrossRepository":true}'
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked
  [[ "$output" == *"--rebase"* ]]
}

@test "--merge fails closed on lookup error, missing metadata, or mixed method flags" {
  unset GH_PR_JSON
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked

  export GH_PR_JSON='not json'
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked

  export GH_PR_JSON="$(jq -nc --argjson rollup "$GREEN" '{headRefOid:"abc123", headRefName:"memory-consolidation", statusCheckRollup:$rollup}')"
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked

  export GH_PR_JSON="$(jq -nc --argjson rollup "$GREEN" '{headRefOid:"abc123", url:"https://github.com/acme/vault/pull/1", statusCheckRollup:$rollup}')"
  gate 'gh pr merge 1 -R acme/vault --merge'
  blocked

  context_pr "$GREEN"
  gate 'gh pr merge 1 -R acme/vault --merge --rebase'
  blocked
  gate 'gh pr merge 1 -R acme/vault --merge --squash'
  blocked
}

@test "--admin and --auto bypass the check gate, so they block" {
  checks "$GREEN"
  gate 'gh pr merge 12 --rebase --admin'
  blocked
  gate 'gh pr merge 12 --rebase --auto'
  blocked
}

@test "a merge through the REST API blocks: it would skip the gate" {
  checks "$GREEN"
  gate 'gh api -X PUT repos/acme/widgets/pulls/12/merge -f merge_method=rebase'
  blocked
  gate 'gh api repos/acme/widgets/pulls/12/merge --method PUT'
  blocked
}

# --- gh pr merge: the parser ------------------------------------------------

@test "the merge is found after other commands and env assignments" {
  checks '[{"__typename":"CheckRun","name":"bats","status":"COMPLETED","conclusion":"FAILURE"}]'
  gate 'echo ok && gh pr merge 12 --rebase'
  blocked
  gate 'FOO=1 gh pr merge 12 --rebase'
  blocked
  gate 'git status; gh pr merge 12 --rebase'
  blocked
}

@test "text that merely mentions a merge or a force-push is data" {
  unset GH_PR_JSON
  gate "echo 'gh pr merge 12 --squash'"
  allowed
  gate "gh issue comment 5 --body 'never git push --force origin main'"
  allowed
  gate 'gh pr view 12 --json state'
  allowed
  gate 'gh pr list --state merged'
  allowed
}

@test "a non-Bash tool call and an empty command are allowed; non-JSON input blocks" {
  run python3 "$HOOK" <<<'{"tool_name":"Read","tool_input":{"file_path":"/x"}}'
  allowed
  gate '   '
  allowed
  run python3 "$HOOK" <<<'not json'
  [ "$status" -eq 2 ]
}

# --- git push: force to main or deploy --------------------------------------

@test "a force of any kind to main or deploy blocks" {
  for flag in --force -f --force-with-lease --force-with-lease=feat/x:abc123 --force-if-includes; do
    gate "git push $flag origin main"
    blocked
    gate "git push $flag origin deploy"
    blocked
    gate "git push origin main $flag"
    blocked
  done
}

@test "a block names the branch and says what to do instead" {
  gate 'git push --force origin main'
  blocked
  [[ "$output" == *"main"* ]]
  [[ "$output" == *"revert"* ]]
}

@test "a refspec that lands on main or deploy blocks, whatever its source" {
  gate 'git push --force-with-lease origin HEAD:main'
  blocked
  gate 'git push --force-with-lease origin feat/x:deploy'
  blocked
  gate 'git push --force-with-lease origin HEAD:refs/heads/main'
  blocked
  gate 'git push -f origin +main'
  blocked
}

@test "a leading + is a force: it blocks on main and deploy, and as a plain force elsewhere" {
  gate 'git push origin +HEAD:main'
  blocked
  gate 'git push origin +feat/x'
  blocked
}

@test "a combined short flag that includes f is a force" {
  gate 'git push -fu origin main'
  blocked
  gate 'git push -uf origin main'
  blocked
}

@test "--all and --mirror with a force would rewrite main and deploy, so they block" {
  gate 'git push --force --all origin'
  blocked
  gate 'git push --force-with-lease --mirror origin'
  blocked
}

@test "a force with no refspec pushes the current branch: blocked on main, allowed on a feature branch" {
  git -C "$REPO" switch -q main
  gate 'git push --force-with-lease'
  blocked
  gate 'git push --force-with-lease origin'
  blocked
  git -C "$REPO" switch -q feat/x
  gate 'git push --force-with-lease'
  allowed
  gate 'git push --force-with-lease origin'
  allowed
}

@test "git -C and a cd choose the repo whose current branch counts" {
  git -C "$REPO" switch -q main
  gate "git -C $REPO push --force-with-lease" "$HOME"
  blocked
  gate "cd $REPO && git push --force-with-lease" "$HOME"
  blocked
}

@test "options before the subcommand do not hide the push" {
  gate 'git -c push.default=current push --force origin main'
  blocked
  gate 'git --no-pager push --force origin main'
  blocked
}

# --- git push: what stays allowed -------------------------------------------

@test "--force-with-lease to any other branch is allowed" {
  gate 'git push --force-with-lease origin feat/x'
  allowed
  gate 'git push --force-with-lease=feat/x:abc123 origin feat/x'
  allowed
  gate 'git push --force-with-lease --force-if-includes origin HEAD:feat/y'
  allowed
  gate 'git push -u --force-with-lease origin fix/1776-merge-gate'
  allowed
}

@test "a branch merely named like main or deploy is another branch" {
  gate 'git push --force-with-lease origin feat/main'
  allowed
  gate 'git push --force-with-lease origin deploy-fix'
  allowed
  gate 'git push --force-with-lease origin HEAD:refs/heads/main-2'
  allowed
}

@test "a plain force to another branch blocks: only --force-with-lease is allowed" {
  gate 'git push --force origin feat/x'
  blocked
  [[ "$output" == *"--force-with-lease"* ]]
  gate 'git push -f origin feat/x'
  blocked
}

@test "an ordinary push, to main or anywhere, is not this gate's concern" {
  gate 'git push origin HEAD:main'
  allowed
  gate 'git push -u origin feat/x'
  allowed
  gate 'git push --delete origin feat/x'
  allowed
  gate 'git log --oneline && git status'
  allowed
}

# --- shell wrappers and heredocs ------------------------------

@test "bash -c, sh -c and zsh -c do not hide a blocked gh pr merge or gh api merge" {
  checks "$GREEN"
  for runner in "bash -c" "sh -c" "zsh -c" "/bin/bash -c" "env bash -c" "bash -lc" "bash -ec" "bash -euo pipefail -c"; do
    gate "$runner 'gh pr merge 12 --squash'"
    blocked || { echo "case: $runner --squash" >&2; return 1; }
    gate "$runner 'gh pr merge 12 --rebase --admin'"
    blocked || { echo "case: $runner --admin" >&2; return 1; }
    gate "$runner 'gh api -X PUT repos/acme/widgets/pulls/12/merge'"
    blocked || { echo "case: $runner gh api" >&2; return 1; }
  done

  checks '[{"__typename":"CheckRun","name":"bats","status":"COMPLETED","conclusion":"FAILURE"}]'
  for shell in bash sh zsh; do
    gate "$shell -c 'gh pr merge 12 --rebase'"
    blocked || { echo "case: $shell red check" >&2; return 1; }
    [[ "$output" == *"bats"* ]]
  done
}

@test "a valid rebase merge or memory-consolidation merge inside bash -c is allowed" {
  checks "$GREEN"
  for shell in bash sh zsh; do
    gate "$shell -c 'gh pr merge 12 --rebase --delete-branch'"
    allowed || { echo "case: $shell rebase" >&2; return 1; }
  done

  context_pr "$GREEN"
  gate "bash -c 'gh pr merge 1 -R acme/vault --merge'"
  allowed

  context_pr '[{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"FAILURE"}]'
  gate "bash -c 'gh pr merge 1 -R acme/vault --merge'"
  blocked
}

@test "a merge inside a heredoc fed to bash, sh or zsh is gated" {
  checks "$GREEN"
  for shell in bash sh zsh "bash -e" "bash -s"; do
    gate "$shell <<'EOF'
echo starting
gh pr merge 12 --squash
EOF"
    blocked || { echo "case: $shell heredoc --squash" >&2; return 1; }
  done

  gate "bash <<-'EOF'
	gh pr merge 12 --squash
	EOF"
  blocked

  checks '[{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"FAILURE"}]'
  gate "bash <<'EOF'
gh pr merge 12 --rebase
EOF"
  blocked
  [[ "$output" == *"lint"* ]]

  checks "$GREEN"
  gate "bash <<'EOF'
gh pr merge 12 --rebase --delete-branch
EOF"
  allowed
}

@test "push checks see force-pushes inside bash -c, sh -c, zsh -c and shell heredocs" {
  for shell in bash sh zsh; do
    gate "$shell -c 'git push --force origin main'"
    blocked || { echo "case: $shell force main" >&2; return 1; }
    gate "$shell -c 'git push --force-with-lease origin deploy'"
    blocked || { echo "case: $shell lease deploy" >&2; return 1; }
    gate "$shell -c 'git push -f origin feat/x'"
    blocked || { echo "case: $shell plain force feat" >&2; return 1; }
    gate "$shell -c 'git push --force-with-lease origin feat/x'"
    allowed || { echo "case: $shell lease feat" >&2; return 1; }
  done

  gate "bash <<'EOF'
git push --force origin main
EOF"
  blocked

  gate "sh <<'EOF'
git push --force-with-lease origin deploy
EOF"
  blocked

  gate "zsh <<'EOF'
git push -f origin feat/x
EOF"
  blocked

  gate "bash <<'EOF'
git push --force-with-lease origin feat/x
EOF"
  allowed
}

@test "cd outside or inside a shell wrapper selects the repo without leaking out" {
  git -C "$REPO" switch -q main
  gate "cd $REPO && bash <<'EOF'
git push --force-with-lease
EOF" "$HOME"
  blocked

  gate "bash -c 'cd $REPO && git push --force-with-lease'" "$HOME"
  blocked

  # A cd inside a subshell does not change the parent shell's directory.
  OTHER="$HOME/work/other"
  mkdir -p "$OTHER"
  git -C "$OTHER" init -q -b feat/y
  echo hi >"$OTHER/README.md"
  git -C "$OTHER" add README.md
  git -C "$OTHER" commit -q -m init
  gate "bash <<'EOF'
cd $REPO
EOF
git push --force-with-lease" "$OTHER"
  allowed
}

@test "nested shell wrappers and eval are unwrapped" {
  checks "$GREEN"
  gate "bash -c \"sh -c 'gh pr merge 12 --squash'\""
  blocked
  gate "eval 'gh pr merge 12 --squash'"
  blocked
  gate "bash <<'EOF'
zsh -c 'git push --force origin main'
EOF"
  blocked
}

@test "data heredocs (gh, cat, or nested inside bash) are not treated as commands" {
  unset GH_PR_JSON
  gate "gh issue comment 5 --body-file - <<'EOF'
Never run gh pr merge 12 --squash or git push --force origin main
EOF"
  allowed

  gate "cat > /tmp/notes.md <<'EOF'
gh pr merge 12 --squash
git push --force origin main
EOF"
  allowed

  gate "bash <<'EOF'
cat <<'DATA'
gh pr merge 12 --squash
git push --force origin main
DATA
EOF"
  allowed
}

# --- registration -----------------------------------------------------------
