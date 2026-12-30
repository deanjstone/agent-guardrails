load test_helper.bash

# hooks/worktree-policy.py against a fake HOME holding a primary checkout
# (~/repos/demo), the T3 worktree folder (~/.t3/worktrees) and an exempt vault
# (~/cairn).

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
  PRIMARY="$HOME/repos/demo"
  WORKTREES="$HOME/.t3/worktrees"
  make_repo "$PRIMARY"
  make_repo "$HOME/cairn"
  mkdir -p "$WORKTREES/demo"
  git -C "$PRIMARY" worktree add -q -b feature/existing "$WORKTREES/demo/existing"
}

teardown() {
  teardown_fake_home
}

make_repo() {
  mkdir -p "$1"
  git -C "$1" init -q -b main
  echo hello > "$1/README.md"
  git -C "$1" add README.md
  git -C "$1" commit -q -m init
}

policy() {
  python3 "$REPO_ROOT/hooks/worktree-policy.py" "$@"
}

# guard_edit <tool> <file_path>
guard_edit() {
  run policy guard <<< "{\"tool_name\":\"$1\",\"cwd\":\"$HOME\",\"tool_input\":{\"file_path\":\"$2\"}}"
}

# guard_bash <cwd> <command>
guard_bash() {
  local payload
  payload="$(jq -nc --arg cwd "$1" --arg command "$2" \
    '{tool_name:"Bash", cwd:$cwd, tool_input:{command:$command}}')"
  run policy guard <<< "$payload"
}

# guard_bash_mode <permission_mode> <cwd> <command>
guard_bash_mode() {
  local payload
  payload="$(jq -nc --arg mode "$1" --arg cwd "$2" --arg command "$3" \
    '{tool_name:"Bash", cwd:$cwd, permission_mode:$mode, tool_input:{command:$command}}')"
  run policy guard <<< "$payload"
}

# want_ask <cwd> <command>: the guard exits 0 with permissionDecision "ask"
want_ask() {
  guard_bash "$1" "$2"
  [ "$status" -eq 0 ] || { echo "case: $2 (cwd $1): want ask, got $status: $output" >&2; return 1; }
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<< "$output")" = "ask" ] \
    || { echo "case: $2 (cwd $1): no ask decision: $output" >&2; return 1; }
}

# want_edit <status> <tool> <file_path>: guard_edit, failing on the wrong status
want_edit() {
  guard_edit "$2" "$3"
  [ "$status" -eq "$1" ] || { echo "case: $2 $3: want $1, got $status" >&2; return 1; }
}

# want_bash <status> <cwd> <command>: guard_bash, failing on the wrong status
want_bash() {
  guard_bash "$2" "$3"
  [ "$status" -eq "$1" ] || { echo "case: $3 (cwd $2): want $1, got $status" >&2; return 1; }
}

# --- guard: file tools -------------------------------------------------------

@test "guard: file tools are blocked in a primary checkout and allowed elsewhere" {
  want_edit 2 Edit "$PRIMARY/README.md"
  [[ "$output" == *"$WORKTREES/demo/"* ]]
  want_edit 2 Write "$PRIMARY/src/new.ts"
  want_edit 0 Edit "$WORKTREES/demo/existing/README.md"
  want_edit 0 Write "$HOME/cairn/note.md"
  want_edit 0 Write "/tmp/scratch-file"
  run policy guard <<< '{"tool_name":"Read","cwd":"/tmp","tool_input":{"file_path":"/etc/hosts"}}'
  [ "$status" -eq 0 ]
}

# --- guard: git ------------------------------------------------------------

@test "guard: git writes in a primary are blocked" {
  want_bash 2 "$PRIMARY" "git commit -m x"
  want_bash 2 "/tmp" "git -C $PRIMARY commit -am x"
  want_bash 2 "/tmp" "builtin cd $PRIMARY && git checkout -b feature/x"
  want_bash 2 "$PRIMARY" "git pull"
  [[ "$output" == *"--ff-only"* ]]
  want_bash 2 "$PRIMARY" "git switch feature/existing"
  want_bash 2 "$PRIMARY" "git --no-pager commit -m x"
  want_bash 2 "$PRIMARY" "gh pr checkout 12"
}

