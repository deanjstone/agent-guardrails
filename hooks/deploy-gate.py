#!/usr/bin/env python3
"""Hold every production deploy for the owner's live approval.

PreToolUse deploy gate. Reads the hook's JSON on stdin and
prints a permission decision for a tool call that would change production:

  ask    when permission_mode is "default": a T3 approval-required thread or a
         terminal session, where the owner approves at a prompt that shows the
         exact command
  deny   in every other mode, and when the mode is missing. T3
         full-access runs as bypassPermissions and auto-approves an ask
  deny   always, for `t3 auth`: it mints a session that can answer the owner's
         T3 approval card. Matched however it is reached: a path, a
         wrapper, a launcher, or a variable or substitution standing for the
         binary, which fails closed when `auth` follows

Anything else gets no output and exit 0, so the call goes on as before.

What counts as a deploy:

  git push whose destination is the deploy branch (promotion; rollback is a
      revert on main plus a new promotion), and gh api writes to that ref
  promote / promote.sh, the promotion script
  deploy.sh, except `deploy.sh verify` (a read-only health check)
  gh workflow run of a deploy workflow
  wrangler deploys, rollbacks, secrets and remote D1/KV/R2 writes
  supabase db push, functions deploy/delete, secrets set/unset
  Supabase and Cloudflare MCP tools that write, plus every production SQL
      query: reads too, because parsing SQL to spot a write is unreliable
  the gate itself: its installed copy, its installer and the live settings.json
      that registers it
  any of these handed to git to run: `-c` program settings and `!` aliases,
      `rebase --exec`, and GIT_EDITOR-style environment prefixes

Text that is only data is left alone: a heredoc body fed to cat or gh (or to
any command reading it as `--body-file -`), at any nesting depth, and the
arguments of gh, git commit or echo. Text that is run is checked: a heredoc fed
to a shell, `bash -c`, `eval`, `ssh` and $( ... ) substitutions.

Lines are read one at a time, so a line inside a multi-line quoted string can
look like a command. Only one shape is read with its quotes spanning lines
instead: `cd`, `git add` and `git commit` joined by `&&`, `;` or newlines, with
nothing the shell would run or redirect. Every other command gets the line by
line reading, plus the quote-aware one on top, which can only add refusals.

A command word that is a shell variable (`W="npx wrangler"; $W secret put X`)
is read through its assignment in the same script. One that cannot be
resolved counts as wrangler or supabase when the script names that tool.

The live gate is an installed copy, not this file: register
~/.local/lib/argus-deploy-gate/deploy-gate.py, which
scripts/install-deploy-gate.sh writes. Never register a path inside a checkout.
Threat model: accidental and unattended deploys. An agent that forges
the owner's approval through tmux or T3's WebSocket is an accepted gap.
"""

import glob
import json
import os
import re
import shlex
import subprocess
import sys
import time

try:
    from hook_log import log_decision
except Exception:
    def log_decision(*_a, **_k):
        return None

GATE = "deploy-gate"
DEPLOY_BRANCH = "deploy"
INSTALL_DIR_NAME = "argus-deploy-gate"

ASK_HINT = (
    "Approve only if you are the owner, at this prompt, and mean to change "
    "production now."
)
DENY_HINT = (
    "Deploys run only from a thread in Supervised mode. Switch this "
    "T3 thread to Supervised (or use a terminal session) and run it again."
)

SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
STRING_RUNNERS = {"eval", "ssh"}
COMMAND_PREFIXES = {"env", "command", "builtin", "exec", "nohup", "time", "sudo", "nice"}
LAUNCHERS = {"npx", "pnpm", "pnpx", "bunx", "yarn", "npm", "bun"}
# Commands whose heredoc body is data, not code.
HEREDOC_DATA = {
    "cat", "tee", "gh", "git", "read", "mapfile", "wc", "jq", "python3", "python",
    "curl", "sed", "awk", "sort", "uniq", "head", "tail", "tr", "base64", "grep",
    "egrep", "rg", "diff", "patch", "column", "fold", "nl", "sha256sum", "md5sum",
}
# A heredoc fed to a command that names stdin as a file (`--body-file -`) is data
# unless the command is a shell or runner that executes what it reads.
STDIN_FILE_FLAGS = {"--body-file", "--file", "--input", "-F", "-f", "-d", "--data", "--data-binary", "--data-raw"}
HEREDOC_CODE = SHELLS | STRING_RUNNERS | {"source", ".", "xargs"}
TOOLS_BY_NAME = ("wrangler", "supabase")
# Commands whose arguments never run anything, so a path in them is just text.
TEXT_COMMANDS = {"echo", "printf", "gh", "git", "grep", "egrep", "rg", "ls", "test", "["}

