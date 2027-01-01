# agent-guardrails

Call sign: **aegis**.

Guards for coding agents. Each one is a small hook that reads a tool call as JSON on stdin and refuses it, with the reason, before it runs: a write into a deploy copy, a deploy nobody approved, a merge on a red head, a secret printed into the transcript. They are plain Python and bash, with no service to run and nothing to deploy.

They were cut out of the author's agent configuration repo, where they run on every session. They fit any harness that can run a command before a tool call and block on exit code 2 (Claude Code's `PreToolUse` hooks; `hooks/agy-hook-adapter.py` translates the same guards for Antigravity).

## What is here

| Guard | Event | What it stops |
|---|---|---|
| `hooks/worktree-policy.py` | write or shell | Edits and git commands that change a deploy copy under `~/repos`. A deploy copy may switch to `main` only when `origin/deploy` holds every commit on `main` (fails closed if `origin/deploy` is missing). Work happens in a worktree under `~/.t3/worktrees/<repo>/`. |
| `hooks/deploy-gate.py` | shell, edit, MCP | Anything that changes production (a push to `deploy`, `promote`, `deploy.sh`, `wrangler`, `supabase`, production SQL) unless a person approves that exact command. Install it as a read-only copy with `scripts/install-deploy-gate.sh`; see [Install the deploy gate](#install-the-deploy-gate). |
| `hooks/merge-gate.py` | shell | `gh pr merge` without `--rebase`, on a head with a failing, running or missing check, with `--admin` or `--auto`; and a force-push to `main` or `deploy`. [Why](docs/instructions/merge-gate.md). |
| `hooks/issue-close-guard.py` | shell, MCP | A worker closing an issue, or writing a closing keyword into a commit, PR title or PR body. |
| `hooks/one-repo-guard.py` | shell | A worker's `git commit` or `git push` in any repo but its own. |
| `hooks/secret-shape-guard.py` | shell, read | Commands that print a secret: `env`, `printenv`, `cat .env`, `bw get`, `curl -u user:password`, `bws` values printed or passed with `--access-token`, `cat ~/.bws_token`, bare `private-value.sh KEY`, `bws run -- printenv`. |
| `hooks/body-scan-guard.py` | MCP | An issue or PR title or body, or a comment, that the scrub scan rejects (T3 Code's issue and PR tools). |
| `hooks/email-send-guard.py` | MCP | Sending or replying to email without asking first. |
| `hooks/agy-hook-adapter.py`, `hooks/agy-permissions-guard.py` | Antigravity | The adapter runs the guards above under Antigravity's `hooks.json`; the permissions guard ports the `deny` and `ask` rules. |
| `hooks/verify-claim.sh` | by hand | Checks an agent's "done": `pr`, `merged`, `tests`, `resolution`, `closed`, `pushed`. A claim counts once the check passes. |
| `scripts/scrub-scan.sh` | by hand, CI | [gitleaks](https://github.com/gitleaks/gitleaks) plus personal-data rules (`scripts/public-safe.gitleaks.toml`): addresses, hostnames, emails, phone numbers, cloud ids, and captured device data (Windows machine accounts, print or scan job titles that carry a document file name, fixture files named real or captured), machine names in UNC paths and `.local` hosts, home-directory paths with a real account name (slash, underscore-, dash- and URL-encoded; `user`, `you`, `example` and `runner` pass), household tariffs named with a supplier, street addresses in test fixtures, quoted owner passages in decision records, and bare `#N` issue refs in comments. Prints no value. Also a pre-push hook (`--install-hook`). |
| `scripts/scrub-body-scan.sh`, `scripts/gh-safe-post.sh` | CI, by hand | The same scan on issue, PR and comment bodies, before and after they post. |
| `scripts/anti-slop-*.sh`, `tools/anti-slop/` | CI | A pinned copy of the [anti-slop](https://github.com/dmmulroy/anti-slop) oxlint rules, a sync script, and a drift check across the repos that vendor it. [Notes](docs/reference/anti-slop.md). |

[docs/instructions/fail-closed-hooks.md](docs/instructions/fail-closed-hooks.md) says which guards must block when they crash, and why.

## Try it

Linux and WSL2 (Ubuntu 24.04 tested) are the clean-machine targets. The guards need `bash`, `git`, `python3` (written and tested on 3.12), `jq`, [`gitleaks`](https://github.com/gitleaks/gitleaks) and [`bats`](https://github.com/bats-core/bats-core). `gh` is used by the merge, close and one-repo guards at run time; the tests use a stand-in.

On a bare Ubuntu or WSL2 machine, one command installs `git`, clones the repo and runs the installer:

```bash
sudo=""; [ "$(id -u)" -eq 0 ] || sudo=sudo; $sudo apt-get update && $sudo apt-get install --yes --no-install-recommends git ca-certificates && git clone https://github.com/deanjstone/agent-guardrails.git && bash agent-guardrails/scripts/install.sh
```

If `git` is already installed, clone and run the one install command:

```bash
git clone https://github.com/deanjstone/agent-guardrails.git
cd agent-guardrails
bash scripts/install.sh
```

`scripts/install.sh` installs `python3`, `jq`, `bats`, `curl`, `ca-certificates`, `gh` where apt has it, and the pinned `gitleaks` onto `PATH`. Then run the tests:

```bash
cd agent-guardrails
bats --jobs 1 tests
```

From clone to green tests takes about three minutes on Ubuntu 24.04.

Run a guard by hand. A refusal prints the reason and exits 2; an allowed call prints nothing and exits 0:

```bash
echo '{"tool_name":"Bash","tool_input":{"command":"printenv"}}' | python3 hooks/secret-shape-guard.py
echo "exit=$?"
```

## Use it

Register a guard in Claude Code's `settings.json` with the absolute path to its file. `onFailure: block` makes a crashed guard refuse, which is what a guard should do:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          { "type": "command", "command": "/usr/bin/python3 /path/to/agent-guardrails/hooks/merge-gate.py", "timeout": 30, "onFailure": "block" }
        ]
      },
      {
        "matcher": "Bash|PowerShell|Read",
        "hooks": [
          { "type": "command", "command": "/usr/bin/python3 /path/to/agent-guardrails/hooks/secret-shape-guard.py", "timeout": 10, "onFailure": "block" }
        ]
      }
    ]
  }
}
```

The docstring at the top of each guard names the event and matcher it expects. Keep the deploy gate's registered path out of any checkout: install it with `scripts/install-deploy-gate.sh` and register the installed copy, so a merge cannot change the gate.

## Install the deploy gate

The deploy gate is installed as a read-only copy outside every checkout, so a merge or a repo sync cannot change the gate that guards production.

1. `bash scripts/install-deploy-gate.sh --dry-run` says what it would write.
2. `bash scripts/install-deploy-gate.sh` writes `~/.local/lib/argus-deploy-gate/deploy-gate.py` (mode 0444). Installing or changing the gate is itself a gated deploy, so the gate asks before it runs.
3. `bash scripts/install-deploy-gate.sh --check` exits 1 when the copy is missing or stale. Run step 2 again after any change to `hooks/deploy-gate.py`.
4. Register the **copy**, never a path inside a checkout, once it exists (a registered hook whose file is missing blocks every call):

   ```json
   { "matcher": "Bash|Edit|Write|MultiEdit|NotebookEdit|mcp__.*",
     "hooks": [ { "type": "command", "command": "/usr/bin/python3 ~/.local/lib/argus-deploy-gate/deploy-gate.py", "timeout": 15, "onFailure": "block" } ] }
   ```

5. Check it fires, from a new session in default permission mode, in a scratch repo whose `deploy` push is harmless: ask the agent to run `git push origin HEAD:deploy`. An approval prompt naming `deploy-gate` must appear; deny it. In any other permission mode the gate denies the call without a prompt.

Settings are environment variables, all optional; [.env.example](.env.example) lists them with their defaults. `merge-gate.py` has no `--merge` exception unless `MERGE_GATE_MERGE_COMMIT_REPO` names one, and the anti-slop drift check reads its consumers from `ANTI_SLOP_CONSUMERS`. Nothing here reads a secret or calls a service other than `gh`.

## Decision log

Each guard appends one JSON line per decision to `~/.argus/logs/guard-decisions.jsonl` (override with `ARGUS_HOOK_LOG`). The line holds fixed fields only: `ts` (UTC), `hook`, `tool` (or event), `decision` (`allow`, `block`, or `error`), `reason` (a fixed code) and `duration_ms`. Command text, file contents, environment values and secret-shaped input are never logged. A logging failure never changes the guard's decision.

The log rotates at 5 MB and keeps three files (`guard-decisions.jsonl`, `.1`, `.2`, `.3`).

Summarise a window with:

```bash
python3 scripts/hook-log-summary --since 24h
```

It prints counts per hook and decision, then every `error` line.

## Standalone limits

Two files these scripts used in the repo they came from are not here, and both are optional:

- `hooks/gh-loop-env.sh` points the agent loop's own `gh` calls at a second token. `verify-claim.sh` loads it when it sits next to the script and runs with your `gh` login otherwise.
- `hooks/waivers-lib.sh` reads the owner's waivers for a red CI run. Without it `verify-claim.sh pushed` has no waivers, so a red run fails.

## Layout

- `hooks/`: the guards and `verify-claim.sh`.
- `scripts/`: the scans, the tools and deploy-gate installers and the anti-slop tools.
- `tools/anti-slop/`: the canonical rules and their manifest.
- `tests/`: bats tests for every guard and script, with a throwaway `$HOME` per test.
- `docs/`: the rationale for the merge gate and the fail-closed rule, the deploy gate diagram and the anti-slop notes.

## Licence

Apache-2.0. See [LICENSE](LICENSE).
