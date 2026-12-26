#!/usr/bin/env python3
"""Block tool calls that would print a secret into the session transcript.

PreToolUse hook. Reads the hook's JSON on stdin; exit 2
with the reason on stderr blocks the call. Every Claude Code transcript is
kept indefinitely, and the weekly secret scan finds what
landed in one only after the fact. This stops the command shapes that put it
there:

  curl -u user:password   a literal credential on the command line
  claude mcp get|list     prints the headers and args an MCP server holds
  cat/head/tail/grep .env a .env file's values to stdout (and the Read tool)
  bw get / bws secret     a vault value printed to the terminal, not captured
  bw list items           every match, decrypted
  bws secret list|get | jq on .value     a Secrets Manager value printed
  bws secret create|edit without -o none  the stored secret echoed back
  bws secret create|edit with a literal value   the value in the transcript
  bws ... --access-token  the token on the command line
  cat ~/.bws_token, ~/.bw_master         a Bitwarden token file printed
  private-value.sh KEY    a value printed, not captured
  bws run -- printenv     every injected secret printed
  env, printenv, export -p, declare -p   the whole environment

A literal curl credential is matched in the whole command text, heredoc bodies
and quoted strings included: written anywhere, it is already in the transcript.
The other shapes do harm only when run, so they are matched in the command with
its data taken out: heredoc bodies fed to cat, gh, git and
the like, and quoted arguments of echo, printf, gh, git and grep. Text that is
run stays in: a body fed to a shell or interpreter, anything piped into one, a
string passed to bash -c, eval or ssh (checked again on its own), and any
$( ... ) or backtick inside double quotes or an unquoted heredoc. A quote or a
heredoc this cannot pair up is matched as written. Hook input that is not JSON
is allowed: it is a guard against mistakes, not a sandbox.
"""

import json
import os
import re
import sys
import time

try:
    from hook_log import log_decision
except Exception:
    def log_decision(*_a, **_k):
        return None

ENV_TEMPLATES = {"example", "sample", "template", "schema", "dist", "defaults"}
ENV_FILE = r"(?:\S*/)?\.env(?:\.[\w.-]+)?"
BOUNDARY = r"(?=$|[\s;|&)'\"])"

CURL_CREDENTIAL = re.compile(
    r"\bcurl\b[^\n;|&]*?\s(?:-[A-Za-z]*u\s*|--user(?:=|\s+))(['\"]?)([^\s'\"]+)\1"
)
CLAUDE_MCP_DUMP = re.compile(r"\bclaude\s+mcp\s+(?:get|list)\b")
ENV_READER = re.compile(
    r"(?:^|[\s;|&(])(?:cat|head|tail|less|more|bat|nl|tac|strings|xxd|od)\b[^\n;|&]*?\s(" + ENV_FILE + ")" + BOUNDARY
)
ENV_GREP = re.compile(r"(?:^|[\s;|&(])grep\b([^\n;|&]*?)\s(" + ENV_FILE + ")" + BOUNDARY)
GREP_SILENT = re.compile(r"\s(?:-[A-Za-z]*[clLq][A-Za-z]*|--count|--quiet|--silent|--files-with(?:out)?-match(?:es)?)\b")
BW_LIST_ITEMS = re.compile(r"\bbw\s+list\s+items\b")
VAULT_READ = re.compile(r"\b(?:bw\s+get\s+(?:password|item|notes|totp)|bws\s+secret\s+(?:get|list))\b")
SEGMENT_END = re.compile(r"&&|\|\||;|\n")
ENV_DUMP = re.compile(r"^(?:env|printenv|export\s+-p|export|declare\s+-[px]|typeset\s+-[px]|set)$")
BWS_VALUE_PRINT = re.compile(r"\bbws\s+secret\s+(?:list|get)\b[^\n;&]*?\|\s*jq\b[^\n;&]*\.value\b")
BWS_WRITE_UNSILENCED = re.compile(r"\bbws\s+secret\s+(?:create|edit)\b(?![^\n;|&]*(?:-o|--output)\s*none\b)")
BWS_LITERAL_VALUE = re.compile(r"\bbws\s+secret\s+(?:create\s+\S+\s+|edit\b[^\n;|&]*?--value\s+)(?![\"']?\$)\S")
BWS_ACCESS_TOKEN_FLAG = re.compile(r"\bbws\b[^\n;|&]*--access-token\b")
BWS_RUN_ENV_DUMP = re.compile(r"\bbws\s+run\b[^\n;|&]*?--\s*(?:env|printenv|set|export\s+-p)(?=$|[\s;|&)'\"])")
TOKEN_FILE_READER = re.compile(
    r"(?:^|[\s;|&(])(?:cat|head|tail|less|more|bat|nl|tac|strings|xxd|od)\b[^\n;|&]*?\s(?:\S*/)?\.(?:bws_token|bw_master)(?=$|[\s;|&)'\"])"
)
PRIVATE_VALUE_CALL = re.compile(r"(?:^|(?<=[\s;|&(/]))private-value\.sh\s+[A-Za-z_]")

