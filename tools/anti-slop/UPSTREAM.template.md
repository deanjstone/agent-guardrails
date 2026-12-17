# Vendored anti-slop (9-rule subset)

Source: [dmmulroy/anti-slop](https://github.com/dmmulroy/anti-slop), commit `@@SHA@@` (plugin @@PLUGIN_VERSION@@). Upstream has no npm package and says to vendor.

Licence: MIT, Copyright (c) 2026 Dillon Mulroy. `LICENSE` is retained verbatim.

Copied files (from `src/`, byte-identical to upstream):

- `rules/no-chained-type-assertions.ts`
- `rules/no-conditional-empty-object-spread.ts`
- `rules/no-module-mocking.ts`
- `rules/no-object-parameters.ts`
- `rules/no-reduce-accumulator-copy.ts`
- `rules/no-reflect-apply.ts`
- `rules/no-reflect-get.ts`
- `rules/no-unknown-type-aliases.ts`
- `rules/no-widen-then-assert.ts`
- `shared/array-method.ts`, `shared/function-parameters.ts`, `shared/lexical-type-parameters.ts`, `shared/reflect-method.ts`, `shared/scope.ts`, `shared/type-alias-resolution.ts`

## Local adaptations

- `index.ts` is trimmed to register only these four rules; upstream registers 18. The other 14 rules and `effect/`, `vendor/eslint-stylistic/` are not vendored.

## Runtime dependency

`@oxlint/plugins`, root devDependency, pinned to the same version as `oxlint`.

## Updating

Do not edit these files here. The canonical copy is `tools/anti-slop/` in agent-guardrails; run its `scripts/anti-slop-sync.sh <this-worktree>` to bring this directory up to date. agent-guardrails' CI (Anti-slop drift) fails when this copy differs from the canonical one. How to bump: agent-guardrails `docs/reference/anti-slop.md`.

## Wiring

TODO: say which config loads this plugin, at what level each rule runs, and what ignores this directory.
