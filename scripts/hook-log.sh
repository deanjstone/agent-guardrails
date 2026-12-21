#!/usr/bin/env bash
# Shared guard decision logger for bash guards.
# Usage: hook_log_decision <hook> <tool_or_event> <decision> <reason> <start_epoch_ms>
# Logging failure never changes the caller's decision.

hook_log_now_ms() {
  if [[ "${EPOCHREALTIME:-}" == *.* ]]; then
    local _s="${EPOCHREALTIME%.*}"
    local _us="${EPOCHREALTIME#*.}"
    _us="${_us}000000"
    echo "$(( _s * 1000 + 10#${_us:0:3} ))"
    return
  fi
  date +%s000 2>/dev/null || echo 0
}

hook_log_decision() {
  # Subshell + || true: logging must never change the guard's decision.
  (
    local hook="${1:-unknown}" tool="${2:-unknown}" decision="${3:-unknown}" reason="${4:-unknown}" start_ms="${5:-0}"
    local log_file="${ARGUS_HOOK_LOG:-${HOME:-}/.argus/logs/guard-decisions.jsonl}"
    local dir
    dir="$(dirname "$log_file")"
    mkdir -p "$dir" 2>/dev/null || exit 0

    local now_ms duration_ms
    now_ms=$(hook_log_now_ms 2>/dev/null || echo 0)
    if [ "${start_ms:-0}" -gt 0 ] 2>/dev/null && [ "${now_ms:-0}" -gt 0 ] 2>/dev/null; then
      duration_ms=$((now_ms - start_ms))
    else
      duration_ms=0
    fi
    [ "$duration_ms" -lt 0 ] && duration_ms=0

    local ts
    ts=$(date -u +"%Y-%m-%dT%H:%M:%S.%3NZ" 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")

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

    if command -v jq >/dev/null 2>&1; then
      jq -nc --arg ts "$ts" --arg hook "$hook" --arg tool "$tool" \
        --arg decision "$decision" --arg reason "$reason" \
        --argjson duration_ms "$duration_ms" \
        '{ts:$ts,hook:$hook,tool:$tool,decision:$decision,reason:$reason,duration_ms:$duration_ms}' \
        >> "$log_file" 2>/dev/null
    else
      printf '{"ts":"%s","hook":"%s","tool":"%s","decision":"%s","reason":"%s","duration_ms":%s}\n' \
        "$ts" "$hook" "$tool" "$decision" "$reason" "$duration_ms" >> "$log_file" 2>/dev/null
    fi
  ) || true
}
