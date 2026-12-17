---
summary: The canonical anti-slop oxlint copy in agent-guardrails, the sync script that writes it into a repo, the drift check that reads every consuming repo, and how to bump the pinned upstream commit.
read_when:
  - Bumping the pinned dmmulroy/anti-slop commit or editing a rule in the canonical copy
  - Adding a repo that vendors the anti-slop plugin, or removing one
  - The Anti-slop drift workflow is red, or a repo's tools/oxlint/anti-slop/ differs from the others
---

# Anti-slop canonical copy

The anti-slop oxlint subset (9 rules from [dmmulroy/anti-slop](https://github.com/dmmulroy/anti-slop); upstream has no npm package and says to vendor it) is vendored into each consuming repo at `tools/oxlint/anti-slop/`, because oxlint resolves `jsPlugins` relative to its config. agent-guardrails holds the canonical copy; the per-repo copies are written from it and checked against it.

## What lives where

| Path | What it is |
|---|---|
| `tools/anti-slop/manifest.json` | Upstream repo, pinned SHA and plugin version, the managed `files`, the allowed `local_files`, `tree_sha256`, and the `consumers` |
| `tools/anti-slop/canonical/` | The managed files, laid out as they sit in a consuming repo: `LICENSE`, `index.ts`, `rules/*.ts`, `shared/*.ts` |
| `tools/anti-slop/UPSTREAM.template.md` | The `UPSTREAM.md` a repo gets when it has none |
| `scripts/anti-slop-sync.sh` | Writes the canonical files into a repo checkout (`<repo-worktree>`), or rehashes the manifest (`--rehash`) |
| `scripts/anti-slop-check.sh` | Compares the canonical copy with the manifest, then reads each consumer through `gh api` (read-only) |
| `.github/workflows/anti-slop-drift.yml` | Runs the check on a push to main, daily (20:00 UTC) and by hand |
| `scripts/anti-slop-upstream-watch.sh`, `.github/workflows/anti-slop-upstream-watch.yml` | Weekly (Monday 08:00 AEDT) and by hand: compares upstream `main` HEAD with the manifest's pinned SHA and files one `chore: dmmulroy/anti-slop moved to <sha9>` issue (`wave:later`, `mode:afk`) per new SHA; `--dry-run` files nothing. Its token is `contents: read` plus `issues: write` |
| `tests/anti_slop.bats`, `tests/anti_slop_workflow.bats`, `tests/anti_slop_upstream_watch.bats` | The logic against fixture repos (one whose copy differs, one missing a file, one with a stray file, one unreadable) and the workflow wiring |

`tree_sha256` is the sha256 of the lines `<git blob sha> <path>` for the managed files, sorted by path. A consuming repo's blob shas come straight from the git trees API, so the check needs no file download: one tree read and one `UPSTREAM.md` read per repo.

## What is managed and what stays local

- **Managed** (byte-identical everywhere): the files in the manifest's `files`.
- **`UPSTREAM.md`** is each repo's own page: its Wiring section says how that repo loads the plugin. Sync creates it from the template when absent and otherwise only moves the pinned `commit \`<sha>\``. The check requires the pin to match the manifest.
- **`package.json`** (for a repo with nested workspaces) is allowed and never touched.
- Any other file in the directory fails the check; sync names it in a warning and leaves it.

## Running the check

```bash
bash scripts/anti-slop-check.sh                    # every consumer in ANTI_SLOP_CONSUMERS, else in the manifest
bash scripts/anti-slop-check.sh owner/repo         # one repo
bash scripts/anti-slop-check.sh --local            # only canonical vs manifest, no network
bash scripts/anti-slop-check.sh --allow-unreadable # a repo it cannot read is a warning, not a failure
```

It exits 1 on any difference and names the repo and file (`owner/repo: rules/x.ts differs from the canonical copy`). CI passes `--allow-unreadable` only while the `ANTI_SLOP_READ_TOKEN` secret is unset: the job token reads public repos only, so the private consumers need a read-only token (Contents: read on the consuming repos) stored as that repository secret. Real drift in a readable repo fails either way.

## Fixing drift

```bash
bash scripts/anti-slop-sync.sh <repo-worktree>
```

Run it in a worktree of the drifted repo, commit the result there as `chore: sync anti-slop from agent-guardrails@<sha>`, land it by that repo's flow, then re-run the check.

## Adding or removing a consuming repo

A repo that is archived leaves the list: nothing can be pushed to it, so its copy would show as drift for good.

Add the repo to the `ANTI_SLOP_CONSUMERS` repository variable (`owner/name` as the repo is reachable by `gh api`, one per line; the manifest's `consumers` list stays empty in a public checkout), run `scripts/anti-slop-sync.sh <worktree>` in the new repo, and land both.

## Bumping upstream

The weekly watch files the issue that starts this. When only docs changed upstream (its issue says nothing under `src/` changed), the vendored files stay byte-identical: set `upstream.sha` and run `--rehash`, then step 4 onwards.

1. Diff the new upstream revision against the pinned SHA, file by file: `gh api repos/dmmulroy/anti-slop/compare/<pinned-sha>...<new-sha>`, or clone it and `git diff <pinned-sha> <new-sha> -- src/rules/<rule>.ts src/shared/scope.ts`.
2. Port the change into `tools/anti-slop/canonical/` (the rule files and `shared/*.ts` stay byte-identical to upstream's `src/`; `index.ts` stays the trimmed nine-rule registration).
3. Set `upstream.sha` (and `plugin_version`) in the manifest, then `bash scripts/anti-slop-sync.sh --rehash`.
4. `bash scripts/anti-slop-check.sh --local`, then `bats tests`, and land in agent-guardrails. From then on the drift check is red for every consumer until step 5.
5. Run `bash scripts/anti-slop-sync.sh <repo-worktree>` in each consuming repo and land each the way that repo lands. Run its own lint after the sync: a rule change can add findings.