@test "guard: git reads, pull --ff-only, switching back to main and worktree commits are allowed" {
  git -C "$PRIMARY" update-ref refs/remotes/origin/deploy main
  git -C "$PRIMARY" branch master main
  want_bash 0 "$PRIMARY" "git fetch --prune && git status -sb && git log -3 --oneline && git pull --ff-only"
  want_bash 0 "$PRIMARY" "git switch main"
  want_bash 0 "$PRIMARY" "git checkout master"
  want_bash 0 "$WORKTREES/demo/existing" "git add -A && git commit -m x && git push"
}

@test "guard: switching to main is blocked while main holds commits origin/deploy lacks" {
  git -C "$PRIMARY" update-ref refs/remotes/origin/deploy HEAD
  echo unpromoted > "$PRIMARY/CONFIG.md"
  git -C "$PRIMARY" add CONFIG.md
  git -C "$PRIMARY" commit -q -m "unpromoted config"
  git -C "$PRIMARY" switch -q --detach origin/deploy
  want_bash 2 "$PRIMARY" "git switch main"
  want_bash 2 "$PRIMARY" "git checkout master"
  want_bash 2 "$PRIMARY" "git checkout -q main"
  [[ "$output" == *"origin/deploy lacks"* ]]
}

@test "guard: switching to main is allowed once origin/deploy holds everything on main" {
  echo promoted > "$PRIMARY/CONFIG.md"
  git -C "$PRIMARY" add CONFIG.md
  git -C "$PRIMARY" commit -q -m "promoted config"
  git -C "$PRIMARY" update-ref refs/remotes/origin/deploy main
  git -C "$PRIMARY" switch -q --detach origin/deploy
  want_bash 0 "$PRIMARY" "git switch main"
}

@test "guard: switching to main fails closed when origin/deploy is missing" {
  git -C "$PRIMARY" update-ref -d refs/remotes/origin/deploy 2>/dev/null || true
  want_bash 2 "$PRIMARY" "git switch main"
}

@test "guard: a primary may be detached at origin/deploy and nowhere else" {
  want_bash 0 "$PRIMARY" "git switch --detach origin/deploy"
  want_bash 0 "$PRIMARY" "git checkout --detach origin/deploy"
  want_bash 0 "$PRIMARY" "git checkout -q --detach origin/deploy"
  want_bash 2 "$PRIMARY" "git switch --detach origin/main"
  want_bash 2 "$PRIMARY" "git checkout --detach abc123"
  want_bash 2 "$PRIMARY" "git switch origin/deploy"
  want_bash 2 "$PRIMARY" "git checkout origin/deploy"
  want_bash 2 "$PRIMARY" "git switch -c feature/x origin/deploy"
  want_bash 2 "$PRIMARY" "git switch --detach origin/deploy -- file"
  want_bash 2 "$PRIMARY" "git checkout --detach origin/deploy -b feature/x"
}

@test "guard: read-only branch, tag, stash and notes forms in a primary are allowed" {
  for command in \
    "git branch --list 'worktree-*'" \
    "git branch -a" \
    "git branch --contains abc123" \
    "git branch --merged main" \
    "git branch --show-current" \
    "git tag -l 'v*'" \
    "git tag --list" \
    "git tag --contains abc123" \
    "git tag" \
    "git stash list" \
    "git stash show -p" \
    "git notes list" \
    "git notes show HEAD"; do
    guard_bash "$PRIMARY" "$command"
    [ "$status" -eq 0 ] || { echo "wrongly blocked: $command"; return 1; }
  done
}

@test "guard: writing branch, tag, stash and notes forms in a primary are blocked" {
  for command in \
    "git branch feature/x" \
    "git branch -D old" \
    "git branch -m new" \
    "git tag v1.0" \
    "git tag -a v1.0 -m x" \
    "git tag -d v1.0" \
    "git stash" \
    "git stash push" \
    "git stash pop" \
    "git notes add -m x"; do
    guard_bash "$PRIMARY" "$command"
    [ "$status" -eq 2 ] || { echo "not blocked: $command"; return 1; }
  done
  # A bare branch -D or tag -d naming a primary is blocked from anywhere.
  want_bash 2 "$HOME" "git -C $PRIMARY branch -D fix/merged"
  want_bash 2 "$HOME" "git -C $PRIMARY tag -d v1.0.0"
}

