---
{
  "schema_version": 1,
  "id": "policy.git-workflow",
  "title": "Main-only Git workflow",
  "kind": "policy-contract",
  "summary": "Owns the default requirement to perform Mellon Chat work directly in the primary checkout on main.",
  "match": {
    "phrases": [
      "work directly on main",
      "do not use branches",
      "do not use worktrees",
      "main only git workflow",
      "avoid Codex branches"
    ],
    "paths": [],
    "symbols": []
  },
  "edges": {
    "related": [
      "policy.context-graph",
      "release.web-deployment"
    ]
  },
  "evidence": {
    "code": [],
    "tests": [],
    "docs": [
      "AGENTS.md"
    ]
  },
  "audience": "repository-default",
  "volatility": "durable"
}
---

# Main-only Git workflow

## Applicability

Apply this contract to repository-changing Mellon Chat work, including commits,
builds, and deployments. Read-only inspection may examine any ref when needed.

## Invariants

- The default working location is the primary checkout at
  `/Users/xavier/mellon-chat` on `main`.
- Do not create or switch to a task branch, Codex-prefixed branch, or additional
  worktree unless Xavier explicitly requests branch or worktree isolation.
- Preserve existing changes found on another branch or worktree and consolidate
  them onto `main`; do not discard, reset, stash, or silently leave the active
  implementation stranded elsewhere.
- When a build or deployment represents current repository work, build it from
  `main`. Its source manifest must report `main` and a clean tree unless Xavier
  explicitly authorizes a different provenance.
- A user-requested pull request, isolated experiment, or release branch is an
  explicit exception for that task only; return to the `main` default afterward.

## Safe change path

Before changing Git state, inspect `git status --short`, `git worktree list`,
branch ancestry, and every dirty checkout. Integrate by fast-forward, merge, or
intentional cherry-pick as appropriate, verify the combined result on `main`,
and keep old refs or worktrees until their unique changes are safely present on
`main`. Ask before deleting a non-generated worktree or branch when cleanup was
not explicitly requested.

## Pitfalls

Do not equate the directory name with the checked-out branch. Do not deploy an
uncommitted side-worktree build and describe it as main. Do not force-update
`main`, rewrite shared history, or remove recovery refs merely to make the
branch list look tidy.

## Verification

Require `git branch --show-current` to report `main`, confirm all intended files
and commits are reachable from `main`, and review every remaining dirty
worktree. For a deployment, match its served build manifest to a clean `main`
commit while retaining the previous verified release as rollback.
