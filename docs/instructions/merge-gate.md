---
summary: Why a hook gates gh pr merge and force-pushes, what it checks, what it deliberately does not, and how it fails.
read_when:
  - Asking why a gh pr merge or a git push --force was blocked
  - Changing hooks/merge-gate.py or the merge or force-push rules in common/git.md
  - Adding server-side branch protection or required checks to a repo
---

# Merge gate: rationale

Owner decision, 27 Nov 2026 (06:43 AEDT): work is built on a branch with small commits pushed regularly, opened as a PR, and merged to main by rebase once its checks are green.

A repo with no server-side branch protection or required checks has nothing on GitHub that stops a red PR merging, or a force-push to `main`. `hooks/merge-gate.py` is that gate for any such repo, a Bash PreToolUse hook in every session. It is a client-side check on the agent's own commands, so where a repo can enforce protection on the server, do that as well.

## What it checks

- **`gh pr merge --help`** (or `-h`, or a help flag anywhere in the command) is read-only: gh prints its usage and merges nothing, so the hook allows it without a PR lookup.
- **`gh pr merge`** needs `--rebase` (or `--merge` without `--delete-branch`, only for the one repo and head branch set in `MERGE_GATE_MERGE_COMMIT_REPO` and `MERGE_GATE_MERGE_COMMIT_BRANCH`; with no repo set there is no such exception) and a green head. It reads `gh pr view --json headRefOid,headRefName,url,isCrossRepository,statusCheckRollup,mergeable,mergeStateStatus,state`, the latest run of each check on the head commit. A check run is green only when `COMPLETED` with conclusion `SUCCESS` or `SKIPPED`; a commit status only when `SUCCESS`. Queued, waiting, in-progress, neutral, cancelled, timed-out and action-required all block. One exception: a cancelled run is settled when a later run of the same workflow and check name on the head commit concluded `SUCCESS` (a concurrency group cancels the earlier runs when Renovate opens a PR and then edits its body within a second). A cancel with no later success, or with no timestamps to order it, still blocks.
- **No checks at all blocks.** A PR whose checks have not registered yet is not green, and the rollup is empty in that window. A repo with no CI at all cannot merge through a worker: that is an owner decision, not a gate to relax.
- **`--admin` and `--auto` block.** `--admin` ignores checks. `--auto` waits only for required checks; a repo with none merges at once.
- **`gh api .../pulls/N/merge` blocks**, the REST route to the same merge.
- **A force-push to `main` or `deploy` blocks**, whatever the flag (`--force`, `-f`, `--force-with-lease`, `--force-if-includes`, `+refspec`). The branch is the refspec destination (`HEAD:main`, `refs/heads/main`), or the current branch when no refspec is given. `--all` and `--mirror` with a force block. A bad commit on `main` is fixed by a revert and a new PR, and `deploy` moves only on the owner's promotion.
- **A plain force to any other branch blocks** (`--force`, `-f`, `+refspec`): the git rule is `--force-with-lease` only, on your own PR branch after a rebase. `--force-with-lease` to any other branch is allowed.
- **Shell wrappers and code heredocs are unwrapped**: commands inside `bash -c`, `sh -c`, `zsh -c`, `eval`, or a heredoc fed to a shell go through the same merge and push checks, while heredocs fed to data commands (`cat`, `gh`, `--body-file -`, etc.) are skipped.

## What it does not cover

- A merge through another tool than Bash (an MCP `pull_request_merge`, the web UI) never reaches a Bash hook.
- A push to another repo is `one-repo-guard`'s (see the top of `hooks/one-repo-guard.py`).
- The head can move between the check read and the merge. `--match-head-commit` closes it, and a hook cannot add a flag, so a worker that wants it passes it.
- Like the other guards it is a guard against mistakes, not a sandbox: a command it cannot parse is allowed.

## Failure

It fails closed ([fail-closed-hooks.md](fail-closed-hooks.md)): a `gh` that fails, times out or returns an unreadable PR blocks the merge, as does a crash in the hook. On Windows the hook runs through `wsl.exe`, so a Windows path as the working directory is not usable there and a bare `gh pr merge` (no PR argument) cannot be looked up: name the PR.
