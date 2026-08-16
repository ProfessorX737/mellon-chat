---
{
  "schema_version": 1,
  "id": "policy.context-graph",
  "title": "Repository context graph",
  "kind": "policy-contract",
  "summary": "Owns how durable agent guidance is retrieved, changed, indexed, and impact-reviewed.",
  "match": {
    "phrases": [
      "agent context graph",
      "change agent guidance",
      "consolidate agent context",
      "remember a repository fact",
      "update agent instructions"
    ],
    "paths": [
      ".agents/skills/context-maintenance/**",
      ".github/workflows/agent_context.yaml",
      "AGENTS.md",
      "docs/agent/**",
      "scripts/agent_context*.mjs"
    ],
    "symbols": [
      "buildImpact",
      "buildPack",
      "runCheck"
    ]
  },
  "edges": {
    "requires": [
      "skill:context-maintenance"
    ],
    "related": [
      "development.flutter-conventions"
    ]
  },
  "evidence": {
    "code": [
      "scripts/agent_context.mjs"
    ],
    "tests": [
      "scripts/agent_context_test.mjs"
    ],
    "docs": [
      "AGENTS.md",
      "docs/agent/audience-policy.json",
      "docs/agent/context-cases.json"
    ]
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Repository context graph

## Applicability

Apply this contract whenever repository memory, agent instructions, routing
metadata, context nodes, project skills, generated context indexes, or context
CI changes.

## Invariants

- Context has four explicit layers:
  1. the compact, always-loaded router for universal obligations;
  2. query/path-routed durable contract nodes;
  3. graph-addressable skills for repeatable procedures; and
  4. task-local evidence from code, tests, closer docs, and live inspection,
     which is read when needed and is not automatically promoted to memory.
- `AGENTS.md` is the compact always-loaded router. It owns only universal
  repository rules and retrieval/maintenance obligations.
- `docs/agent/nodes/` is the canonical owner for durable, non-obvious,
  actionable repository contracts.
- `.agents/skills/` owns reusable procedures. A node that mandates a procedure
  uses a hard edge to `skill:<name>` instead of copying the workflow.
- `requires`, `governed_by`, and `derived_from` are hard transitive edges. Their
  combined node subgraph remains acyclic.
- `related` is optional discovery, never a concealed prerequisite.
- `docs/agent/INDEX.md` and `docs/agent/graph.json` are generated artifacts and
  are never edited by hand.
- `docs/agent/audience-policy.json` is the hand-authored allowlist for node,
  skill, and generated-metadata audiences. Every node declares an opaque
  audience ID; validation rejects missing or disallowed audiences.
- A single task may use repeated `--query` arguments for independent concerns.
  Each query is scored and bounded independently. `DIRECT` is a strong routing
  owner; `CANDIDATE` is a weaker optional lead. Hard dependencies are never
  truncated by the direct-match budget.
- Repository-relative POSIX paths and stable IDs survive file moves.

## Safe change path

Use the `context-maintenance` skill. Search for the existing canonical owner
before adding prose, preserve uncertainty explicitly, update representative
routing cases when triggers or edges change, and use explicit changed paths for
reverse-impact review. Classify each candidate source as one of:

- canonical node prose when it meets the durable-memory and audience threshold;
- a `LINK` to an authoritative document;
- a narrow summary whose details remain in the authoritative source;
- `RAW_ONLY` task evidence that must be retrieved directly; or
- intentionally excluded transient, duplicated, stale, private, or
  audience-incompatible material.

Never promote a source merely because it is available. Inspect generated
metadata as a disclosure surface: IDs, titles, summaries, triggers, source
paths, skill descriptions, and evidence paths must be safe for the generated
artifact audience.

## Pitfalls

Do not turn product documentation, incident diaries, current task status,
secret/private material, personal identifiers, or exhaustive file maps into
graph memory. Do not copy restricted source detail into a broader audience
node. Compactness is not permission to delete a rule without classifying its
destination.

## Verification

Regenerate the indexes, run `check` and the standard-library tests, inspect
`audit`, exercise realistic query- and path-routed packs, and review explicit
impact output—including unowned paths—for every changed guidance or graph
implementation path. Review generated metadata for audience-safe disclosure.
