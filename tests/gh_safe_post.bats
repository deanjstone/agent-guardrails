#!/usr/bin/env bats
# Tests for scripts/gh-safe-post.sh: body-file scan wrapper for gh issue|pr create|comment|edit.
# Every leak value is built at runtime so this file holds no private-looking literal.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  command -v gitleaks > /dev/null || skip "gitleaks is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  setup_fake_home
  GH_LOG="$HOME/gh-invoked.log"
  GH_STUB="$HOME/gh-stub"
  cat > "$GH_STUB" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$GH_LOG"
echo "https://github.com/example/repo/issues/1"
EOF
  chmod +x "$GH_STUB"
  export GH_BIN="$GH_STUB"
  export GH_LOG
}

teardown() {
  teardown_fake_home
}

fake_email() {
  local at="@" dot="."
  printf 'bob%smail%sinvalid-tld-example%sorg' "$at" "$dot" "$dot"
}

fake_tailnet() {
  local dot="."
  printf 'node%stail9f8e7%sts%snet' "$dot" "$dot" "$dot"
}

fake_lan_ip() {
  local dot="."
  printf '192%s168%s42%s17' "$dot" "$dot" "$dot"
}

@test "posts cleanly when --body-file has no findings" {
  local body="$HOME/clean-body.md"
  printf 'Summary: updated docs for example.com\n' > "$body"
  run bash "$REPO_ROOT/scripts/gh-safe-post.sh" issue comment 42 -R example/repo --body-file "$body"
  [ "$status" -eq 0 ]
  [ -f "$GH_LOG" ]
  grep -qx 'issue' "$GH_LOG"
  grep -qx 'comment' "$GH_LOG"
  grep -qx "$body" "$GH_LOG"
}

@test "refuses to post on a seeded leak in --body-file and never invokes gh or prints the value" {
  local body="$HOME/leak-body.md"
  local leak
  leak="$(fake_email)"
  printf 'Reach out to %s for access.\n' "$leak" > "$body"
  run bash "$REPO_ROOT/scripts/gh-safe-post.sh" issue comment 42 -R example/repo --body-file "$body"
  [ "$status" -eq 1 ]
  [ ! -e "$GH_LOG" ]
  [[ "$output" == *"personal-email"* ]]
  [[ "$output" != *"$leak"* ]]
}

@test "refuses to post on a seeded leak in pr create --body-file=path" {
  local body="$HOME/pr-leak.md"
  local leak
  leak="$(fake_tailnet)"
  printf 'Tested against https://%s/health\n' "$leak" > "$body"
  run bash "$REPO_ROOT/scripts/gh-safe-post.sh" pr create --title "chore: clean title" "--body-file=$body"
  [ "$status" -eq 1 ]
  [ ! -e "$GH_LOG" ]
  [[ "$output" == *"tailnet-hostname"* ]]
  [[ "$output" != *"$leak"* ]]
}

@test "refuses to post on a seeded leak in --title or inline --body" {
  local body="$HOME/clean.md"
  local leak
  leak="$(fake_lan_ip)"
  printf 'Clean body text.\n' > "$body"
  run bash "$REPO_ROOT/scripts/gh-safe-post.sh" issue create --title "Fix host $leak" --body-file "$body"
  [ "$status" -eq 1 ]
  [ ! -e "$GH_LOG" ]
  [[ "$output" == *"lan-ip"* ]]
  [[ "$output" != *"$leak"* ]]

  run bash "$REPO_ROOT/scripts/gh-safe-post.sh" pr comment 7 --body "Host is $leak"
  [ "$status" -eq 1 ]
  [ ! -e "$GH_LOG" ]
  [[ "$output" == *"lan-ip"* ]]
  [[ "$output" != *"$leak"* ]]
}

@test "scans stdin when --body-file - is used and forwards a temp file to gh" {
  local leak
  leak="$(fake_email)"
  run bash -c 'printf "clean stdin body\n" | bash "$1/scripts/gh-safe-post.sh" issue comment 9 --body-file -' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ -f "$GH_LOG" ]

  rm -f "$GH_LOG"
  run bash -c 'printf "leak: %s\n" "$2" | bash "$1/scripts/gh-safe-post.sh" issue comment 9 --body-file -' _ "$REPO_ROOT" "$leak"
  [ "$status" -eq 1 ]
  [ ! -e "$GH_LOG" ]
  [[ "$output" != *"$leak"* ]]
}

@test "refuses unsupported subcommands, missing body flags, or missing body files (exit 2)" {
  run bash "$REPO_ROOT/scripts/gh-safe-post.sh" issue view 1
  [ "$status" -eq 2 ]
  [ ! -e "$GH_LOG" ]

  run bash "$REPO_ROOT/scripts/gh-safe-post.sh" issue comment 1
  [ "$status" -eq 2 ]
  [ ! -e "$GH_LOG" ]

  run bash "$REPO_ROOT/scripts/gh-safe-post.sh" issue comment 1 --body-file "$HOME/missing.md"
  [ "$status" -eq 2 ]
  [ ! -e "$GH_LOG" ]
}

@test "fails closed when the scanner exits 2" {
  local body="$HOME/clean.md"
  printf 'Clean body.\n' > "$body"
  local broken="$HOME/broken-scan.sh"
  printf '#!/usr/bin/env bash\necho "broken scanner" >&2\nexit 2\n' > "$broken"
  chmod +x "$broken"
  SCRUB_SCAN_SCRIPT="$broken" run bash "$REPO_ROOT/scripts/gh-safe-post.sh" issue comment 1 --body-file "$body"
  [ "$status" -eq 2 ]
  [ ! -e "$GH_LOG" ]
}
