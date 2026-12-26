#!/usr/bin/env python3
"""Block a slot worker from closing an issue.

PreToolUse hook on Bash and on mcp__t3-code__set_issue_state. Reads the hook's
JSON on stdin; exit 2 with the reason on stderr blocks the call. Until roles are defined, only the
orchestrator closes an issue that a slot worker or child works on: the worker
leaves it open with a Resolution comment, and the orchestrator closes it after
verifying. Workers had been closing early, so an unverified issue read as done
everywhere (the queue, the hub feed, the map auto-close).

Blocked, in any session that is not the orchestrator's:

  gh issue close                               (also the gh api PATCH to state=closed)
  gh pr create|edit|merge, git commit          whose title, body, message or
                                               body file carries a closing keyword
                                               (close/fix/resolve, in any tense,
                                               before an issue reference)
  git push                                     whose unpushed commits carry one

GitHub closes the issue on its own for such a keyword in a PR title or body, or
in a commit that reaches the default branch, so the keyword is blocked where it
is written, not only where `gh issue close` is typed.

A hygiene:* issue closes only from the orchestrator while it carries
hygiene:applying. That holds for set_issue_state and for ARGUS_OWNER_CLOSE=1:
the opt-in never reaches a hygiene issue. A label that cannot be read fails closed.

The orchestrator is a session whose project dir (CLAUDE_PROJECT_DIR) or working
directory is under ~/aquila or ~/afk. An owner-driven session outside the slot
loop (an owner closing their own /todo item) opts in by putting
ARGUS_OWNER_CLOSE=1 on the command; a worker is told not to. Hook input that is
not JSON, or a command this cannot parse, is allowed: this is a guard against
mistakes, not a sandbox.
"""

import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

try:
    from hook_log import log_decision
except Exception:
    def log_decision(*_a, **_k):
        return None

ORCHESTRATOR_DIRS = ("aquila", "afk")
OPT_IN = re.compile(r"(?:^|[\s;&|(])ARGUS_OWNER_CLOSE=1(?=$|[\s;&|)])")

# <<WORD, <<-WORD, <<'WORD', <<"WORD" -- but not the <<< here-string.
HEREDOC = re.compile(r"(?<!<)<<(-?)\s*(['\"]?)([A-Za-z_][\w.-]*)\2")
QUOTED = re.compile(r"'[^']*'|\"[^\"]*\"")
RUNS_STRING = re.compile(r"(?:\s-c|\beval)\s*$")

COMMAND_START = r"(?:^|[;&|(\n'\"]|\$\()\s*(?:[A-Za-z_]\w*=\S*\s+)*"
GH_ISSUE_CLOSE = re.compile(COMMAND_START + r"gh\s+issue\s+close\b")
GH_API_CLOSE = re.compile(
    COMMAND_START + r"gh\s+api\b[^\n;|&]*\bissues/\d+\b[^\n;|&]*\bstate=['\"]?closed\b"
)
PR_WRITE = re.compile(COMMAND_START + r"gh\s+pr\s+(?:create|edit|merge)\b")
GIT_COMMIT = re.compile(COMMAND_START + r"git\s+(?:-C\s+\S+\s+)?commit\b")
GIT_PUSH = re.compile(COMMAND_START + r"git\s+(?:-C\s+(\S+)\s+)?push\b")
BODY_FILE = re.compile(r"(?:--body-file|--file|-F)[\s=]+(['\"]?)([^\s'\"]+)\1")
GH_ISSUE_CLOSE_ARGS = re.compile(COMMAND_START + r"gh\s+issue\s+close\s+([^\s;&|)]+)([^\n;|&]*)")
REPO_FLAG = re.compile(r"(?:-R|--repo)[\s=]+([^\s;&|)]+)")
API_ISSUE = re.compile(r"repos/([\w.-]+/[\w.-]+)/issues/(\d+)")
SET_ISSUE_STATE_TOOL = "mcp__t3-code__set_issue_state"
REOPEN_STATES = frozenset({"open", "reopen", "reopened"})

CLOSING_KEYWORD = re.compile(
    r"(?<![\w-])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s*:?\s+"
    r"(?:\[[^\]\n]*\]\()?"
    r"(?:https?://github\.com/[\w.-]+/[\w.-]+/issues/\d+|(?:[\w.-]+/[\w.-]+)?#\d+)",
    re.IGNORECASE,
)

MAX_BODY_FILE_BYTES = 200_000

