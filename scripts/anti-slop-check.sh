#!/usr/bin/env bash
# Finds a consuming repo whose anti-slop copy drifted from the canonical one. Read-only: it only reads, through `gh api`.
#
#   bash scripts/anti-slop-check.sh [--allow-unreadable] [<owner/repo> ...]
#   bash scripts/anti-slop-check.sh --local
#
# With no repo given it checks every consumer in tools/anti-slop/manifest.json. For each it
# reads the repo's git tree (one call) and compares every managed file's blob sha with the
# canonical one, then reads its UPSTREAM.md (one call) for the pinned commit. It fails on a
# file that differs, is missing, or is neither managed nor an allowed local file, on an
# UPSTREAM.md that pins another commit, and on a repo it cannot read. --allow-unreadable
# downgrades only the last to a warning (CI passes it while no cross-repo token is set); real
# drift still fails. --local checks only that the committed canonical copy matches the
# manifest's tree_sha256, with no network.
#
# Env: GH_BIN overrides `gh` (the tests' fake), ANTI_SLOP_DIR the tools/anti-slop directory,
# ANTI_SLOP_CONSUMERS the consuming repos to check (owner/repo, space or newline separated),
# read before the manifest's `consumers` list, which a public checkout leaves empty.
set -euo pipefail

# shellcheck source=scripts/anti-slop-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/anti-slop-lib.sh"
anti_slop_need_jq
# shellcheck source=/dev/null
[ ! -f "$(dirname "${BASH_SOURCE[0]}")/hook-log.sh" ] || source "$(dirname "${BASH_SOURCE[0]}")/hook-log.sh"
if ! declare -F hook_log_decision >/dev/null 2>&1; then hook_log_decision() { :; }; fi
if ! declare -F hook_log_now_ms >/dev/null 2>&1; then hook_log_now_ms() { python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo 0; }; fi
ANTI_SLOP_START_MS=$(hook_log_now_ms 2>/dev/null || echo 0)

gh_bin="${GH_BIN:-gh}"
allow_unreadable=0
local_only=0
repos=()
for arg in "$@"; do
  case "$arg" in
    --allow-unreadable) allow_unreadable=1 ;;
    --local) local_only=1 ;;
    -*)
      hook_log_decision "anti-slop" "check" "error" "usage_error" "${ANTI_SLOP_START_MS:-0}" 2>/dev/null || true
      echo "usage: anti-slop-check.sh [--allow-unreadable] [<owner/repo> ...] | --local" >&2
      exit 2
      ;;
    *) repos+=("$arg") ;;
  esac
done

failed=0
fail() {
  echo "anti-slop-check: $1" >&2
  failed=1
}

manifest_hash=$(anti_slop_field '.tree_sha256')
if [ "$(anti_slop_canonical_hash)" != "$manifest_hash" ]; then
  hook_log_decision "anti-slop" "check" "block" "canonical_drift" "${ANTI_SLOP_START_MS:-0}" 2>/dev/null || true
  echo "anti-slop-check: tools/anti-slop/canonical does not match the manifest's tree_sha256; run scripts/anti-slop-sync.sh --rehash" >&2
  exit 1
fi
echo "anti-slop-check: canonical copy matches the manifest (tree ${manifest_hash:0:12}, upstream $(anti_slop_field '.upstream.repo')@$(anti_slop_field '.upstream.sha' | cut -c1-9))"
if [ "$local_only" -eq 1 ]; then hook_log_decision "anti-slop" "local" "allow" "pass" "${ANTI_SLOP_START_MS:-0}" 2>/dev/null || true; exit 0; fi

if [ "${#repos[@]}" -eq 0 ]; then
  if [ -n "${ANTI_SLOP_CONSUMERS:-}" ] && [ -n "${ANTI_SLOP_CONSUMERS//[[:space:]]/}" ]; then
    read -r -a repos <<<"${ANTI_SLOP_CONSUMERS//$'\n'/ }"
  else
    mapfile -t repos < <(jq -r '.consumers[]' "$ANTI_SLOP_MANIFEST")
  fi
