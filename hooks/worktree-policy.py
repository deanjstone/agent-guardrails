#!/usr/bin/env python3
"""Worktree policy for Claude Code on Linux and WSL2 hosts.

The checkouts in ~/repos/<repo> are deploy copies: they stay on main (or rest detached at origin/deploy) and
agents never write to them. All work happens in worktrees under
~/.t3/worktrees/<repo>/, the folder T3 Code creates its own worktrees in.
~/cairn and ~/CORTEX are exempt.

Three modes, one per hook event, each reading the hook's JSON on stdin:

  guard   PreToolUse (Edit|Write|MultiEdit|NotebookEdit|Bash). Exit 2 with the
          reason on stderr blocks the call. Blocks file writes into a primary
          checkout, git commands that move or rewrite one, shell writes into
          one, `git worktree add` to any target outside ~/.t3/worktrees,
          and scripts/prune-merged-branches.py --apply in any form but
          `python3 <path>/prune-merged-branches.py --apply ...`. That form
          gets permissionDecision "ask" on stdout, so the owner approves it.
          `rm`/`rmdir` of state git does not track gets "ask" too, when every
          target is a whole top-level ~/repos/<name> directory or a path in a
          primary with no tracked file under it. A tracked
          path, anything under .git, and a target the shell would expand (glob,
          brace list, $VAR, command substitution) stay blocked, and so does
          every such rm in bypassPermissions mode, where a hook "ask" does not
          prompt. An rm/rmdir of ~/repos itself, or of a glob, brace list or
          variable that can expand to it or a child of it (`rm -r ~/repos/*`),
          is always blocked. A bare `$(...)` is not judged.
          A command it cannot parse is allowed: this is a guard against
          mistakes, not a sandbox. Each line of a multi-line command is its
          own command; heredoc bodies are skipped, since they are data.
          $VAR and ${VAR} expand from assignments earlier in the command,
          then from the hook's own environment. A variable set neither way
          (a loop variable, $(...) output) stays literal and resolves as a
          path relative to cwd, as it always has.
  create  WorktreeCreate. Creates ~/.t3/worktrees/<repo>/<name> on branch
          worktree-<name> from the caller's HEAD and prints the path, which
          is what Claude Code's own worktrees (Agent isolation, EnterWorktree,
          --worktree) then use. An exempt vault keeps Claude Code's default
          <repo>/.claude/worktrees/<name>.
  remove  WorktreeRemove. `git worktree remove` without --force, so a dirty
          worktree is kept and the hook fails. Then `git branch -d` on the
          create mode's worktree-<name> branch, which keeps it if unmerged.

T3 Code's storage cleanup only removes worktrees a T3 thread points at, so
worktrees made by `create` are never removed by T3: `remove` is their only
cleanup path.
"""

import fnmatch
import io
import json
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path

try:
    from hook_log import log_decision
except Exception:
    def log_decision(*_a, **_k):
        return None

HOME = Path.home()
REPOS_ROOT = Path(os.environ.get("ARGUS_REPOS_ROOT", HOME / "repos"))
WORKTREES_ROOT = Path(os.environ.get("ARGUS_WORKTREES_ROOT", HOME / ".t3" / "worktrees"))
EXEMPT_REPOS = [HOME / "cairn", HOME / "CORTEX"]

