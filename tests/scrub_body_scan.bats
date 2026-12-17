#!/usr/bin/env bats
# Tests for scripts/scrub-body-scan.sh: post-time backstop scanner for GitHub issue, PR and
# comment events. Every leak value is built at runtime so this file
# holds no private-looking literal.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  command -v gitleaks > /dev/null || skip "gitleaks is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  setup_fake_home
  SCRIPT="$REPO_ROOT/scripts/scrub-body-scan.sh"
  GH_LOG="$HOME/gh-invoked.log"
  GH_STUB="$HOME/gh-stub"
  SUMMARY_FILE="$HOME/step-summary.md"
  cat > "$GH_STUB" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
if [ "${GH_STUB_FORBIDDEN:-0}" = "1" ]; then
  echo "gh: Resource not accessible by integration (HTTP 403)" >&2
  exit 1
fi
exit 0
EOF
  chmod +x "$GH_STUB"
  export GH_BIN="$GH_STUB"
  export GH_LOG
  export GITHUB_STEP_SUMMARY="$SUMMARY_FILE"
}

teardown() {
  teardown_fake_home
}

fake_email() {
  local at="@" dot="."
  printf 'alice%smail%sinvalid-tld-example%sorg' "$at" "$dot" "$dot"
}

fake_tailnet() {
  local dot="."
  printf 'box%stail8a7b6%sts%snet' "$dot" "$dot" "$dot"
}

fake_lan_ip() {
  local dot="."
  printf '192%s168%s55%s12' "$dot" "$dot" "$dot"
}

write_event() {
  local path="$1"
  cat > "$path"
}

@test "clean issue_comment passes with exit 0 and makes no gh calls" {
  local ev="$HOME/event.json"
  write_event "$ev" <<'JSON'
{
  "action": "created",
  "sender": {"login": "contributor"},
  "repository": {"full_name": "example/repo"},
  "issue": {"number": 12, "html_url": "https://github.com/example/repo/issues/12"},
  "comment": {
    "node_id": "IC_kwDOFake1",
    "html_url": "https://github.com/example/repo/issues/12#issuecomment-1",
    "body": "Clean comment referencing example.com only."
  }
}
JSON
  run bash "$SCRIPT" --event-name issue_comment --event-path "$ev" --repo example/repo --alert-user owner-handle
  [ "$status" -eq 0 ]
  [[ "$output" == *"scrub-body-scan: pass (0 findings)"* ]]
  [ ! -e "$GH_LOG" ]
}

@test "leaked issue_comment hides the comment via GraphQL minimizeComment, alerts owner, never prints value" {
  local ev="$HOME/event.json" leak
  leak="$(fake_email)"
  jq -n --arg body "Contact $leak for details." '{
    action: "created",
    sender: {login: "contributor"},
    repository: {full_name: "example/repo"},
    issue: {number: 12, html_url: "https://github.com/example/repo/issues/12"},
    comment: {
      node_id: "IC_kwDOFakeLeak1",
      html_url: "https://github.com/example/repo/issues/12#issuecomment-9",
      body: $body
    }
  }' > "$ev"

  run bash "$SCRIPT" --event-name issue_comment --event-path "$ev" --repo example/repo --alert-user owner-handle
  [ "$status" -eq 1 ]
  [[ "$output" == *"personal-email"* ]]
  [[ "$output" != *"$leak"* ]]
  [ -f "$GH_LOG" ]
  grep -q 'api graphql' "$GH_LOG"
  grep -q 'minimizeComment' "$GH_LOG"
  grep -q 'IC_kwDOFakeLeak1' "$GH_LOG"
  grep -q 'issue comment 12' "$GH_LOG"
  [ -f "$SUMMARY_FILE" ]
  grep -q 'personal-email' "$SUMMARY_FILE"
  ! grep -qF "$leak" "$SUMMARY_FILE"
  ! grep -qF "$leak" "$GH_LOG"
}

@test "leaked pull_request_review_comment hides the review comment and alerts on the PR" {
  local ev="$HOME/event.json" leak
  leak="$(fake_tailnet)"
  jq -n --arg body "Check https://$leak/status" '{
    action: "created",
    sender: {login: "reviewer"},
    repository: {full_name: "example/repo"},
    pull_request: {number: 34, html_url: "https://github.com/example/repo/pull/34"},
    comment: {
      node_id: "PRRC_kwDOFakeLeak2",
      html_url: "https://github.com/example/repo/pull/34#discussion_r1",
      body: $body
    }
  }' > "$ev"

  run bash "$SCRIPT" --event-name pull_request_review_comment --event-path "$ev" --repo example/repo --alert-user owner-handle
  [ "$status" -eq 1 ]
  [[ "$output" == *"tailnet-hostname"* ]]
  [[ "$output" != *"$leak"* ]]
  grep -q 'minimizeComment' "$GH_LOG"
  grep -q 'PRRC_kwDOFakeLeak2' "$GH_LOG"
  grep -q 'issue comment 34' "$GH_LOG"
  ! grep -qF "$leak" "$GH_LOG"
}

