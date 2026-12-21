#!/usr/bin/env bash
# Install the deploy gate as a read-only copy outside every checkout.
#
# The live gate is a copy, never a symlink into a checkout: an AFK merge to
# this repo, or a host's repo sync, must not be able to change it. Running
# this for real is itself a gated deploy, so the gate asks before it runs.
#
#   bash scripts/install-deploy-gate.sh            install or refresh the copy
#   bash scripts/install-deploy-gate.sh --check    exit 1 if the copy is missing or stale
#   bash scripts/install-deploy-gate.sh --dry-run  say what would be installed
#
# DEPLOY_GATE_SOURCE overrides the source file (tests only).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE="${DEPLOY_GATE_SOURCE:-$SCRIPT_DIR/../hooks/deploy-gate.py}"
DEST_DIR="$HOME/.local/lib/argus-deploy-gate"
DEST="$DEST_DIR/deploy-gate.py"
LOG_SOURCE="$(dirname "$SOURCE")/hook_log.py"
LOG_DEST="$DEST_DIR/hook_log.py"

mode=install
case "${1:-}" in
  "") ;;
  --check) mode=check ;;
  --dry-run) mode=dry-run ;;
  *) echo "usage: $0 [--check | --dry-run]" >&2; exit 2 ;;
esac

if [[ ! -f "$SOURCE" ]]; then
  echo "deploy-gate: source not found: $SOURCE" >&2
  exit 1
fi

case "$mode" in
  check)
    if [[ ! -e "$DEST" ]]; then
      echo "deploy-gate: not installed at $DEST"
      exit 1
    fi
    if [[ -L "$DEST" ]] || ! cmp -s "$SOURCE" "$DEST"; then
      echo "deploy-gate: installed copy is stale (or a symlink): $DEST"
      exit 1
    fi
    if [[ -f "$LOG_SOURCE" ]]; then
      if [[ ! -e "$LOG_DEST" ]] || [[ -L "$LOG_DEST" ]] || ! cmp -s "$LOG_SOURCE" "$LOG_DEST"; then
        echo "deploy-gate: installed log helper is stale (or a symlink): $LOG_DEST"
        exit 1
      fi
    fi
    echo "deploy-gate: installed copy matches $SOURCE"
    exit 0
    ;;
  dry-run)
    echo "deploy-gate: would install $SOURCE -> $DEST (mode 0444)"
    if [[ -f "$LOG_SOURCE" ]]; then
      echo "deploy-gate: would install $LOG_SOURCE -> $LOG_DEST (mode 0444)"
    fi
    exit 0
    ;;
esac

mkdir -p "$DEST_DIR"
# Remove first: install(1) would follow a symlink at the destination and
# overwrite its target, which may be the source itself.
rm -f "$DEST" "$LOG_DEST"
install -m 0444 "$SOURCE" "$DEST"
echo "deploy-gate: installed $DEST ($(sha256sum "$DEST" | cut -c1-12))"
if [[ -f "$LOG_SOURCE" ]]; then
  install -m 0444 "$LOG_SOURCE" "$LOG_DEST"
  echo "deploy-gate: installed $LOG_DEST ($(sha256sum "$LOG_DEST" | cut -c1-12))"
fi
echo "Register it as a PreToolUse hook command:"
echo "  /usr/bin/python3 $DEST"