# <<WORD, <<-WORD, <<'WORD', <<"WORD" -- but not the <<< here-string (as in worktree-policy.py).
HEREDOC = re.compile(r"(?<!<)<<(-?)\s*(['\"]?)([A-Za-z_][\w.-]*)\2")
# Commands whose heredoc body is data, not code.
HEREDOC_DATA = {"cat", "tee", "gh", "git", "read", "mapfile", "wc"}
# Commands whose quoted arguments are data, not code.
STRING_DATA = {"echo", "printf", "gh", "git", "grep", "egrep", "fgrep", "rg"}
# Commands that run a string argument: its text is checked as a command of its own.
STRING_RUNNERS = {"eval", "ssh"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "pwsh", "powershell"}
COMMAND_PREFIXES = {"env", "command", "builtin", "sudo", "time", "nohup", "exec"}
CONTROL = re.compile(r"&&|\|\||\$\(|[;|&()`\n]")
PIPE_INTO_RUNNER = re.compile(
    r"\|\s*(?:sudo\s+)?(?:(?:ba|z|da|k)?sh|pwsh|python3?|node|perl|ruby|xargs|ssh|eval|source)\b"
)


def is_env_file(path):
    name = os.path.basename(path)
    if not re.fullmatch(r"\.env(?:\.[\w.-]+)?", name):
        return False
    suffixes = set(name.split(".")[2:])
    return not suffixes & ENV_TEMPLATES


def substitution_depth(text, position):
    """How many $( ... ) or backtick substitutions enclose position."""
    depth = 0
    backtick = False
    index = 0
    while index < position:
        if text.startswith("$(", index):
            depth += 1
            index += 2
            continue
        char = text[index]
        if char == "(" and depth:
            depth += 1
        elif char == ")" and depth:
            depth -= 1
        elif char == "`":
            backtick = not backtick
        index += 1
    return depth + (1 if backtick else 0)


def printed_to_terminal(text, start):
    """True when the command starting at start is neither captured nor piped/redirected."""
    if substitution_depth(text, start):
        return False
    end = SEGMENT_END.search(text, start)
    rest = text[start:end.start() if end else len(text)]
    return not re.search(r"\|(?!\|)|(?<![0-9&])>", rest)


def command_name(words):
    """The command a segment runs, past NAME=value assignments and prefixes such as env or sudo."""
    prefixed = False
    for word in words:
        if re.match(r"[A-Za-z_]\w*=", word) or word in COMMAND_PREFIXES:
            prefixed = prefixed or word in COMMAND_PREFIXES
        elif not (prefixed and word.startswith("-")):
            return os.path.basename(word)
    return None


def heredoc_is_data(line, match, quote, body):
    """True when a heredoc body only feeds a data command: nothing in it is run."""
    words = CONTROL.split(line[:match.start()])[-1].split()
    if command_name(words) not in HEREDOC_DATA or "|" in line[match.end():]:
        return False
    return bool(quote) or not any("$(" in body_line or "`" in body_line for body_line in body)


