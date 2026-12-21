#!/usr/bin/env bash
# Shared guard decision logger for bash guards.
# Usage: hook_log_decision <hook> <tool_or_event> <decision> <reason> <start_epoch_ms>
# Logging failure never changes the caller's decision.

hook_log_decision() {
  # Subshell + || true: logging must never change the guard's decision.
  (
    local hook="${1:-unknown}" tool="${2:-unknown}" decision="${3:-unknown}" reason="${4:-unknown}" start_ms="${5:-0}"
    local log_file="${ARGUS_HOOK_LOG:-${HOME:-}/.argus/logs/guard-decisions.jsonl}"
    local dir
    dir="$(dirname "$log_file")"
    mkdir -p "$dir" 2>/dev/null || exit 0
    local now_ms end_ms duration_ms
    now_ms=$(python3 - <<'PY'
import time
print(int(time.time()*1000))
PY
    ) || now_ms=0
    if [ "${start_ms:-0}" -gt 0 ] 2>/dev/null && [ "${now_ms:-0}" -gt 0 ] 2>/dev/null; then
      duration_ms=$((now_ms - start_ms))
    else
      duration_ms=0
    fi
    [ "$duration_ms" -lt 0 ] && duration_ms=0
    local ts
    ts=$(python3 - <<'PY'
from datetime import datetime, timezone
print(datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.%fZ'))
PY
    ) || ts=""

    # Rotate at 5 MB, keep 3 files.
    if [ -f "$log_file" ]; then
      local size
      size=$(wc -c < "$log_file" 2>/dev/null || echo 0)
      if [ "${size:-0}" -ge 5242880 ] 2>/dev/null; then
        rm -f "${log_file}.3" 2>/dev/null || true
        [ -f "${log_file}.2" ] && mv -f "${log_file}.2" "${log_file}.3" 2>/dev/null || true
        [ -f "${log_file}.1" ] && mv -f "${log_file}.1" "${log_file}.2" 2>/dev/null || true
        mv -f "$log_file" "${log_file}.1" 2>/dev/null || true
      fi
    fi

    HOOK_LOG_FILE="$log_file" HOOK_LOG_TS="$ts" HOOK_LOG_HOOK="$hook" HOOK_LOG_TOOL="$tool" \
    HOOK_LOG_DECISION="$decision" HOOK_LOG_REASON="$reason" HOOK_LOG_DURATION="$duration_ms" \
    python3 - <<'PY'
import json, os
path = os.environ["HOOK_LOG_FILE"]
entry = {
    "ts": os.environ.get("HOOK_LOG_TS", ""),
    "hook": os.environ.get("HOOK_LOG_HOOK", ""),
    "tool": os.environ.get("HOOK_LOG_TOOL", ""),
    "decision": os.environ.get("HOOK_LOG_DECISION", ""),
    "reason": os.environ.get("HOOK_LOG_REASON", ""),
    "duration_ms": int(os.environ.get("HOOK_LOG_DURATION", "0") or 0),
}
with open(path, "a", encoding="utf-8") as f:
    f.write(json.dumps(entry, separators=(",", ":"), ensure_ascii=True) + "\n")
PY
  ) || true
}

hook_log_now_ms() {
  python3 - <<'PY'
import time
print(int(time.time()*1000))
PY
}
