---
name: context-maintenance
description: Retrieve, add, update, validate, or consolidate this repository's context graph.
---

# Context maintenance

Maintain durable repository memory without turning the always-loaded router into
a knowledge dump or duplicating an existing owner.

## Retrieve the current contract

Start from a clean understanding of the task:

1. Inspect `git status --short` and preserve existing work.
2. Reduce the request to concise user-facing surface, operation, and domain
   terms without secrets.
3. Keep independent concerns independent and repeat `--query`:

   ```sh
   node scripts/agent_context.mjs pack \
     --query "<surface>" \
     --query "<operation or domain>" \
     --path <likely/repository/file>
   ```

4. Add each likely file with another `--path`. Rerun after discovering the
   actual files.
5. Read every `DIRECT` source and its hard dependencies completely and use
   every required skill. Treat `CANDIDATE` and `RELATED` branches as optional
   review leads; if you use one, follow its hard dependencies.
6. Inspect the implementation, tests, closer scoped instructions, and
   authoritative docs. Retrieval is a minimum context set, not a substitute for
   evidence.

If the CLI cannot run, search:

```sh
rg -n "<task terms>" docs/agent/INDEX.md docs/agent/nodes .agents/skills
```

## Decide whether a fact is durable

Add or update graph memory only when the fact is:

- verified;
- reusable across future tasks;
- non-obvious from the nearby code alone;
- actionable;
- costly or risky to forget; and
- not already canonically owned by code, tests, a skill, a closer instruction
  file, or authoritative documentation.

Keep current task status, one-off debugging detail, incident chronology,
finished implementation diaries, credentials, identifiers, tokens, private
content, and speculative conclusions out of the graph. Link authoritative
product/architecture/runbook docs instead of ingesting them wholesale.

When certainty is incomplete, record the scope and uncertainty explicitly.
Never promote a guess to a durable invariant.

## Classify sources and audiences

The repository uses four layers: the universal router, routed durable nodes,
graph-addressable procedural skills, and task-local evidence. Availability does
not make a source durable memory.

For every candidate source, choose deliberately:

- promote verified, reusable, non-obvious, actionable contract prose to its
  canonical node only when its audience is allowed;
- `LINK` to an authoritative document when it already owns the detail;
- keep a narrow durable summary when the source is too large or volatile;
- mark it `RAW_ONLY` in the migration ledger when agents must retrieve the
  source directly; or
- exclude transient, duplicated, stale, private, or audience-incompatible
  material with a rationale.

Read `docs/agent/audience-policy.json` before adding an audience. Audience IDs
are opaque routing/validation labels, not names of people or secret-bearing
descriptions. Do not expand the allowlist casually. Treat generated
`INDEX.md`/`graph.json` metadata as a disclosure surface: inspect titles,
summaries, phrases, symbols, paths, and skill descriptions for suitability at
the declared generated-artifact audience.

## Find the canonical owner

Before adding prose:

1. Search node IDs, titles, triggers, bodies, evidence, and skills.
2. Decide whether the change belongs in:
   - the compact router for a truly universal rule;
   - an existing node for a durable contract;
   - a skill for a reusable procedure;
   - a nested `AGENTS.md` for valuable directory-local scope;
   - an authoritative linked document; or
   - nowhere because it is transient, duplicated, or stale.
3. Keep one owner. Replace copied prose with links or typed edges.
4. Add a new node only for one coherent concern that has no existing owner.

## Author a node

Use JSON, not YAML, in Markdown frontmatter:

```markdown
---
{
  "schema_version": 1,
  "id": "domain.stable-concern-id",
  "title": "Human title",
  "kind": "surface-contract",
  "summary": "One routing sentence explaining what this node owns.",
  "match": {
    "phrases": ["realistic user wording"],
    "paths": ["lib/relevant/**"],
    "symbols": ["DurableEntryPoint"]
  },
  "edges": {
    "requires": ["domain.required-contract"],
    "governed_by": ["policy.controlling-rule"],
    "derived_from": ["architecture.authoritative-source"],
    "related": ["other.optional-concern"]
  },
  "evidence": {
    "code": ["lib/relevant/**"],
    "tests": ["test/relevant/**"],
    "docs": ["docs/authoritative.md"]
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Human title

State applicability, invariants, safe change path, pitfalls, and verification.
```

Keep IDs stable, lowercase, and domain-prefixed. Use realistic phrases, narrow
paths, durable symbols, and repository-relative POSIX paths. Evidence supports
the prose but never replaces it.

Use edges precisely:

- `requires`: another contract or `skill:<name>` needed to apply this safely;
- `governed_by`: a controlling policy/invariant;
- `derived_from`: an authoritative upstream contract;
- `related`: optional discovery only;
- `tested_by`: a verification relationship;
- `supersedes`: addressable replacement history;
- `conflicts_with`: an explicit unresolved or scope-dependent conflict.

`requires`, `governed_by`, and `derived_from` are hard and transitive. Keep
their combined node subgraph acyclic. Link mandated workflows as hard
`skill:<name>` edges; do not copy their steps into node bodies.

## Review reverse impact

After behavioral or guidance changes, pass explicit paths so a shared dirty
worktree cannot broaden the result:

```sh
node scripts/agent_context.mjs impact \
  --path path/changed-one \
  --path path/changed-two
```

Review every direct context owner and reverse hard dependent. RELATED results
are review candidates, not automatic rewrite instructions. Investigate every
unowned path; either add a justified narrow owner/evidence relationship or
record why no durable context owns it. Use `--changed` only when intentionally
reviewing the entire dirty worktree.

## Regenerate and validate

When a node, project skill, router, case, or context script changes:

1. Add/update a realistic case in `docs/agent/context-cases.json` if routing
   behavior changed. Protect both required retrieval and meaningful false
   positives.
2. Regenerate deterministic artifacts:

   ```sh
   node scripts/agent_context.mjs index
   ```

3. Validate and test:

   ```sh
   node scripts/agent_context.mjs check
   node scripts/agent_context_test.mjs
   node scripts/agent_context.mjs audit
   ```

4. Exercise representative `pack` calls with task wording and real file paths.
5. Run explicit-path impact on every changed graph/router/skill/script path.
6. Run `check` once more after corrections.

Never hand-edit `docs/agent/INDEX.md` or `docs/agent/graph.json`.

## Audit and consolidate

Treat isolated nodes, high fan-in, duplicate phrases, broad ownership globs,
oversized hard closures, and weak/noisy representative candidates as review
candidates. Do not mechanically merge nodes, rewrite every neighbor, narrow a
glob without checking ownership, or delete a rule because an audit reports it.
Re-check canonical ownership, task routing, audience, hard dependencies,
evidence, and cases first. Preserve deliberately scoped concerns when
consolidation would make retrieval broader or ownership ambiguous.
