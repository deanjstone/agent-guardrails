#!/usr/bin/env python3
"""Merge gate: no `gh pr merge` on a red or running head, no force-push to main or deploy.

PreToolUse hook on Bash. Reads the hook's JSON on stdin; exit 2 with the reason on
stderr blocks the call. Work lands by branch and PR, and a PR whose checks are green is
merged with a rebase. A repo with no server-side branch protection or required checks has
nothing else that stops a red PR merging or a force-push to `main`, so this hook applies the
gate in every repo, whatever the plan the repo is on.

Blocked, in every session (workers, the orchestrator and owner-driven ones alike):

  gh pr merge            unless the command says --rebase (or --merge, without
                         --delete-branch, for the one repo and head branch named by
                         MERGE_GATE_MERGE_COMMIT_REPO and MERGE_GATE_MERGE_COMMIT_BRANCH;
                         unset, there is no such exception) and every check on the PR's
                         head SHA has concluded SUCCESS or SKIPPED (a queued, waiting or
                         in-progress check, any other conclusion, or no checks at all
                         blocks). A CANCELLED run is settled when a later run of the same
                         workflow and check name on the head SHA concluded SUCCESS; a cancel with no later success blocks.
                         --admin and --auto bypass the check gate, so they block.
  gh api .../pulls/N/merge
                         the REST route to the same merge, which would skip the gate.
  git push               with --force, -f, --force-with-lease, --force-if-includes or a
                         +refspec to main or deploy (a refspec's destination, or the
                         current branch when none is given; --all and --mirror reach them
                         too). A plain force (--force, -f, +refspec) to any other branch
                         blocks as well: only --force-with-lease is allowed there, on
                         your own branch after a rebase.

The checks come from `gh pr view --json headRefOid,headRefName,url,isCrossRepository,statusCheckRollup,mergeable,mergeStateStatus,state`, the rollup of
the latest runs on the head commit. Commands wrapped in `bash -c`, `sh -c`, `zsh -c`,
`eval`, or a heredoc fed to a shell are unwrapped and checked the same way; heredocs
fed to data commands (`cat`, `gh`, `--body-file -`, etc.) are skipped.
A `gh` that fails, times out or returns something
unreadable blocks (fail closed). Hook input that is not JSON blocks too; a command this
cannot parse is allowed: this is a guard against mistakes, not a sandbox. Cross-repo
pushes are one-repo-guard's job, and a merge through a tool other than Bash (an MCP
pull_request_merge) is outside any Bash hook.
"""

import importlib.util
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

HERE = Path(__file__).resolve().parent
GH_TIMEOUT_SECONDS = 20
GIT_TIMEOUT_SECONDS = 10
PROTECTED_BRANCHES = ("main", "deploy")
GREEN_CONCLUSIONS = {"SUCCESS", "SKIPPED"}
MAX_LISTED = 5
API_MERGE = re.compile(r"(^|/)pulls/\d+/merge\b")
# One repo and head branch may merge with a merge commit and keep their branch (a standing
# branch that is merged repeatedly). Both are settings; with no repo set there is no exception.
MERGE_COMMIT_EXCEPTION_REPO = os.environ.get("MERGE_GATE_MERGE_COMMIT_REPO", "").strip().lower()
MERGE_COMMIT_EXCEPTION_BRANCH = os.environ.get("MERGE_GATE_MERGE_COMMIT_BRANCH", "").strip() or "memory-consolidation"
PR_URL_RE = re.compile(r"^https://github\.com/([^/]+/[^/]+)/pull/\d+$", re.IGNORECASE)

# git options that take a value as the next token, before the subcommand.
GIT_VALUE_OPTIONS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path"}
# git push options that take a value as the next token.
PUSH_VALUE_OPTIONS = {"-o", "--push-option", "--repo", "--receive-pack", "--exec"}
# gh pr merge options that take a value as the next token (long, then short letters).
MERGE_VALUE_LONG = {"--repo", "--subject", "--body", "--body-file", "--match-head-commit", "--author-email"}
MERGE_VALUE_SHORT = {"R", "t", "b", "F", "A"}

SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
SHELL_VALUE_LONG = {"--rcfile", "--init-file"}
SHELL_VALUE_SHORT = {"o", "O"}
COMMAND_PREFIXES = {"env", "command", "builtin", "exec", "nohup", "time", "sudo", "nice"}
ASSIGNMENT = re.compile(r"^[A-Za-z_]\w*=")
HEREDOC = re.compile(r"(?<!<)<<(-?)\s*(['\"]?)([A-Za-z_][\w.-]*)\2")
HEREDOC_DATA = {
    "cat", "tee", "gh", "git", "read", "mapfile", "wc", "jq", "python3", "python",
    "curl", "sed", "awk", "sort", "uniq", "head", "tail", "tr", "base64", "grep",
    "egrep", "rg", "diff", "patch", "column", "fold", "nl", "sha256sum", "md5sum",
}
STDIN_FILE_FLAGS = {"--body-file", "--file", "--input", "-F", "-f", "-d", "--data", "--data-binary", "--data-raw"}
HEREDOC_CODE = SHELLS | {"eval", "ssh", "source", ".", "xargs"}
MAX_SHELL_DEPTH = 10

BYPASS_REASON = (
    "merge-gate: {flag} merges without waiting for the checks, so the gate cannot allow it. Drop it and run `gh pr merge <PR> --rebase --delete-branch` once every "
    "check on the PR's head SHA is green."
)
METHOD_REASON = (
    "merge-gate: merge with --rebase. A PR "
    "whose checks are green is merged by rebase, never squash or a merge commit. Run "
    "`gh pr merge <PR> --rebase --delete-branch`."
)
DELETE_BRANCH_REASON = (
    f"merge-gate: the {MERGE_COMMIT_EXCEPTION_BRANCH} branch in {MERGE_COMMIT_EXCEPTION_REPO} is never deleted. "
    f"Drop --delete-branch / -d and run "
    f"`gh pr merge <PR> -R {MERGE_COMMIT_EXCEPTION_REPO} --merge`."
)
API_REASON = (
    "merge-gate: a merge through the REST API skips the check gate. "
    "Use `gh pr merge <PR> --rebase --delete-branch`."
)
CHECKS_REASON = (
    "merge-gate: not every check on the head SHA ({sha}) is green, so this merge is blocked. {problems} Wait for them (a worker releases its slot with "
    "slot_await_ci), fix what is red, then merge."
)
NO_CHECKS_REASON = (
    "merge-gate: no checks are reported on the head SHA ({sha}) yet, so none can be green. Checks that have not registered are not a pass: wait for them to "
    "start, then merge."
)
LOOKUP_REASON = (
    "merge-gate: could not read the PR's checks ({why}), so the merge is blocked. Fail closed: confirm `gh pr view <PR> --json statusCheckRollup` "
    "works, then retry."
)
CONFLICT_REASON = (
    "merge-gate: PR has merge conflicts ({detail}), so this merge is blocked. Rebase onto origin/main, resolve conflicts, push with "
    "--force-with-lease, and wait for checks before merging."
)
STATE_REASON = (
    "merge-gate: PR state is {state}, not OPEN, so this merge is blocked."
)
PROTECTED_REASON = (
    "merge-gate: a force-push to {branch} is blocked. main and deploy are "
    "never rewritten: fix a bad commit with `git revert` and a new PR, and let the owner's "
    "promotion move deploy."
)
PLAIN_FORCE_REASON = (
    "merge-gate: a plain force-push is blocked. Use --force-with-lease, "
    "on your own PR branch after a rebase."
)


