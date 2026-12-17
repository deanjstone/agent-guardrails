#!/usr/bin/env python3
"""Enforce Claude Code permissions.deny/ask rules and Bitwarden MCP prompts for Antigravity.

Tokenises shell commands properly (line continuations, backticks, $(), shlex, control operators,
wrapper/env stripping, backslash removal, basename resolution, recursive bash/sh -c and ssh).
When a shell command cannot be parsed, emits `ask` (translated to `force_ask` by agy-hook-adapter.py).

- Deny: `tailscale funnel` (public internet exposure).
- Ask:
  - `bw get` / `bw list` (any flags or path)
  - `mcp__bitwarden__*` MCP tool calls
  - `curl` write flags (`-X`/`--request` POST|PUT|PATCH|DELETE, `-d`, `-F`, `-T`, `--data*`, `--form*`, `--json`, `--upload-file`)
  - `systemctl --user` state changes (`enable`, `disable`, `start`, `restart`, `stop`, `reload`, `mask`, `unmask`)
  - `sudo` (local or over `ssh`)
  - `journalctl` `--vacuum*` / `--rotate`
  - `cf-expose.sh` and `prune-merged-branches.py --apply`

Fails closed (exit 2) on unreadable or invalid stdin JSON or internal errors.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import sys

CONTROL_TOKENS = {";", "&&", "||", "|", "|&", "&", "(", ")", "\n"}
WRAPPERS = {"env", "command", "builtin", "exec", "nohup", "nice", "time", "timeout"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
WRITE_METHODS = {"POST", "PUT", "PATCH", "DELETE"}
SYSTEMCTL_WRITES = {"enable", "disable", "start", "restart", "stop", "reload", "mask", "unmask"}
SSH_VALUE_OPTS = set("bcDEeFIiJLlmOopQRSWw")
BW_VALUE_OPTS = {"--session", "--pretty", "--raw", "--response"}  # --session takes a value
ASSIGNMENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")


class Decision(Exception):
    def __init__(self, decision: str, reason: str) -> None:
        super().__init__(reason)
        self.decision = decision
        self.reason = reason


def emit(decision: str, reason: str) -> int:
    print(
        json.dumps(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PreToolUse",
                    "permissionDecision": decision,
                    "permissionDecisionReason": f"agy-permissions-guard: {reason}",
                }
            }
        )
    )
    return 0


def extract_substitutions(command: str) -> list[str]:
    """Extract inner commands from backticks and $(...) outside single quotes."""
    inner: list[str] = []
    i = 0
    n = len(command)
    in_single = False
    in_double = False
    while i < n:
        ch = command[i]
        if ch == "\\" and not in_single and i + 1 < n:
            i += 2
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
            i += 1
            continue
        if ch == '"' and not in_single:
            in_double = not in_double
            i += 1
            continue
        if not in_single and ch == "`":
            j = i + 1
            buf: list[str] = []
            while j < n and command[j] != "`":
                if command[j] == "\\" and j + 1 < n:
                    buf.append(command[j + 1])
                    j += 2
                else:
                    buf.append(command[j])
                    j += 1
            if j >= n:
                raise Decision("ask", "unclosed backtick command substitution requires explicit approval.")
            inner.append("".join(buf))
            i = j + 1
            continue
        if not in_single and ch == "$" and i + 1 < n and command[i + 1] == "(":
            if i + 2 < n and command[i + 2] == "(":
                i += 3
                continue
            depth = 1
            j = i + 2
            s_q = False
            d_q = False
            while j < n and depth > 0:
                c = command[j]
                if c == "\\" and not s_q and j + 1 < n:
                    j += 2
                    continue
                if c == "'" and not d_q:
                    s_q = not s_q
                elif c == '"' and not s_q:
                    d_q = not d_q
                elif not s_q and not d_q:
                    if c == "(":
                        depth += 1
                    elif c == ")":
                        depth -= 1
                j += 1
            if depth != 0:
                raise Decision("ask", "unclosed $() command substitution requires explicit approval.")
            inner.append(command[i + 2 : j - 1])
            i = j
            continue
        i += 1
    return inner


def split_segments(command: str) -> list[list[str]]:
    normalized = command.replace("\\\r\n", "").replace("\\\n", "")
    lexer = shlex.shlex(normalized, posix=True, punctuation_chars="();|&\n")
    lexer.whitespace_split = True
    try:
        tokens = list(lexer)
    except ValueError as exc:
        raise Decision("ask", f"command could not be parsed ({exc}); requires explicit approval.") from exc

    segments: list[list[str]] = []
    current: list[str] = []
    for tok in tokens:
        if tok in CONTROL_TOKENS:
            if current:
                segments.append(current)
                current = []
        else:
            current.append(tok)
    if current:
        segments.append(current)
    return segments


def strip_wrappers(argv: list[str]) -> list[str]:
    idx = 0
    while idx < len(argv):
        word = argv[idx]
        if ASSIGNMENT_RE.match(word):
            idx += 1
            continue
        base = os.path.basename(word.lstrip("\\"))
        if base in WRAPPERS:
            idx += 1
            if base == "env":
                while idx < len(argv) and (argv[idx].startswith("-") or ASSIGNMENT_RE.match(argv[idx])):
                    if argv[idx] in ("-u", "-C", "-S") and idx + 1 < len(argv):
                        idx += 2
                    else:
                        idx += 1
            elif base == "timeout":
                while idx < len(argv) and argv[idx].startswith("-"):
                    if argv[idx] in ("-k", "-s", "--kill-after", "--signal") and idx + 1 < len(argv):
                        idx += 2
                    else:
                        idx += 1
                if idx < len(argv):
                    idx += 1  # duration
            elif base in ("nice", "command"):
                while idx < len(argv) and argv[idx].startswith("-"):
                    if base == "nice" and argv[idx] == "-n" and idx + 1 < len(argv):
                        idx += 2
                    else:
                        idx += 1
            continue
        break
    return argv[idx:]


def check_curl(args: list[str]) -> None:
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--":
            break
        if arg in ("-X", "--request"):
            method = args[i + 1].upper() if i + 1 < len(args) else ""
            if method in WRITE_METHODS:
                raise Decision("ask", f"curl {method} request requires explicit owner approval.")
            i += 2
            continue
        if arg.startswith("--request="):
            method = arg.split("=", 1)[1].upper()
            if method in WRITE_METHODS:
                raise Decision("ask", f"curl {method} request requires explicit owner approval.")
        elif (
            arg in ("-d", "-F", "-T", "--data", "--form", "--form-string", "--json", "--upload-file")
            or arg.startswith(("--data-", "--data=", "--form=", "--form-string=", "--json=", "--upload-file="))
        ):
            raise Decision("ask", "curl write request requires explicit owner approval.")
        elif arg.startswith("-") and not arg.startswith("--") and len(arg) > 1:
            flags = arg[1:]
            x_idx = flags.find("X")
            if x_idx != -1:
                rest = flags[x_idx + 1 :]
                method = (rest or (args[i + 1] if i + 1 < len(args) else "")).upper()
                if method in WRITE_METHODS:
                    raise Decision("ask", f"curl {method} request requires explicit owner approval.")
                if not rest:
                    i += 2
                    continue
            for ch in ("d", "F", "T"):
                if ch in flags:
                    raise Decision("ask", "curl write request requires explicit owner approval.")
        i += 1


def check_bw(args: list[str]) -> None:
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--session":
            i += 2
            continue
        if arg.startswith("-"):
            i += 1
            continue
        if arg in ("get", "list"):
            raise Decision("ask", f"Bitwarden CLI read (`bw {arg}`) requires explicit owner approval.")
        return


def check_systemctl(args: list[str]) -> None:
    if "--user" not in args:
        return
    for arg in args:
        if arg.startswith("-"):
            continue
        if arg in SYSTEMCTL_WRITES:
            raise Decision("ask", f"systemctl --user {arg} requires explicit owner approval.")
        return


def check_argv(argv: list[str], depth: int) -> None:
    if depth > 6:
        raise Decision("ask", "deeply nested shell command requires explicit owner approval.")
    argv = strip_wrappers(argv)
    if not argv:
        return

    cmd = os.path.basename(argv[0].lstrip("\\"))
    args = argv[1:]

    if cmd == "tailscale":
        first = next((a for a in args if not a.startswith("-")), "")
        if first == "funnel":
            raise Decision("deny", "tailscale funnel exposes a local port to the public internet (use tailscale serve).")
        return

    if cmd == "sudo":
        raise Decision("ask", "sudo requires explicit owner approval.")

    if cmd == "bw":
        check_bw(args)
        return

    if cmd == "curl":
        check_curl(args)
        return

    if cmd == "systemctl":
        check_systemctl(args)
        return

    if cmd == "journalctl":
        if any(a.startswith("--vacuum") or a == "--rotate" for a in args):
            raise Decision("ask", "journalctl log rotation/vacuum requires explicit owner approval.")
        return

    if cmd == "cf-expose.sh" or any(os.path.basename(a) == "cf-expose.sh" for a in args):
        raise Decision("ask", "cf-expose.sh changes Cloudflare ingress and requires explicit owner approval.")

    if (cmd == "prune-merged-branches.py" or any(os.path.basename(a) == "prune-merged-branches.py" for a in args)) and "--apply" in args:
        raise Decision("ask", "prune-merged-branches.py --apply deletes refs and requires explicit owner approval.")

    if cmd in SHELLS:
        i = 0
        while i < len(args):
            a = args[i]
            if a == "--":
                break
            if a == "-c" or (a.startswith("-") and not a.startswith("--") and "c" in a[1:]):
                if i + 1 < len(args):
                    check_command(args[i + 1], depth + 1)
                return
            if a in ("-o", "+o") and i + 1 < len(args):
                i += 2
                continue
            if not a.startswith("-"):
                break
            i += 1
        return

    if cmd == "ssh":
        i = 0
        while i < len(args):
            a = args[i]
            if a == "--":
                i += 1
                break
            if a.startswith("-") and len(a) == 2 and a[1] in SSH_VALUE_OPTS:
                i += 2
                continue
            if a.startswith("-"):
                i += 1
                continue
            # First positional is destination; remainder is remote command
            if i + 1 < len(args):
                check_command(" ".join(args[i + 1 :]), depth + 1)
            return


def check_command(command: str, depth: int = 0) -> None:
    if not command.strip():
        return
    ask_hit: Decision | None = None
    for sub in extract_substitutions(command):
        try:
            check_command(sub, depth + 1)
        except Decision as dec:
            if dec.decision == "deny":
                raise
            ask_hit = ask_hit or dec
    for argv in split_segments(command):
        try:
            check_argv(argv, depth)
        except Decision as dec:
            if dec.decision == "deny":
                raise
            ask_hit = ask_hit or dec
    if ask_hit is not None:
        raise ask_hit


def main() -> int:
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as exc:
        sys.stderr.write(f"agy-permissions-guard: unreadable hook input ({exc}); failing closed.\n")
        return 2
    if not isinstance(payload, dict):
        sys.stderr.write("agy-permissions-guard: hook input must be a JSON object; failing closed.\n")
        return 2

    tool_name = payload.get("tool_name") or ""
    if isinstance(tool_name, str) and tool_name.startswith("mcp__bitwarden__"):
        return emit("ask", f"{tool_name} accesses Bitwarden vault data and requires explicit owner approval.")

    if tool_name != "Bash":
        return 0
    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        return 0
    command = tool_input.get("command")
    if not isinstance(command, str) or not command.strip():
        return 0

    try:
        check_command(command)
    except Decision as dec:
        return emit(dec.decision, dec.reason)
    except Exception as exc:
        sys.stderr.write(f"agy-permissions-guard: internal error ({type(exc).__name__}: {exc}); failing closed.\n")
        return 2

    return 0


if __name__ == "__main__":
    sys.exit(main())
