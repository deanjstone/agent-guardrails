#!/usr/bin/env bats
# Wiring and public-safety tests for .github/workflows/scrub-body-scan.yml.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  WORKFLOW="$REPO_ROOT/.github/workflows/scrub-body-scan.yml"
}

@test "reusable scrub-body-scan workflow exists and triggers on workflow_call" {
  [ -f "$WORKFLOW" ]
  grep -qE '^  workflow_call:' "$WORKFLOW"
}

@test "reusable scrub-body-scan workflow runs on ubuntu-latest with no pull_request_target or extra secrets" {
  grep -qE '^permissions:' "$WORKFLOW"
  grep -qE '^  contents: read$' "$WORKFLOW"
  grep -qE '^    runs-on: ubuntu-latest$' "$WORKFLOW"
  ! grep -qE 'self-hosted|CI_RUNS_ON|pull_request_target|BWS_ACCESS_TOKEN' "$WORKFLOW"
  ! grep -v '^[[:space:]]*#' "$WORKFLOW" | grep -oE 'secrets\.[A-Za-z0-9_]+' | grep -qvx 'secrets.GITHUB_TOKEN'
}

@test "reusable scrub-body-scan workflow never interpolates event body or title into shell" {
  ! grep -v '^[[:space:]]*#' "$WORKFLOW" | grep -qE 'github\.event\.(issue|comment|pull_request)\.(body|title)'
  grep -qF 'GITHUB_EVENT_PATH' "$WORKFLOW"
}

@test "reusable scrub-body-scan workflow pins gitleaks by SHA-256 and runs scrub-body-scan.sh" {
  grep -qE 'GITLEAKS_SHA256:' "$WORKFLOW"
  grep -qF 'sha256sum --check -' "$WORKFLOW"
  grep -qF 'scrub-body-scan.sh' "$WORKFLOW"
}

@test "reusable scrub-body-scan workflow resolves its tools from the called workflow, not the caller" {
  grep -qF 'job.workflow_repository' "$WORKFLOW"
  grep -qF 'job.workflow_sha' "$WORKFLOW"
  ! grep -v '^[[:space:]]*#' "$WORKFLOW" | grep -qF 'github.workflow_ref'
}

@test "reusable scrub-body-scan workflow passes actionlint" {
  command -v actionlint > /dev/null || skip "actionlint is not installed"
  # actionlint 1.7.12 predates the job.workflow_* properties (GitHub docs, contexts reference).
  run actionlint -config-file "$REPO_ROOT/.github/actionlint.yaml" \
    -ignore 'property "workflow_(repository|sha)" is not defined' "$WORKFLOW"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