def strip_data_heredocs(command):
    """Drop heredoc bodies that are data. An unterminated heredoc leaves the command as written."""
    lines = command.split("\n")
    kept = []
    index = 0
    while index < len(lines):
        line = lines[index]
        kept.append(line)
        index += 1
        for match in HEREDOC.finditer(line):
            dash, quote, word = match.groups()
            end = next(
                (j for j in range(index, len(lines)) if (lines[j].lstrip("\t") if dash else lines[j]) == word),
                None,
            )
            if end is None:
                return command
            if not heredoc_is_data(line, match, quote, lines[index:end]):
                kept.extend(lines[index:end + 1])
            index = end + 1
    return "\n".join(kept)


def closing_quote(text, start):
    """Index of the quote that closes the one at start, or None. Quotes inside $( ... ) don't count."""
    if text[start] == "'":
        end = text.find("'", start + 1)
        return end if end != -1 else None
    depth = 0
    index = start + 1
    while index < len(text):
        char = text[index]
        advance = None
        if char == "\\":
            index += 2
            continue
        if text.startswith("$(", index):
            depth += 1
            index += 2
            continue
        if char == "(" and depth:
            depth += 1
        elif char == ")" and depth:
            depth -= 1
        elif char == '"' and not depth:
            return index
        index += 1
    return None


def separate_strings(text, data=True):
    """Return text with data strings emptied, and the strings that are run as commands.

    With data=False nothing counts as data, and every quoted string is run.
    A quote with no partner leaves the text as written.
    """
    out, words, run = [], [], []
    word = ""
    index = 0
    while index < len(text):
        char = text[index]
        advance = None
        if char == "\\":
            piece = text[index:index + 2]
        elif char == "#" and not word:
            end = text.find("\n", index)
            piece = text[index:end if end != -1 else len(text)]
        elif char in "'\"":
            end = closing_quote(text, index)
            if end is None:
                return text, []
            body = text[index + 1:end]
            name = command_name(words + ([word] if word else []))
            literal = char == "'" or not ("$(" in body or "`" in body)
            shell = next((position for position, each in enumerate(words) if os.path.basename(each) in SHELLS), None)
            shell_command = shell is not None and any(re.fullmatch(r"-[a-z]*c[a-z]*", flag) for flag in words[shell + 1:])
            if data and literal and name in STRING_DATA and re.search(r"\s", body):
                piece = char * 2
            else:
                piece = text[index:end + 1]
                if not data or name in STRING_RUNNERS or shell_command:
                    run.append(body)
            advance = end + 1 - index
        else:
            control = CONTROL.match(text, index)
            if control or char in " \t\r":
                if word:
                    words.append(word)
                word = ""
                if control:
                    words = []
                piece = control.group() if control else char
                out.append(piece)
                index += len(piece)
                continue
            piece = char
        out.append(piece)
        word += piece
        index += advance or len(piece)
    return "".join(out), run


def bash_reason(command, depth=0):
    for match in CURL_CREDENTIAL.finditer(command):
        user, _, password = match.group(2).partition(":")
        if password and not password.startswith("$"):
            return ("curl_credential", "curl has a literal user:password after -u/--user. Put it in a variable read from Bitwarden (-u \"user:$TOKEN\") or a --netrc-file.")
    try:
        view, run = separate_strings(strip_data_heredocs(command))
        if PIPE_INTO_RUNNER.search(view):
            view, run = separate_strings(command, data=False)
    except (IndexError, ValueError, RecursionError):
        view, run = command, []
    reason = shape_reason(view)
    if reason or depth >= 3:
        return reason
    return next((reason for reason in (bash_reason(body, depth + 1) for body in run) if reason), None)


