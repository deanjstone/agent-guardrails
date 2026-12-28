load test_helper.bash

# hooks/one-repo-guard.py: one thread = one repo. A worker session
# (project dir under ~/.t3/worktrees) may not `git commit` or `git push` in any repo but
# its worktree's, unless the command names an open `sweep` issue with ARGUS_SWEEP=.
# Runs against a fake HOME holding two primaries, a worktree of each, and the vaults.

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  unset CLAUDE_PROJECT_DIR ARGUS_SWEEP
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
  HOOK="$REPO_ROOT/hooks/one-repo-guard.py"
  make_repo "$HOME/repos/alpha"
  make_repo "$HOME/repos/beta"
  make_repo "$HOME/cairn"
  mkdir -p "$HOME/.t3/worktrees/alpha" "$HOME/.t3/worktrees/beta" "$HOME/aquila" "$HOME/afk"
  git -C "$HOME/repos/alpha" worktree add -q -b feat/a "$HOME/.t3/worktrees/alpha/feat-a"
  git -C "$HOME/repos/beta" worktree add -q -b feat/b "$HOME/.t3/worktrees/beta/feat-b"
  ALPHA_WT="$HOME/.t3/worktrees/alpha/feat-a"
  BETA_WT="$HOME/.t3/worktrees/beta/feat-b"
  # a gh that answers `issue view` from $GH_ISSUE_JSON and fails when it is unset
  mkdir -p "$HOME/bin"
  cat >"$HOME/bin/gh" <<'SH'
#!/usr/bin/env bash
[ -n "${GH_ISSUE_JSON:-}" ] || exit 1
printf '%s' "$GH_ISSUE_JSON"
SH
  chmod +x "$HOME/bin/gh"
  export PATH="$HOME/bin:$PATH"
}

teardown() {
  teardown_fake_home
}

make_repo() {
  mkdir -p "$1"
  git -C "$1" init -q -b main
  echo hello >"$1/README.md"
  git -C "$1" add README.md
  git -C "$1" commit -q -m init
}

# guard <command> [cwd]: the cwd defaults to alpha's worktree, the session's repo
guard() {
  local payload
  payload="$(jq -nc --arg command "$1" --arg cwd "${2:-$ALPHA_WT}" \
    '{tool_name:"Bash", cwd:$cwd, tool_input:{command:$command}}')"
  CLAUDE_PROJECT_DIR="${PROJECT_DIR:-${2:-$ALPHA_WT}}" run python3 "$HOOK" <<<"$payload"
}

blocked() {
  [ "$status" -eq 2 ] || { echo "status=$status output=$output" >&2; return 1; }
  [[ "$output" == *"one-repo-guard"* ]]
  [[ "$output" == *"one thread = one repo"* ]]
}

allowed() {
  [ "$status" -eq 0 ] || { echo "status=$status output=$output" >&2; return 1; }
  [ -z "$output" ]
}

SWEEP_OPEN='{"state":"OPEN","labels":[{"name":"sweep"},{"name":"wave:w1"}]}'

# --- the same repo ----------------------------------------------------------

@test "a commit and a push in the worker's own worktree are allowed" {
  guard 'git commit -m "feat: x"'
  allowed
  guard 'git push origin HEAD:main'
  allowed
  guard "git -C $ALPHA_WT commit -m x"
  allowed
}

@test "another worktree or the primary of the same repo is the same repo" {
  guard "git -C $HOME/repos/alpha commit -m x"
  allowed
}

# --- another repo -----------------------------------------------------------

@test "a second clone of the same repo, by its origin, is the same repo" {
  git -C "$HOME/repos/alpha" remote add origin https://github.com/deanjstone/alpha.git
  make_repo "$HOME/clones/alpha"
  git -C "$HOME/clones/alpha" remote add origin git@github.com:deanjstone/alpha.git
  guard "git -C $HOME/clones/alpha commit -m x"
  allowed
  guard "git -C $HOME/clones/alpha push origin HEAD:main"
  allowed
}

@test "a clone whose origin names another repo is still blocked" {
  git -C "$HOME/repos/alpha" remote add origin https://github.com/deanjstone/alpha.git
  make_repo "$HOME/clones/beta"
  git -C "$HOME/clones/beta" remote add origin https://github.com/deanjstone/beta.git
  guard "git -C $HOME/clones/beta commit -m x"
  blocked
}

@test "git -C into another repo's primary or worktree is blocked, naming the rule" {
  guard "git -C $HOME/repos/beta commit -m x"
  blocked
  [[ "$output" == *"child issue"* ]]
  [[ "$output" == *"ARGUS_SWEEP"* ]]
  guard "git -C $BETA_WT push origin HEAD:main"
  blocked
}

@test "a cd into another repo, then commit, is blocked; a relative path resolves from the cwd" {
  guard "cd $HOME/repos/beta && git commit -m x"
  blocked
  guard "cd ../../beta/feat-b && git push" "$ALPHA_WT/../../alpha/feat-a"
  blocked
  guard 'cd ../../beta/feat-b; git commit -m x'
  blocked
}