FILE_TOOLS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}
CONTROL_TOKENS = {"&&", "||", ";", "|", "&", "|&", ";;", "(", ")"}
# shlex's punctuation characters, plus newline so that each line splits off.
PUNCTUATION = "();<>|&\n"
# <<WORD, <<-WORD, <<'WORD', <<"WORD" -- but not the <<< here-string.
HEREDOC = re.compile(r"(?<!<)<<(-?)\s*(['\"]?)([A-Za-z_][\w.-]*)\2")
VARIABLE = re.compile(r"\$(?:\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*))")
ASSIGNMENT = re.compile(r"[A-Za-z_]\w*=")
DECLARATION_BUILTINS = {"export", "declare", "local", "readonly", "typeset"}
REDIRECT_TOKENS = {">", ">>", ">|", "&>", "&>>"}
DEFAULT_BRANCHES = {"main", "master"}
# A deploy copy may rest detached at origin/deploy: it is the runtime, and a
# manual deploy path needs HEAD there.
DEPLOY_REF = "origin/deploy"
# The sanctioned prune of merged deploy-copy branches. Its
# --apply runs only in the form the settings.json ask rule
# `Bash(python3 *prune-merged-branches.py --apply*)` matches: that rule, not
# this hook's "ask", is what prompts in bypassPermissions mode.
PRUNE_SCRIPT = "prune-merged-branches"
PRUNE_APPLY_REASON = (
    "prune-merged-branches --apply deletes the listed refs in deploy copies. "
    "Approve only if the owner approved this plan id from the --list output."
)
# git subcommands that change a checkout's branch, index, working tree or history.
GIT_WRITES = {
    "add", "am", "apply", "cherry-pick", "clean", "commit", "merge", "mv",
    "push", "rebase", "reset", "restore", "revert", "rm",
}
# Flags that make `git branch` / `git tag` list rather than create, so a
# positional argument is a pattern or commit, not a new ref name.
LISTING_FLAGS = {
    "-l", "--list", "-a", "--all", "-r", "--remotes", "--contains", "--no-contains",
    "--merged", "--no-merged", "--points-at", "--show-current", "-v", "-vv", "--verbose",
}
BRANCH_WRITE_FLAGS = {"-d", "-D", "--delete", "-m", "-M", "--move", "-c", "-C", "--copy", "-f", "--force", "-u", "--set-upstream-to", "--unset-upstream"}
TAG_WRITE_FLAGS = {"-a", "--annotate", "-s", "--sign", "-d", "--delete", "-f", "--force", "-m", "-F"}
# Subcommands of `git stash` / `git notes` that only read.
READ_ONLY_SUBCOMMANDS = {"stash": {"list", "show"}, "notes": {"list", "show"}}
# Every argument of these is a path the command writes or deletes.
WRITE_ALL_ARGS = {"touch", "mkdir", "truncate"}
# Deleting these asks the owner instead of blocking when nothing tracked is lost.
REMOVE_COMMANDS = {"rm", "rmdir"}
# What the shell expands before rm runs: the hook sees the pattern, not the paths.
SHELL_EXPANDED = re.compile(r"[*?\[\]{}$`]")
GLOB_CHARACTER = re.compile(r"[*?\[]")
# A variable or backtick substitution the hook cannot resolve: it could expand to anything.
UNRESOLVED = re.compile(r"\$\{[^}]*\}?|\$\w*|`[^`]*`?")
REMOVE_ASK_REASON = (
    "This rm/rmdir deletes untracked state in ~/repos (a whole checkout directory or "
    "files git does not track). Approve only if the owner approved this exact command."
)
# The last argument of these is the destination they write to.
WRITE_LAST_ARG = {"cp", "mv", "ln", "install", "rsync"}


def resolve(path, base):
    expanded = Path(os.path.expanduser(str(path)))
    return Path(os.path.realpath(expanded if expanded.is_absolute() else Path(base) / expanded))


def is_within(path, root):
    try:
        path.relative_to(os.path.realpath(root))
        return True
    except ValueError:
        return False


def find_git_marker(path):
    """Return (toplevel, .git path) for the nearest enclosing checkout, or (None, None)."""
    for candidate in [path, *path.parents]:
        marker = candidate / ".git"
        if marker.exists():
            return candidate, marker
    return None, None


def main_repo_of(path):
    """The main checkout that owns path, following a linked worktree's .git file."""
    toplevel, marker = find_git_marker(path)
    if toplevel is None:
        return None
    if marker.is_dir():
        return toplevel
    try:
        gitdir = marker.read_text().strip().removeprefix("gitdir:").strip()
    except OSError:
        return None
    # <main>/.git/worktrees/<name> -> <main>
    common = Path(os.path.realpath(toplevel / gitdir)).parent.parent
    return common.parent if common.name == ".git" else None