HEREDOC = re.compile(r"(?<!<)<<(-?)\s*(['\"]?)([A-Za-z_][\w.-]*)\2")
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
CONTROL_TOKENS = {";", "&&", "||", "|", "&", "|&", ";;", "(", ")", "{", "}"}
DEPLOY_WORKFLOW = re.compile(r"deploy", re.IGNORECASE)
DEPLOY_REF = re.compile(r"(?:^|[/=])heads/deploy$")
SUBST_PLACEHOLDER = "__deploy_gate_subst__"
PARAMETER_EXPANSION = re.compile(r"\$\{[^}]*\}")
# How far into a command a variable or substitution may stand and still be
# taken for the binary: `$T3 ...`, `xargs $T3 ...`, `sudo -u user $T3 ...`.
DYNAMIC_BINARY_REACH = 3

SUPABASE_WRITES = {
    "execute_sql", "apply_migration", "deploy_edge_function", "merge_branch",
    "reset_branch", "rebase_branch", "delete_branch", "pause_project",
    "restore_project", "create_project", "update_storage_config",
}
CLOUDFLARE_WRITE = re.compile(
    r"(?:^|_)(?:create|delete|update|edit|query|put|write|deploy|publish|rollback|execute)(?:_|$)"
)


class Deploy(Exception):
    """A deploy path: ask in default mode, deny otherwise."""


class Forbidden(Exception):
    """Denied in every mode."""


def install_dir():
    return os.path.join(os.path.expanduser("~"), ".local", "lib", INSTALL_DIR_NAME)


def live_settings_paths():
    paths = {
        os.path.realpath(os.path.expanduser("~/.claude/settings.json")),
        os.path.realpath(os.path.expanduser("~/.gemini/config/hooks.json")),
        os.path.realpath(os.path.expanduser("~/aquila/.agents/hooks.json")),
    }
    for path in glob.glob(os.path.expanduser("~/.t3/userdata/providers/antigravity/*/config/hooks.json")):
        paths.add(os.path.realpath(path))
    return paths


def strip_substitutions(text):
    """Replace each $( ... ) and backtick span with a placeholder.

    Returns the flattened text and the inner commands, which are checked on
    their own. An unbalanced $( leaves the text as it is. A single-quoted span
    is literal text, so a backtick or $( inside one is not a substitution; an apostrophe with no closing quote stays a plain character, so
    it cannot hide a real substitution after it.
    """
    inner = []
    result = []
    index = 0
    in_double = False
    while index < len(text):
        if text[index] == "\\" and index + 1 < len(text):
            result.append(text[index:index + 2])
            index += 2
            continue
        if text[index] == '"':
            in_double = not in_double
        elif text[index] == "'" and not in_double:
            end = text.find("'", index + 1)
            if end != -1:
                result.append(text[index:end + 1])
                index = end + 1
                continue
        if text.startswith("$(", index) and not text.startswith("$((", index):
            depth = 1
            cursor = index + 2
            while cursor < len(text) and depth:
                if text.startswith("$(", cursor):
                    depth += 1
                    cursor += 2
                    continue
                if text[cursor] == "(":
                    depth += 1
                elif text[cursor] == ")":
                    depth -= 1
                cursor += 1
            if depth:
                result.append(text[index:])
                break
            inner.append(text[index + 2:cursor - 1])
            result.append(SUBST_PLACEHOLDER)
            index = cursor
            continue
        if text[index] == "`":
            end = text.find("`", index + 1)
            if end == -1:
                result.append(text[index:])
                break
            inner.append(text[index + 1:end])
            result.append(SUBST_PLACEHOLDER)
            index = end + 1
            continue
        result.append(text[index])
        index += 1
    return "".join(result), inner


