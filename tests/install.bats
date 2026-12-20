#!/usr/bin/env bats
# Tests for scripts/install.sh: usage, syntax, and its pinned gitleaks matching CI.
# The install itself is network and apt work; the README's clean-machine run covers it.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  INSTALL="$REPO_ROOT/scripts/install.sh"
  CI="$REPO_ROOT/.github/workflows/ci.yml"
}

ci_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}: \([^[:space:]]*\).*/\1/p" "$CI" | head -n 1
}

script_value() {
  local key="$1"
  sed -n "s/^${key}=\"\(.*\)\"\$/\\1/p" "$INSTALL" | head -n 1
}

@test "install script has valid bash syntax" {
  [ -f "$INSTALL" ]
  bash -n "$INSTALL"
}

@test "install --help prints usage and exits 0" {
  run bash "$INSTALL" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"usage:"* ]]
}

@test "install refuses an unknown option" {
  run bash "$INSTALL" --bogus
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown option"* || "$output" == *"usage:"* ]]
}

@test "install pins the same gitleaks version and sha256 as CI" {
  [ "$(script_value GITLEAKS_VERSION)" != "" ]
  [ "$(script_value GITLEAKS_VERSION)" = "$(ci_value GITLEAKS_VERSION)" ]
  [ "$(script_value GITLEAKS_SHA256)" != "" ]
  [ "$(script_value GITLEAKS_SHA256)" = "$(ci_value GITLEAKS_SHA256)" ]
}
