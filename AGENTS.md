# Mellon Chat agent router

## Purpose

This file is the small always-loaded entrypoint for repository work. Detailed,
durable contracts live in `docs/agent/nodes/`; reusable procedures live in
`.agents/skills/`. Do not add runbooks, status snapshots, incident diaries, or
long file maps here.

## Required context retrieval

Before repository-specific diagnosis, review, planning, or implementation:

1. Reduce the request to concise user-facing surface, operation, and domain
   terms. Do not include secrets or private identifiers. Keep independent
   concerns separate.
2. Retrieve the minimum context pack:

   ```sh
   node scripts/agent_context.mjs pack \
     --query "<surface>" \
     --query "<operation or domain>" \
     --path <likely/repository/file>
   ```

3. Repeat `--query` for each independent concern and `--path` for every likely
   file. Each query is routed independently. Rerun after discovering the actual
   files because path routing may reveal contracts that wording misses.
4. Read every `DIRECT` non-skill source and its hard dependencies completely
   and use every required skill. `CANDIDATE` and `RELATED` branches are optional
   review leads; follow their hard dependencies if you use them.
5. In the first progress update, name the selected node and skill IDs.

Retrieval is a minimum context set, not permission to ignore code, tests,
closer scoped instructions, authoritative docs, or contradictory evidence. If
the CLI cannot run, fall back to:

```sh
rg -n "<task terms>" docs/agent/INDEX.md docs/agent/nodes .agents/skills
```

## Context maintenance

Use the `context-maintenance` skill when asked to remember a repository fact,
change agent guidance, consolidate context, or when verified implementation
changes a documented contract.

Durable knowledge is verified, reusable, non-obvious, actionable, costly or
risky to forget, and not already canonically owned elsewhere. Keep temporary
status, one-off debugging details, secrets, and implementation diaries out of
the graph.

Use four layers deliberately: this universal router, routed durable nodes,
graph-addressable procedural skills, and task-local evidence from code, tests,
closer docs, or live inspection. Promote a source only when it meets the
durable-memory threshold and the allowlist in
`docs/agent/audience-policy.json`; otherwise link, narrowly summarize, keep it
raw-only, or exclude it with a rationale. Treat generated index/graph metadata
as a disclosure surface.

After behavioral or guidance changes, run explicit-path reverse impact:

```sh
node scripts/agent_context.mjs impact \
  --path path/changed-one \
  --path path/changed-two
```

Use `--changed` only when intentionally reviewing the entire dirty worktree.
After node or skill changes, run:

```sh
node scripts/agent_context.mjs index
node scripts/agent_context.mjs check
node scripts/agent_context_test.mjs
```

Never hand-edit generated `docs/agent/INDEX.md` or
`docs/agent/graph.json`.

## Project skills

Project skills are discovered from `.agents/skills/<name>/SKILL.md`. This
repository does not use a mirrored `.claude/skills` convention; do not invent
one. Skills own repeatable procedures. Graph nodes own durable domain,
architecture, policy, surface, operations, and verification contracts, and
link to required skills with typed edges.

## Git workflow

Work in the primary checkout on `main` by default. Do not create or switch to a
task branch or additional worktree unless Xavier explicitly requests that
isolation. If work already exists elsewhere, preserve it and consolidate it
onto `main` before continuing or deploying. Apply the detailed contract in
`policy.git-workflow`.

## Repository-wide safety

- Start by reading `git status --short`. Treat every existing modification and
  untracked file as user-owned; preserve it and avoid unrelated edits.
- Do not use destructive reset, checkout, stash, cleanup, or broad rewrite
  commands. Inspect exact targets before deleting generated material, and ask
  before removing or moving anything non-generated.
- Never print, move, encode, commit, or record credentials, tokens, recovery
  material, private account identifiers, Keychain values, signing secrets, or
  browser session data. Refer to secret locations only by path or environment
  variable. Use temporary mode-`0600` files when an authorized test needs a
  secret.
- Coordinate Flutter commands that share `.dart_tool` or generated outputs.
  Preserve the human-facing web server during isolated verification.
- Do not edit generated source/artifacts unless their generator contract says
  to. Do not commit, push, publish, upload, or cross a store/deployment approval
  boundary unless the user requested and authorized it.
- Keep repository-specific behavior and evidence ahead of generic advice.
  Preserve uncertainty when code, tests, and guidance disagree.

## Completion contract

Before handoff:

- confirm retrieved context covers every file actually changed;
- run proportionate focused tests and every required verification skill;
- run explicit-path impact for changed behavior or guidance and review all hard
  reverse dependents and unowned paths;
- regenerate and check the graph after graph/router/skill changes;
- inspect the final diff for unrelated edits and generated determinism; and
- report selected context, changed files, validation, accepted audit findings,
  and remaining uncertainty.
