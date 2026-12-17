#!/usr/bin/env bash
# Shared helpers of scripts/anti-slop-sync.sh and scripts/anti-slop-check.sh. Sourced, never run. The caller sets `set -euo pipefail`.
#
# The canonical anti-slop copy lives in tools/anti-slop/: `manifest.json` (upstream repo,
# pinned SHA, managed files, tree hash, consumers) and `canonical/` (the managed files, laid
# out as they sit in a consuming repo's tools/oxlint/anti-slop/).

ANTI_SLOP_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ANTI_SLOP_DIR="${ANTI_SLOP_DIR:-$ANTI_SLOP_ROOT/tools/anti-slop}"
ANTI_SLOP_MANIFEST="$ANTI_SLOP_DIR/manifest.json"
ANTI_SLOP_CANONICAL="$ANTI_SLOP_DIR/canonical"

anti_slop_need_jq() {
  command -v jq >/dev/null 2>&1 || {
    echo "anti-slop: jq is not installed" >&2
    return 1
  }
}

# A manifest field, raw: anti_slop_field '.upstream.sha'
anti_slop_field() {
  jq -er "$1" "$ANTI_SLOP_MANIFEST"
}

# The managed files, one repo-relative path per line.
anti_slop_files() {
  jq -r '.files[]' "$ANTI_SLOP_MANIFEST"
}

# The tree hash of a list of "<git blob sha> <path>" lines on stdin: sha256 of the lines
# sorted by path. A consuming repo's blob shas come straight from the git trees API, so
# the same hash is reproducible without downloading a single file.
anti_slop_hash_lines() {
  LC_ALL=C sort -k2 | sha256sum | cut -d' ' -f1
}

# The tree hash of the canonical copy, from the files on disk.
anti_slop_canonical_hash() {
  local file
  while IFS= read -r file; do
    printf '%s %s\n' "$(git hash-object --no-filters "$ANTI_SLOP_CANONICAL/$file")" "$file"
  done < <(anti_slop_files) | anti_slop_hash_lines
}