def tokenize(text):
    lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|(){}")
    lexer.whitespace_split = True
    lexer.commenters = "#"
    return list(lexer)


def segments(tokens):
    current = []
    for token in tokens:
        if token in CONTROL_TOKENS or (token and set(token) <= set(";&|(){}")):
            if current:
                yield current
            current = []
            continue
        current.append(token)
    if current:
        yield current


def strip_prefixes(argv):
    """Drop VAR=value assignments and wrappers such as env, sudo and time."""
    index = 0
    while index < len(argv):
        word = argv[index]
        if ASSIGNMENT.match(word):
            index += 1
            continue
        if os.path.basename(word) in COMMAND_PREFIXES:
            index += 1
            while index < len(argv) and argv[index].startswith("-"):
                index += 1
            continue
        if word == "timeout":
            index += 1
            while index < len(argv) and argv[index].startswith("-"):
                index += 1
            index += 1  # the duration
            continue
        break
    return argv[index:]


def current_branch(cwd):
    if not cwd or not os.path.isdir(cwd):
        return None
    try:
        result = subprocess.run(
            ["git", "-C", cwd, "symbolic-ref", "--quiet", "--short", "HEAD"],
            capture_output=True, text=True, timeout=3,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return result.stdout.strip() if result.returncode == 0 else None


def is_deploy_ref(ref):
    ref = ref.lstrip("+")
    return ref == DEPLOY_BRANCH or ref == f"refs/heads/{DEPLOY_BRANCH}"


GIT_PUSH_VALUE_OPTIONS = {"--repo", "-o", "--push-option", "--receive-pack", "--exec"}


def check_git(argv, cwd):
    args = argv[1:]
    index = 0
    while index < len(args) and args[index].startswith("-"):
        option = args[index]
        if option in ("-C", "-c", "--git-dir", "--work-tree", "--namespace"):
            if option == "-C" and index + 1 < len(args):
                target = os.path.expanduser(args[index + 1])
                cwd = target if os.path.isabs(target) else os.path.join(cwd or ".", target)
            index += 2
            continue
        index += 1
    if index >= len(args) or args[index] != "push":
        return
    deleting = False
    positional = []
    rest = args[index + 1:]
    position = 0
    while position < len(rest):
        word = rest[position]
        if word in ("--all", "--mirror", "--branches"):
            raise Deploy(f"`git push {word}` can move the {DEPLOY_BRANCH} branch")
        if word in ("-d", "--delete"):
            deleting = True
        elif word in GIT_PUSH_VALUE_OPTIONS:
            position += 1
        elif not word.startswith("-"):
            positional.append(word)
        position += 1
    refspecs = positional[1:]
    if not refspecs:
        if current_branch(cwd) == DEPLOY_BRANCH:
            raise Deploy(f"`git push` from the {DEPLOY_BRANCH} branch moves production")
        return
    for refspec in refspecs:
        if deleting:
            destination = refspec
        elif ":" in refspec:
            destination = refspec.split(":", 1)[1]
        elif refspec.lstrip("+") == "HEAD":
            destination = current_branch(cwd) or ""
        else:
            destination = refspec
        if is_deploy_ref(destination):
            raise Deploy(
                f"a push to the {DEPLOY_BRANCH} branch is a promotion or rollback"
            )


GH_API_METHOD_FLAGS = {"-X", "--method"}
GH_API_BODY_FLAGS = {"-f", "-F", "--field", "--raw-field", "--input"}
GH_API_READ_METHODS = {"GET", "HEAD"}


def gh_api_is_write(args):
    """Whether a `gh api` argv writes, judged by its effective method and body flags.

    A call with no body flag and a GET or HEAD method is a read. A method or
    body flag that cannot be read (a variable, a substitution) counts as a write.
    """
    method = None
    index = 0
    while index < len(args):
        word = args[index]
        if word in GH_API_METHOD_FLAGS:
            method = args[index + 1] if index + 1 < len(args) else ""
            index += 2
            continue
        if word.startswith("--method="):
            method = word.split("=", 1)[1]
        elif word.startswith("-X") and len(word) > 2:
            method = word[2:]
        elif word in GH_API_BODY_FLAGS or word.startswith(("--field=", "--raw-field=", "--input=")):
            return True
        elif word.startswith(("-f", "-F")) and not word.startswith("--"):
            return True
        index += 1
    if method is None:
        return False
    if is_dynamic(method):
        return True
    return method.upper() not in GH_API_READ_METHODS


def check_gh(argv):
    args = argv[1:]
    if args[:1] == ["api"]:
        if any(DEPLOY_REF.search(word) for word in args[1:]) and gh_api_is_write(args[1:]):
            raise Deploy(f"a GitHub API write to refs/heads/{DEPLOY_BRANCH}")
        return
    if args[:2] == ["workflow", "run"] and any(DEPLOY_WORKFLOW.search(word) for word in args[2:]):
        raise Deploy("dispatching a deploy workflow")


def check_wrangler(args):
    words = [word for word in args if not word.startswith("-")]
    flags = set(args)
    if not words:
        return
    if any(word in ("deploy", "publish", "rollback") for word in words):
        raise Deploy(f"`wrangler {' '.join(words[:2])}` changes production")
    if words[0] == "secret" or words[:2] == ["pages", "secret"]:
        if any(word in ("put", "delete", "bulk") for word in words):
            raise Deploy("`wrangler secret` changes a production secret")
    if words[0] == "delete":
        raise Deploy("`wrangler delete` removes a production Worker")
    if words[0] in ("d1", "kv", "r2") and "--local" not in flags:
        writes = {"execute", "apply", "put", "delete", "bulk", "create"}
        if any(word in writes for word in words[1:]) and (words[0] != "d1" or "--remote" in flags):
            raise Deploy(f"`wrangler {words[0]}` writes to a production store")


def check_supabase(args):
    words = [word for word in args if not word.startswith("-")]
    pair = words[:2]
    if pair in (["db", "push"], ["functions", "deploy"], ["functions", "delete"],
                ["secrets", "set"], ["secrets", "unset"], ["migration", "repair"]):
        raise Deploy(f"`supabase {' '.join(pair)}` changes production")
    if pair == ["db", "reset"] and ("--linked" in args or any(a.startswith("--db-url") for a in args)):
        raise Deploy("`supabase db reset --linked` wipes a production database")


def launched_tool(argv):
    """For npx/pnpm/yarn-launched commands, the argv from wrangler, supabase or t3 on.

    A launcher left to a variable (`$NPX wrangler deploy`) counts as a launcher.
    """
    if os.path.basename(argv[0]) not in LAUNCHERS and not is_dynamic(argv[0]):
        return None
    for index, word in enumerate(argv[1:], start=1):
        name = os.path.basename(word).split("@", 1)[0]
        if name in ("wrangler", "supabase", "t3"):
            return [name] + argv[index + 1:]
    return None


def is_dynamic(word):
    """A word whose value the shell decides later: a variable or a substitution."""
    return "$" in word or SUBST_PLACEHOLDER in word


def reaches_t3_auth(argv):
    """Whether argv runs `t3 auth`, however the binary or the subcommand is reached.

    Fails closed: a variable or substitution standing where the binary
    would be (`T3=...; $T3 auth ...`) is unreadable, so it counts as t3 when
    `auth` follows. Text commands (echo, grep, gh, git) only print their words.
    """
    if os.path.basename(argv[0]) in TEXT_COMMANDS:
        return False
    for index, word in enumerate(argv):
        args = argv[index + 1:]
        if os.path.basename(word) == "t3":
            if "auth" in args:
                return True
            first = next((arg for arg in args if not arg.startswith("-")), "")
            if is_dynamic(first):
                return True
        elif index < DYNAMIC_BINARY_REACH and is_dynamic(word) and "auth" in args:
            return True
    return False


def check_script(argv):
    """deploy.sh, promote and the gate installer, run directly or through a shell."""
    script = os.path.basename(argv[0])
    args = argv[1:]
    if script in ("promote", "promote.sh"):
        raise Deploy("the promotion script moves the deploy branch")
    if script == "deploy.sh":
        words = [word for word in args if not word.startswith("-")]
        if words[:1] != ["verify"]:
            raise Deploy("deploy.sh pushes to production")
    if script == "install-deploy-gate.sh" and "--check" not in args:
        raise Deploy("installing the deploy gate is itself a gated deploy")
    if script == "uninstall-antigravity-parity.sh" and not any(a in ("--dry-run", "--help", "-h") for a in args):
        raise Deploy("uninstalling Antigravity hooks/guards is itself a gated deploy")


def mentions_install_dir(argv):
    if os.path.basename(argv[0]) in TEXT_COMMANDS:
        return False
    return any(f".local/lib/{INSTALL_DIR_NAME}" in word for word in argv)


VARIABLE_WORD = re.compile(r"^\$([A-Za-z_][A-Za-z0-9_]*)$")
SIMPLE_BRACED = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}")
ASSIGNMENT_BUILTINS = {"export", "declare", "typeset", "local", "readonly"}
TOOL_NAME = re.compile(r"(?<![\w-])(%s)(?![\w-])" % "|".join(TOOLS_BY_NAME))
MAX_EXPANSION_DEPTH = 3