@test "guard: prune-merged-branches --apply in the canonical form asks the owner" {
  for command in \
    "python3 $REPO_ROOT/scripts/prune-merged-branches.py --apply /tmp/plan.json --plan-id abc" \
    "cd /tmp && python3 ~/repos/widgets/scripts/prune-merged-branches.py --apply=/tmp/plan.json --plan-id abc" \
    "ARGUS_REPOS_ROOT=x python3 scripts/prune-merged-branches.py --apply p --plan-id abc"; do
    guard_bash "$HOME" "$command"
    [ "$status" -eq 0 ] || { echo "not asked: $command"; return 1; }
    decision="$(jq -r '.hookSpecificOutput | "\(.hookEventName) \(.permissionDecision)"' <<< "$output")"
    [ "$decision" = "PreToolUse ask" ] || { echo "decision '$decision' for: $command"; return 1; }
    [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<< "$output")" == *"owner"* ]]
  done
}

@test "guard: prune-merged-branches --apply outside the canonical form is blocked" {
  # The settings.json ask rule matches `python3 *prune-merged-branches.py --apply*` only,
  # so any other form would skip the prompt in bypassPermissions mode.
  for command in \
    "scripts/prune-merged-branches.py --apply=/tmp/plan.json" \
    "python $REPO_ROOT/scripts/prune-merged-branches.py --apply p" \
    "python3 -I $REPO_ROOT/scripts/prune-merged-branches.py --apply p" \
    "env python3 $REPO_ROOT/scripts/prune-merged-branches.py --apply p" \
    "python3 $REPO_ROOT/scripts/prune-merged-branches.py --list --apply p"; do
    guard_bash "$HOME" "$command"
    [ "$status" -eq 2 ] || { echo "not blocked: $command"; return 1; }
    [[ "$output" == *"python3"*"--apply"* ]]
  done
}

@test "guard: a blocked segment wins over a prune --apply ask in the same command" {
  guard_bash "$HOME" "python3 $REPO_ROOT/scripts/prune-merged-branches.py --apply p --plan-id abc && git -C $PRIMARY branch -D fix/merged"
  [ "$status" -eq 2 ]
}

@test "guard: prune-merged-branches --list is allowed without a prompt" {
  guard_bash "$HOME" "python3 $REPO_ROOT/scripts/prune-merged-branches.py --list --plan-out /tmp/plan.json"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# --- guard: shell writes -----------------------------------------------------

@test "guard: a primary whose path starts with /dev/ is still protected (CI keeps temp files on /dev/shm)" {
  [ -d /dev/shm ] && [ -w /dev/shm ] || skip "/dev/shm is not writable here"
  teardown_fake_home
  FAKE_HOME="$(mktemp -d /dev/shm/worktree-policy.XXXXXX)"
  export HOME="$FAKE_HOME"
  make_repo "$HOME/repos/demo"
  want_bash 2 "/tmp" "printf x >> $HOME/repos/demo/README.md"
  want_bash 0 "/tmp" "echo x > /dev/null"
}

@test "guard: shell writes into a primary are blocked" {
  want_bash 2 "$PRIMARY" "echo x > README.md"
  want_bash 2 "/tmp" "printf x >> $PRIMARY/README.md"
  want_bash 2 "/tmp" "sed -i s/a/b/ $PRIMARY/README.md"
  want_bash 2 "/tmp" "echo x | tee $PRIMARY/a"
  want_bash 2 "/tmp" "cp /tmp/a $PRIMARY/a"
  want_bash 2 "$PRIMARY" "rm README.md"
}

# --- guard: rm of untracked state asks the owner ----------------------

# A dead checkout beside the primary, and untracked and tracked state inside it.
make_removal_fixtures() {
  make_repo "$HOME/repos/dead"
  mkdir -p "$PRIMARY/src" "$PRIMARY/scratch/deep"
  echo tracked > "$PRIMARY/src/a.ts"
  git -C "$PRIMARY" add src/a.ts
  git -C "$PRIMARY" commit -q -m src
  echo x > "$PRIMARY/scratch/deep/leftover.txt"
  echo x > "$PRIMARY/stray.txt"
  echo x > "$PRIMARY/src/untracked.ts"
  echo x > "$PRIMARY/sh -t labbox systemctl start x; journalctl -n 12"
}

@test "guard: rm or rmdir of a whole top-level ~/repos/<name> directory asks the owner" {
  make_removal_fixtures
  want_ask "/tmp" "rm -r $HOME/repos/dead"
  want_ask "/tmp" "rm -rf $HOME/repos/dead/"
  want_ask "/tmp" "rm -r ~/repos/dead"
  want_ask "$HOME/repos" "rm -r dead"
  want_ask "$HOME/repos/dead" "rm -r ."
  want_ask "/tmp" "rmdir $HOME/repos/dead"
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<< "$output")" == *"owner"* ]]
}