def load_worktree_policy():
    """hooks/worktree-policy.py as a module: its command-segment parser and path helpers."""
    spec = importlib.util.spec_from_file_location("worktree_policy", HERE / "worktree-policy.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


POLICY = load_worktree_policy()


def strip_assignments(tokens):
    while tokens and ASSIGNMENT.match(tokens[0]):
        tokens = tokens[1:]
    return tokens


def strip_prefixes(tokens):
    """Drop VAR=value assignments and command wrappers such as env, command, exec, sudo, time."""
    index = 0
    while index < len(tokens):
        word = tokens[index]
        if ASSIGNMENT.match(word):
            index += 1
            continue
        base = os.path.basename(word)
        if base in COMMAND_PREFIXES:
            index += 1
            while index < len(tokens) and tokens[index].startswith("-"):
                index += 1
            continue
        if base == "timeout":
            index += 1
            while index < len(tokens) and tokens[index].startswith("-"):
                index += 1
            index += 1  # the duration
            continue
        break
    return tokens[index:]


def shell_c_command(tokens):
    """The command string passed to `<shell> ... -c <cmd>`, or None."""
    if not tokens or os.path.basename(tokens[0]) not in SHELLS:
        return None
    index = 1
    while index < len(tokens):
        token = tokens[index]
        if token == "--":
            return None
        if token.startswith("--"):
            index += 2 if token in SHELL_VALUE_LONG else 1
        elif (token.startswith("-") or token.startswith("+")) and len(token) > 1:
            is_minus = token.startswith("-")
            consume = 0
            has_c = False
            for letter in token[1:]:
                if letter in SHELL_VALUE_SHORT:
                    consume += 1
                elif is_minus and letter == "c":
                    has_c = True
            if has_c:
                cmd_index = index + 1 + consume
                return tokens[cmd_index] if cmd_index < len(tokens) else None
            index += 1 + consume
        else:
            return None
    return None


def heredoc_is_data(feeder_words):
    """Whether a heredoc fed to this command is text, not something it runs (matches deploy-gate)."""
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


def iter_command_chunks(command):
    """Yield (text, is_subshell) in execution order: outer lines, then each code heredoc body.

    Data heredocs (cat, gh, --body-file -, etc.) are dropped. An unterminated heredoc
    leaves subsequent lines intact so text like `echo '<<EOF'` cannot swallow the script.
    """
    lines = command.split("\n")
    outer = []
    index = 0
    while index < len(lines):
        line = lines[index]
        outer.append(line)
        index += 1
        code_bodies = []
        for match in HEREDOC.finditer(line):
            delimiter = match.group(3)
            strip_tabs = match.group(1) == "-"
            end = next(
                (
                    j for j in range(index, len(lines))
                    if (lines[j].lstrip("\t") if strip_tabs else lines[j]) == delimiter
                ),
                None,
            )
            if end is None:
                break
            body = lines[index:end]
            index = end + 1
            feeder = re.split(r"&&|\|\||[;|]", line[:match.start()])[-1]
            words = strip_prefixes(feeder.split())
            if not heredoc_is_data(words):
                code_bodies.append("\n".join(body))
        if code_bodies:
            yield "\n".join(outer), False
            outer = []
            for body_text in code_bodies:
                yield body_text, True
    if outer:
        yield "\n".join(outer), False


def split_segments_no_heredoc(text):
    """Like POLICY.split_segments, on text whose heredoc bodies have already been removed."""
    text = text.replace("\\\n", "")
    lexer = shlex.shlex(POLICY._CommentKeepsNewline(text), posix=True, punctuation_chars=POLICY.PUNCTUATION)
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    segment = []
    for token in lexer:
        if POLICY.is_separator(token):
            if segment:
                yield segment
            segment = []
        else:
            segment.append(token)
    if segment:
        yield segment


def usable_directory(directory):
    """The directory for a subprocess, or None when it does not exist here (a Windows path)."""
    return directory if directory and Path(directory).is_dir() else None


# --- gh pr merge ------------------------------------------------------------


def parse_merge(tokens):
    """The flags and selector of `gh pr merge` (tokens after `merge`)."""
    parsed = {"rebase": False, "squash": False, "merge": False, "admin": False, "auto": False,
              "delete_branch": False, "help": False, "repo": None, "selector": None}
    index = 0
    while index < len(tokens):
        token = tokens[index]
        index += 1
        if token.startswith("--"):
            name, equals, value = token.partition("=")
            if name in MERGE_VALUE_LONG and not equals:
                value = tokens[index] if index < len(tokens) else ""
                index += 1
            if name in ("--repo",):
                parsed["repo"] = value
            elif name == "--rebase":
                parsed["rebase"] = True
            elif name == "--squash":
                parsed["squash"] = True
            elif name == "--merge":
                parsed["merge"] = True
            elif name == "--admin":
                parsed["admin"] = True
            elif name == "--auto":
                parsed["auto"] = True
            elif name == "--delete-branch":
                parsed["delete_branch"] = True
            elif name == "--help":
                parsed["help"] = True
        elif token.startswith("-") and len(token) > 1:
            for position, letter in enumerate(token[1:], start=1):
                if letter in MERGE_VALUE_SHORT:
                    value = token[position + 1:]
                    if not value:
                        value = tokens[index] if index < len(tokens) else ""
                        index += 1
                    if letter == "R":
                        parsed["repo"] = value
                    break
                if letter == "h":
                    parsed["help"] = True
                elif letter == "r":
                    parsed["rebase"] = True
                elif letter == "s":
                    parsed["squash"] = True
                elif letter == "m":
                    parsed["merge"] = True
                elif letter == "d":
                    parsed["delete_branch"] = True
        elif parsed["selector"] is None:
            parsed["selector"] = token
    return parsed


def read_pr_info(parsed, directory):
    """(pull dict, None) from gh, or (None, why) when gh's answer cannot be used."""
    gh_bin = os.environ.get("GH_BIN") or "gh"
    command = [gh_bin, "pr", "view"]
    if parsed["selector"]:
        command.append(parsed["selector"])
    if parsed["repo"]:
        command += ["-R", parsed["repo"]]
    command += [
        "--json",
        "headRefOid,headRefName,url,isCrossRepository,statusCheckRollup,mergeable,mergeStateStatus,state",
    ]
    try:
        result = subprocess.run(
            command, capture_output=True, text=True, timeout=GH_TIMEOUT_SECONDS, check=False,
            cwd=usable_directory(directory),
        )
    except (OSError, subprocess.SubprocessError) as error:
        return None, f"gh did not answer ({type(error).__name__})"
    if result.returncode != 0:
        return None, "gh pr view failed"
    try:
        pull = json.loads(result.stdout)
        sha = pull["headRefOid"]
        rollup = pull["statusCheckRollup"]
    except (ValueError, KeyError, TypeError):
        return None, "gh returned an unreadable PR"
    if not isinstance(sha, str) or not sha or not isinstance(rollup, list) \
            or not all(isinstance(entry, dict) for entry in rollup):
        return None, "gh returned an unreadable PR"
    return pull, None


def read_pr_checks(parsed, directory):
    """(head SHA, rollup entries) from gh, or (None, why) when gh's answer cannot be used."""
    pull, error = read_pr_info(parsed, directory)
    if pull is None:
        return None, error
    return pull["headRefOid"], pull["statusCheckRollup"]


def is_merge_commit_exception(pull):
    """True only for a PR from the configured head branch in the configured repo."""
    if not MERGE_COMMIT_EXCEPTION_REPO:
        return False
    if pull.get("headRefName") != MERGE_COMMIT_EXCEPTION_BRANCH:
        return False
    if pull.get("isCrossRepository") is True:
        return False
    url = pull.get("url")
    if not isinstance(url, str):
        return False
    match = PR_URL_RE.match(url)
    return bool(match and match.group(1).lower() == MERGE_COMMIT_EXCEPTION_REPO)


def check_problem(entry):
    """A phrase for a check that is not green, or None when it is success or skipped."""
    name = entry.get("name") or entry.get("context") or "unnamed check"
    if "state" in entry and "conclusion" not in entry:  # a commit status
        state = entry.get("state")
        return None if state == "SUCCESS" else f"{name} is {state}"
    status = entry.get("status")
    conclusion = entry.get("conclusion") or ""
    if status != "COMPLETED":
        return f"{name} is {status or 'not complete'}"
    if conclusion not in GREEN_CONCLUSIONS:
        return f"{name} concluded {conclusion or 'nothing'}"
    return None


def run_key(entry):
    """(started, completed) of a check run as sortable text, or None when either is missing.

    gh prints both as UTC `YYYY-MM-DDTHH:MM:SSZ`, which sorts the same as the time it names.
    """
    started, completed = entry.get("startedAt"), entry.get("completedAt")
    if not all(isinstance(stamp, str) and stamp for stamp in (started, completed)):
        return None
    return started, completed


def is_superseded_cancel(entry, rollup):
    """True for a cancelled check run that a later run of the same check passed.

    A workflow's concurrency group cancels the earlier runs when a PR event fires several
    times in a second (Renovate opens a PR, then edits its body), so a cancel is settled by a
    successful run of the same workflow and check name on the same commit that started after
    it. Anything unreadable stays a block: a run with no timestamps is never superseded.
    """
    if entry.get("status") != "COMPLETED" or entry.get("conclusion") != "CANCELLED":
        return False
    cancelled = run_key(entry)
    if cancelled is None:
        return False
    identity = (entry.get("workflowName"), entry.get("name"))
    for other in rollup:
        if other is entry or (other.get("workflowName"), other.get("name")) != identity:
            continue
        if other.get("status") != "COMPLETED" or other.get("conclusion") != "SUCCESS":
            continue
        later = run_key(other)
        if later is not None and later > cancelled:
            return True
    return False


def check_merge_gate(tokens, directory):
    """(violation message or None, head SHA or None) for a `gh pr merge` token list."""
    parsed = parse_merge(tokens)
    if parsed["help"]:
        # gh prints its usage and merges nothing when a help flag is present.
        return None, None
    for flag in ("admin", "auto"):
        if parsed[flag]:
            return BYPASS_REASON.format(flag=f"--{flag}"), None
    is_rebase = parsed["rebase"] and not parsed["squash"] and not parsed["merge"]
    is_merge = parsed["merge"] and not parsed["rebase"] and not parsed["squash"]
    if not (is_rebase or is_merge):
        return METHOD_REASON, None
    pull, error = read_pr_info(parsed, directory)
    if pull is None:
        return LOOKUP_REASON.format(why=error), None
    sha = pull["headRefOid"]
    rollup = pull["statusCheckRollup"]
    state = pull.get("state")
    mergeable = pull.get("mergeable")
    merge_state = pull.get("mergeStateStatus")
    if is_merge:
        if not is_merge_commit_exception(pull):
            return METHOD_REASON, sha
        if parsed["delete_branch"]:
            return DELETE_BRANCH_REASON, sha
    if isinstance(state, str) and state and state != "OPEN":
        return STATE_REASON.format(state=state), sha
    if mergeable == "CONFLICTING" or merge_state == "DIRTY":
        detail = f"mergeable={mergeable or 'unknown'}"
        if merge_state:
            detail += f", mergeStateStatus={merge_state}"
        return CONFLICT_REASON.format(detail=detail), sha
    if not rollup:
        return NO_CHECKS_REASON.format(sha=sha[:12]), sha
    problems = [
        problem for entry in rollup
        if not is_superseded_cancel(entry, rollup)
        for problem in [check_problem(entry)] if problem
    ]
    if not problems:
        return None, sha
    listed = "; ".join(problems[:MAX_LISTED])
    if len(problems) > MAX_LISTED:
        listed += f"; and {len(problems) - MAX_LISTED} more"
    return CHECKS_REASON.format(sha=sha[:12], problems=f"{listed}."), sha


def merge_violation(tokens, directory):
    message, _ = check_merge_gate(tokens, directory)
    return message


# --- git push ---------------------------------------------------------------


def git_push_arguments(tokens, directory):
    """(push arguments, directory it runs in) for a `git ... push` segment, else None."""
    if not tokens or os.path.basename(tokens[0]) != "git":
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
            return (tokens[index + 1:], run_in) if token == "push" else None
    return None


def parse_push(arguments):
    """(plain force, lease force, mirror or all, positionals) from `git push` arguments."""
    plain = lease = every_ref = False
    positionals = []
    index = 0
    while index < len(arguments):
        token = arguments[index]
        index += 1
        if token == "--":
            positionals += arguments[index:]
            break
        if token.startswith("--"):
            name = token.partition("=")[0]
            if name in PUSH_VALUE_OPTIONS and "=" not in token:
                index += 1
            if name == "--force":
                plain = True
            elif name in ("--force-with-lease", "--force-if-includes"):
                lease = True
            elif name == "--mirror":
                plain = every_ref = True
            elif name == "--all":
                every_ref = True
        elif token.startswith("-") and len(token) > 1:
            for letter in token[1:]:
                if letter == "o":
                    index += 1
                    break
                if letter == "f":
                    plain = True
        else:
            positionals.append(token)
    return plain, lease, every_ref, positionals


def current_branch(directory):
    """The checked-out branch of the repo at directory, or None when it cannot be told."""
    try:
        result = subprocess.run(
            ["git", "symbolic-ref", "--short", "-q", "HEAD"], capture_output=True, text=True,
            timeout=GIT_TIMEOUT_SECONDS, check=False, cwd=usable_directory(directory),
        )
    except (OSError, subprocess.SubprocessError):
        return None
    branch = result.stdout.strip()
    return branch if result.returncode == 0 and branch else None


def destination_branch(refspec, directory):
    """(branch a refspec updates, whether it carries a leading +)."""
    forced = refspec.startswith("+")
    destination = refspec.lstrip("+")
    if ":" in destination:
        destination = destination.partition(":")[2]
    destination = destination.removeprefix("refs/heads/")
    if destination == "HEAD":
        destination = current_branch(directory) or destination
    return destination, forced


def push_violation(arguments, directory):
    plain, lease, every_ref, positionals = parse_push(arguments)
    refspecs = positionals[1:]  # the first positional is the remote
    destinations = []
    for refspec in refspecs:
        destination, forced = destination_branch(refspec, directory)
        plain = plain or forced
        destinations.append(destination)
    if not (plain or lease):
        return None
    if every_ref:
        return PROTECTED_REASON.format(branch="main and deploy (--all and --mirror reach every branch)")
    if not refspecs:
        branch = current_branch(directory)
        if branch:
            destinations.append(branch)
    for destination in destinations:
        if destination in PROTECTED_BRANCHES:
            return PROTECTED_REASON.format(branch=destination)
    if plain:
        return PLAIN_FORCE_REASON
    return None


# --- the command ------------------------------------------------------------


def check_command(command, directory, depth=0):
    """The message that blocks this command (unwrapping shell -c, eval and code heredocs), or None."""
    if depth > MAX_SHELL_DEPTH:
        return None
    for chunk, is_subshell in iter_command_chunks(command):
        if is_subshell:
            message = check_command(chunk, directory, depth + 1)
            if message:
                return message
            continue
        for segment in split_segments_no_heredoc(chunk):
            tokens = strip_prefixes(segment)
            if not tokens:
                continue
            name = os.path.basename(tokens[0])
            if name == "cd":
                # cd <path>; a bare cd, `cd -` or an unresolved variable leaves the directory as it was.
                if len(tokens) > 1 and tokens[1] != "-" and "$" not in tokens[1]:
                    directory = str(POLICY.resolve(tokens[1], directory))
                continue
            if name in SHELLS:
                inner = shell_c_command(tokens)
                message = check_command(inner, directory, depth + 1) if inner else None
            elif name == "eval" and len(tokens) > 1:
                message = check_command(" ".join(tokens[1:]), directory, depth + 1)
            elif name == "gh" and tokens[1:3] == ["pr", "merge"]:
                message = merge_violation(tokens[3:], directory)
            elif name == "gh" and tokens[1:2] == ["api"] and any(API_MERGE.search(t) for t in tokens[2:]):
                message = API_REASON
            elif name == "git":
                pushed = git_push_arguments(tokens, directory)
                message = push_violation(*pushed) if pushed else None
            else:
                message = None
            if message:
                return message
    return None


def violation(command, cwd):
    """The message that blocks this command, or None."""
    directory = str(POLICY.resolve(cwd or os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd(), "/"))
    return check_command(command, directory)


def reason_code(message):
    if not message:
        return "allow"
    if "merge with --rebase" in message:
        return "merge_not_rebase"
    if "merges without waiting" in message:
        return "merge_bypass_flag"
    if "never deleted" in message:
        return "merge_delete_branch"
    if "not every check" in message:
        return "checks_not_green"
    if "no checks are reported" in message:
        return "no_checks"
    if "could not read the PR" in message:
        return "lookup_failed"
    if "merge conflicts" in message:
        return "conflict"
    if "state is" in message and "not OPEN" in message:
        return "state_not_open"
    if "force-push to" in message:
        return "protected_force_push"
    if "plain force-push" in message:
        return "plain_force_push"
    if "REST API skips" in message:
        return "api_merge"
    return "block"


def run_check_merge_cli(argv):
    """Library CLI entry point for scripts/worker/merge-gate-lib.sh.

    Usage: merge-gate.py --check-merge [--cwd <dir>] -- <gh-pr-merge-args...>
    Prints headRefOid on stdout and exits 0 when allowed; prints the reason on stderr
    and exits 1 when blocked; exits 2 on usage error.
    """
    started = time.monotonic()
    cwd = os.getcwd()
    index = 0
    merge_tokens = None
    while index < len(argv):
        token = argv[index]
        if token == "--cwd":
            if index + 1 >= len(argv):
                print("merge-gate: --cwd requires a directory", file=sys.stderr)
                log_decision("merge-gate", "cli", "error", "usage_error", started)
                return 2
            cwd = argv[index + 1]
            index += 2
        elif token == "--":
            merge_tokens = argv[index + 1:]
            break
        else:
            merge_tokens = argv[index:]
            break
    if not merge_tokens:
        print("merge-gate: --check-merge requires gh pr merge arguments", file=sys.stderr)
        log_decision("merge-gate", "cli", "error", "usage_error", started)
        return 2
    message, sha = check_merge_gate(merge_tokens, cwd)
    if message is not None:
        print(message, file=sys.stderr)
        log_decision("merge-gate", "cli", "block", reason_code(message), started)
        return 1
    if sha:
        print(sha)
    log_decision("merge-gate", "cli", "allow", "allow", started)
    return 0


def main():
    started = time.monotonic()
    if len(sys.argv) > 1 and sys.argv[1] == "--check-merge":
        return run_check_merge_cli(sys.argv[2:])
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError) as error:
        print(f"Blocked by merge-gate: could not parse hook input ({error})", file=sys.stderr)
        log_decision("merge-gate", "unknown", "error", "parse_error", started)
        return 2
    if not isinstance(payload, dict) or payload.get("tool_name") != "Bash":
        log_decision("merge-gate", str(payload.get("tool_name", "unknown")) if isinstance(payload, dict) else "unknown", "allow", "not_applicable", started)
        return 0
    tool = str(payload.get("tool_name", "unknown"))
    tool_input = payload.get("tool_input")
    command = tool_input.get("command") if isinstance(tool_input, dict) else None
    if not isinstance(command, str) or not command.strip():
        log_decision("merge-gate", tool, "allow", "not_applicable", started)
        return 0

    try:
        message = violation(command, payload.get("cwd"))
    except ValueError:
        log_decision("merge-gate", tool, "allow", "unparseable_allow", started)
        return 0  # a command this cannot parse is allowed
    if message is None:
        log_decision("merge-gate", tool, "allow", "allow", started)
        return 0
    print(message, file=sys.stderr)
    log_decision("merge-gate", tool, "block", reason_code(message), started)
    return 2


def guarded_main():
    """main(), with a crash inside the guard blocking the call (exit 2), never exit 1."""
    try:
        return main()
    except Exception as error:  # a guard bug must fail closed, never open
        print(f"Blocked by merge-gate: internal error ({type(error).__name__}: {error})", file=sys.stderr)
        try:
            log_decision("merge-gate", "unknown", "error", "internal_error", time.monotonic())
        except Exception:
            pass
        return 2


if __name__ == "__main__":
    sys.exit(guarded_main())