REASON = (
    "issue-close-guard: only the orchestrator closes a slot issue, and {what}. Leave the issue open: post the Resolution "
    "comment on it, use `Refs #N` in every commit, PR title and PR body, and "
    "report with /report-to-aquila; Aquila verifies and closes. An owner-driven "
    "session outside the slot loop (closing its own /todo item) puts "
    "ARGUS_OWNER_CLOSE=1 on the command."
)


def strip_heredoc_bodies(command):
    """The command with every heredoc body removed: that text is data."""
    lines = command.split("\n")
    kept = []
    pending = []
    for line in lines:
        if pending:
            terminator, allow_tabs = pending[0]
            candidate = line.lstrip("\t") if allow_tabs else line
            if candidate == terminator:
                pending.pop(0)
            continue
        kept.append(line)
        for match in HEREDOC.finditer(line):
            pending.append((match.group(3), match.group(1) == "-"))
    return "\n".join(kept)


def blank_quoted_data(command):
    """Empty every quoted string except one a shell is asked to run (-c, eval)."""

    def replace(match):
        if RUNS_STRING.search(command[: match.start()]):
            return match.group(0)
        return '""'

    return QUOTED.sub(replace, command)


def in_orchestrator_workspace(*directories):
    home = Path.home()
    roots = [home / name for name in ORCHESTRATOR_DIRS]
    for directory in directories:
        if not directory:
            continue
        candidate = Path(os.path.realpath(os.path.expanduser(str(directory))))
        for root in roots:
            real_root = Path(os.path.realpath(root))
            if candidate == real_root or real_root in candidate.parents:
                return True
    return False


def has_closing_keyword(text):
    return CLOSING_KEYWORD.search(text) is not None


def read_body_files(command, cwd):
    texts = []
    for match in BODY_FILE.finditer(command):
        path = Path(os.path.expanduser(match.group(2)))
        if not path.is_absolute():
            path = Path(cwd or ".") / path
        try:
            if path.is_file() and path.stat().st_size <= MAX_BODY_FILE_BYTES:
                texts.append(path.read_text(errors="replace"))
        except OSError:
            continue
    return texts


def unpushed_messages(directory):
    """Messages of the commits a push would send, or "" when they cannot be read."""
    for base in ("@{push}", "@{upstream}", "origin/main"):
        try:
            result = subprocess.run(
                ["git", "-C", directory, "log", "--format=%B", f"{base}..HEAD"],
                capture_output=True, text=True, timeout=10, check=False,
            )
        except (OSError, subprocess.SubprocessError):
            return ""
        if result.returncode == 0:
            return result.stdout
    return ""


def violation(command, cwd):
    """What the command does that a worker may not, or None."""
    data_free = strip_heredoc_bodies(command)
    code = blank_quoted_data(data_free)

    if GH_ISSUE_CLOSE.search(code) or GH_API_CLOSE.search(data_free):
        return "this command closes an issue"

    keyword_message = "this command writes a closing keyword that makes GitHub close an issue"
    if PR_WRITE.search(code) or GIT_COMMIT.search(code):
        texts = [command, *read_body_files(command, cwd)]
        if any(has_closing_keyword(text) for text in texts):
            return keyword_message

    push = GIT_PUSH.search(code)
    if push:
        directory = push.group(1) or cwd
        if directory and has_closing_keyword(unpushed_messages(directory)):
            return "a commit this push sends carries a closing keyword that makes GitHub close an issue"
    return None