fi
for repo_name in "${repos[@]}"; do
  [[ "$repo_name" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
    hook_log_decision "anti-slop" "check" "error" "bad_repo_name" "${ANTI_SLOP_START_MS:-0}" 2>/dev/null || true
    echo "anti-slop-check: not an owner/repo name: $repo_name" >&2
    exit 2
  }
done
if [ "${#repos[@]}" -eq 0 ]; then
  echo "anti-slop-check: no consuming repo listed (set ANTI_SLOP_CONSUMERS, or name one as an argument)"
  hook_log_decision "anti-slop" "check" "allow" "no_consumers" "${ANTI_SLOP_START_MS:-0}" 2>/dev/null || true
  exit 0
fi

sha=$(anti_slop_field '.upstream.sha')
target_dir=$(anti_slop_field '.target_dir')
expected=$(while IFS= read -r file; do
  printf '%s %s\n' "$(git hash-object --no-filters "$ANTI_SLOP_CANONICAL/$file")" "$file"
done < <(anti_slop_files))
known=$(jq -r '(.files + .local_files)[]' "$ANTI_SLOP_MANIFEST")

check_repo() { # <owner/repo>; prints findings, returns 1 on drift, 2 when unreadable
  local repo="$1" tree actual content drift=0
  if ! tree=$("$gh_bin" api "repos/$repo/git/trees/HEAD?recursive=1" 2>/dev/null); then
    echo "$repo: unreadable (git tree)"
    return 2
  fi
  if [ "$(jq -r '.truncated' <<<"$tree")" != "false" ]; then
    echo "$repo: git tree is truncated, cannot compare"
    return 1
  fi
  actual=$(jq -r --arg d "$target_dir/" \
    '.tree[] | select(.type == "blob") | select(.path | startswith($d)) | "\(.sha) \(.path | ltrimstr($d))"' <<<"$tree")

  local want_sha file
  while IFS=' ' read -r want_sha file; do
    local got
    got=$(awk -v f="$file" '{ if (substr($0, 42) == f) print substr($0, 1, 40) }' <<<"$actual")
    if [ -z "$got" ]; then
      echo "$repo: $file is missing"
      drift=1
    elif [ "$got" != "$want_sha" ]; then
      echo "$repo: $file differs from the canonical copy"
      drift=1
    fi
  done <<<"$expected"

  while IFS=' ' read -r _ file; do
    [ -n "$file" ] || continue
    grep -qxF -- "$file" <<<"$known" || {
      echo "$repo: $file is not part of the canonical copy"
      drift=1
    }
  done <<<"$actual"

  if awk '{ print substr($0, 42) }' <<<"$actual" | grep -qxF UPSTREAM.md; then
    if ! content=$("$gh_bin" api "repos/$repo/contents/$target_dir/UPSTREAM.md" 2>/dev/null); then
      echo "$repo: unreadable (UPSTREAM.md)"
      return 2
    fi
    if ! jq -r '.content' <<<"$content" | base64 -d | grep -qF "commit \`$sha\`"; then
      echo "$repo: UPSTREAM.md does not pin commit ${sha:0:9}"
      drift=1
    fi
  else
    echo "$repo: UPSTREAM.md is missing"
    drift=1
  fi

  [ "$drift" -eq 0 ] || return 1
  echo "$repo: in sync"
}

for repo in "${repos[@]}"; do
  rc=0
  out=$(check_repo "$repo") || rc=$?
  case "$rc" in
    0) echo "$out" ;;
    2)
      if [ "$allow_unreadable" -eq 1 ]; then
        echo "$out (warning: not counted, --allow-unreadable)"
      else
        echo "$out"
        failed=1
      fi
      ;;
    *)
      echo "$out"
      failed=1
      ;;
  esac
done

if [ "$failed" -ne 0 ]; then
  hook_log_decision "anti-slop" "check" "block" "drift" "${ANTI_SLOP_START_MS:-0}" 2>/dev/null || true
  echo "anti-slop-check: drift found; run scripts/anti-slop-sync.sh <repo-worktree> in each repo named above" >&2
  exit 1
fi
hook_log_decision "anti-slop" "check" "allow" "pass" "${ANTI_SLOP_START_MS:-0}" 2>/dev/null || true