class Scope:
    """What a script says about itself: its variable assignments and the tools it names.

    Order is ignored on purpose: every value a variable is given anywhere in the
    script is a value it may hold when the command word runs.
    """

    def __init__(self):
        self.values = {}
        self.tools = set()

    def note_text(self, text):
        self.tools.update(TOOL_NAME.findall(text))

    def note_argv(self, argv):
        words = list(argv)
        while words and words[0] in ASSIGNMENT_BUILTINS:
            words.pop(0)
            while words and words[0].startswith("-"):
                words.pop(0)
        if not words or not all(ASSIGNMENT.match(word) for word in words):
            return
        for word in words:
            name, _, value = word.partition("=")
            self.values.setdefault(name, []).append(value)


def expand_command_word(argv, scope):
    """The argvs a `$VAR ...` command word may stand for; [argv] when it is not one."""
    match = VARIABLE_WORD.match(argv[0])
    if not match or match.group(1) not in scope.values:
        return [argv]
    expanded = []
    for value in scope.values[match.group(1)]:
        try:
            words = shlex.split(value)
        except ValueError:
            words = value.split()
        expanded.append(words + argv[1:])
    return expanded


def check_dynamic_command(argv, scope):
    """A command word nobody can read: wrangler or supabase when the script names them."""
    if "wrangler" in scope.tools:
        check_wrangler(argv[1:])
    if "supabase" in scope.tools:
        check_supabase(argv[1:])


