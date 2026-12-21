"""Append one JSON decision line to the per-host guard log.

Every guard calls log_decision once per decision. A logging failure never
changes the guard's decision: this module swallows every error.

Log: $HOME/.argus/logs/guard-decisions.jsonl (override: ARGUS_HOOK_LOG).
Rotation: when the log reaches 5 MB it becomes .1, .1 becomes .2, .2 becomes .3
(three kept files). The line holds only fixed codes, never command text, file
contents, environment values or secret-shaped input.
"""

from __future__ import annotations

import json
import os
import time
from datetime import datetime, timezone
from pathlib import Path

MAX_BYTES = 5 * 1024 * 1024
KEEP = 3
LOG_NAME = "guard-decisions.jsonl"


def log_path() -> Path:
    override = os.environ.get("ARGUS_HOOK_LOG")
    if override:
        return Path(override)
    return Path.home() / ".argus" / "logs" / LOG_NAME


def _rotate(path: Path) -> None:
    try:
        if not path.exists() or path.stat().st_size < MAX_BYTES:
            return
    except OSError:
        return
    for index in range(KEEP, 0, -1):
        src = path if index == 1 else path.with_name(f"{path.name}.{index - 1}")
        dst = path.with_name(f"{path.name}.{index}")
        try:
            if index == KEEP and dst.exists():
                dst.unlink()
        except OSError:
            pass
        try:
            if src.exists():
                src.replace(dst)
        except OSError:
            pass


def log_decision(hook: str, tool: str, decision: str, reason: str, started: float) -> None:
    """Append one decision line. Never raises."""
    try:
        path = log_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        _rotate(path)
        duration_ms = max(0, int((time.monotonic() - started) * 1000))
        entry = {
            "ts": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
            "hook": str(hook),
            "tool": str(tool),
            "decision": str(decision),
            "reason": str(reason),
            "duration_ms": duration_ms,
        }
        line = json.dumps(entry, separators=(",", ":"), ensure_ascii=True) + "\n"
        with path.open("a", encoding="utf-8") as handle:
            handle.write(line)
    except Exception:
        return
