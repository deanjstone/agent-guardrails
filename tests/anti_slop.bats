#!/usr/bin/env bats
#
# The canonical anti-slop copy (tools/anti-slop), scripts/anti-slop-sync.sh
# that writes it into a repo, and scripts/anti-slop-check.sh that finds a consuming repo whose
# copy drifted. The check's remote reads go through a fake `gh` built from local fixture repos.

load test_helper.bash

setup() {
  ROOT="$(repo_root)"
  CANON="$ROOT/tools/anti-slop/canonical"
  TARGET_DIR="tools/oxlint/anti-slop"
  WT="$BATS_TEST_TMPDIR/worktree"
  REMOTE="$BATS_TEST_TMPDIR/remote"
  mkdir -p "$WT" "$REMOTE"
  # Fake gh: `gh api repos/<owner>/<name>/git/trees/HEAD?recursive=1` and
  # `gh api repos/<owner>/<name>/contents/<path>`, served from $REMOTE/<owner>__<name>/.
  GH_FAKE="$BATS_TEST_TMPDIR/gh"
  cat >"$GH_FAKE" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = api ] || exit 2
path="${2#repos/}"
owner_name="${path%%/*}"
rest="${path#*/}"
name="${rest%%/*}"
rest="${rest#*/}"
dir="$REMOTE/${owner_name}__${name}"
[ -d "$dir" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
case "$rest" in
  git/trees/*)
    ( cd "$dir"
      find . -type f | sed 's|^\./||' | sort | while IFS= read -r f; do
        jq -n --arg p "$f" --arg s "$(git hash-object --no-filters "$f")" '{path:$p,type:"blob",sha:$s}'
      done | jq -s '{tree: ., truncated: false}' )
    ;;
  contents/*)
    file="$dir/${rest#contents/}"
    [ -f "$file" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    jq -n --arg c "$(base64 <"$file")" '{content: $c}'
    ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$GH_FAKE"
  export GH_BIN="$GH_FAKE" REMOTE
}

# remote_repo <owner/name>: a consuming repo in sync with the canonical copy.
remote_repo() {
  local dir="$REMOTE/${1/\//__}/$TARGET_DIR"
  mkdir -p "$dir"
  cp -R "$CANON/." "$dir/"
  printf '# Vendored anti-slop\n\nSource: x, commit `%s` (plugin 0.1.2).\n\n## Wiring\n\nlocal.\n' \
    "$(jq -r .upstream.sha "$ROOT/tools/anti-slop/manifest.json")" >"$dir/UPSTREAM.md"
  printf '{\n  "private": true,\n  "type": "module"\n}\n' >"$dir/package.json"
}

# ---- the committed canonical copy ----

@test "canonical copy matches the manifest's tree hash" {
  run bash "$ROOT/scripts/anti-slop-check.sh" --local
  [ "$status" -eq 0 ]
  [[ "$output" == *"canonical copy matches the manifest"* ]]
}

@test "manifest names the upstream repo, a full pinned SHA and every managed file on disk" {
  manifest="$ROOT/tools/anti-slop/manifest.json"
  [ "$(jq -r .upstream.repo "$manifest")" = "dmmulroy/anti-slop" ]
  [[ "$(jq -r .upstream.sha "$manifest")" =~ ^[0-9a-f]{40}$ ]]
  [[ "$(jq -r .tree_sha256 "$manifest")" =~ ^[0-9a-f]{64}$ ]]
  while IFS= read -r f; do [ -f "$CANON/$f" ] || { echo "missing $f"; return 1; }; done < <(jq -r '.files[]' "$manifest")
  [ -z "$(find "$CANON" -type f | while IFS= read -r f; do rel="${f#"$CANON"/}"; jq -e --arg r "$rel" '.files|index($r)' "$manifest" >/dev/null || echo "$rel"; done)" ]
}

@test "--local fails when a canonical file was edited without a rehash" {
  cp -R "$ROOT/tools/anti-slop" "$BATS_TEST_TMPDIR/tools"
  echo "// edit" >>"$BATS_TEST_TMPDIR/tools/canonical/index.ts"
  ANTI_SLOP_DIR="$BATS_TEST_TMPDIR/tools" run bash "$ROOT/scripts/anti-slop-check.sh" --local
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not match"* ]]
}

@test "sync --rehash rewrites the manifest's tree hash after a canonical edit" {
  cp -R "$ROOT/tools/anti-slop" "$BATS_TEST_TMPDIR/tools"
  echo "// edit" >>"$BATS_TEST_TMPDIR/tools/canonical/index.ts"
  ANTI_SLOP_DIR="$BATS_TEST_TMPDIR/tools" run bash "$ROOT/scripts/anti-slop-sync.sh" --rehash
  [ "$status" -eq 0 ]
  ANTI_SLOP_DIR="$BATS_TEST_TMPDIR/tools" run bash "$ROOT/scripts/anti-slop-check.sh" --local
  [ "$status" -eq 0 ]
}

# ---- sync ----

@test "sync writes the managed files byte-for-byte into the repo's tools/oxlint/anti-slop" {
  run bash "$ROOT/scripts/anti-slop-sync.sh" "$WT"
  [ "$status" -eq 0 ]
  while IFS= read -r f; do cmp "$CANON/$f" "$WT/$TARGET_DIR/$f"; done < <(jq -r '.files[]' "$ROOT/tools/anti-slop/manifest.json")
}

@test "sync creates UPSTREAM.md pinning the manifest SHA when the repo has none" {
  bash "$ROOT/scripts/anti-slop-sync.sh" "$WT"
  grep -q "commit \`$(jq -r .upstream.sha "$ROOT/tools/anti-slop/manifest.json")\`" "$WT/$TARGET_DIR/UPSTREAM.md"
}

@test "sync keeps a repo's own UPSTREAM.md wiring text and package.json, only moving the pinned SHA" {
  mkdir -p "$WT/$TARGET_DIR"
  printf 'Source: x, commit `%s` (plugin 0.0.1).\n\n## Wiring\n\nmy wiring.\n' "$(printf '0%.0s' {1..40})" >"$WT/$TARGET_DIR/UPSTREAM.md"
  printf '{"private":true}\n' >"$WT/$TARGET_DIR/package.json"
  run bash "$ROOT/scripts/anti-slop-sync.sh" "$WT"
  [ "$status" -eq 0 ]
  grep -q "my wiring." "$WT/$TARGET_DIR/UPSTREAM.md"
  grep -q "commit \`$(jq -r .upstream.sha "$ROOT/tools/anti-slop/manifest.json")\`" "$WT/$TARGET_DIR/UPSTREAM.md"
  [ "$(cat "$WT/$TARGET_DIR/package.json")" = '{"private":true}' ]
}

@test "sync reports in sync on a second run and changes nothing" {
  bash "$ROOT/scripts/anti-slop-sync.sh" "$WT"
  before="$(find "$WT" -type f -exec sha256sum {} + | sort)"
  run bash "$ROOT/scripts/anti-slop-sync.sh" "$WT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already in sync"* ]]
  [ "$before" = "$(find "$WT" -type f -exec sha256sum {} + | sort)" ]
}

@test "sync overwrites a drifted copy and warns about a file it does not manage" {
  bash "$ROOT/scripts/anti-slop-sync.sh" "$WT"
  echo "// drift" >>"$WT/$TARGET_DIR/rules/no-module-mocking.ts"
  echo "stray" >"$WT/$TARGET_DIR/stray.ts"
  run bash "$ROOT/scripts/anti-slop-sync.sh" "$WT"
  [ "$status" -eq 0 ]
  cmp "$CANON/rules/no-module-mocking.ts" "$WT/$TARGET_DIR/rules/no-module-mocking.ts"
  [[ "$output" == *"stray.ts"* ]]
  [ -f "$WT/$TARGET_DIR/stray.ts" ]
}

@test "sync refuses a path that is not a directory and writes no symlink target" {
  run bash "$ROOT/scripts/anti-slop-sync.sh" "$BATS_TEST_TMPDIR/nope"
  [ "$status" -eq 1 ]
  run bash "$ROOT/scripts/anti-slop-sync.sh"
  [ "$status" -eq 2 ]
}

# ---- drift check against consuming repos ----

@test "check passes when every consumer's copy matches the manifest" {
  remote_repo acme/one
  remote_repo acme/two
  run bash "$ROOT/scripts/anti-slop-check.sh" acme/one acme/two
  [ "$status" -eq 0 ]
  [[ "$output" == *"acme/one: in sync"* ]]
  [[ "$output" == *"acme/two: in sync"* ]]
}

@test "check fails and names the repo and file whose copy differs" {
  remote_repo acme/one
  remote_repo acme/two
  echo "// drift" >>"$REMOTE/acme__two/$TARGET_DIR/rules/no-widen-then-assert.ts"
  run bash "$ROOT/scripts/anti-slop-check.sh" acme/one acme/two
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/one: in sync"* ]]
  [[ "$output" == *"acme/two: rules/no-widen-then-assert.ts differs"* ]]
}

@test "check fails on a missing managed file" {
  remote_repo acme/one
  rm "$REMOTE/acme__one/$TARGET_DIR/shared/scope.ts"
  run bash "$ROOT/scripts/anti-slop-check.sh" acme/one
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/one: shared/scope.ts is missing"* ]]
}

@test "check fails on a file that is neither managed nor an allowed local file" {
  remote_repo acme/one
  echo "x" >"$REMOTE/acme__one/$TARGET_DIR/rules/extra.ts"
  run bash "$ROOT/scripts/anti-slop-check.sh" acme/one
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/one: rules/extra.ts is not part of the canonical copy"* ]]
}

@test "check fails when UPSTREAM.md pins another commit" {
  remote_repo acme/one
  printf 'Source: x, commit `%s`.\n' "$(printf 'a%.0s' {1..40})" >"$REMOTE/acme__one/$TARGET_DIR/UPSTREAM.md"
  run bash "$ROOT/scripts/anti-slop-check.sh" acme/one
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/one: UPSTREAM.md does not pin"* ]]
}

@test "check allows a repo's own UPSTREAM.md wiring text and package.json" {
  remote_repo acme/one
  printf '\nmore wiring\n' >>"$REMOTE/acme__one/$TARGET_DIR/UPSTREAM.md"
  rm "$REMOTE/acme__one/$TARGET_DIR/package.json"
  run bash "$ROOT/scripts/anti-slop-check.sh" acme/one
  [ "$status" -eq 0 ]
}

@test "check fails on an unreadable repo, and --allow-unreadable turns it into a warning" {
  remote_repo acme/one
  run bash "$ROOT/scripts/anti-slop-check.sh" acme/one acme/gone
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/gone: unreadable"* ]]
  run bash "$ROOT/scripts/anti-slop-check.sh" --allow-unreadable acme/one acme/gone
  [ "$status" -eq 0 ]
  [[ "$output" == *"acme/gone: unreadable"* ]]
}

@test "--allow-unreadable still fails on real drift in a readable repo" {
  remote_repo acme/one
  echo "// drift" >>"$REMOTE/acme__one/$TARGET_DIR/index.ts"
  run bash "$ROOT/scripts/anti-slop-check.sh" --allow-unreadable acme/one acme/gone
  [ "$status" -eq 1 ]
}

@test "check with no repo arguments reads every consumer in the manifest" {
  mkdir -p "$BATS_TEST_TMPDIR/tools"
  cp -R "$ROOT/tools/anti-slop/." "$BATS_TEST_TMPDIR/tools/"
  jq '.consumers = ["acme/one","acme/two"]' "$ROOT/tools/anti-slop/manifest.json" >"$BATS_TEST_TMPDIR/tools/manifest.json"
  remote_repo acme/one
  remote_repo acme/two
  echo "// drift" >>"$REMOTE/acme__one/$TARGET_DIR/index.ts"
  ANTI_SLOP_DIR="$BATS_TEST_TMPDIR/tools" run bash "$ROOT/scripts/anti-slop-check.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/one: index.ts differs"* ]]
  [[ "$output" == *"acme/two: in sync"* ]]
}

@test "ANTI_SLOP_CONSUMERS names the consumers, and no list at all checks nothing" {
  remote_repo acme/one
  remote_repo acme/two
  echo "// drift" >>"$REMOTE/acme__two/$TARGET_DIR/index.ts"
  ANTI_SLOP_CONSUMERS=$'acme/one\nacme/two' run bash "$ROOT/scripts/anti-slop-check.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/one: in sync"* ]]
  [[ "$output" == *"acme/two: index.ts differs"* ]]
  ANTI_SLOP_CONSUMERS="" run bash "$ROOT/scripts/anti-slop-check.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no consuming repo listed"* ]]
}

@test "a consumer that is not owner/repo is refused before any call" {
  ANTI_SLOP_CONSUMERS="acme/one ../orgs/acme" run bash "$ROOT/scripts/anti-slop-check.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not an owner/repo name"* ]]
}

@test "the committed manifest lists no consuming repo, so a public checkout names none" {
  [ "$(jq '.consumers | length' "$ROOT/tools/anti-slop/manifest.json")" -eq 0 ]
}

@test "a repo synced by the sync script passes the check" {
  mkdir -p "$BATS_TEST_TMPDIR/synced"
  bash "$ROOT/scripts/anti-slop-sync.sh" "$BATS_TEST_TMPDIR/synced"
  mkdir -p "$REMOTE/acme__synced"
  cp -R "$BATS_TEST_TMPDIR/synced/." "$REMOTE/acme__synced/"
  run bash "$ROOT/scripts/anti-slop-check.sh" acme/synced
  [ "$status" -eq 0 ]
}

@test "the scripts pass ShellCheck at CI's severity without following sourced files (the lib's variables are uppercase, so SC2154 stays quiet)" {
  command -v shellcheck >/dev/null || skip "shellcheck is not installed"
  run shellcheck --severity=warning "$ROOT"/scripts/anti-slop-lib.sh "$ROOT"/scripts/anti-slop-sync.sh "$ROOT"/scripts/anti-slop-check.sh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