@test "guard: rm of a path no tracked file lives under asks the owner" {
  make_removal_fixtures
  want_ask "/tmp" "rm -r $PRIMARY/scratch"
  want_ask "/tmp" "rm -r $PRIMARY/scratch/deep"
  want_ask "/tmp" "rm $PRIMARY/stray.txt"
  want_ask "$PRIMARY" "rm -f stray.txt"
  want_ask "$PRIMARY" "rm -- 'sh -t labbox systemctl start x; journalctl -n 12'"
  want_ask "$PRIMARY" "rm -r scratch stray.txt src/untracked.ts"
  want_ask "$PRIMARY" "rm -rf -- scratch"
  want_ask "/tmp" "rm -r $PRIMARY/does-not-exist"
}

@test "guard: rm of tracked files, directories holding them and .git stays blocked" {
  make_removal_fixtures
  want_bash 2 "$PRIMARY" "rm README.md"
  want_bash 2 "/tmp" "rm -f $PRIMARY/README.md"
  want_bash 2 "/tmp" "rm -rf $PRIMARY/src"
  want_bash 2 "$PRIMARY" "rm -r src/a.ts"
  want_bash 2 "$PRIMARY" "rm -- README.md"
  want_bash 2 "$PRIMARY" "rm -rf -- src"
  want_bash 2 "$PRIMARY" "rm ./src/../README.md"
  want_bash 2 "/tmp" "rm -r $PRIMARY/.git"
  want_bash 2 "/tmp" "rm -r $PRIMARY/.git/hooks"
  want_bash 2 "/tmp" "rm -r $PRIMARY/scratch/../.git"
  want_bash 2 "/tmp" "rmdir $PRIMARY/src"
}

@test "guard: a tracked symlink is judged as the link, not its target" {
  make_removal_fixtures
  ln -s /tmp "$PRIMARY/tracked-link"
  git -C "$PRIMARY" add tracked-link
  git -C "$PRIMARY" commit -q -m link
  want_bash 2 "/tmp" "rm $PRIMARY/tracked-link"
}

@test "guard: rm with a glob, brace list, variable or command substitution in the target stays blocked" {
  make_removal_fixtures
  for command in \
    "rm -r $PRIMARY/scratch/*" \
    "rm -r $PRIMARY/{scratch,stray.txt}" \
    "rm -r \$(echo $PRIMARY/scratch)" \
    "rm -r \`echo $PRIMARY/scratch\`" \
    "rm -r \$UNSET_TARGET_965"; do
    guard_bash "$PRIMARY" "$command"
    [ "$status" -eq 2 ] || { echo "not blocked: $command"; return 1; }
  done
}

