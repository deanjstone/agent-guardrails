load test_helper.bash

# hooks/issue-close-guard.py: a PreToolUse guard that stops a slot worker closing
# an issue. Only the orchestrator (a session in ~/aquila or
# ~/afk) closes; an owner-driven session opts in with ARGUS_OWNER_CLOSE=1.
#
# Closing keywords are assembled from fragments (KW_CLOSES etc.) so that this file
# never carries one followed by an issue number: a commit of it would close that
# issue the moment it reached main.

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  unset CLAUDE_PROJECT_DIR
  HOOK="$REPO_ROOT/hooks/issue-close-guard.py"
  WORKER_DIR="$HOME/.t3/worktrees/widgets/fix-x"
  mkdir -p "$WORKER_DIR" "$HOME/aquila" "$HOME/afk"
  # The guard reads an issue's labels through gh before a close; a gh that
  # reports no labels keeps these tests about the close rules alone.
  mkdir -p "$HOME/bin"
  printf '%s\n' '#!/bin/sh' 'exit 0' >"$HOME/bin/gh"
  chmod +x "$HOME/bin/gh"
  export PATH="$HOME/bin:$PATH"
  KW_CLOSES="Clo""ses"
  KW_FIXES="Fi""xes"
  KW_RESOLVED="resol""ved"
}

teardown() {
  teardown_fake_home
}

# guard <command> [cwd]
guard() {
  local payload
  payload="$(jq -nc --arg command "$1" --arg cwd "${2:-$WORKER_DIR}" \
    '{tool_name:"Bash", cwd:$cwd, tool_input:{command:$command}}')"
  run python3 "$HOOK" <<<"$payload"
}

blocked() {
  [ "$status" -eq 2 ] || { echo "status=$status output=$output" >&2; return 1; }
  [[ "$output" == *"issue-close-guard"* ]]
}

allowed() {
  [ "$status" -eq 0 ] || { echo "status=$status output=$output" >&2; return 1; }
  [ -z "$output" ]
}

# --- gh issue close ----------------------------------------------------------

@test "a worker's gh issue close is blocked, with the rule in the message" {
  guard 'gh issue close 12 -R acme/widgets'
  blocked
  [[ "$output" == *"Resolution"* ]]
  [[ "$output" == *"Refs #N"* ]]
}

@test "a close inside a chain, after env assignments, or through gh api is blocked" {
  guard 'git status && gh issue close 12'
  blocked
  guard 'GH_TOKEN=x gh issue close 12'
  blocked
  guard 'gh api -X PATCH repos/o/r/issues/12 -f state=closed'
  blocked
  guard 'gh api repos/o/r/issues/12 -X PATCH -f "state=closed"'
  blocked
}

@test "the orchestrator workspaces may close" {
  guard 'gh issue close 12 -R acme/widgets' "$HOME/aquila"
  allowed
  guard 'gh issue close 12' "$HOME/afk"
  allowed
  guard 'gh issue close 12' "$HOME/aquila/sub/dir"
  allowed
}

@test "the orchestrator is recognised by the session's project dir even after a cd" {
  export CLAUDE_PROJECT_DIR="$HOME/aquila"
  guard 'gh issue close 12' "$HOME/repos/argus"
  allowed
}

@test "a sibling that only shares the prefix is not an orchestrator workspace" {
  guard 'gh issue close 12' "$HOME/aquila-notes"
  blocked
}

@test "an owner-driven session may close with ARGUS_OWNER_CLOSE=1 on the command" {
  guard 'ARGUS_OWNER_CLOSE=1 gh issue close 12 -R acme/widgets'
  allowed
  guard "ARGUS_OWNER_CLOSE=1 git commit -m 'feat: x ${KW_CLOSES} #12'"
  allowed
}

@test "a worker's other issue and PR commands are untouched" {
  guard 'gh issue comment 12 --body-file /tmp/r.md'
  allowed
  guard 'gh issue view 12 --comments'
  allowed
  guard 'gh issue list --state closed'
  allowed
  guard 'gh pr merge 9 --squash --delete-branch --subject "fix: x"'
  allowed
  guard 'gh api repos/o/r/issues/12/comments -f body=hi'
  allowed
}

@test "gh issue close quoted as data is not a close" {
  guard 'echo "gh issue close 12 is the orchestrator step"'
  allowed
  guard "gh issue comment 12 --body-file - <<'EOF'
Aquila runs: gh issue close 12
EOF"
  allowed
}

@test "gh issue close inside bash -c is still a close" {
  guard "bash -c 'gh issue close 12'"
  blocked
}

# --- closing keywords --------------------------------------------------------

@test "a commit message with a closing keyword is blocked, whatever the spelling" {
  guard "git commit -m 'fix: thing ${KW_CLOSES} #12'"
  blocked
  guard "git commit -m 'fix: thing ${KW_FIXES} acme/widgets#12'"
  blocked
  guard "git commit -m 'fix: thing ${KW_RESOLVED} #12'"
  blocked
  guard "git commit -m 'fix: thing ${KW_CLOSES}: #12'"
  blocked
  guard "git commit -m 'fix: thing close #12'"
  blocked
}