def primary_of(path):
    """The primary checkout under ~/repos containing path, or None."""
    toplevel, marker = find_git_marker(path)
    if toplevel is None or not marker.is_dir():
        return None
    return toplevel if is_within(toplevel, REPOS_ROOT) else None


def is_exempt(repo):
    return any(repo == Path(os.path.realpath(exempt)) for exempt in EXEMPT_REPOS)


def worktree_hint(repo):
    return (
        f"Work in a worktree instead: git -C {repo} worktree add "
        f"{WORKTREES_ROOT / repo.name}/<branch-slug> -b <branch> origin/main"
    )


class Blocked(Exception):
    pass


def block_primary_write(primary, what):
    raise Blocked(
        f"{what} — {primary} is a deploy copy: it stays on main (or detached at origin/deploy) "
        f"and is never edited directly. {worktree_hint(primary)}"
    )


def check_write_target(target, cwd, what):
    primary = primary_of(resolve(target, cwd))
    if primary is not None:
        block_primary_write(primary, what)


def removal_targets(args):
    """The paths of an rm/rmdir: every non-option argument, and all of them after `--`."""
    targets = []
    options_done = False
    for arg in args:
        if not options_done and arg == "--":
            options_done = True
        elif options_done or not arg.startswith("-"):
            targets.append(arg)
    return targets


def resolve_entry(target, cwd):
    """Like resolve, but a final symlink stays: rm removes the link, not what it points at."""
    expanded = Path(os.path.expanduser(target))
    absolute = expanded if expanded.is_absolute() else Path(cwd) / expanded
    if absolute.name in {"", ".", ".."}:
        return resolve(target, cwd)
    return Path(os.path.realpath(absolute.parent)) / absolute.name


def is_untracked_in_primary(entry):
    """True when entry sits in a primary checkout and no tracked file is entry or under it."""
    owner = primary_of(entry.parent)
    if owner is None:
        return False
    relative = entry.relative_to(owner)
    if ".git" in relative.parts:
        return False
    try:
        listing = git("--literal-pathspecs", "ls-files", "--cached", "--", str(relative), cwd=owner)
    except OSError:
        return False
    return listing.returncode == 0 and not listing.stdout.strip()


def brace_alternatives(pattern):
    """Expand the first {a,b} list in pattern, recursively; a brace without a comma is literal."""
    start = pattern.find("{")
    while start != -1:
        depth, commas = 0, []
        for index in range(start, len(pattern)):
            char = pattern[index]
            if char == "{":
                depth += 1
            elif char == "," and depth == 1:
                commas.append(index)
            elif char == "}":
                depth -= 1
                if depth == 0:
                    if commas:
                        bounds = [start, *commas, index]
                        head, tail = pattern[:start], pattern[index + 1:]
                        return [
                            alternative
                            for low, high in zip(bounds, bounds[1:])
                            for alternative in brace_alternatives(head + pattern[low + 1:high] + tail)
                        ]
                    break
        start = pattern.find("{", start + 1)
    return [pattern]


def reaches_repos_root(target, cwd):
    """True when target is ~/repos itself, or an expansion that could name ~/repos or a child of it.

    The hook sees the pattern, not the paths the shell will expand it to, so a glob
    component is matched against the name it would have to take to lead into ~/repos.
    """
    repos_root = Path(os.path.realpath(REPOS_ROOT))
    expanded = bool(SHELL_EXPANDED.search(target))
    for alternative in brace_alternatives(UNRESOLVED.sub("*", os.path.expanduser(target))):
        glob = GLOB_CHARACTER.search(alternative)
        if glob is None:
            named = resolve(alternative, cwd)
            # A brace list of whole checkouts is a mass delete, not the one named directory the owner approves.
            if named == repos_root or (expanded and named.parent == repos_root):
                return True
            continue
        directory, _, pattern_head = alternative[:glob.start()].rpartition("/")
        pattern = pattern_head + alternative[glob.start():].split("/")[0]
        base = resolve(f"{directory}/" if directory else ("/" if alternative.startswith("/") else "."), cwd)
        if base == repos_root:
            return True
        if is_within(repos_root, base):
            next_name = repos_root.relative_to(base).parts[0]
            if fnmatch.fnmatchcase(next_name, pattern) and not (next_name.startswith(".") and not pattern.startswith(".")):
                return True
    return False


