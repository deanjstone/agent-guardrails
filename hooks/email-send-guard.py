#!/usr/bin/env python3
"""Prompt before sending or replying to email via `email` or `email-service` MCP."""

import json
import sys

ASK_TOOLS = frozenset({
    "mcp__email__send_email",
    "mcp__email__reply_to_conversation",
    "mcp__email-service__send_email",
    "mcp__email-service__reply_to_conversation",
})


def main() -> int:
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as exc:
        sys.stderr.write(f"email-send-guard: unreadable hook input ({exc}); failing closed.\n")
        return 2
    if not isinstance(payload, dict):
        sys.stderr.write("email-send-guard: hook input must be a JSON object; failing closed.\n")
        return 2

    tool_name = payload.get("tool_name")
    if tool_name in ASK_TOOLS:
        print(json.dumps({
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "ask",
                "permissionDecisionReason": (
                    f"email-send-guard: {tool_name} sends email externally and requires explicit "
                    "owner approval."
                ),
            }
        }))
    return 0


if __name__ == "__main__":
    sys.exit(main())
