#!/usr/bin/env bats
# Tests for scripts/scrub-scan.sh: --install-hook, --pre-push, --file, --config, --repo.
# Every test value is constructed at runtime so this file holds no private-looking literal.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  command -v gitleaks > /dev/null || skip "gitleaks is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  setup_fake_home
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
}

teardown() {
  teardown_fake_home
}

make_repo() {
  local dir="$1"
  mkdir -p "$dir"
  git -c core.hooksPath=/dev/null init -q -b main "$dir"
  printf 'clean readme\n' > "$dir/README.md"
  git -c core.hooksPath=/dev/null -C "$dir" add README.md
  git -c core.hooksPath=/dev/null -C "$dir" commit -q -m "init"
}

fake_email() {
  local at="@" dot="."
  printf 'alice%smail%sinvalid-tld-example%sorg' "$at" "$dot" "$dot"
}

fake_tailnet() {
  local dot="."
  printf 'box%stail1a2b3%sts%snet' "$dot" "$dot" "$dot"
}

@test "--file passes on a clean text file" {
  local body="$HOME/clean.md"
  printf 'Summary of changes for example.com\n' > "$body"
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --file "$body"
  [ "$status" -eq 0 ]
  [[ "$output" == *"scrub-scan: pass (0 findings)"* ]]
}

@test "--file fails on a seeded leak and never prints the leaked value" {
  local body="$HOME/leak.md"
  local leak
  leak="$(fake_email)"
  printf 'Contact %s for details\n' "$leak" > "$body"
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --file "$body"
  [ "$status" -eq 1 ]
  [[ "$output" == *"scrub-scan: FAIL: 1 finding(s)"* ]]
  [[ "$output" == *"personal-email"* ]]
  [[ "$output" != *"$leak"* ]]
}

@test "--file exits 2 on a missing file" {
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --file "$HOME/does-not-exist.md"
  [ "$status" -eq 2 ]
}

@test "--install-hook installs an executable pre-push hook in one command and is idempotent" {
  local target="$HOME/sample-repo"
  make_repo "$target"
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --install-hook "$target"
  [ "$status" -eq 0 ]
  [ -x "$target/.git/hooks/pre-push" ]
  grep -q 'installed by scrub-scan.sh' "$target/.git/hooks/pre-push"
  # Re-running is idempotent.
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --install-hook "$target"
  [ "$status" -eq 0 ]
}

@test "--install-hook refuses to overwrite an existing unrelated pre-push hook" {
  local target="$HOME/custom-hook-repo"
  make_repo "$target"
  mkdir -p "$target/.git/hooks"
  printf '#!/usr/bin/env bash\necho custom\n' > "$target/.git/hooks/pre-push"
  chmod +x "$target/.git/hooks/pre-push"
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --install-hook "$target"
  [ "$status" -eq 2 ]
  grep -q 'echo custom' "$target/.git/hooks/pre-push"
}

@test "installed pre-push hook allows a clean push and blocks a commit with a seeded leak" {
  local target="$HOME/push-repo"
  local remote="$HOME/push-remote.git"
  make_repo "$target"
  git init -q --bare "$remote"
  git -C "$target" remote add origin "$remote"
  bash "$REPO_ROOT/scripts/scrub-scan.sh" --install-hook "$target"

  # Clean push succeeds (explicitly using the repo's own hooks dir).
  run git -c core.hooksPath="$target/.git/hooks" -C "$target" push -q origin main
  [ "$status" -eq 0 ]

  # Commit a seeded leak and try to push: pre-push must refuse without printing the value.
  local leak
  leak="$(fake_tailnet)"
  printf 'host = "%s"\n' "$leak" > "$target/config.txt"
  git -c core.hooksPath=/dev/null -C "$target" add config.txt
  git -c core.hooksPath=/dev/null -C "$target" commit -q -m "add leak"
  run git -c core.hooksPath="$target/.git/hooks" -C "$target" push -q origin main
  [ "$status" -ne 0 ]
  [[ "$output" == *"tailnet-hostname"* ]]
  [[ "$output" != *"$leak"* ]]
}

@test "--pre-push skips branch deletions (zero sha)" {
  local target="$HOME/delete-repo"
  make_repo "$target"
  local zero="0000000000000000000000000000000000000000"
  local sha
  sha="$(git -C "$target" rev-parse HEAD)"
  run bash -c 'cd "$1" && printf "(delete) %s refs/heads/old %s\n" "$2" "$3" | bash "$4/scripts/scrub-scan.sh" --pre-push origin https://example.com/repo.git' \
    _ "$target" "$zero" "$sha" "$REPO_ROOT"
  [ "$status" -eq 0 ]
}

@test "--head --repo scans another repo cleanly and catches leaks using shared rules when no .gitleaks.toml exists" {
  local target="$HOME/other-repo"
  make_repo "$target"
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --head --repo "$target"
  [ "$status" -eq 0 ]
  [[ "$output" == *"scrub-scan: pass (0 findings)"* ]]

  local leak
  leak="$(fake_email)"
  printf 'owner=%s\n' "$leak" > "$target/notes.txt"
  git -c core.hooksPath=/dev/null -C "$target" add notes.txt
  git -c core.hooksPath=/dev/null -C "$target" commit -q -m "add email"
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --head --repo "$target"
  [ "$status" -eq 1 ]
  [[ "$output" == *"personal-email"* ]]
  [[ "$output" != *"$leak"* ]]
}