def check_removal(name, args, cwd, asks, can_ask):
    """Block an rm/rmdir that could delete tracked state; ask for one that cannot."""
    asking = False
    for target in removal_targets(args):
        if reaches_repos_root(target, cwd):
            raise Blocked(
                f"{name} {target} — it names or expands to ~/repos itself, which holds every deploy copy. "
                f"Name the one directory to remove, e.g. {name} {REPOS_ROOT}/<name>."
            )
        entry = resolve_entry(target, cwd)
        primary = primary_of(entry)
        if primary is None:
            continue
        what = f"{name} {target}"
        if SHELL_EXPANDED.search(target):
            block_primary_write(primary, what)
        whole_checkout = entry.parent == Path(os.path.realpath(REPOS_ROOT))
        if not (whole_checkout or is_untracked_in_primary(entry)):
            block_primary_write(primary, what)
        if not can_ask:
            raise Blocked(
                f"{what} — {primary} is a deploy copy, and bypassPermissions mode cannot prompt "
                f"the owner to approve a delete there. Run it from a session in default permission mode."
            )
        asking = True
    if asking:
        asks.append(REMOVE_ASK_REASON)


def strip_heredoc_bodies(command):
    """Drop heredoc bodies, which are data, not commands. Unterminated ones are kept."""
    lines = command.split("\n")
    kept = []
    index = 0
    while index < len(lines):
        line = lines[index]
        kept.append(line)
        index += 1
        for dash, _quote, word in HEREDOC.findall(line):
            end = next(
                (j for j in range(index, len(lines)) if (lines[j].lstrip("\t") if dash else lines[j]) == word),
                None,
            )
            if end is None:
                break
            index = end + 1
    return "\n".join(kept)


class _CommentKeepsNewline(io.StringIO):
    """shlex skips a comment with readline(), swallowing the newline that ends the command."""

    def readline(self, size=-1):
        line = super().readline(size)
        if line.endswith("\n"):
            self.seek(self.tell() - 1)
            return line[:-1]
        return line


def is_separator(token):
    return token in CONTROL_TOKENS or ("\n" in token and set(token) <= set(PUNCTUATION))


def split_segments(command):
    command = strip_heredoc_bodies(command).replace("\\\n", "")
    lexer = shlex.shlex(_CommentKeepsNewline(command), posix=True, punctuation_chars=PUNCTUATION)
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    segment = []
    for token in lexer:
        if is_separator(token):
            if segment:
                yield segment
            segment = []
        else:
            segment.append(token)
    if segment:
        yield segment


def expand(token, variables):
    """Expand $NAME and ${NAME} that are known; leave the rest literal."""
    return VARIABLE.sub(lambda match: variables.get(match.group(1) or match.group(2), match.group(0)), token)


def take_assignments(tokens, variables):
    """Record a segment made only of NAME=value assignments; return whether it was one."""
    if tokens and tokens[0] in DECLARATION_BUILTINS:
        tokens = [token for token in tokens[1:] if not token.startswith("-")]
    if not tokens or not all(ASSIGNMENT.match(token) for token in tokens):
        return False
    for token in tokens:
        name, _, value = token.partition("=")
        variables[name] = value
    return True


def strip_prefixes(tokens):
    while tokens and ("=" in tokens[0] and not tokens[0].startswith("=") or tokens[0] in {"builtin", "command", "env", "time", "nohup"}):
        tokens = tokens[1:]
    return tokens


def take_redirects(tokens, cwd):
    """Check every redirect target, and return the tokens with redirects removed."""
    remaining = []
    index = 0
    while index < len(tokens):
        token = tokens[index]
        if token in REDIRECT_TOKENS or token == "<":
            if token != "<" and index + 1 < len(tokens):
                check_write_target(tokens[index + 1], cwd, f"Redirect into {tokens[index + 1]}")
            index += 2
            continue
        if token.isdigit() and index + 1 < len(tokens) and tokens[index + 1] in REDIRECT_TOKENS:
            index += 1
            continue
        remaining.append(token)
        index += 1
    return remaining


