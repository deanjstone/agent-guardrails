#!/usr/bin/env python3
"""Translate between Antigravity hooks.json payloads and Claude Code hook scripts.

Subcommands:
  pre-tool      Translate PreToolUse stdin/stdout; fails CLOSED on errors/timeouts.
  session-start Translate SessionStart stdin and stdout/additionalContext; fails open.
  first-prompt  Run on PreInvocation when invocationNum == 0 (once per turn); fails open.
  stop          Translate Stop stdin and emit {"decision": "allow"}; fails open.

Antigravity fails open on non-zero exit codes in user/workspace hooks.json, so this
adapter always exits 0 and emits strict protojson on stdout.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys

KNOWN_MCP_SERVERS = (
    "email-service",
    "loop-state-afk",
    "claude-memory",
    "notice-board",
    "agent-intern",
    "cloudflare",
    "loop-state",
    "bitwarden",
    "headroom",
    "supabase",
    "t3-code",
    "email",
    "x",
)


def emit(obj: dict) -> int:
    sys.stdout.write(json.dumps(obj) + "\n")
    return 0


def parse_args(argv: list[str]) -> tuple[str, float, bool, list[str]]:
    if len(argv) < 2:
        raise ValueError("missing subcommand")
    subcmd = argv[1]
    if subcmd not in {"pre-tool", "session-start", "first-prompt", "stop"}:
        raise ValueError(f"unknown subcommand: {subcmd}")

    timeout = 25.0
    background = False
    idx = 2
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--":
            cmd = argv[idx + 1 :]
            if not cmd:
                raise ValueError("missing target command after --")
            return subcmd, timeout, background, cmd
        if arg == "--timeout":
            if idx + 1 >= len(argv):
                raise ValueError("--timeout requires a value")
            timeout = float(argv[idx + 1])
            idx += 2
        elif arg.startswith("--timeout="):
            timeout = float(arg.split("=", 1)[1])
            idx += 1
        elif arg == "--background":
            background = True
            idx += 1
        else:
            raise ValueError(f"unknown flag: {arg}")
    raise ValueError("missing -- separator before target command")


def extract_cwd(payload: dict) -> str:
    cwd = payload.get("cwd")
    if isinstance(cwd, str) and cwd:
        return cwd
    workspaces = payload.get("workspacePaths")
    if isinstance(workspaces, list):
        for entry in workspaces:
            if isinstance(entry, str) and entry:
                return entry
    return ""


def normalize_mcp_name(name: str, args: dict) -> tuple[str, dict]:
    """Map Antigravity `mcp_<server>_<tool>` (or `call_mcp_tool`) to Claude `mcp__<server>__<tool>`."""
    if name == "call_mcp_tool":
        server = str(args.get("ServerName") or "")
        tool = str(args.get("ToolName") or "")
        inner = args.get("Arguments") if isinstance(args.get("Arguments"), dict) else {}
        if server == "t3-code" and tool == "tool_call" and isinstance(inner.get("name"), str):
            inner_name = inner["name"]
            inner_args = inner.get("arguments") if isinstance(inner.get("arguments"), dict) else {}
            base = inner_name[len("mcp__t3-code__") :] if inner_name.startswith("mcp__t3-code__") else inner_name
            return f"mcp__t3-code__{base}", inner_args
        return f"mcp__{server}__{tool}", inner

    for server in KNOWN_MCP_SERVERS:
        prefix = f"mcp_{server}_"
        if name.startswith(prefix):
            tool = name[len(prefix) :]
            if server == "t3-code" and tool == "tool_call" and isinstance(args.get("name"), str):
                inner_name = args["name"]
                inner_args = args.get("arguments") if isinstance(args.get("arguments"), dict) else {}
                base = inner_name[len("mcp__t3-code__") :] if inner_name.startswith("mcp__t3-code__") else inner_name
                return f"mcp__t3-code__{base}", inner_args
            return f"mcp__{server}__{tool}", dict(args)

    rest = name[4:]
    server, sep, tool = rest.partition("_")
    return (f"mcp__{server}__{tool}" if sep else name), dict(args)


def translate_tool_call(tool_call: dict) -> tuple[str, dict]:
    name = tool_call.get("name") or ""
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}

    if name == "run_command":
        tool_input: dict = {"command": args.get("CommandLine") or ""}
        if args.get("IsDaemon") is True:
            tool_input["run_in_background"] = True
        return "Bash", tool_input
    if name in ("read_file", "view_file"):
        return "Read", {"file_path": args.get("Path") or args.get("AbsolutePath") or ""}
    if name in ("write_file", "write_to_file"):
        return "Write", {
            "file_path": args.get("Path") or args.get("TargetFile") or "",
            "content": args.get("Content") or args.get("CodeContent") or "",
        }
    if name in ("edit_file", "replace_file_content", "multi_replace_file_content"):
        return "Edit", {
            "file_path": args.get("Path") or args.get("TargetFile") or "",
            "old_string": args.get("Target") or args.get("TargetContent") or "",
            "new_string": args.get("Replacement") or args.get("ReplacementContent") or "",
        }
    if name == "invoke_subagent":
        return "Agent", {"run_in_background": True, **args}
    if name == "schedule":
        return "Monitor", dict(args)
    if name == "call_mcp_tool" or name.startswith("mcp_"):
        return normalize_mcp_name(name, args)
    return name, dict(args)


def handle_pre_tool(raw_stdin: str, cmd: list[str], timeout: float) -> int:
    try:
        payload = json.loads(raw_stdin) if raw_stdin.strip() else None
    except json.JSONDecodeError as exc:
        return emit({"decision": "deny", "reason": f"agy-hook-adapter: invalid hook JSON ({exc}); failing closed."})
    if not isinstance(payload, dict):
        return emit({"decision": "deny", "reason": "agy-hook-adapter: hook input must be a JSON object; failing closed."})

    tool_call = payload.get("toolCall") if isinstance(payload.get("toolCall"), dict) else {}
    tool_name, tool_input = translate_tool_call(tool_call)
    effective_cwd = extract_cwd(payload)
    if tool_call.get("name") == "run_command" and isinstance(tool_call.get("args"), dict):
        cmd_cwd = tool_call["args"].get("Cwd") or tool_call["args"].get("cwd")
        if isinstance(cmd_cwd, str) and cmd_cwd.strip():
            expanded = os.path.expanduser(cmd_cwd.strip())
            if not os.path.isabs(expanded) and effective_cwd:
                expanded = os.path.normpath(os.path.join(effective_cwd, expanded))
            effective_cwd = expanded

    claude_payload = {
        "hook_event_name": "PreToolUse",
        "session_id": payload.get("conversationId") or "",
        "cwd": effective_cwd,
        "transcript_path": payload.get("transcriptPath") or "",
        "tool_name": tool_name,
        "tool_input": tool_input,
    }

    try:
        proc = subprocess.run(
            cmd,
            input=json.dumps(claude_payload).encode("utf-8"),
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return emit({"decision": "deny", "reason": f"agy-hook-adapter: target hook timed out after {timeout:g}s; failing closed."})
    except Exception as exc:
        return emit({"decision": "deny", "reason": f"agy-hook-adapter: target hook failed ({type(exc).__name__}: {exc}); failing closed."})

    stdout = (proc.stdout or b"").decode("utf-8", errors="replace").strip()
    stderr = (proc.stderr or b"").decode("utf-8", errors="replace").strip()
    if stdout:
        try:
            out_json = json.loads(stdout)
        except json.JSONDecodeError:
            out_json = None
        if isinstance(out_json, dict):
            hso = out_json.get("hookSpecificOutput")
            if isinstance(hso, dict):
                decision = hso.get("permissionDecision")
                reason = str(hso.get("permissionDecisionReason") or "").strip()
                if decision == "deny":
                    return emit({"decision": "deny", "reason": reason or "blocked by hook"})
                if decision == "ask":
                    return emit({"decision": "force_ask", "reason": reason or "requires explicit approval"})
                if decision == "allow":
                    return emit({"decision": "allow"})

    if proc.returncode == 2:
        reason = stderr or stdout or "blocked by hook"
        return emit({"decision": "deny", "reason": reason})
    if proc.returncode != 0:
        detail = stderr or f"exit {proc.returncode}"
        return emit({"decision": "deny", "reason": f"agy-hook-adapter: target hook failed ({detail}); failing closed."})
    if stdout:
        return emit({
            "decision": "deny",
            "reason": "agy-hook-adapter: target hook returned non-JSON or unrecognized stdout on exit 0; failing closed.",
        })
    return emit({"decision": "allow"})


def extract_context_text(stdout: str) -> str:
    trimmed = stdout.strip()
    if not trimmed:
        return ""
    if trimmed.startswith("{"):
        try:
            parsed = json.loads(trimmed)
        except json.JSONDecodeError:
            return trimmed
        if isinstance(parsed, dict):
            hso = parsed.get("hookSpecificOutput")
            if isinstance(hso, dict) and isinstance(hso.get("additionalContext"), str):
                return hso["additionalContext"].strip()
    return trimmed


def run_fail_open(claude_payload: dict, cmd: list[str], timeout: float) -> str:
    try:
        proc = subprocess.run(
            cmd,
            input=json.dumps(claude_payload),
            text=True,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    if proc.returncode != 0:
        return ""
    return extract_context_text(proc.stdout or "")


def handle_session_start(raw_stdin: str, cmd: list[str], timeout: float, background: bool) -> int:
    try:
        payload = json.loads(raw_stdin) if raw_stdin.strip() else {}
    except json.JSONDecodeError:
        payload = {}
    if not isinstance(payload, dict):
        payload = {}

    cwd = extract_cwd(payload)
    if background:
        try:
            subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                cwd=cwd or None,
                start_new_session=True,
            )
        except OSError:
            pass
        return emit({})

    claude_payload = {
        "hook_event_name": "SessionStart",
        "session_id": payload.get("conversationId") or "",
        "cwd": cwd,
        "transcript_path": payload.get("transcriptPath") or "",
        "source": "startup",
    }
    text = run_fail_open(claude_payload, cmd, timeout)
    if text:
        return emit({"injectSteps": [{"systemMessage": {"systemMessage": text}}]})
    return emit({})


def handle_first_prompt(raw_stdin: str, cmd: list[str], timeout: float) -> int:
    try:
        payload = json.loads(raw_stdin) if raw_stdin.strip() else {}
    except json.JSONDecodeError:
        payload = {}
    if not isinstance(payload, dict):
        payload = {}

    if payload.get("invocationNum", 0) != 0:
        return emit({})

    claude_payload = {
        "hook_event_name": "UserPromptSubmit",
        "session_id": payload.get("conversationId") or "",
        "cwd": extract_cwd(payload),
        "transcript_path": payload.get("transcriptPath") or "",
        "prompt": payload.get("lastUserInput") or "",
    }
    text = run_fail_open(claude_payload, cmd, timeout)
    if text:
        return emit({"injectSteps": [{"systemMessage": {"systemMessage": text}}]})
    return emit({})


def handle_stop(raw_stdin: str, cmd: list[str], timeout: float) -> int:
    try:
        payload = json.loads(raw_stdin) if raw_stdin.strip() else {}
    except json.JSONDecodeError:
        payload = {}
    if not isinstance(payload, dict):
        payload = {}

    claude_payload = {
        "hook_event_name": "Stop",
        "session_id": payload.get("conversationId") or "",
        "cwd": extract_cwd(payload),
        "transcript_path": payload.get("transcriptPath") or "",
    }
    run_fail_open(claude_payload, cmd, timeout)
    return emit({"decision": "allow"})


def main() -> int:
    try:
        subcmd, timeout, background, cmd = parse_args(sys.argv)
    except ValueError as exc:
        if len(sys.argv) > 1 and sys.argv[1] == "pre-tool":
            return emit({"decision": "deny", "reason": f"agy-hook-adapter: {exc}; failing closed."})
        sys.stderr.write(f"agy-hook-adapter: {exc}\n")
        return emit({})

    try:
        raw_stdin = sys.stdin.buffer.read().decode("utf-8", errors="replace")
        if subcmd == "pre-tool":
            return handle_pre_tool(raw_stdin, cmd, timeout)
        if subcmd == "session-start":
            return handle_session_start(raw_stdin, cmd, timeout, background)
        if subcmd == "first-prompt":
            return handle_first_prompt(raw_stdin, cmd, timeout)
        if subcmd == "stop":
            return handle_stop(raw_stdin, cmd, timeout)
    except Exception as exc:
        if subcmd == "pre-tool":
            return emit({"decision": "deny", "reason": f"agy-hook-adapter: internal error ({type(exc).__name__}: {exc}); failing closed."})
        sys.stderr.write(f"agy-hook-adapter: {type(exc).__name__}: {exc}\n")
        return emit({})
    return 0


if __name__ == "__main__":
    sys.exit(main())
