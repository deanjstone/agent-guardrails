load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  ADAPTER="$REPO_ROOT/hooks/agy-hook-adapter.py"
  export GIT_CONFIG_GLOBAL=/dev/null
}

teardown() {
  teardown_fake_home
}

@test "pre-tool translates run_command allow, deny (exit 2), and ask (hookSpecificOutput -> force_ask)" {
  local stub="$HOME/stub-hook.py"
  cat > "$stub" <<'PY'
import json, sys
p = json.load(sys.stdin)
assert p["tool_name"] == "Bash"
cmd = p["tool_input"]["command"]
if "deny-me" in cmd:
    sys.stderr.write("blocked by policy\n")
    sys.exit(2)
if "ask-me" in cmd:
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "ask",
        "permissionDecisionReason": "needs confirm",
    }}))
    sys.exit(0)
sys.exit(0)
PY

  run python3 "$ADAPTER" pre-tool -- python3 "$stub" <<< '{"conversationId":"c1","cwd":"/tmp","toolCall":{"name":"run_command","args":{"CommandLine":"ls -la"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "allow" ]

  run python3 "$ADAPTER" pre-tool -- python3 "$stub" <<< '{"conversationId":"c1","cwd":"/tmp","toolCall":{"name":"run_command","args":{"CommandLine":"deny-me"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
  [[ "$(jq -r '.reason' <<< "$output")" == *"blocked by policy"* ]]

  run python3 "$ADAPTER" pre-tool -- python3 "$stub" <<< '{"conversationId":"c1","cwd":"/tmp","toolCall":{"name":"run_command","args":{"CommandLine":"ask-me"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "force_ask" ]
  [ "$(jq -r '.reason' <<< "$output")" = "needs confirm" ]
}

@test "pre-tool fails closed on invalid stdin JSON, target crash, or target timeout" {
  run python3 "$ADAPTER" pre-tool -- true <<< 'not-json'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]

  run python3 "$ADAPTER" pre-tool -- python3 -c 'import sys; sys.exit(1)' <<< '{"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
  [[ "$(jq -r '.reason' <<< "$output")" == *"failing closed"* ]]

  run python3 "$ADAPTER" pre-tool --timeout 0.2 -- sleep 5 <<< '{"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
  [[ "$(jq -r '.reason' <<< "$output")" == *"timed out"* ]]
}

@test "pre-tool translates write_file and edit_file to Write/Edit for worktree-policy" {
  mkdir -p "$HOME/repos/demo/.git"
  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$REPO_ROOT/hooks/worktree-policy.py" guard \
    <<< "{\"cwd\":\"$HOME/repos/demo\",\"toolCall\":{\"name\":\"edit_file\",\"args\":{\"Path\":\"$HOME/repos/demo/a.txt\",\"Target\":\"old\",\"Replacement\":\"new\"}}}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
  [[ "$(jq -r '.reason' <<< "$output")" == *"deploy copy"* ]]

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$REPO_ROOT/hooks/worktree-policy.py" guard \
    <<< "{\"cwd\":\"$HOME\",\"toolCall\":{\"name\":\"write_file\",\"args\":{\"Path\":\"$HOME/repos/demo/b.txt\",\"Content\":\"x\"}}}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
}

@test "pre-tool forces approval on email send/reply via email-send-guard and allows reads" {
  local guard="$REPO_ROOT/hooks/email-send-guard.py"

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"email","ToolName":"send_email","Arguments":{"to":"recipient@example.com"}}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "force_ask" ]

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"mcp_email_reply_to_conversation","args":{"conversationId":"1"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "force_ask" ]

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"email","ToolName":"list_conversations","Arguments":{}}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "allow" ]

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"email-service","ToolName":"send_email","Arguments":{"to":"recipient@example.com"}}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "force_ask" ]

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"mcp_email-service_reply_to_conversation","args":{"conversationId":"1"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "force_ask" ]

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"email-service","ToolName":"list_conversations","Arguments":{}}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "allow" ]
}