GIT_PROGRAM_VARIABLES = {
    "GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_PAGER", "EDITOR", "VISUAL", "PAGER",
    "GIT_SSH", "GIT_SSH_COMMAND", "GIT_ASKPASS", "GIT_EXTERNAL_DIFF",
}
GIT_PROGRAM_CONFIG = re.compile(
    r"^(core\.(pager|editor|hookspath|sshcommand|fsmonitor|askpass)|sequence\.editor|pager\..+"
    r"|diff\.external|credential\.helper)$",
    re.IGNORECASE,
)


def git_programs(words):
    """The strings a git command line hands to git to run: config, environment, rebase --exec."""
    start = next((i for i, word in enumerate(words) if os.path.basename(word) == "git"), None)
    if start is None:
        return []
    programs = []
    for word in words[:start]:
        name, _, value = word.partition("=")
        if name in GIT_PROGRAM_VARIABLES:
            programs.append(value)
    args = words[start + 1:]
    index = 0
    while index < len(args) and args[index].startswith("-"):
        if args[index] == "-c" and index + 1 < len(args):
            key, _, value = args[index + 1].partition("=")
            if GIT_PROGRAM_CONFIG.match(key):
                programs.append(value)
            elif key.lower().startswith("alias.") and value.startswith("!"):
                programs.append(value[1:])
        index += 2 if args[index] in ("-C", "-c", "--git-dir", "--work-tree", "--namespace") else 1
    if args[index:index + 1] == ["rebase"]:
        rest = args[index + 1:]
        for position, word in enumerate(rest):
            if word in ("-x", "--exec"):
                programs.extend(rest[position + 1:position + 2])
            elif word.startswith("--exec="):
                programs.append(word[len("--exec="):])
            elif word.startswith("-x"):
                programs.append(word[2:])
    return programs


