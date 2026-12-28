#!/usr/bin/env python3
"""One thread = one repo: block a worker's commit or push into any other repo.

PreToolUse hook on Bash. Reads the hook's JSON on stdin; exit 2 with the reason
on stderr blocks the call. Owner decision, 27 Nov 2026 07:00 AEDT: a worker makes no
commits across repos, so one thread works in one repo. Cross-repo work is a map
in the repo that owns the outcome plus one child issue per repo, and one thread
takes one child. The one exemption is a mechanical sweep: an issue labelled
`sweep`, where one thread may push the same change to many repos, one branch and
PR per repo.

A worker session is one whose project directory (CLAUDE_PROJECT_DIR, else the
working directory) is a worktree under ~/.t3/worktrees. Its repo is the main
checkout that worktree belongs to. Blocked, in such a session:

  git commit, git push        run against any other repo: `git -C <path>`, a `cd`
                              earlier in the command, or the working directory
                              having moved into another repo's checkout

Allowed: reading any repo, filing or commenting on issues anywhere, and the
cairn and CORTEX vaults (they follow their own rules). Sessions outside
~/.t3/worktrees (the orchestrator in ~/aquila or ~/afk, an owner-driven session)
are not workers and are untouched.

The sweep exemption is `ARGUS_SWEEP=<owner/repo>#<N>` on the command (or in the
hook's environment). The hook reads that issue with `gh` and allows the call only
when it is open and carries the `sweep` label, so a worker cannot opt out without
naming a real sweep issue. A `gh` that fails or times out blocks (fail closed).
Hook input that is not JSON blocks too; a command this cannot parse is allowed:
this is a guard against mistakes, not a sandbox.
"""

import importlib.util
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

HERE = Path(__file__).resolve().parent
SWEEP_VARIABLE = "ARGUS_SWEEP"
SWEEP_LABEL = "sweep"
SWEEP_REFERENCE = re.compile(r"^([\w.-]+/[\w.-]+)[#:](\d+)$")
# `#` starts a comment for the shell lexer, so owner/repo#N is read as owner/repo:N.
BARE_SWEEP_HASH = re.compile(r"(\bARGUS_SWEEP=[\w.-]+/[\w.-]+)#(?=\d)")
GH_TIMEOUT_SECONDS = 15
GUARDED_SUBCOMMANDS = {"commit", "push"}
# `https://host/owner/name(.git)`, `git@host:owner/name(.git)`, `ssh://git@host/owner/name`.
ORIGIN_URL = re.compile(r"^(?:[a-z+]+://)?(?:[^@/]+@)?([^/:]+)[/:]([^/]+/[^/]+?)(?:\.git)?/?$", re.IGNORECASE)
# git options that take a value as the next token, before the subcommand.
GIT_VALUE_OPTIONS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path"}

REASON = (
    "one-repo-guard: one thread = one repo. This session's worktree "
    "belongs to {home}, and this command runs `git {subcommand}` in {target}. "
    "Do not commit or push to another repo. Cross-repo work is a map with one child issue "
    "per repo, and one thread takes one child: leave this change for the child issue of "
    "{target_name}, and say so on your issue. Only a mechanical sweep may touch many repos "
    "(an issue labelled `sweep`, one PR per repo): put ARGUS_SWEEP=<owner/repo>#<N> on the "
    "command, naming that issue. Reading other repos and commenting on their issues stays allowed."
)
SWEEP_REJECTED = (
    "one-repo-guard: {variable}={value} is not a usable sweep reference ({why}). The exemption "
    "needs an open issue labelled `sweep` named as <owner/repo>#<N>. One thread = one repo "
    "otherwise: {home} is this session's repo, and this command runs "
    "`git {subcommand}` in {target}."
)


