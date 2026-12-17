#!/usr/bin/env python3
"""Scan T3 Code issue and PR tool payloads before they are posted.

PreToolUse hook on T3 Code issue/PR write tools (both direct MCP tools and deferred calls
through mcp__t3-code__tool_call). Reads the hook's JSON on stdin; exit 2 with the reason
on stderr blocks the call. Never prints a matched secret or private value.

Gated tools:
  - pull_request_create  (title, body)
  - pull_request_update  (title, body)
  - pull_request_review  (body, comments[].body)
  - pull_request_respond (body)
  - create_issue         (title, body)
  - comment_on_issue     (body)

Runs scripts/scrub-scan.sh --file against the extracted text (overridable via
BODY_SCAN_SCRIPT for tests). Fails closed (exit 2) on any finding or scanner error.

Honest limit: this hook runs in Claude Code sessions. Non-Claude
providers in T3 Code (Codex, Antigravity) do not execute Claude Code PreToolUse hooks;
their T3 issue/PR tool calls remain ungated at the harness level until T3 Code adds native
hook support or they post via scripts/gh-safe-post.sh.
"""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

T3_PREFIX = "mcp__t3-code__"
GATED_TOOLS = frozenset({
    "pull_request_create",
    "pull_request_update",
    "pull_request_review",
    "pull_request_respond",
    "create_issue",
    "comment_on_issue",
})


def resolve_call(payload):
    """Return (base_tool_name, args_dict) when the call is a gated T3 write tool, else (None, None)."""
    tool_name = payload.get("tool_name")
    tool_input = payload.get("tool_input")
    if not isinstance(tool_name, str) or not isinstance(tool_input, dict):
        return None, None

    if tool_name == f"{T3_PREFIX}tool_call":
        inner_name = tool_input.get("name")
        inner_args = tool_input.get("arguments")
        if not isinstance(inner_name, str) or not isinstance(inner_args, dict):
            return None, None
        base = inner_name[len(T3_PREFIX):] if inner_name.startswith(T3_PREFIX) else inner_name
        return (base, inner_args) if base in GATED_TOOLS else (None, None)

    if tool_name.startswith(T3_PREFIX):
        base = tool_name[len(T3_PREFIX):]
        if base in GATED_TOOLS:
            return base, tool_input

    return None, None


def extract_texts(tool_name, args):
    """Collect (label, text) pairs from the tool arguments."""
    texts = []
    for field in ("title", "body"):
        val = args.get(field)
        if isinstance(val, str) and val.strip():
            texts.append((field, val))
    if tool_name == "pull_request_review":
        comments = args.get("comments")
        if isinstance(comments, list):
            for idx, item in enumerate(comments):
                if isinstance(item, dict):
                    body = item.get("body")
                    if isinstance(body, str) and body.strip():
                        texts.append((f"comments[{idx}].body", body))
    return texts


def default_scanner():
    repo_root = Path(__file__).resolve().parent.parent
    return str(repo_root / "scripts" / "scrub-scan.sh")


def main():
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
    except json.JSONDecodeError:
        sys.stderr.write("body-scan-guard: refused: invalid JSON on stdin\n")
        return 2

    if not isinstance(payload, dict):
        return 0

    tool_name, args = resolve_call(payload)
    if not tool_name:
        return 0

    texts = extract_texts(tool_name, args)
    if not texts:
        return 0

    scanner = os.environ.get("BODY_SCAN_SCRIPT") or default_scanner()
    if not os.path.isfile(scanner):
        sys.stderr.write(f"body-scan-guard: refused: scanner not found at {scanner}\n")
        return 2

    combined = "\n\n".join(f"--- {label} ---\n{text}" for label, text in texts) + "\n"
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".md", delete=False) as fh:
            fh.write(combined)
            tmp_path = fh.name

        proc = subprocess.run(
            ["bash", scanner, "--file", tmp_path],
            capture_output=True,
            text=True,
            timeout=25,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        sys.stderr.write(f"body-scan-guard: refused: scanner failed to run ({exc})\n")
        return 2
    finally:
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass

    if proc.returncode == 0:
        return 0

    details = (proc.stdout or "").strip() or (proc.stderr or "").strip() or f"exit {proc.returncode}"
    # scrub-scan.sh redacts every value (--redact=100), emitting only rule IDs and line numbers.
    sys.stderr.write(
        f"body-scan-guard: blocked {tool_name} (private value or secret detected, or scanner error):\n"
        f"{details}\n"
    )
    return 2


if __name__ == "__main__":
    sys.exit(main())
