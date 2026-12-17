#!/usr/bin/env bats
# Tests for hooks/body-scan-guard.py (PreToolUse hook for T3 issue and PR tools).
# Every leak value is built at runtime so this file holds no private-looking literal.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  command -v gitleaks > /dev/null || skip "gitleaks is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  setup_fake_home
  HOOK="$REPO_ROOT/hooks/body-scan-guard.py"
}

teardown() {
  teardown_fake_home
}

fake_email() {
  local at="@" dot="."
  printf 'carol%smail%sinvalid-tld-example%sorg' "$at" "$dot" "$dot"
}

fake_tailnet() {
  local dot="."
  printf 'host%stail7c6b5%sts%snet' "$dot" "$dot" "$dot"
}

run_hook() {
  local payload="$1"
  run python3 "$HOOK" <<< "$payload"
}

@test "allows clean pull_request_create, create_issue and comment_on_issue payloads" {
  run_hook '{"tool_name":"mcp__t3-code__pull_request_create","tool_input":{"title":"docs: update README","body":"Clean summary for example.com"}}'
  [ "$status" -eq 0 ]

  run_hook '{"tool_name":"mcp__t3-code__create_issue","tool_input":{"title":"feat: add test","body":"No private values here."}}'
  [ "$status" -eq 0 ]

  run_hook '{"tool_name":"mcp__t3-code__comment_on_issue","tool_input":{"url":"https://github.com/example/repo/issues/1","body":"Looks good."}}'
  [ "$status" -eq 0 ]
}

@test "blocks pull_request_create with a seeded leak in body without printing the leaked value" {
  local leak payload
  leak="$(fake_email)"
  payload="$(jq -nc --arg leak "$leak" '{tool_name:"mcp__t3-code__pull_request_create",tool_input:{title:"feat: add thing",body:("Contact " + $leak)}}')"
  run_hook "$payload"
  [ "$status" -eq 2 ]
  [[ "$output" == *"personal-email"* ]]
  [[ "$output" != *"$leak"* ]]
}

@test "blocks create_issue and comment_on_issue with a seeded leak in title or body" {
  local leak payload
  leak="$(fake_tailnet)"
  payload="$(jq -nc --arg leak "$leak" '{tool_name:"mcp__t3-code__create_issue",tool_input:{title:("Fix " + $leak),body:"clean"}}')"
  run_hook "$payload"
  [ "$status" -eq 2 ]
  [[ "$output" == *"tailnet-hostname"* ]]
  [[ "$output" != *"$leak"* ]]

  payload="$(jq -nc --arg leak "$leak" '{tool_name:"mcp__t3-code__comment_on_issue",tool_input:{body:("Tested on " + $leak)}}')"
  run_hook "$payload"
  [ "$status" -eq 2 ]
  [[ "$output" == *"tailnet-hostname"* ]]
  [[ "$output" != *"$leak"* ]]
}

@test "blocks deferred mcp__t3-code__tool_call invoking pull_request_create, pull_request_review or comment_on_issue with a leak" {
  local leak payload
  leak="$(fake_email)"
  payload="$(jq -nc --arg leak "$leak" '{tool_name:"mcp__t3-code__tool_call",tool_input:{name:"pull_request_create",arguments:{title:"clean",body:("Email " + $leak)}}}')"
  run_hook "$payload"
  [ "$status" -eq 2 ]
  [[ "$output" == *"personal-email"* ]]
  [[ "$output" != *"$leak"* ]]

  payload="$(jq -nc --arg leak "$leak" '{tool_name:"mcp__t3-code__tool_call",tool_input:{name:"pull_request_review",arguments:{verdict:"comment",body:"ok",comments:[{path:"a.txt",line:1,body:("See " + $leak)}]}}}')"
  run_hook "$payload"
  [ "$status" -eq 2 ]
  [[ "$output" == *"personal-email"* ]]
  [[ "$output" != *"$leak"* ]]
}

@test "ignores unrelated tool calls" {
  local leak payload
  leak="$(fake_email)"
  payload="$(jq -nc --arg leak "$leak" '{tool_name:"mcp__t3-code__tool_call",tool_input:{name:"pull_request_read",arguments:{body:$leak}}}')"
  run_hook "$payload"
  [ "$status" -eq 0 ]
}

@test "fails closed (exit 2) when the scanner script fails" {
  local broken="$HOME/broken.sh"
  printf '#!/usr/bin/env bash\necho "scanner unavailable" >&2\nexit 2\n' > "$broken"
  chmod +x "$broken"
  BODY_SCAN_SCRIPT="$broken" run_hook '{"tool_name":"mcp__t3-code__comment_on_issue","tool_input":{"body":"clean"}}'
  [ "$status" -eq 2 ]
  [[ "$output" == *"body-scan-guard"* ]]
}
