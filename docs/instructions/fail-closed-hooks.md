---
summary: Why every PreToolUse guard sets onFailure block with a timeout, what each guard's exit codes mean.
read_when:
  - Adding or changing a PreToolUse hook in any envs/*/settings.json
  - A guard crashed, timed out or blocked every call after a settings sync
---

# Fail-closed guards — rationale

Decided by the owner on 20 Nov 2026 (20:20 AEDT). Claude Code's default is that a hook which fails lets the action through. The four PreToolUse guards exist to block things, so a guard that crashed or hung allowed exactly what it was there to stop.

## What the harness does

Source: [Claude Code hooks, "Block the action when a hook fails"](https://code.claude.com/docs/en/hooks#block-the-action-when-a-hook-fails) (read 21 Nov 2026; `onFailure` needs Claude Code 2.1.295 or later).

- `"onFailure": "block"` sits on the command hook object, next to `type`, `command` and `timeout`.
- With it set, these count as a failure and block the tool call: the hook cannot start, it reaches its `timeout`, it exits with any code other than 0 or 2, or it prints JSON that does not parse. A hook that exits 2 blocks either way.
- Without it, exit 1, a timeout and a crash are non-blocking errors. A missing script is the one case that was already closed: `python3 <missing file>` exits 2.
- The default hook `timeout` is 600 seconds, so a hung guard stalled the call for ten minutes and then let it through.

Checked on the installed 2.1.329 on 21 Nov 2026 (07:27 AEDT), with a throwaway `--settings` file and a hook of `/bin/sh -c 'exit 1'` on `Bash`: with `onFailure: "block"` the call was refused (`failed; blocking because onFailure is "block"`); without it the command ran. T3 starts the same `claude` binary (the fnm alias), so its sessions read the same settings and honour the key.

## What each guard does now

| Guard | Exit codes | Timeout (Linux, WSL2) | Timeout (Windows, via `wsl.exe`) | Slowest path |
| --- | --- | --- | --- | --- |
| `worktree-policy.py guard` | 2 block; 0 allow or `ask` JSON; unreadable input or a crash now 2 | 15 s | not registered | `git ls-files` per `rm` target, no timeout of its own, so the hook timeout bounds it |
| `secret-shape-guard.py` | 2 block; 0 allow; unreadable input or a crash now 2 | 10 s | 30 s | regex only |
| `issue-close-guard.py` | 2 block; 0 allow; unreadable input or a crash now 2 | 45 s | 60 s | up to three `git log` calls at 10 s each |
| `one-repo-guard.py` | 2 block; 0 allow; unreadable input or a crash now 2 | 30 s | not registered | one `gh issue view` at 15 s, only on a `sweep` opt-in |
| `merge-gate.py` | 2 block; 0 allow; unreadable input or a crash now 2 | 30 s | 60 s | one `gh pr view` at 20 s on a `gh pr merge`; one `git symbolic-ref` at 10 s on a force-push with no refspec |
| `deploy-gate.py` | always 0 with a `deny` or `ask` JSON; already denied on unreadable input and any internal error | 15 s | 30 s | one `git symbolic-ref` at 3 s |

Two layers, on purpose. The scripts exit 2 on their own bug, so a guard is closed even under a Claude Code that ignores `onFailure`. The `onFailure` key then covers what a script cannot report about itself: a missing or non-executable `python3`, a timeout, a killed process.

`WorktreeCreate` and `WorktreeRemove` do not set `onFailure`: any non-zero exit already fails those events.

## What this costs

A broken `python3`, or on Windows a `wsl.exe` that cannot start the distro, now blocks every call a guard matches. The `deploy-gate.py` matcher covers `Bash`, `Edit`, `Write` and every `mcp__` tool, so such a session cannot edit its own settings. Fix it from outside Claude Code (an editor, or `sync-settings.sh` from another shell). That is the intended trade: a guard that cannot run is not a guard.

A new PreToolUse hook must set `onFailure` and a `timeout`; the repo that registers the hooks should fail its tests otherwise.
