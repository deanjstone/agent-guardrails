#!/usr/bin/env bats
#
# Wiring of .github/workflows/anti-slop-drift.yml. It holds a cross-repo
# read token, so it must never start on a pull request (tests/public_safe.bats bans a secret
# there), and it tolerates an unreadable private repo only while that token is unset.

load test_helper.bash

setup() {
  WF="$(repo_root)/.github/workflows/anti-slop-drift.yml"
}

@test "it starts on a push to main, daily and by hand, and never on a pull request" {
  grep -qE '^  push:$' "$WF"
  grep -qE '^    branches: \[main\]$' "$WF"
  grep -qE '^  schedule:$' "$WF"
  grep -qE '^  workflow_dispatch:$' "$WF"
  run grep -nE '^  pull_request(_target)?:' "$WF"
  [ "$status" -ne 0 ]
}

@test "its one job runs on a GitHub-hosted ubuntu-latest runner" {
  [ "$(grep -cE '^  [a-z-]+:$' <(sed -n '/^jobs:/,$p' "$WF"))" -eq 1 ]
  grep -qxF "    runs-on: ubuntu-latest" "$WF"
}

@test "the token is read-only and the cross-repo secret falls back to the job token" {
  if grep -E ': write' "$WF"; then false; fi
  grep -qF 'GH_TOKEN: ${{ secrets.ANTI_SLOP_READ_TOKEN || github.token }}' "$WF"
}

@test "--allow-unreadable is passed only while the read token is unset" {
  grep -qF 'READ_TOKEN_SET: ${{ secrets.ANTI_SLOP_READ_TOKEN != '"''"' }}' "$WF"
  grep -qF 'if [ "$READ_TOKEN_SET" != true ]; then' "$WF"
  grep -qF 'flags+=(--allow-unreadable)' "$WF"
  grep -qF 'bash scripts/anti-slop-check.sh "${flags[@]}"' "$WF"
}