@test "guard: rm of ~/repos itself, or a glob, brace list or substitution that can reach a child of it, is blocked" {
  make_removal_fixtures
  for command in \
    "rm -r $HOME/repos" \
    "rm -r ~/repos/" \
    "rm -r ~/repos/." \
    "rm -r ~/repos/../repos" \
    "rmdir $HOME/repos" \
    "rm -r $HOME/repos/*" \
    "rm -rf ~/repos/*" \
    "rm -r ~/repos/d*" \
    "rm -r ~/repos/?ead" \
    "rm -r ~/repos/[dx]ead" \
    "rm -r ~/repos/.*" \
    "rm -r ~/repos/*/scratch" \
    "rm -r ~/repos/{dead,demo}" \
    "rm -r ~/{repos,other}" \
    "rm -r ~/re*" \
    "rm -r ~/*" \
    "rm -r ~/{re,x}pos/dead" \
    "rm -r ~/repos/\$UNSET_TARGET_967" \
    "rm -r ~/repos/\`ls\`" \
    "rm -r ~/repos/\$(ls)"; do
    for cwd in /tmp "$HOME"; do
      guard_bash "$cwd" "$command"
      [ "$status" -eq 2 ] || { echo "not blocked: $command (cwd $cwd): status $status: $output"; return 1; }
    done
  done
  guard_bash "$HOME/repos" "rm -r ."
  [ "$status" -eq 2 ]
  guard_bash "$HOME/repos" "rm -r *"
  [ "$status" -eq 2 ]
  guard_bash "$HOME/repos" "rm -r ../repos"
  [ "$status" -eq 2 ]
  [[ "$output" == *"~/repos"* || "$output" == *"$HOME/repos"* ]]
}

@test "guard: an rm glob aimed at ~/repos is blocked in every permission mode" {
  make_removal_fixtures
  for mode in default plan acceptEdits bypassPermissions; do
    guard_bash_mode "$mode" "/tmp" "rm -r ~/repos/*"
    [ "$status" -eq 2 ] || { echo "mode $mode: want block, got $status: $output"; return 1; }
  done
}

@test "guard: rm globs that cannot reach ~/repos are not a decision" {
  make_removal_fixtures
  mkdir -p "$HOME/scratch" "$HOME/notes"
  echo x > "$HOME/old.log"
  echo x > "$HOME/scratch/a.txt"
  want_bash 0 "/tmp" "rm $HOME/*.log"
  want_bash 0 "/tmp" "rm -r $HOME/scratch/*"
  want_bash 0 "/tmp" "rm -r $HOME/.cache/*"
  want_bash 0 "/tmp" "rm -r $HOME/n*"
  want_bash 0 "/tmp" "rm -r $HOME/{scratch,notes}"
  want_bash 0 "/tmp" "rm -rf /tmp/build-*"
  want_bash 0 "/tmp" "rm $WORKTREES/demo/existing/*.log"
  want_bash 0 "/tmp" "rm -r $HOME/.t3/worktrees/demo/*"
  want_bash 0 "$HOME/scratch" "rm -r *"
  [ -z "$output" ]
}

@test "guard: one blocked rm target, or a blocked segment, blocks the whole command" {
  make_removal_fixtures
  want_bash 2 "$PRIMARY" "rm stray.txt README.md"
  want_bash 2 "$PRIMARY" "rm -r scratch .git"
  want_bash 2 "/tmp" "rm -r $HOME/repos/dead && git -C $PRIMARY commit --allow-empty -m x"
  want_bash 2 "/tmp" "rm -r $HOME/repos/dead && rm $PRIMARY/README.md"
}

@test "guard: rm outside every primary, and of an untracked nested path in a worktree, is still not a decision" {
  make_removal_fixtures
  echo x > /tmp/worktree-policy-965-scratch
  want_bash 0 "/tmp" "rm /tmp/worktree-policy-965-scratch"
  want_bash 0 "/tmp" "rm -r $WORKTREES/demo/existing/README.md"
  [ -z "$output" ]
}

@test "guard: in bypassPermissions mode an rm that would ask is blocked, since a hook ask does not prompt there" {
  make_removal_fixtures
  for mode in default plan acceptEdits; do
    guard_bash_mode "$mode" "/tmp" "rm -r $HOME/repos/dead"
    [ "$status" -eq 0 ] || { echo "mode $mode: want ask, got $status: $output"; return 1; }
  done
  guard_bash_mode bypassPermissions "/tmp" "rm -r $HOME/repos/dead"
  [ "$status" -eq 2 ]
  guard_bash_mode bypassPermissions "/tmp" "rm $PRIMARY/stray.txt"
  [ "$status" -eq 2 ]
  [[ "$output" == *"bypassPermissions"* ]]
  [[ "$output" == *"Supervised"* ]]
  [[ "$output" != *"default permission mode"* ]]
}