def check_argv(argv, cwd, found, scope=None, depth=0):
    scope = scope or Scope()
    words = argv
    argv = strip_prefixes(argv)
    if not argv:
        return cwd
    if depth < MAX_EXPANSION_DEPTH:
        variants = expand_command_word(argv, scope)
        if variants != [argv]:
            first_deploy = None
            for variant in variants:
                try:
                    check_argv(variant, cwd, found, scope, depth + 1)
                except Deploy as reason:
                    first_deploy = first_deploy or reason
            if first_deploy:
                raise first_deploy
            return cwd
    name = os.path.basename(argv[0])
    if name in ("cd", "pushd") and len(argv) > 1:
        target = os.path.expanduser(argv[1])
        return target if os.path.isabs(target) else os.path.join(cwd or ".", target)
    if reaches_t3_auth(argv):
        raise Forbidden(
            "`t3 auth` mints a session that can answer the owner's approval card"
        )
    if mentions_install_dir(argv):
        raise Deploy("the installed deploy gate protects itself")
    if name in SHELLS:
        if "-c" in argv[1:]:
            position = argv.index("-c")
            if position + 1 < len(argv):
                check_command(argv[position + 1], cwd, found, scope)
            return cwd
        scripts = [word for word in argv[1:] if not word.startswith("-")]
        if scripts:
            check_argv(scripts[:1] + argv[argv.index(scripts[0]) + 1:], cwd, found, scope)
        return cwd
    if name in STRING_RUNNERS:
        payload = argv[1:]
        if name == "ssh":
            payload = [word for word in payload if not word.startswith("-")][1:]
        if payload:
            check_command(" ".join(payload), cwd, found, scope)
        return cwd
    if name == "git":
        for program in git_programs(words):
            check_command(program, cwd, found, scope)
        check_git(argv, cwd)
    elif name == "gh":
        check_gh(argv)
    elif name == "wrangler":
        check_wrangler(argv[1:])
    elif name == "supabase":
        check_supabase(argv[1:])
    else:
        launched = launched_tool(argv)
        if launched:
            check_argv(launched, cwd, found, scope)
        elif is_dynamic(argv[0]):
            check_dynamic_command(argv, scope)
        elif name in ("pnpm", "npm", "yarn") and "deploy" in argv[1:3]:
            raise Deploy(f"`{name} {' '.join(argv[1:3])}` runs a deploy script")
        else:
            check_script(argv)
    return cwd


def heredoc_is_data(feeder_words):
    """Whether a heredoc fed to this command is text, not something it runs.

    A command in HEREDOC_DATA reads it as data. Any other command that names
    stdin as a file (`--body-file -`, `-F -`, `@-`) does too, unless it is a
    shell or runner.
    """
    head = os.path.basename(feeder_words[0]) if feeder_words else ""
    if not head:
        return True
    if head in SHELLS:
        # `bash script.sh --body-file - <<EOF` hands stdin to the script; a bare
        # `bash <<EOF`, `bash -s` or `bash -` runs it.
        arguments = feeder_words[1:]
        if "-s" in arguments or "-" in arguments[:1] or not [w for w in arguments if not w.startswith("-")]:
            return False
        feeder_words = feeder_words[1:]
    elif head in HEREDOC_CODE:
        return False
    elif head in HEREDOC_DATA:
        return True
    for index, word in enumerate(feeder_words):
        if word.endswith("@-") or (word in STDIN_FILE_FLAGS and feeder_words[index + 1:index + 2] == ["-"]):
            return True
        if word.startswith("--") and word.endswith("=-") and word[:-1] in {f"{flag}=" for flag in STDIN_FILE_FLAGS}:
            return True
    return False