def issue_labels(reference, repo, cwd):
    """Label names on the issue, or None when gh cannot read them."""
    command = ["gh", "issue", "view", reference, "--json", "labels", "--jq", ".labels[].name"]
    if repo:
        command += ["-R", repo]
    working_directory = cwd if cwd and Path(cwd).is_dir() else None
    try:
        result = subprocess.run(
            command, capture_output=True, text=True, timeout=20, check=False, cwd=working_directory,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0:
        return None
    return [line.strip() for line in result.stdout.splitlines() if line.strip()]


def close_targets(command):
    """(reference, repo) for each issue the command closes through gh issue close or the gh api PATCH."""
    data_free = strip_heredoc_bodies(command)
    code = blank_quoted_data(data_free)
    targets = []
    for match in GH_ISSUE_CLOSE_ARGS.finditer(code):
        repo_flag = REPO_FLAG.search(match.group(2))
        targets.append((match.group(1), repo_flag.group(1) if repo_flag else None))
    if GH_API_CLOSE.search(data_free):
        for match in API_ISSUE.finditer(data_free):
            targets.append((match.group(2), match.group(1)))
    return targets


def closing_refusal(reference, repo, cwd, orchestrator):
    """Why closing this issue is refused, or None. A hygiene:* issue closes only from the orchestrator at hygiene:applying."""
    if not reference:
        return "the issue to close cannot be named, so its hygiene state is unknown"
    labels = issue_labels(reference, repo, cwd)
    if labels is None:
        return "its labels cannot be read, so its hygiene state is unknown"
    if not any(label.startswith("hygiene:") for label in labels):
        return None
    if orchestrator and "hygiene:applying" in labels:
        return None
    return "this issue carries a hygiene:* label, which closes only from the orchestrator at hygiene:applying"


def bash_hygiene_violation(command, cwd, orchestrator):
    """The first close of a hygiene issue this Bash command makes that is refused, or None."""
    for reference, repo in close_targets(command):
        what = closing_refusal(reference, repo, cwd, orchestrator)
        if what:
            return what
    return None


def set_issue_state_violation(tool_input, cwd):
    """What a set_issue_state call does that a worker may not, or None."""
    state = tool_input.get("state")
    if isinstance(state, str) and state.strip().lower() in REOPEN_STATES:
        return None
    if not in_orchestrator_workspace(os.environ.get("CLAUDE_PROJECT_DIR"), cwd):
        return "this call closes an issue"
    url = tool_input.get("url")
    return closing_refusal(url if isinstance(url, str) else None, None, cwd, orchestrator=True)


def reason_code(what):
    if not what:
        return "allow"
    if "hygiene state is unknown" in what:
        return "hygiene_unknown"
    if "hygiene:* label" in what:
        return "hygiene_close"
    if "closing keyword" in what and "push sends" in what:
        return "closing_keyword_push"
    if "closing keyword" in what:
        return "closing_keyword"
    if "closes an issue" in what:
        return "close_issue"
    return "block"


def block(what, tool, started):
    print(REASON.format(what=what), file=sys.stderr)
    log_decision("issue-close-guard", tool, "block", reason_code(what), started)
    return 2


def main():
    started = time.monotonic()
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as error:
        print(f"Blocked by issue-close-guard: could not parse hook input ({error})", file=sys.stderr)
        log_decision("issue-close-guard", "unknown", "error", "parse_error", started)
        return 2
    if not isinstance(payload, dict):
        log_decision("issue-close-guard", "unknown", "allow", "not_applicable", started)
        return 0
    cwd = payload.get("cwd")
    tool_input = payload.get("tool_input")
    tool = str(payload.get("tool_name", "unknown"))

    if tool == SET_ISSUE_STATE_TOOL:
        what = set_issue_state_violation(tool_input if isinstance(tool_input, dict) else {}, cwd)
        if what:
            return block(what, tool, started)
        log_decision("issue-close-guard", tool, "allow", "allow", started)
        return 0
    if tool != "Bash":
        log_decision("issue-close-guard", tool, "allow", "not_applicable", started)
        return 0
    command = tool_input.get("command") if isinstance(tool_input, dict) else None
    if not isinstance(command, str) or not command.strip():
        log_decision("issue-close-guard", tool, "allow", "not_applicable", started)
        return 0

    orchestrator = in_orchestrator_workspace(os.environ.get("CLAUDE_PROJECT_DIR"), cwd)
    if orchestrator or OPT_IN.search(strip_heredoc_bodies(command)):
        what = bash_hygiene_violation(command, cwd, orchestrator)
        if what:
            return block(what, tool, started)
        log_decision("issue-close-guard", tool, "allow", "allow", started)
        return 0

    what = violation(command, cwd)
    if what:
        return block(what, tool, started)
    log_decision("issue-close-guard", tool, "allow", "allow", started)
    return 0


def guarded_main():
    """main(), with a crash inside the guard blocking the call (exit 2), never exit 1."""
    try:
        return main()
    except Exception as error:  # a guard bug must fail closed, never open
        print(f"Blocked by issue-close-guard: internal error ({type(error).__name__}: {error})", file=sys.stderr)
        try:
            log_decision("issue-close-guard", "unknown", "error", "internal_error", time.monotonic())
        except Exception:
            pass
        return 2


if __name__ == "__main__":
    sys.exit(guarded_main())