@test "guard: shell writes to /tmp, sed -n and copying out of a primary are allowed" {
  want_bash 0 "$PRIMARY" "git log > /tmp/log.txt 2>/dev/null"
  want_bash 0 "$PRIMARY" "sed -n 1p README.md"
  want_bash 0 "$PRIMARY" "sed -i s/a/b/ /tmp/file"
  want_bash 0 "$PRIMARY" "cp README.md /tmp/readme"
}

# --- guard: worktree targets -----------------------------------------------

@test "guard: worktree add is held to ~/.t3/worktrees/<repo>, except for an exempt vault" {
  want_bash 0 "/tmp" "git -C $PRIMARY worktree add $WORKTREES/demo/feature-x -b feature/x origin/main"
  want_bash 2 "$PRIMARY" "git worktree add -b feature/x ../demo-worktrees/feature-x"
  [[ "$output" == *"$WORKTREES/demo/"* ]]
  want_bash 2 "$WORKTREES/demo/existing" "git worktree add /tmp/elsewhere"
  want_bash 0 "/tmp" "git -C $HOME/cairn worktree add /tmp/cairn-wt -b chore/x origin/main"
}

# --- guard: multi-line commands and variables -----------------------

@test "guard: a primary write hidden by lines, comments, continuations, heredocs or variables is blocked" {
  want_bash 2 "$HOME" $'true\ngit -C '"$PRIMARY"$' branch -D foo'
  want_bash 2 "$HOME" $'# clean up\ngit -C '"$PRIMARY"$' branch -D foo'
  want_bash 2 "$HOME" $'git status # look first\ngit -C '"$PRIMARY"$' commit -m x'
  want_bash 2 "$HOME" $'git -C '"$PRIMARY"$' \\\n  branch -D foo'
  want_bash 2 "$WORKTREES/demo/existing" $'cat > /tmp/msg <<\'EOF\'\nit\'s fine\nEOF\ngit -C '"$PRIMARY"$' branch -D foo'
  want_bash 2 "$HOME" $'CONFIG_REPO='"$PRIMARY"$'\ngit -C "$CONFIG_REPO" branch -D foo'
  want_bash 2 "$HOME" "export CONFIG_REPO=$PRIMARY; git -C \"\${CONFIG_REPO}\" commit -m x"
  export CONFIG_REPO="$PRIMARY"
  want_bash 2 "$HOME" 'git -C "$CONFIG_REPO" branch -D foo'
}

@test "guard: multi-line worktree commands, unset variables, heredoc text and unparsable input are allowed" {
  want_bash 0 "$PRIMARY" $'builtin cd '"$WORKTREES"$'/demo/existing\ngit add -A\ngit commit -m x\ngit push'
  want_bash 0 "$HOME" $'git -C '"$WORKTREES"$'/demo/existing \\\n  commit -m x'
  want_bash 0 "$HOME" $'WT='"$WORKTREES"$'/demo/existing\ngit -C "$WT" commit -m x\ngit -C "$WT" push'
  want_bash 0 "$WORKTREES/demo/existing" 'git -C "$UNSET_WT" commit -m x'
  want_bash 0 "$WORKTREES/demo/existing" $'git commit -F - <<\'EOF\'\nstop running git -C '"$PRIMARY"$' branch -D foo\nEOF\ngit push'
  want_bash 0 "$WORKTREES/demo/existing" $'gh pr create --body <<-EOF\n\tgit -C '"$PRIMARY"$' commit -m x\n\tEOF'
  want_bash 0 "$HOME" $'echo "line one\ngit -C '"$PRIMARY"$' branch -D foo"'
  want_bash 0 "$PRIMARY" "echo 'unterminated"
}

# --- create / remove ---------------------------------------------------------