def positional(args):
    return [arg for arg in args if not arg.startswith("-")]


def check_git(args, cwd):
    directory = cwd
    while args and args[0].startswith("-"):
        if args[0] == "-C" and len(args) > 1:
            directory = resolve(args[1], directory)
            args = args[2:]
        elif args[0] in {"-c", "--git-dir", "--work-tree"} and len(args) > 1:
            args = args[2:]
        else:
            args = args[1:]
    if not args:
        return
    subcommand, rest = args[0], args[1:]

    if subcommand == "worktree" and rest[:1] == ["add"]:
        check_worktree_add(rest[1:], directory)
        return

    primary = primary_of(directory)
    if primary is None:
        return
    if subcommand in GIT_WRITES:
        block_primary_write(primary, f"git {subcommand} in a primary checkout")
    if subcommand == "pull" and "--ff-only" not in rest:
        block_primary_write(primary, "git pull without --ff-only in a primary checkout (use git pull --ff-only)")
    if subcommand in {"checkout", "switch"}:
        targets = positional(rest)
        creates = any(flag in rest for flag in ("-b", "-B", "-c", "-C", "--orphan"))
        detaches_to_deploy = targets == [DEPLOY_REF] and "--detach" in rest
        if creates or len(targets) != 1 or "--" in rest or not (targets[0] in DEFAULT_BRANCHES or detaches_to_deploy):
            block_primary_write(primary, f"git {subcommand} off the default branch in a primary checkout")
        if targets[0] in DEFAULT_BRANCHES and not promoted(primary, targets[0]):
            block_primary_write(
                primary,
                f"git {subcommand} {targets[0]} in a primary checkout: {targets[0]} holds commits "
                f"{DEPLOY_REF} lacks, so switching would put unpromoted config live",
            )
    if subcommand in {"branch", "tag"}:
        write_flags = BRANCH_WRITE_FLAGS if subcommand == "branch" else TAG_WRITE_FLAGS
        creates = positional(rest) and not LISTING_FLAGS.intersection(rest)
        if write_flags.intersection(rest) or creates:
            block_primary_write(primary, f"git {subcommand} changes in a primary checkout")
    if subcommand in READ_ONLY_SUBCOMMANDS:
        # A bare `git notes` lists; a bare `git stash` pushes.
        action = rest[0] if rest else ("list" if subcommand == "notes" else "push")
        if action not in READ_ONLY_SUBCOMMANDS[subcommand]:
            block_primary_write(primary, f"git {subcommand} {action} in a primary checkout")


def promoted(primary, branch):
    """True when origin/deploy holds every commit on branch. A missing ref fails closed."""
    result = git("rev-list", "--count", f"{DEPLOY_REF}..{branch}", cwd=primary)
    return result.returncode == 0 and result.stdout.strip() == "0"


def check_worktree_add(args, directory):
    repo = main_repo_of(directory)
    if repo is None or is_exempt(repo):
        return
    target = None
    index = 0
    while index < len(args):
        arg = args[index]
        if arg in {"-b", "-B", "--reason"}:
            index += 2
            continue
        if not arg.startswith("-"):
            target = arg
            break
        index += 1
    if target is None:
        return
    wanted = WORKTREES_ROOT / repo.name
    if not is_within(resolve(target, directory), wanted):
        raise Blocked(f"git worktree add outside {wanted}/ — every worktree for {repo.name} lives there. {worktree_hint(repo)}")


def check_sed(args, cwd):
    if not any(arg == "-i" or arg.startswith("-i") or arg == "--in-place" for arg in args):
        return
    files = positional(args)
    has_script_flag = any(arg in {"-e", "-f"} or arg.startswith("--expression") for arg in args)
    for target in files if has_script_flag else files[1:]:
        check_write_target(target, cwd, f"sed -i on {target}")