def shape_reason(command):
    if CLAUDE_MCP_DUMP.search(command):
        return ("claude_mcp_dump", "`claude mcp get/list` prints the secrets an MCP server holds in --header or args. Inspect ~/.claude.json with jq on non-secret keys instead.")
    for match in ENV_READER.finditer(command):
        if is_env_file(match.group(1)):
            return ("env_file_read", f"this prints {match.group(1)} to the transcript. Check one key with `grep -c '^KEY=' {match.group(1)}`, or source it inside the command that needs it.")
    for match in ENV_GREP.finditer(command):
        if is_env_file(match.group(2)) and not GREP_SILENT.search(" " + match.group(1)):
            return ("env_grep", f"grep prints the matching lines of {match.group(2)}, values included. Use grep -c or grep -q to test for a key.")
    if BW_LIST_ITEMS.search(command):
        return ("bw_list_items", "`bw list items` prints every match decrypted. Use `bw get <field> <exact item>` captured into its consumer.")
    for match in VAULT_READ.finditer(command):
        if printed_to_terminal(command, match.start()):
            return ("vault_read", "this prints a vault value to the transcript. Capture it (X=$(bw get ...)) or pipe it straight into its consumer, and print only non-secret output.")
    if BWS_VALUE_PRINT.search(command):
        return ("bws_value_print", "this prints a Secrets Manager value: `jq` on `.value` of a bws list or get. Filter on `.key` or pipe the value straight into its consumer.")
    if BWS_WRITE_UNSILENCED.search(command):
        return ("bws_write_output", "`bws secret create` and `edit` echo the stored secret unless `-o none` is set. Add `-o none`.")
    if BWS_LITERAL_VALUE.search(command):
        return ("bws_literal_value", "a literal value on `bws secret create` or `--value` sits in the transcript. Read it into a variable first, e.g. `\"$VALUE\"`.")
    if BWS_ACCESS_TOKEN_FLAG.search(command):
        return ("bws_access_token_flag", "`--access-token` puts the Secrets Manager token on the command line. Export BWS_ACCESS_TOKEN and let bws read it.")
    if BWS_RUN_ENV_DUMP.search(command):
        return ("bws_run_env_dump", "`bws run -- printenv` (or env) prints every injected secret. Run the real command under `bws run` instead.")
    for match in TOKEN_FILE_READER.finditer(command):
        if printed_to_terminal(command, match.start()):
            return ("token_file_read", "this prints a Bitwarden token file to the transcript. Capture it inside the command that needs it: `X=$(cat ~/.bws_token)`.")
    for match in PRIVATE_VALUE_CALL.finditer(command):
        if printed_to_terminal(command, match.start()):
            return ("private_value_print", "`private-value.sh KEY` prints the value to the transcript. Capture it: `X=$(scripts/private-value.sh KEY)`.")
    for segment in re.split(r"&&|\|\||;|\||\n", command):
        if ENV_DUMP.match(segment.strip()):
            return ("env_dump", "this dumps the environment, secrets included. Test one variable with `[ -n \"${NAME:-}\" ] && echo set`.")
    return None


def reason_for(payload):
    tool_input = payload.get("tool_input") or {}
    command = tool_input.get("command")
    if isinstance(command, str):
        return bash_reason(command)
    path = tool_input.get("file_path")
    if payload.get("tool_name") == "Read" and isinstance(path, str) and is_env_file(path):
        return ("env_file_read", f"Read would put the values in {os.path.basename(path)} into the transcript. Check for a key with `grep -c '^KEY=' <file>`.")
    return None


def main():
    started = time.monotonic()
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, UnicodeDecodeError) as error:
        print(f"Blocked by secret-shape-guard: could not parse hook input ({error})", file=sys.stderr)
        log_decision("secret-shape-guard", "unknown", "error", "parse_error", started)
        return 2
    tool = str(payload.get("tool_name", "unknown")) if isinstance(payload, dict) else "unknown"
    reason = reason_for(payload) if isinstance(payload, dict) else None
    if reason:
        code, message = reason
        print(f"Blocked by secret-shape-guard: {message}", file=sys.stderr)
        log_decision("secret-shape-guard", tool, "block", code, started)
        return 2
    log_decision("secret-shape-guard", tool, "allow", "allow", started)
    return 0


def guarded_main():
    """main(), with a crash inside the guard blocking the call (exit 2), never exit 1."""
    try:
        return main()
    except Exception as error:  # a guard bug must fail closed, never open
        print(f"Blocked by secret-shape-guard: internal error ({type(error).__name__}: {error})", file=sys.stderr)
        try:
            log_decision("secret-shape-guard", "unknown", "error", "internal_error", time.monotonic())
        except Exception:
            pass
        return 2


if __name__ == "__main__":
    sys.exit(guarded_main())
