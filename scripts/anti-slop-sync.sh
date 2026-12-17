#!/usr/bin/env bash
# Writes the canonical anti-slop copy into a repo checkout.
#
#   bash scripts/anti-slop-sync.sh <repo-worktree>   copy the canonical files into
#                                                    <repo-worktree>/tools/oxlint/anti-slop/
#   bash scripts/anti-slop-sync.sh --rehash          after editing tools/anti-slop/canonical/,
#                                                    rewrite the manifest's tree_sha256
#
# Per-repo copies stay: oxlint resolves `jsPlugins` relative to the config, so a repo cannot
# read the files from here. The managed files are the ones tools/anti-slop/manifest.json lists;
# each is overwritten byte-for-byte. UPSTREAM.md is the repo's own page (its Wiring section
# says how this repo uses the plugin): it is created from tools/anti-slop/UPSTREAM.template.md
# when absent, and otherwise only its pinned commit SHA moves. package.json and every other
# file is left alone; a file the manifest neither manages nor allows is named in a warning,
# never deleted. It commits nothing: commit the result in the target repo as
# `chore: sync anti-slop from agent-guardrails@<sha>`, then `bash scripts/anti-slop-check.sh`
# (or CI's Anti-slop drift run) confirms it.
set -euo pipefail

# shellcheck source=scripts/anti-slop-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/anti-slop-lib.sh"
anti_slop_need_jq

if [ "${1:-}" = "--rehash" ]; then
  [ "$#" -eq 1 ] || {
    echo "usage: anti-slop-sync.sh <repo-worktree> | --rehash" >&2
    exit 2
  }
  new_hash=$(anti_slop_canonical_hash)
  tmp=$(mktemp)
  jq --arg h "$new_hash" '.tree_sha256 = $h' "$ANTI_SLOP_MANIFEST" >"$tmp"
  cat "$tmp" >"$ANTI_SLOP_MANIFEST"
  rm -f "$tmp"
  echo "anti-slop-sync: manifest tree_sha256 is now $new_hash"
  exit 0
fi

[ "$#" -eq 1 ] || {
  echo "usage: anti-slop-sync.sh <repo-worktree> | --rehash" >&2
  exit 2
}
worktree="$1"
[ -d "$worktree" ] || {
  echo "anti-slop-sync: $worktree is not a directory" >&2
  exit 1
}

# A canonical copy that no longer matches its manifest would spread an unreviewed edit.
if [ "$(anti_slop_canonical_hash)" != "$(anti_slop_field '.tree_sha256')" ]; then
  echo "anti-slop-sync: tools/anti-slop/canonical does not match the manifest's tree_sha256; run --rehash after an edit" >&2
  exit 1
fi

sha=$(anti_slop_field '.upstream.sha')
dest="$worktree/$(anti_slop_field '.target_dir')"
changed=0

while IFS= read -r file; do
  if [ -f "$dest/$file" ] && cmp -s "$ANTI_SLOP_CANONICAL/$file" "$dest/$file"; then
    continue
  fi
  mkdir -p "$(dirname "$dest/$file")"
  cp "$ANTI_SLOP_CANONICAL/$file" "$dest/$file"
  echo "anti-slop-sync: wrote $file"
  changed=1
done < <(anti_slop_files)

upstream_md="$dest/UPSTREAM.md"
if [ ! -f "$upstream_md" ]; then
  mkdir -p "$dest"
  sed -e "s/@@SHA@@/$sha/g" -e "s/@@PLUGIN_VERSION@@/$(anti_slop_field '.upstream.plugin_version')/g" \
    "$ANTI_SLOP_DIR/UPSTREAM.template.md" >"$upstream_md"
  echo "anti-slop-sync: wrote UPSTREAM.md from the template; fill in its Wiring section"
  changed=1
elif ! grep -qF "commit \`$sha\`" "$upstream_md"; then
  tmp=$(mktemp)
  sed -E "s/commit \`[0-9a-f]{40}\`/commit \`$sha\`/" "$upstream_md" >"$tmp"
  if ! grep -qF "commit \`$sha\`" "$tmp"; then
    rm -f "$tmp"
    echo "anti-slop-sync: $upstream_md has no \`commit <40-hex SHA>\` to move; add one by hand" >&2
    exit 1
  fi
  cat "$tmp" >"$upstream_md"
  rm -f "$tmp"
  echo "anti-slop-sync: moved the pinned commit in UPSTREAM.md to ${sha:0:9}"
  changed=1
fi

# Warn about files the manifest neither manages nor allows (never delete them).
known=$(jq -r '(.files + .local_files)[]' "$ANTI_SLOP_MANIFEST")
while IFS= read -r found; do
  rel="${found#"$dest"/}"
  grep -qxF -- "$rel" <<<"$known" || echo "anti-slop-sync: warning: $rel is not part of the canonical copy (left in place)" >&2
done < <(find "$dest" -type f | LC_ALL=C sort)

if [ "$changed" -eq 0 ]; then
  echo "anti-slop-sync: $dest already in sync"
fi