@test "pre-tool translates CLI file tools view_file, write_to_file, replace_file_content, multi_replace_file_content" {
  mkdir -p "$HOME/repos/demo/.git" "$HOME/.gemini/config"
  printf '[]\n' > "$HOME/.gemini/config/hooks.json"

  # view_file on .env -> secret-shape-guard denies
  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$REPO_ROOT/hooks/secret-shape-guard.py" \
    <<< "{\"cwd\":\"$HOME\",\"toolCall\":{\"name\":\"view_file\",\"args\":{\"AbsolutePath\":\"$HOME/app/.env\"}}}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]

  # replace_file_content on live hooks.json -> deploy-gate denies
  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$REPO_ROOT/hooks/deploy-gate.py" \
    <<< "{\"cwd\":\"$HOME\",\"toolCall\":{\"name\":\"replace_file_content\",\"args\":{\"TargetFile\":\"$HOME/.gemini/config/hooks.json\",\"TargetContent\":\"[]\",\"ReplacementContent\":\"{}\"}}}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]

  # multi_replace_file_content on deploy copy -> worktree-policy denies
  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$REPO_ROOT/hooks/worktree-policy.py" guard \
    <<< "{\"cwd\":\"$HOME/repos/demo\",\"toolCall\":{\"name\":\"multi_replace_file_content\",\"args\":{\"TargetFile\":\"$HOME/repos/demo/a.txt\",\"ReplacementChunks\":[]}}}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]

  # write_to_file on deploy copy -> worktree-policy denies
  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$REPO_ROOT/hooks/worktree-policy.py" guard \
    <<< "{\"cwd\":\"$HOME\",\"toolCall\":{\"name\":\"write_to_file\",\"args\":{\"TargetFile\":\"$HOME/repos/demo/b.txt\",\"CodeContent\":\"x\"}}}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
}

@test "pre-tool fails closed on non-UTF-8 output from target hook" {
  run python3 "$ADAPTER" pre-tool -- python3 -c 'import sys; sys.stdout.buffer.write(b"\xff\xfe\x00"); sys.exit(2)' \
    <<< '{"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]

  run python3 "$ADAPTER" pre-tool -- python3 -c 'import sys; sys.stderr.buffer.write(b"\xff\xfe"); sys.exit(1)' \
    <<< '{"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
}

@test "agy-permissions-guard denies tailscale funnel, asks on bw/curl-write/systemctl/sudo/journalctl, allows reads" {
  local guard="$REPO_ROOT/hooks/agy-permissions-guard.py"

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"run_command","args":{"CommandLine":"tailscale funnel 3000"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]

  local cmd
  for cmd in \
    "bw get password my-item" \
    "bw list items" \
    "bw --session X get my-item" \
    "bw --raw get my-item" \
    "/usr/local/bin/bw get my-item" \
    "bash -c 'bw get my-item'" \
    'echo `bw get my-item`' \
    "curl -X POST https://example.com/api" \
    "curl -X 'POST' https://example.com/api" \
    "curl -sXPOST https://example.com/api" \
    "curl -sd a=1 https://example.com/api" \
    "curl -F f=@a https://example.com/api" \
    "curl --json '{}' https://example.com/api" \
    "curl -T /tmp/a https://example.com/api" \
    $'curl \\\n-X POST https://example.com/api' \
    "curl --data foo=bar https://example.com/api" \
    "curl -d '{}' https://example.com/api" \
    "curl --upload-file /tmp/a https://example.com/api" \
    "systemctl --user restart t3-code" \
    "systemctl --user disable t3-code" \
    "systemctl --user --now enable t3-code" \
    "sudo apt update" \
    "/usr/bin/sudo ls" \
    '\sudo ls' \
    "bash -c 'sudo ls'" \
    "ssh labbox sudo systemctl restart caddy" \
    "journalctl --vacuum-time=1d" \
    "journalctl --rotate" \
    "bash scripts/cf-expose.sh" \
    "python3 scripts/prune-merged-branches.py --apply" \
    'echo "unclosed quote'; do
    run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
      <<< "$(jq -n --arg c "$cmd" '{toolCall:{name:"run_command",args:{CommandLine:$c}}}')"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.decision' <<< "$output")" = "force_ask" ]
  done

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"run_command","args":{"CommandLine":"/usr/bin/tailscale funnel 3000"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"bitwarden","ToolName":"get","Arguments":{"id":"1"}}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "force_ask" ]

  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
    <<< '{"toolCall":{"name":"mcp_bitwarden_get","args":{"id":"1"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "force_ask" ]

  for cmd in \
    "tailscale serve 3000" \
    "curl https://example.com" \
    "systemctl --user status t3-code" \
    "journalctl --user -u t3-code -n 20" \
    "git status"; do
    run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$guard" \
      <<< "$(jq -n --arg c "$cmd" '{toolCall:{name:"run_command",args:{CommandLine:$c}}}')"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.decision' <<< "$output")" = "allow" ]
  done
}

@test "pre-tool forwards run_command Cwd to deploy-gate and worktree-policy (Finding 1)" {
  mkdir -p "$HOME/repos/demo" "$HOME/deploy-repo"
  git -C "$HOME/repos/demo" init -q
  git -C "$HOME/deploy-repo" init -q -b deploy

  # git push in a deploy-branch repo via Cwd while session cwd is $HOME -> deploy-gate denies
  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$REPO_ROOT/hooks/deploy-gate.py" \
    <<< "{\"cwd\":\"$HOME\",\"toolCall\":{\"name\":\"run_command\",\"args\":{\"CommandLine\":\"git push\",\"Cwd\":\"$HOME/deploy-repo\"}}}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]

  # git commit in a primary checkout via Cwd while session cwd is $HOME -> worktree-policy denies
  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$REPO_ROOT/hooks/worktree-policy.py" guard \
    <<< "{\"cwd\":\"$HOME\",\"toolCall\":{\"name\":\"run_command\",\"args\":{\"CommandLine\":\"git commit -m x\",\"Cwd\":\"$HOME/repos/demo\"}}}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
}

@test "pre-tool fails closed on non-JSON or malformed stdout with exit 0 (Finding 6)" {
  run python3 "$ADAPTER" pre-tool -- printf 'not valid json\n' \
    <<< '{"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]

  run python3 "$ADAPTER" pre-tool -- printf '{"unexpected":true}\n' \
    <<< '{"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
}

@test "deploy-gate blocks uninstall-antigravity-parity.sh (Finding 2)" {
  run python3 "$ADAPTER" pre-tool -- /usr/bin/python3 "$REPO_ROOT/hooks/deploy-gate.py" \
    <<< '{"cwd":"/tmp","toolCall":{"name":"run_command","args":{"CommandLine":"bash scripts/uninstall-antigravity-parity.sh"}}}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "deny" ]
}

@test "session-start injects plain stdout and additionalContext JSON, failing open on errors" {
  run python3 "$ADAPTER" session-start -- printf 'hello session\n' <<< '{"conversationId":"c1","cwd":"/tmp"}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.injectSteps[0].systemMessage.systemMessage' <<< "$output")" = "hello session" ]

  run python3 "$ADAPTER" session-start -- printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"from notice board"}}\n' \
    <<< '{"conversationId":"c1","cwd":"/tmp"}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.injectSteps[0].systemMessage.systemMessage' <<< "$output")" = "from notice board" ]

  run python3 "$ADAPTER" session-start -- python3 -c 'import sys; sys.exit(1)' <<< '{"conversationId":"c1"}'
  [ "$status" -eq 0 ]
  [ "$(jq -c '.' <<< "$output")" = "{}" ]
}

@test "session-start --background returns {} immediately after spawning" {
  local marker="$HOME/bg-ran"
  run python3 "$ADAPTER" session-start --background -- bash -c "touch '$marker'" <<< '{"conversationId":"c1","cwd":"'"$HOME"'"}'
  [ "$status" -eq 0 ]
  [ "$(jq -c '.' <<< "$output")" = "{}" ]
  for _ in $(seq 1 40); do [ -e "$marker" ] && break; sleep 0.05; done
  [ -e "$marker" ]
}

@test "first-prompt runs only when invocationNum is 0 and stop emits allow" {
  run python3 "$ADAPTER" first-prompt -- printf 'injected memory list\n' \
    <<< '{"conversationId":"c1","invocationNum":0,"lastUserInput":"hi","cwd":"/tmp"}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.injectSteps[0].systemMessage.systemMessage' <<< "$output")" = "injected memory list" ]

  run python3 "$ADAPTER" first-prompt -- printf 'should not run\n' \
    <<< '{"conversationId":"c1","invocationNum":1,"lastUserInput":"hi","cwd":"/tmp"}'
  [ "$status" -eq 0 ]
  [ "$(jq -c '.' <<< "$output")" = "{}" ]

  run python3 "$ADAPTER" stop -- true <<< '{"conversationId":"c1","cwd":"/tmp"}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.decision' <<< "$output")" = "allow" ]
}
