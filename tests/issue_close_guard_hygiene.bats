load test_helper.bash

# hooks/issue-close-guard.py, closing routes beyond `gh issue close`:
#   - the T3 set_issue_state MCP tool, which closed a walkthrough issue early;
#   - the ARGUS_OWNER_CLOSE=1 opt-in, which must not close a hygiene:* issue;
#   - a hygiene:* issue closes only from the orchestrator with hygiene:applying.
# gh is replaced by a fake on PATH: it prints FAKE_LABELS (space-separated), or
# exits 1 when FAKE_GH_FAIL=1.

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  unset CLAUDE_PROJECT_DIR
  HOOK="$REPO_ROOT/hooks/issue-close-guard.py"
  WORKER_DIR="$HOME/.t3/worktrees/widgets/fix-x"
  ORCHESTRATOR_DIR="$HOME/aquila"
  mkdir -p "$WORKER_DIR" "$HOME/aquila" "$HOME/afk" "$HOME/repos/widgets"
  FAKE_BIN="$HOME/bin"
  mkdir -p "$FAKE_BIN"
  printf '%s\n' \
    '#!/bin/sh' \
    'if [ "${FAKE_GH_FAIL:-0}" = 1 ]; then echo "fake gh failure" >&2; exit 1; fi' \
    'printf "%s" "${FAKE_LABELS:-}" | tr " " "\n"' \
    >"$FAKE_BIN/gh"
  chmod +x "$FAKE_BIN/gh"
  export PATH="$FAKE_BIN:$PATH"
  export FAKE_LABELS=""
  export FAKE_GH_FAIL=0
  ISSUE_URL="https://github.com/acme/widgets/issues/1618"
}

teardown() {
  teardown_fake_home
}

# mcp_guard <state> [cwd] [url]: a set_issue_state call from a session in cwd.
mcp_guard() {
  local payload
  payload="$(jq -nc --arg state "$1" --arg cwd "${2:-$WORKER_DIR}" --arg url "${3:-$ISSUE_URL}" \
    '{tool_name:"mcp__t3-code__set_issue_state", cwd:$cwd, tool_input:{url:$url, state:$state}}')"
  run python3 "$HOOK" <<<"$payload"
}

# bash_guard <command> [cwd]: a Bash call from a session in cwd.
bash_guard() {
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

# --- set_issue_state ----------------------------------------------------------

@test "set_issue_state to closed is blocked from a worker session" {
  mcp_guard closed
  blocked
  [[ "$output" == *"Resolution"* ]]
}

@test "set_issue_state to closed is allowed from the orchestrator workspace when no hygiene label" {
  FAKE_LABELS="type:bug wave:w2" mcp_guard closed "$ORCHESTRATOR_DIR"
  allowed
}

@test "set_issue_state to a state other than closed is allowed from a worker" {
  mcp_guard open
  allowed
}

@test "set_issue_state closed on a hygiene issue is blocked even from the orchestrator unless hygiene:applying" {
  FAKE_LABELS="hygiene:answered type:bug" mcp_guard closed "$ORCHESTRATOR_DIR"
  blocked
  [[ "$output" == *"hygiene"* ]]
}

@test "set_issue_state closed on a hygiene issue is allowed from the orchestrator at hygiene:applying" {
  FAKE_LABELS="hygiene:applying" mcp_guard closed "$ORCHESTRATOR_DIR"
  allowed
}

@test "set_issue_state closed on a hygiene:applying issue is blocked from a worker" {
  FAKE_LABELS="hygiene:applying" mcp_guard closed
  blocked
}

@test "set_issue_state closed fails closed when the label lookup fails" {
  FAKE_GH_FAIL=1 mcp_guard closed "$ORCHESTRATOR_DIR"
  blocked
}

# --- ARGUS_OWNER_CLOSE=1 opt-in on gh issue close ----------------------------

@test "the owner opt-in still closes a non-hygiene issue" {
  FAKE_LABELS="type:bug" bash_guard "ARGUS_OWNER_CLOSE=1 gh issue close 12 -R acme/widgets" "$HOME/repos/widgets"
  allowed
}

@test "the owner opt-in does not close a hygiene:answered issue" {
  FAKE_LABELS="hygiene:answered" bash_guard "ARGUS_OWNER_CLOSE=1 gh issue close 12 -R acme/widgets" "$HOME/repos/widgets"
  blocked
  [[ "$output" == *"hygiene"* ]]
}

@test "the owner opt-in does not close a hygiene issue from the orchestrator unless hygiene:applying" {
  FAKE_LABELS="hygiene:waiting" bash_guard "ARGUS_OWNER_CLOSE=1 gh issue close 12 -R acme/widgets" "$ORCHESTRATOR_DIR"
  blocked
}

@test "the owner opt-in fails closed when the label lookup fails" {
  FAKE_GH_FAIL=1 bash_guard "ARGUS_OWNER_CLOSE=1 gh issue close 12 -R acme/widgets" "$HOME/repos/widgets"
  blocked
}

# --- settings registration ----------------------------------------------------