def split_heredocs(command):
    """Yield the command text, plus each heredoc body that is fed to code.

    A body fed to a data command (cat, gh, tee and the like) is dropped. A body
    fed to code is split again, so a data heredoc nested inside it is dropped
    too.
    """
    lines = command.split("\n")
    kept = []
    index = 0
    while index < len(lines):
        line = lines[index]
        kept.append(line)
        index += 1
        for match in HEREDOC.finditer(line):
            delimiter = match.group(3)
            strip_tabs = match.group(1) == "-"
            body = []
            while index < len(lines):
                candidate = lines[index].lstrip("\t") if strip_tabs else lines[index]
                index += 1
                if candidate == delimiter:
                    break
                body.append(lines[index - 1])
            feeder = re.split(r"&&|\|\||[;|]", line[:match.start()])[-1]
            words = strip_prefixes(feeder.split())
            if not heredoc_is_data(words):
                yield from split_heredocs("\n".join(body))
    yield "\n".join(kept)


def command_argvs(flattened):
    for line in flattened.split("\n"):
        try:
            tokens = tokenize(line)
        except ValueError:
            tokens = line.split()
        yield from segments(tokens)


def check_command(command, cwd, found, scope=None):
    """Record each deploy in found; a Forbidden command raises at once.

    Reads the whole script for its variable assignments and tool names first, so a command word set in one place and run in another resolves.
    """
    scope = scope or Scope()
    parsed = []
    for chunk in split_heredocs(command):
        scope.note_text(chunk)
        flattened, inner = strip_substitutions(chunk)
        flattened = SIMPLE_BRACED.sub(r"$\1", flattened)
        flattened = PARAMETER_EXPANSION.sub(SUBST_PLACEHOLDER, flattened)
        argvs = list(command_argvs(flattened))
        for argv in argvs:
            scope.note_argv(argv)
        parsed.append((inner, argvs))
    for inner, argvs in parsed:
        for nested in inner:
            check_command(nested, cwd, found, scope)
        for argv in argvs:
            try:
                cwd = check_argv(argv, cwd, found, scope)
            except Deploy as reason:
                found.append(str(reason))


PLAIN_WORD_CHAR = re.compile(r"[A-Za-z0-9_./:=@%+,~-]")
WORD_BREAKS = set(";&|()`\n")


def read_words(command):
    """Split a script into simple commands, letting quotes span lines.

    Returns (argvs, plain), or None for an unterminated quote or a heredoc.
    plain means the script holds only literal words joined by `&&`, `;` or
    newlines: no substitution, variable, redirection, pipe, background job,
    group or comment.
    """
    argvs, argv, word = [], [], None
    plain = True
    index = 0
    while index < len(command):
        char = command[index]
        if char == "\\":
            pair = command[index + 1:index + 2]
            if pair != "\n":
                word = (word or "") + pair
                plain = False
            index += 2
            continue
        if char == "'":
            end = command.find("'", index + 1)
            if end == -1:
                return None
            word = (word or "") + command[index + 1:end]
            index = end + 1
            continue
        if char == '"':
            word = word or ""
            index += 1
            while index < len(command) and command[index] != '"':
                if command[index] == "\\":
                    pair = command[index + 1:index + 2]
                    if pair != "\n":
                        word += pair if pair and pair in '"\\$`' else "\\" + pair
                    index += 2
                    continue
                if command[index] in "$`":
                    plain = False
                word += command[index]
                index += 1
            if index >= len(command):
                return None
            index += 1
            continue
        if char == "#" and word is None:
            plain = False
            end = command.find("\n", index)
            index = len(command) if end == -1 else end
            continue
        if char in " \t" or char in WORD_BREAKS:
            if word is not None:
                argv.append(word)
                word = None
            if char in WORD_BREAKS:
                if command.startswith("&&", index):
                    index += 1
                elif char not in ";\n":
                    plain = False
                if argv:
                    argvs.append(argv)
                argv = []
            index += 1
            continue
        if command.startswith("<<", index):
            return None
        if not PLAIN_WORD_CHAR.match(char):
            plain = False
        word = (word or "") + char
        index += 1
    if word is not None:
        argv.append(word)
    if argv:
        argvs.append(argv)
    return argvs, plain


def is_staging_command(argv):
    """`cd <dir>`, or `git [-C <dir>] add|commit ...`: nothing that runs an argument."""
    if argv[0] == "cd":
        return len(argv) == 2 and not argv[1].startswith("-")
    if argv[0] != "git":
        return False
    args = argv[1:]
    if args[:1] == ["-C"]:
        args = args[2:]
    return args[:1] in (["add"], ["commit"])