@test "a closing keyword before a markdown issue link is blocked" {
  guard "git commit -m 'fix: thing ${KW_CLOSES} [#12](https://github.com/acme/widgets/issues/12)'"
  blocked
  guard "git commit -m 'fix: thing ${KW_FIXES} [acme/widgets#12](https://github.com/acme/widgets/issues/12)'"
  blocked
  guard "git commit -m 'fix: thing [Refs](https://github.com/acme/widgets/issues/12)'"
  allowed
}

@test "a heredoc commit message with a closing keyword is blocked" {
  guard "git commit -m \"\$(cat <<'EOF'
fix: thing

${KW_CLOSES} #12
EOF
)\""
  blocked
}

@test "a commit that says Refs, or names the keyword in prose, is allowed" {
  guard "git commit -m 'fix: thing

Refs #12'"
  allowed
  guard "git commit -m 'fix: the closing keyword rule, no keyword for the issue'"
  allowed
  guard "git commit -m 'fix: handle #12 edge'"
  allowed
}

@test "gh pr create, edit and merge with a closing keyword in title or body are blocked" {
  guard "gh pr create --title 'fix: x' --body '${KW_CLOSES} #12'"
  blocked
  guard "gh pr edit 9 --body '${KW_FIXES} #12'"
  blocked
  guard "gh pr merge 9 --squash --body '${KW_CLOSES} #12'"
  blocked
  guard "gh pr create --title '${KW_CLOSES} #12: x' --body 'Refs #12'"
  blocked
}

@test "a PR body file with a closing keyword is blocked, one with Refs is allowed" {
  printf 'Summary\n\n%s #12\n' "$KW_CLOSES" >"$HOME/body-bad.md"
  printf 'Summary\n\nRefs #12\n' >"$HOME/body-good.md"
  guard "gh pr create --title 'fix: x' --body-file $HOME/body-bad.md"
  blocked
  guard "gh pr create --title 'fix: x' --body-file $HOME/body-good.md"
  allowed
}

@test "the orchestrator may use closing keywords" {
  guard "git commit -m 'fix: x ${KW_CLOSES} #12'" "$HOME/aquila"
  allowed
  guard "gh pr create --body '${KW_CLOSES} #12'" "$HOME/aquila"
  allowed
}

@test "a Resolution comment that quotes a keyword is not a PR or commit" {
  guard "gh issue comment 12 --body '${KW_CLOSES} #12 was the old rule'"
  allowed
}

# --- git push ----------------------------------------------------------------

make_repo() {
  local bare="$HOME/remote.git"
  git init -q --bare -b main "$bare"
  git init -q -b main "$WORKER_DIR"
  git -C "$WORKER_DIR" config user.email t@example.com
  git -C "$WORKER_DIR" config user.name t
  git -C "$WORKER_DIR" remote add origin "$bare"
  git -C "$WORKER_DIR" commit -q --allow-empty -m 'chore: base'
  git -C "$WORKER_DIR" push -q origin main
}

@test "git push is blocked when an unpushed commit carries a closing keyword" {
  make_repo
  git -C "$WORKER_DIR" commit -q --allow-empty -m "fix: x

${KW_CLOSES} #12"
  guard 'git push origin HEAD:main'
  blocked
}

@test "git push is allowed when the unpushed commits say Refs, or nothing is unpushed" {
  make_repo
  guard 'git push origin HEAD:main'
  allowed
  git -C "$WORKER_DIR" commit -q --allow-empty -m "fix: x

Refs #12"
  guard 'git push origin HEAD:main'
  allowed
}

@test "a keyword in an already-pushed commit does not block a later push" {
  make_repo
  git -C "$WORKER_DIR" commit -q --allow-empty -m "fix: old ${KW_CLOSES} #3"
  git -C "$WORKER_DIR" push -q origin HEAD:main
  git -C "$WORKER_DIR" commit -q --allow-empty -m 'fix: new

Refs #12'
  guard 'git push origin HEAD:main'
  allowed
}

@test "git push from the orchestrator is not checked" {
  make_repo
  git -C "$WORKER_DIR" commit -q --allow-empty -m "fix: x ${KW_CLOSES} #12"
  guard 'git push origin HEAD:main' "$HOME/aquila"
  allowed
}

# --- not our business --------------------------------------------------------

@test "non-Bash tools and empty commands are allowed" {
  run python3 "$HOOK" <<<'{"tool_name":"Edit","tool_input":{"file_path":"/tmp/x"}}'
  allowed
  guard ''
  allowed
}

@test "unreadable hook input is blocked, not allowed" {
  run python3 "$HOOK" <<<'not json'
  [ "$status" -eq 2 ]
  [[ "$output" == *"issue-close-guard"* ]]
}

@test "a crash inside the guard blocks the call, not exit 1" {
  run python3 - "$HOOK" <<'PY'
import importlib.util, io, sys
spec = importlib.util.spec_from_file_location("guard", sys.argv[1])
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)
def boom(command, cwd):
    raise RuntimeError("simulated crash")
guard.violation = boom
sys.stdin = io.StringIO('{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"ls"}}')
sys.exit(guard.guarded_main())
PY
  [ "$status" -eq 2 ]
  [[ "$output" == *"issue-close-guard"* ]]
  [[ "$output" == *"simulated crash"* ]]
}

# --- registration ------------------------------------------------------------