def load_worktree_policy():
    """hooks/worktree-policy.py as a module: its parsing and repo-ownership helpers."""
    spec = importlib.util.spec_from_file_location("worktree_policy", HERE / "worktree-policy.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


POLICY = load_worktree_policy()


def worker_repo(project_dir, cwd):
    """The main checkout of a worker session's worktree, or None when this is not a worker."""
    for candidate in (project_dir, cwd):
        if not candidate:
            continue
        path = POLICY.resolve(candidate, "/")
        if path != Path(os.path.realpath(POLICY.WORKTREES_ROOT)) and POLICY.is_within(path, POLICY.WORKTREES_ROOT):
            return POLICY.main_repo_of(path)
        return None
    return None


def git_target(tokens, directory):
    """(subcommand, directory it runs in) for a `git ... commit|push` segment, else None."""
    if not tokens or tokens[0] != "git":
        return None
    index = 1
    run_in = directory
    while index < len(tokens):
        token = tokens[index]
        if token == "-C" and index + 1 < len(tokens):
            run_in = str(POLICY.resolve(tokens[index + 1], run_in))
            index += 2
        elif token in GIT_VALUE_OPTIONS:
            index += 2
        elif token.startswith("-"):
            index += 1
        else:
            return (token, run_in) if token in GUARDED_SUBCOMMANDS else None
    return None


def sweep_reference(tokens):
    """The ARGUS_SWEEP value on a segment's leading assignments, or the hook's environment."""
    for token in tokens:
        name, separator, value = token.partition("=")
        if not separator or not re.fullmatch(r"[A-Za-z_]\w*", name):
            break
        if name == SWEEP_VARIABLE:
            return value
    return os.environ.get(SWEEP_VARIABLE)


def sweep_problem(reference):
    """Why the reference is not an open `sweep` issue, or None when it is one."""
    match = SWEEP_REFERENCE.match(reference)
    if not match:
        return "not <owner/repo>#<N>"
    repo, number = match.groups()
    try:
        result = subprocess.run(
            ["gh", "issue", "view", number, "-R", repo, "--json", "state,labels"],
            capture_output=True, text=True, timeout=GH_TIMEOUT_SECONDS, check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        return f"gh could not read it ({type(error).__name__})"
    if result.returncode != 0:
        return "gh could not read it"
    try:
        issue = json.loads(result.stdout)
        labels = {label["name"] for label in issue["labels"]}
        state = issue["state"]
    except (ValueError, KeyError, TypeError):
        return "gh returned an unreadable issue"
    if state != "OPEN":
        return "the issue is not open"
    if SWEEP_LABEL not in labels:
        return "the issue is not labelled `sweep`"
    return None


def remote_identity(repo):
    """The normalised origin of a checkout as host/owner/name, or None when it has none."""
    try:
        result = subprocess.run(
            ["git", "-C", str(repo), "remote", "get-url", "origin"],
            capture_output=True, text=True, timeout=GH_TIMEOUT_SECONDS, check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0:
        return None
    match = ORIGIN_URL.search(result.stdout.strip())
    if not match:
        return None
    host, path = match.groups()
    return f"{host.lower()}/{path.lower()}"


def same_repo(checkout, home):
    """True for the same checkout, or another clone whose origin names the same repo."""
    if checkout == home:
        return True
    identity = remote_identity(checkout)
    return identity is not None and identity == remote_identity(home)


def strip_assignments(tokens):
    while tokens and re.match(r"^[A-Za-z_]\w*=", tokens[0]):
        tokens = tokens[1:]
    return tokens


def violation(command, project_dir, cwd):
    """The message that blocks this command, or None."""
    home = worker_repo(project_dir, cwd)
    if home is None:
        return None
    directory = str(POLICY.resolve(cwd or project_dir, "/"))
    for segment in POLICY.split_segments(BARE_SWEEP_HASH.sub(r"\1:", command)):
        sweep = sweep_reference(segment)
        tokens = strip_assignments(segment)
        if tokens and tokens[0] == "cd":
            # cd <path>; a bare cd, `cd -` or an unresolved variable leaves the directory as it was.
            if len(tokens) > 1 and tokens[1] not in {"-"} and "$" not in tokens[1]:
                directory = str(POLICY.resolve(tokens[1], directory))
            continue
        target = git_target(tokens, directory)
        if target is None:
            continue
        subcommand, run_in = target
        repo = POLICY.main_repo_of(POLICY.resolve(run_in, "/"))
        if repo is None or same_repo(repo, home) or POLICY.is_exempt(repo):
            continue
        details = {"home": home.name, "subcommand": subcommand, "target": str(repo), "target_name": repo.name}
        if sweep is None:
            return REASON.format(**details)
        problem = sweep_problem(sweep)
        if problem is not None:
            return SWEEP_REJECTED.format(variable=SWEEP_VARIABLE, value=sweep, why=problem, **details)
    return None


def reason_code(message):
    if not message:
        return "allow"
    if "not a usable sweep reference" in message:
        return "sweep_rejected"
    if "one thread = one repo" in message:
        return "cross_repo"
    return "block"


def main():
    started = time.monotonic()
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as error:
        print(f"Blocked by one-repo-guard: could not parse hook input ({error})", file=sys.stderr)
        log_decision("one-repo-guard", "unknown", "error", "parse_error", started)
        return 2
    if not isinstance(payload, dict) or payload.get("tool_name") != "Bash":
        log_decision("one-repo-guard", str(payload.get("tool_name", "unknown")) if isinstance(payload, dict) else "unknown", "allow", "not_applicable", started)
        return 0
    tool = str(payload.get("tool_name", "unknown"))
    tool_input = payload.get("tool_input")
    command = tool_input.get("command") if isinstance(tool_input, dict) else None
    if not isinstance(command, str) or not command.strip():
        log_decision("one-repo-guard", tool, "allow", "not_applicable", started)
        return 0

    try:
        message = violation(command, os.environ.get("CLAUDE_PROJECT_DIR"), payload.get("cwd"))
    except ValueError:
        log_decision("one-repo-guard", tool, "allow", "unparseable_allow", started)
        return 0  # a command this cannot parse is allowed
    if message is None:
        log_decision("one-repo-guard", tool, "allow", "allow", started)
        return 0
    print(message, file=sys.stderr)
    log_decision("one-repo-guard", tool, "block", reason_code(message), started)
    return 2


def guarded_main():
    """main(), with a crash inside the guard blocking the call (exit 2), never exit 1."""
    try:
        return main()
    except Exception as error:  # a guard bug must fail closed, never open
        print(f"Blocked by one-repo-guard: internal error ({type(error).__name__}: {error})", file=sys.stderr)
        try:
            log_decision("one-repo-guard", "unknown", "error", "internal_error", time.monotonic())
        except Exception:
            pass
        return 2


if __name__ == "__main__":
    sys.exit(guarded_main())