def check_prune_apply(tokens):
    """True for a prune --apply in the one form the ask rule matches; Blocked for any other form."""
    runs_prune = any(os.path.basename(token).startswith(PRUNE_SCRIPT) for token in tokens)
    if not runs_prune or not any(token == "--apply" or token.startswith("--apply=") for token in tokens):
        return False
    while tokens and ASSIGNMENT.match(tokens[0]):
        tokens = tokens[1:]
    canonical = (
        len(tokens) >= 3 and tokens[0] == "python3"
        and os.path.basename(tokens[1]) == f"{PRUNE_SCRIPT}.py"
        and (tokens[2] == "--apply" or tokens[2].startswith("--apply="))
    )
    if not canonical:
        raise Blocked(
            f"{PRUNE_SCRIPT} --apply deletes refs in deploy copies and runs only as "
            f"`python3 <path>/{PRUNE_SCRIPT}.py --apply <plan> --plan-id <id>`, the form "
            f"that prompts the owner for approval."
        )
    return True


def check_command(tokens, cwd, asks, can_ask=True):
    """Check one simple command; return the cwd for the next one."""
    if check_prune_apply(tokens):
        asks.append(PRUNE_APPLY_REASON)
    tokens = take_redirects(strip_prefixes(tokens), cwd)
    if not tokens:
        return cwd
    name, args = os.path.basename(tokens[0]), tokens[1:]
    if name in {"cd", "z", "pushd"}:
        targets = positional(args)
        return resolve(targets[0], cwd) if targets else HOME
    if name == "git":
        check_git(args, cwd)
    elif name == "gh" and args[:2] == ["pr", "checkout"]:
        primary = primary_of(cwd)
        if primary is not None:
            block_primary_write(primary, "gh pr checkout in a primary checkout")
    elif name == "sed":
        check_sed(args, cwd)
    elif name == "perl" and any(arg.startswith("-") and "i" in arg for arg in args):
        for target in positional(args)[1:]:
            check_write_target(target, cwd, f"perl -i on {target}")
    elif name == "tee":
        for target in positional(args):
            check_write_target(target, cwd, f"tee into {target}")
    elif name in REMOVE_COMMANDS:
        check_removal(name, args, cwd, asks, can_ask)
    elif name in WRITE_ALL_ARGS:
        for target in positional(args):
            check_write_target(target, cwd, f"{name} {target}")
    elif name in WRITE_LAST_ARG:
        targets = positional(args)
        if targets:
            check_write_target(targets[-1], cwd, f"{name} into {targets[-1]}")
    return cwd


def guard(payload):
    """Raise Blocked, or return the reasons to ask the owner (empty: no decision)."""
    tool = payload.get("tool_name", "")
    tool_input = payload.get("tool_input") or {}
    cwd = Path(payload.get("cwd") or os.getcwd())
    if tool in FILE_TOOLS:
        target = tool_input.get("file_path") or tool_input.get("notebook_path")
        if target:
            primary = primary_of(resolve(target, cwd))
            if primary is not None:
                block_primary_write(primary, f"{tool} on {target}")
        return []
    asks = []
    if tool == "Bash":
        try:
            segments = list(split_segments(tool_input.get("command", "")))
        except ValueError as error:
            print(f"worktree-policy: could not parse command, allowing it ({error})", file=sys.stderr)
            return []
        variables = dict(os.environ)
        # A hook "ask" prompts the owner in every mode but bypassPermissions.
        can_ask = payload.get("permission_mode") != "bypassPermissions"
        for segment in segments:
            segment = [expand(token, variables) for token in segment]
            if not take_assignments(segment, variables):
                cwd = check_command(segment, cwd, asks, can_ask)
    return asks


def git(*args, cwd):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)


def create(payload):
    name = payload["name"]
    cwd = Path(payload.get("cwd") or os.getcwd())
    repo = main_repo_of(Path(os.path.realpath(cwd)))
    if repo is None:
        sys.exit(f"worktree-policy: {cwd} is not inside a git repository")
    path = repo / ".claude" / "worktrees" / name if is_exempt(repo) else WORKTREES_ROOT / repo.name / name
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        branch = f"worktree-{name}"
        head = git("rev-parse", "HEAD", cwd=cwd).stdout.strip()
        branch_exists = git("show-ref", "--verify", "--quiet", f"refs/heads/{branch}", cwd=repo).returncode == 0
        add = ["worktree", "add", str(path), branch] if branch_exists else ["worktree", "add", "-b", branch, str(path), head]
        result = git(*add, cwd=repo)
        if result.returncode != 0:
            sys.exit(f"worktree-policy: git {' '.join(add)} failed: {result.stderr.strip()}")
    print(path)