def check_bash(command, cwd, found):
    words = read_words(command)
    argvs, plain = words if words else ([], False)
    if not (plain and all(is_staging_command(argv) for argv in argvs)):
        check_command(command, cwd, found)
    scope = Scope()
    for argv in argvs:
        try:
            cwd = check_argv(argv, cwd, found, scope)
        except Deploy as reason:
            found.append(str(reason))


def check_mcp(tool_name):
    parts = tool_name.split("__")
    if len(parts) < 3:
        return
    server = "__".join(parts[1:-1]).lower()
    action = parts[-1]
    if "supabase" in server and action in SUPABASE_WRITES:
        raise Deploy(f"Supabase `{action}` touches the production database")
    if "cloudflare" in server and CLOUDFLARE_WRITE.search(action):
        raise Deploy(f"Cloudflare `{action}` changes or queries production")


def check_file(path):
    if not path:
        return
    real = os.path.realpath(os.path.expanduser(path))
    guarded = os.path.realpath(install_dir())
    if real == guarded or real.startswith(guarded + os.sep):
        raise Deploy("the installed deploy gate protects itself")
    if real in live_settings_paths():
        raise Deploy("the live settings.json registers the deploy gate")


def classify(payload):
    tool = payload.get("tool_name") or ""
    tool_input = payload.get("tool_input") or {}
    cwd = payload.get("cwd") or ""
    if tool == "Bash":
        found = []
        check_bash(tool_input.get("command") or "", cwd, found)
        if found:
            raise Deploy(found[0])
    elif tool in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
        check_file(tool_input.get("file_path") or tool_input.get("notebook_path"))
    elif tool.startswith("mcp__"):
        check_mcp(tool)


def emit(decision, reason):
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": decision,
            "permissionDecisionReason": reason,
        }
    }))


def reason_code(reason, kind):
    text = str(reason)
    if "t3 auth" in text:
        return "t3_auth"
    if "installed deploy gate protects itself" in text:
        return "gate_self"
    if "live settings.json" in text:
        return "settings_self"
    if "promotion script" in text:
        return "promote_script"
    if "deploy.sh" in text:
        return "deploy_script"
    if "installing the deploy gate" in text:
        return "gate_install"
    if "uninstalling Antigravity" in text:
        return "uninstall_guard"
    if "deploy branch" in text or "moves production" in text and "git push" in text:
        return "deploy_push"
    if "GitHub API write" in text:
        return "deploy_api"
    if "deploy workflow" in text:
        return "deploy_workflow"
    if "wrangler" in text:
        return "wrangler"
    if "Supabase" in text or "supabase" in text:
        return "supabase"
    if "Cloudflare" in text:
        return "cloudflare"
    return "deploy" if kind == "deploy" else "forbidden"


def main():
    started = time.monotonic()
    try:
        payload = json.loads(sys.stdin.read())
        if not isinstance(payload, dict):
            raise ValueError("hook input is not a JSON object")
    except ValueError as error:
        emit("deny", f"{GATE}: unreadable hook input ({error}); failing closed.")
        log_decision("deploy-gate", "unknown", "error", "parse_error", started)
        return 0
    mode = payload.get("permission_mode")
    tool = str(payload.get("tool_name", "unknown"))
    try:
        classify(payload)
        log_decision("deploy-gate", tool, "allow", "allow", started)
    except Forbidden as reason:
        emit("deny", f"{GATE}: {reason}. Denied in every permission mode.")
        log_decision("deploy-gate", tool, "block", reason_code(reason, "forbidden"), started)
    except Deploy as reason:
        if mode == "default":
            emit("ask", f"{GATE}: {reason}. {ASK_HINT}")
        else:
            emit("deny", f"{GATE}: {reason}. Permission mode is {mode or 'missing'}. {DENY_HINT}")
        log_decision("deploy-gate", tool, "block", reason_code(reason, "deploy"), started)
    except Exception as error:  # a gate bug must fail closed, never open
        emit("deny", f"{GATE}: internal error ({type(error).__name__}: {error}); failing closed.")
        log_decision("deploy-gate", tool, "error", "internal_error", started)
    return 0


if __name__ == "__main__":
    sys.exit(main())