@test "the cwd having moved into another repo is blocked, whatever the project dir" {
  PROJECT_DIR="$ALPHA_WT" guard 'git commit -m x' "$BETA_WT"
  blocked
}

@test "git options before the subcommand do not hide it" {
  guard "git -c user.name=x -C $HOME/repos/beta commit -m x"
  blocked
  guard "GIT_AUTHOR_NAME=x git -C $HOME/repos/beta push"
  blocked
  guard "echo hi && git --no-pager -C $HOME/repos/beta commit -m x"
  blocked
}

# --- what stays allowed -----------------------------------------------------

@test "reading another repo is allowed" {
  guard "git -C $HOME/repos/beta log --oneline"
  allowed
  guard "git -C $HOME/repos/beta status && git -C $HOME/repos/beta diff"
  allowed
  guard "cd $HOME/repos/beta && git fetch && git show HEAD"
  allowed
}

@test "filing or commenting on another repo's issue is allowed" {
  guard 'gh issue create -R acme/other --title x --body-file /tmp/b.md'
  allowed
  guard 'gh issue comment 5 -R acme/other --body-file /tmp/b.md'
  allowed
}

@test "text that merely mentions a commit in another repo is data" {
  guard "echo 'git -C $HOME/repos/beta commit -m x'"
  allowed
  guard "gh issue comment 5 -R acme/other --body 'run git -C $HOME/repos/beta push'"
  allowed
}

@test "the cairn vault is exempt, like worktree-policy's" {
  guard "git -C $HOME/cairn commit -m x"
  allowed
}

@test "a path that is not a repo is left to git" {
  mkdir -p "$HOME/plain"
  guard "git -C $HOME/plain commit -m x"
  allowed
}

# --- who is a worker --------------------------------------------------------

@test "the orchestrator and an owner-driven session are not workers" {
  guard "git -C $HOME/repos/beta commit -m x" "$HOME/aquila"
  allowed
  guard "git -C $HOME/repos/beta commit -m x" "$HOME/afk"
  allowed
  guard "git -C $HOME/repos/beta commit -m x" "$HOME/repos/alpha"
  allowed
}

@test "a non-Bash tool, an empty command and unparsable input" {
  run python3 "$HOOK" <<<'{"tool_name":"Edit","cwd":"/","tool_input":{"file_path":"/x"}}'
  allowed
  guard '   '
  allowed
  run python3 "$HOOK" <<<'not json'
  [ "$status" -eq 2 ]
  [[ "$output" == *"one-repo-guard"* ]]
}

@test "an unbalanced quote is allowed, not a crash" {
  guard "git -C $HOME/repos/beta commit -m 'unterminated"
  allowed
}

# --- the sweep exemption ----------------------------------------------------

@test "ARGUS_SWEEP naming an open sweep issue allows the cross-repo commit and push" {
  export GH_ISSUE_JSON="$SWEEP_OPEN"
  guard "ARGUS_SWEEP=acme/hub#7 git -C $HOME/repos/beta commit -m x"
  allowed
  guard "ARGUS_SWEEP=acme/hub#7 git -C $HOME/repos/beta push origin HEAD"
  allowed
}

@test "the sweep variable in the hook's environment counts too" {
  export GH_ISSUE_JSON="$SWEEP_OPEN"
  ARGUS_SWEEP=acme/hub#7 guard "git -C $HOME/repos/beta commit -m x"
  allowed
}

@test "an issue without the sweep label, a closed one or a malformed reference is refused" {
  export GH_ISSUE_JSON='{"state":"OPEN","labels":[{"name":"mode:afk"}]}'
  guard "ARGUS_SWEEP=acme/hub#7 git -C $HOME/repos/beta commit -m x"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not labelled \`sweep\`"* ]]
  export GH_ISSUE_JSON='{"state":"CLOSED","labels":[{"name":"sweep"}]}'
  guard "ARGUS_SWEEP=acme/hub#7 git -C $HOME/repos/beta commit -m x"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not open"* ]]
  guard "ARGUS_SWEEP=1 git -C $HOME/repos/beta commit -m x"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not <owner/repo>#<N>"* ]]
}

@test "a gh that cannot read the issue fails closed" {
  unset GH_ISSUE_JSON
  guard "ARGUS_SWEEP=acme/hub#7 git -C $HOME/repos/beta commit -m x"
  [ "$status" -eq 2 ]
  [[ "$output" == *"gh could not read it"* ]]
}

@test "the sweep exemption is only asked for when a command leaves the worker's repo" {
  unset GH_ISSUE_JSON
  guard "ARGUS_SWEEP=acme/hub#7 git commit -m x"
  allowed
}

@test "an exemption on one segment does not cover a later cross-repo segment" {
  export GH_ISSUE_JSON="$SWEEP_OPEN"
  guard "ARGUS_SWEEP=acme/hub#7 git -C $HOME/repos/beta commit -m x && git -C $HOME/repos/beta push"
  blocked
}
