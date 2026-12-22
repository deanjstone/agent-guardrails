#!/usr/bin/env bats
#
# scripts/anti-slop-upstream-watch.sh compares the upstream `main` HEAD with
# the manifest's pinned SHA and files one issue per new SHA; .github/workflows/anti-slop-upstream-watch.yml
# runs it weekly. The remote reads and the issue write go through a fake `gh`.

load test_helper.bash

setup() {
  ROOT="$(repo_root)"
  SCRIPT="$ROOT/scripts/anti-slop-upstream-watch.sh"
  WF="$ROOT/.github/workflows/anti-slop-upstream-watch.yml"
  PINNED="$(jq -r .upstream.sha "$ROOT/tools/anti-slop/manifest.json")"
  NEW_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  CALLS="$BATS_TEST_TMPDIR/calls"
  : >"$CALLS"
  GH_FAKE="$BATS_TEST_TMPDIR/gh"
  cat >"$GH_FAKE" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$CALLS"
case "$1 $2" in
  "api repos/dmmulroy/anti-slop/commits/main")
    jq -n --arg s "$UPSTREAM_HEAD" '{sha: $s}' ;;
  "api repos/dmmulroy/anti-slop/compare/"*)
    jq -n '{ahead_by: 2, files: [{filename: "README.md"}, {filename: "src/rules/no-reflect-get.ts"}]}' ;;
  "issue list")
    printf '%s\n' "${EXISTING_ISSUES:-[]}" ;;
  "issue create")
    shift 2
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --body-file) cp "$2" "$BODY_OUT"; shift 2 ;;
        *) shift ;;
      esac
    done
    echo "https://github.com/acme/widgets/issues/9999" ;;
  "issue comment")
    shift 3
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --body-file) cp "$2" "$COMMENT_OUT"; shift 2 ;;
        *) shift ;;
      esac
    done ;;
  *) echo "fake gh: unexpected: $*" >&2; exit 2 ;;
esac
SH
  chmod +x "$GH_FAKE"
  BODY_OUT="$BATS_TEST_TMPDIR/body"
  COMMENT_OUT="$BATS_TEST_TMPDIR/comment"
  export GH_BIN="$GH_FAKE" CALLS BODY_OUT COMMENT_OUT
}

@test "upstream HEAD equal to the pinned SHA files nothing" {
  UPSTREAM_HEAD="$PINNED" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"unchanged"* ]]
  run grep -c "issue create" "$CALLS"
  [ "$output" = "0" ]
}

@test "a new upstream HEAD files one issue naming both SHAs, with the labels and no Mode line" {
  UPSTREAM_HEAD="$NEW_SHA" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c "issue create" "$CALLS")" -eq 1 ]
  create="$(grep "issue create" "$CALLS")"
  [[ "$create" == *"--repo deanjstone/agent-guardrails"* ]]
  [[ "$create" == *"--title chore: dmmulroy/anti-slop moved to aaaaaaaaa"* ]]
  [[ "$create" == *"--label mode:afk"* ]]
  [[ "$create" == *"--label type:chore"* ]]
  [[ "$create" == *"--label wave:later"* ]]
  grep -qF "$PINNED" "$BODY_OUT"
  grep -qF "$NEW_SHA" "$BODY_OUT"
  grep -qF "src/rules/no-reflect-get.ts" "$BODY_OUT"
  grep -qF "docs/reference/anti-slop.md" "$BODY_OUT"
  run grep -qE '^(Mode|Wave):' "$BODY_OUT"
  [ "$status" -ne 0 ]
}

@test "the wave reason is filed as the issue's first comment, not in the body" {
  UPSTREAM_HEAD="$NEW_SHA" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c "issue comment" "$CALLS")" -eq 1 ]
  grep -qF "issue comment https://github.com/acme/widgets/issues/9999 --repo deanjstone/agent-guardrails" "$CALLS"
  grep -qF "wave:later" "$COMMENT_OUT"
  grep -qF "a vendored-copy bump is not urgent" "$COMMENT_OUT"
  run grep -qF "vendored-copy bump is not urgent" "$BODY_OUT"
  [ "$status" -ne 0 ]
}

@test "an issue already filed for that SHA, open or closed, files no second one" {
  UPSTREAM_HEAD="$NEW_SHA" EXISTING_ISSUES='[{"number":12,"title":"chore: dmmulroy/anti-slop moved to aaaaaaaaa"}]' run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already filed"* ]]
  [ "$(grep -c "issue create" "$CALLS")" -eq 0 ]
  grep "issue list" "$CALLS" | grep -qF -- "--state all"
}

@test "an issue for an older SHA does not stop one for the new SHA" {
  UPSTREAM_HEAD="$NEW_SHA" EXISTING_ISSUES='[{"number":3,"title":"chore: dmmulroy/anti-slop moved to bbbbbbbbb"}]' run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c "issue create" "$CALLS")" -eq 1 ]
}

@test "--dry-run prints the title and files nothing" {
  UPSTREAM_HEAD="$NEW_SHA" run bash "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"chore: dmmulroy/anti-slop moved to aaaaaaaaa"* ]]
  [ "$(grep -c "issue create" "$CALLS")" -eq 0 ]
}

@test "its only gh writes are the issue create; the upstream reads are api GETs" {
  UPSTREAM_HEAD="$NEW_SHA" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  while IFS= read -r call; do
    case "$call" in
      "api repos/dmmulroy/anti-slop/"*) [[ "$call" != *"-X "* && "$call" != *"--method"* ]] ;;
      "issue list "* | "issue create "* | "issue comment "*) ;;
      *) echo "unexpected gh call: $call"; return 1 ;;
    esac
  done <"$CALLS"
}

@test "the workflow runs weekly and by hand, never on a push or pull request" {
  grep -qE '^  schedule:$' "$WF"
  grep -qE '^    - cron: "[0-9]+ [0-9]+ \* \* [0-6]"$' "$WF"
  grep -qE '^  workflow_dispatch:$' "$WF"
  run grep -nE '^  (push|pull_request(_target)?):' "$WF"
  [ "$status" -ne 0 ]
}

@test "the workflow's token may write issues and contents read only, on a hosted runner" {
  grep -qE '^  issues: write$' "$WF"
  grep -qE '^  contents: read$' "$WF"
  if grep -E 'contents: write|pull-requests: write' "$WF"; then false; fi
  grep -qxF "    runs-on: ubuntu-latest" "$WF"
  grep -qF 'GH_TOKEN: ${{ github.token }}' "$WF"
  grep -qF 'bash scripts/anti-slop-upstream-watch.sh' "$WF"
}