@test "leaked issues body flags the issue with label and alert comment, never prints value" {
  local ev="$HOME/event.json" leak
  leak="$(fake_lan_ip)"
  jq -n --arg body "Server runs at $leak." '{
    action: "opened",
    sender: {login: "reporter"},
    repository: {full_name: "example/repo"},
    issue: {
      number: 55,
      node_id: "I_kwDOFake55",
      title: "Clean title",
      html_url: "https://github.com/example/repo/issues/55",
      body: $body
    }
  }' > "$ev"

  run bash "$SCRIPT" --event-name issues --event-path "$ev" --repo example/repo --alert-user owner-handle --flag-label scrub-alert
  [ "$status" -eq 1 ]
  [[ "$output" == *"lan-ip"* ]]
  [[ "$output" != *"$leak"* ]]
  grep -q 'issue edit 55' "$GH_LOG"
  grep -q 'scrub-alert' "$GH_LOG"
  grep -q 'issue comment 55' "$GH_LOG"
  ! grep -q 'minimizeComment' "$GH_LOG"
  ! grep -qF "$leak" "$GH_LOG"
}

@test "leaked pull_request title or body flags the PR and handles fork read-only 403 gracefully" {
  local ev="$HOME/event.json" leak
  leak="$(fake_email)"
  jq -n --arg title "Fix config for $leak" '{
    action: "opened",
    sender: {login: "fork-user"},
    repository: {full_name: "example/repo"},
    pull_request: {
      number: 77,
      node_id: "PR_kwDOFake77",
      title: $title,
      html_url: "https://github.com/example/repo/pull/77",
      body: "Clean body text.",
      head: {repo: {full_name: "fork-user/repo", fork: true}}
    }
  }' > "$ev"

  GH_STUB_FORBIDDEN=1 run bash "$SCRIPT" --event-name pull_request --event-path "$ev" --repo example/repo --alert-user owner-handle
  [ "$status" -eq 1 ]
  [[ "$output" == *"personal-email"* ]]
  [[ "$output" != *"$leak"* ]]
  [ -f "$SUMMARY_FILE" ]
  grep -q 'personal-email' "$SUMMARY_FILE"
  ! grep -qF "$leak" "$SUMMARY_FILE"
}

@test "body with shell metacharacters is scanned as a file and never executed" {
  local ev="$HOME/event.json" sentinel="$HOME/pwned-sentinel"
  jq -n --arg body "\$(touch $sentinel) \`touch $sentinel\` \"' ; echo pwn" '{
    action: "created",
    sender: {login: "contributor"},
    repository: {full_name: "example/repo"},
    issue: {number: 19, html_url: "https://github.com/example/repo/issues/19"},
    comment: {
      node_id: "IC_kwDOFakeMeta",
      html_url: "https://github.com/example/repo/issues/19#issuecomment-2",
      body: $body
    }
  }' > "$ev"

  run bash "$SCRIPT" --event-name issue_comment --event-path "$ev" --repo example/repo
  [ "$status" -eq 0 ]
  [ ! -e "$sentinel" ]
}

@test "skips events authored by github-actions[bot] to prevent self-trigger loops" {
  local ev="$HOME/event.json"
  write_event "$ev" <<'JSON'
{
  "action": "created",
  "sender": {"login": "github-actions[bot]"},
  "repository": {"full_name": "example/repo"},
  "issue": {"number": 12, "html_url": "https://github.com/example/repo/issues/12"},
  "comment": {
    "node_id": "IC_kwDOBot1",
    "html_url": "https://github.com/example/repo/issues/12#issuecomment-10",
    "body": "Scrub backstop alert"
  }
}
JSON
  run bash "$SCRIPT" --event-name issue_comment --event-path "$ev" --repo example/repo
  [ "$status" -eq 0 ]
  [ ! -e "$GH_LOG" ]
}

@test "rejects unsupported event names with exit 2" {
  local ev="$HOME/event.json"
  printf '{}\n' > "$ev"
  run bash "$SCRIPT" --event-name push --event-path "$ev" --repo example/repo
  [ "$status" -eq 2 ]
}