def remove(payload):
    path = Path(payload["worktree_path"])
    if not path.exists():
        return
    repo = main_repo_of(Path(os.path.realpath(path)))
    if repo is None:
        sys.exit(f"worktree-policy: {path} is not a git worktree")
    branch = git("branch", "--show-current", cwd=path).stdout.strip()
    result = git("worktree", "remove", str(path), cwd=repo)
    if result.returncode != 0:
        sys.exit(f"worktree-policy: kept {path}: {result.stderr.strip()}")
    if branch == f"worktree-{path.name}":
        # -d, not -D: a branch with unmerged commits is kept for the owner to decide.
        git("branch", "-d", branch, cwd=repo)


def block_reason_code(message):
    m = str(message)
    if "worktree add outside" in m:
        return "worktree_target"
    if "git worktree remove --force" in m:
        return "worktree_remove_force"
    if "git worktree add" in m and "outside" in m:
        return "worktree_target"
    if "is a deploy copy" in m:
        return "primary_write"
    if "kept " in m and "worktree remove" in m:
        return "worktree_remove_kept"
    return "block"


def ask_reason_code(asks):
    text = " ".join(asks)
    if "prune-merged-branches" in text:
        return "prune_apply_ask"
    if "rm/rmdir" in text or "deletes untracked state" in text:
        return "rm_untracked_ask"
    return "ask"


def main():
    started = time.monotonic()
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    try:
        payload = json.load(sys.stdin)
    except json.JSONDecodeError as error:
        print(f"worktree-policy: unreadable hook input ({error})", file=sys.stderr)
        log_decision("worktree-policy", mode or "unknown", "error", "parse_error", started)
        sys.exit(2 if mode == "guard" else 1)
    if mode == "guard":
        tool = str(payload.get("tool_name", "unknown")) if isinstance(payload, dict) else "unknown"
        try:
            asks = guard(payload)
        except Blocked as reason:
            print(f"Blocked by worktree-policy: {reason}", file=sys.stderr)
            log_decision("worktree-policy", tool, "block", block_reason_code(reason), started)
            sys.exit(2)
        except Exception as error:  # a guard bug must fail closed, never open
            print(f"Blocked by worktree-policy: internal error ({type(error).__name__}: {error})", file=sys.stderr)
            log_decision("worktree-policy", tool, "error", "internal_error", started)
            sys.exit(2)
        if asks:
            print(json.dumps({"hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "ask",
                "permissionDecisionReason": " ".join(asks),
            }}))
            log_decision("worktree-policy", tool, "block", ask_reason_code(asks), started)
        else:
            log_decision("worktree-policy", tool, "allow", "allow", started)
    elif mode == "create":
        try:
            create(payload)
        except SystemExit as error:
            if error.code not in (None, 0):
                log_decision("worktree-policy", "create", "error", "create_error", started)
            else:
                log_decision("worktree-policy", "create", "allow", "allow", started)
            raise
        except Exception:
            log_decision("worktree-policy", "create", "error", "internal_error", started)
            raise
        log_decision("worktree-policy", "create", "allow", "allow", started)
    elif mode == "remove":
        try:
            remove(payload)
        except SystemExit as error:
            if error.code not in (None, 0):
                log_decision("worktree-policy", "remove", "error", "remove_error", started)
            else:
                log_decision("worktree-policy", "remove", "allow", "allow", started)
            raise
        except Exception:
            log_decision("worktree-policy", "remove", "error", "internal_error", started)
            raise
        log_decision("worktree-policy", "remove", "allow", "allow", started)
    else:
        log_decision("worktree-policy", mode or "unknown", "error", "usage_error", started)
        sys.exit("usage: worktree-policy.py guard|create|remove < hook-input.json")


if __name__ == "__main__":
    main()
