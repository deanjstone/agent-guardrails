#!/usr/bin/env bash
# Files an issue when dmmulroy/anti-slop's default branch moves past the SHA the manifest pins. Reads upstream through `gh api` (GET only); its one write is
# `gh issue create`, and only when no issue (open or closed) already carries that SHA in its
# title, so it files at most one issue per new upstream SHA however often it runs.
#
#   bash scripts/anti-slop-upstream-watch.sh [--dry-run]
#
# --dry-run prints the title and body it would file and files nothing.
# Env: GH_BIN overrides `gh` (the tests' fake), ISSUE_REPO the repo that gets the issue
# (default deanjstone/agent-guardrails), ANTI_SLOP_DIR the tools/anti-slop directory.
set -euo pipefail

# shellcheck source=scripts/anti-slop-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/anti-slop-lib.sh"
anti_slop_need_jq

gh_bin="${GH_BIN:-gh}"
issue_repo="${ISSUE_REPO:-deanjstone/agent-guardrails}"
dry_run=0
case "${1:-}" in
  "") ;;
  --dry-run) dry_run=1 ;;
  *)
    echo "usage: anti-slop-upstream-watch.sh [--dry-run]" >&2
    exit 2
    ;;
esac

upstream=$(anti_slop_field '.upstream.repo')
pinned=$(anti_slop_field '.upstream.sha')

head=$("$gh_bin" api "repos/$upstream/commits/main" | jq -er '.sha')
if [ "$head" = "$pinned" ]; then
  echo "anti-slop-upstream-watch: $upstream main is still at the pinned ${pinned:0:9}; unchanged"
  exit 0
fi

title="chore: $upstream moved to ${head:0:9}"

if [ "$dry_run" -eq 0 ]; then
  existing=$("$gh_bin" issue list --repo "$issue_repo" --state all --search "\"$title\" in:title" --json number,title --limit 20 |
    jq -r --arg t "$title" '[.[] | select(.title == $t)] | first | .number // empty')
  if [ -n "$existing" ]; then
    echo "anti-slop-upstream-watch: $upstream moved to ${head:0:9}; issue #$existing already filed"
    exit 0
  fi
fi

compare=$("$gh_bin" api "repos/$upstream/compare/$pinned...$head")
changed=$(jq -r '[.files[].filename] | map("- `" + . + "`") | .[:30] | join("\n")' <<<"$compare")
rule_files=$(jq -r '[.files[].filename | select(startswith("src/"))] | length' <<<"$compare")
if [ "$rule_files" -gt 0 ]; then
  impact="$rule_files file(s) under \`src/\` changed: diff them against \`tools/anti-slop/canonical/\` before bumping."
else
  impact="Nothing under \`src/\` changed, so the vendored files stay byte-identical: moving the pin is enough."
fi

body_file=$(mktemp)
cat >"$body_file" <<EOF
\`$upstream\` main moved from \`$pinned\` (pinned in \`tools/anti-slop/manifest.json\`) to \`$head\`.

[Compare ${pinned:0:9}...${head:0:9}](https://github.com/$upstream/compare/$pinned...$head). Files changed:

$changed

$impact

Bump procedure: \`docs/reference/anti-slop.md\` (Bumping upstream). Filed by \`scripts/anti-slop-upstream-watch.sh\` (weekly \`Anti-slop upstream watch\` workflow), at most once per upstream SHA.
EOF

if [ "$dry_run" -eq 1 ]; then
  echo "anti-slop-upstream-watch: dry run, would file in $issue_repo: $title"
  cat "$body_file"
  rm -f "$body_file"
  exit 0
fi

url=$("$gh_bin" issue create --repo "$issue_repo" --title "$title" --body-file "$body_file" \
  --label mode:afk --label type:chore --label wave:later)
rm -f "$body_file"

wave_file=$(mktemp)
cat >"$wave_file" <<'EOF'
Wave `wave:later`: a vendored-copy bump is not urgent; the orchestrator may move it.
EOF
"$gh_bin" issue comment "$url" --repo "$issue_repo" --body-file "$wave_file" >/dev/null
rm -f "$wave_file"
echo "anti-slop-upstream-watch: filed $url"