@test "create: from a primary checkout lands in ~/.t3/worktrees/<repo>/<name>" {
  run policy create <<< "{\"name\":\"agent-1\",\"cwd\":\"$PRIMARY\"}"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "$WORKTREES/demo/agent-1" ]
  [ -f "$WORKTREES/demo/agent-1/.git" ]
  [ "$(git -C "$WORKTREES/demo/agent-1" branch --show-current)" = "worktree-agent-1" ]
}

@test "create: from inside a T3 worktree still lands under the main repo's name" {
  run policy create <<< "{\"name\":\"agent-2\",\"cwd\":\"$WORKTREES/demo/existing\"}"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "$WORKTREES/demo/agent-2" ]
  [ "$(git -C "$WORKTREES/demo/agent-2" rev-parse HEAD)" = "$(git -C "$WORKTREES/demo/existing" rev-parse HEAD)" ]
}

@test "create: re-using an existing name returns the same path" {
  policy create <<< "{\"name\":\"agent-3\",\"cwd\":\"$PRIMARY\"}"
  run policy create <<< "{\"name\":\"agent-3\",\"cwd\":\"$PRIMARY\"}"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "$WORKTREES/demo/agent-3" ]
}

@test "create: an exempt vault keeps Claude Code's default location" {
  run policy create <<< "{\"name\":\"agent-4\",\"cwd\":\"$HOME/cairn\"}"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "$HOME/cairn/.claude/worktrees/agent-4" ]
}

@test "create: outside a git repo fails" {
  run policy create <<< '{"name":"agent-5","cwd":"/"}'
  [ "$status" -ne 0 ]
}

@test "remove: a clean worktree is removed along with the hook's worktree-<name> branch" {
  policy create <<< "{\"name\":\"agent-6\",\"cwd\":\"$PRIMARY\"}"
  run policy remove <<< "{\"worktree_path\":\"$WORKTREES/demo/agent-6\"}"
  [ "$status" -eq 0 ]
  [ ! -e "$WORKTREES/demo/agent-6" ]
  ! git -C "$PRIMARY" show-ref --verify --quiet refs/heads/worktree-agent-6
}

@test "remove: keeps a worktree-<name> branch that has unmerged commits" {
  policy create <<< "{\"name\":\"agent-9\",\"cwd\":\"$PRIMARY\"}"
  echo change >> "$WORKTREES/demo/agent-9/README.md"
  git -C "$WORKTREES/demo/agent-9" commit -q -am change
  run policy remove <<< "{\"worktree_path\":\"$WORKTREES/demo/agent-9\"}"
  [ "$status" -eq 0 ]
  git -C "$PRIMARY" show-ref --verify --quiet refs/heads/worktree-agent-9
}

@test "remove: a dirty worktree is kept and the hook fails" {
  policy create <<< "{\"name\":\"agent-7\",\"cwd\":\"$PRIMARY\"}"
  echo change >> "$WORKTREES/demo/agent-7/README.md"
  run policy remove <<< "{\"worktree_path\":\"$WORKTREES/demo/agent-7\"}"
  [ "$status" -ne 0 ]
  [ -d "$WORKTREES/demo/agent-7" ]
}

@test "remove: an already-missing worktree is a no-op" {
  run policy remove <<< "{\"worktree_path\":\"$WORKTREES/demo/gone\"}"
  [ "$status" -eq 0 ]
}

@test "guard: unreadable hook input is blocked with exit 2" {
  run policy guard <<< 'not json'
  [ "$status" -eq 2 ]
  [[ "$output" == *"worktree-policy"* ]]
}

@test "guard: a crash inside the guard blocks the call, not exit 1" {
  run python3 - "$REPO_ROOT/hooks/worktree-policy.py" <<'PY'
import importlib.util, io, sys
spec = importlib.util.spec_from_file_location("policy", sys.argv[1])
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)
def boom(payload):
    raise RuntimeError("simulated crash")
policy.guard = boom
sys.argv = ["worktree-policy.py", "guard"]
sys.stdin = io.StringIO('{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"ls"}}')
policy.main()
PY
  [ "$status" -eq 2 ]
  [[ "$output" == *"worktree-policy"* ]]
  [[ "$output" == *"simulated crash"* ]]
}
