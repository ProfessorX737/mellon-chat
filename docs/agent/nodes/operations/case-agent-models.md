---
{
  "schema_version": 1,
  "id": "operations.case-agent-models",
  "title": "CASE OpenClaw configuration",
  "kind": "operations-contract",
  "summary": "Owns safe, complete configuration upgrades and non-mutating verification for the OpenClaw CASE runtime.",
  "match": {
    "phrases": [
      "CASE model override",
      "CASE configuration",
      "case-agent",
      "upgrade CASE"
    ],
    "paths": [],
    "symbols": [
      "CODEX_PROXY_MODELS",
      "case-agent",
      "modelOverride",
      "providerOverride"
    ]
  },
  "edges": {
    "related": [
      "ai.model-switching",
      "architecture.matrix-free-v2"
    ]
  },
  "evidence": {
    "code": [],
    "tests": [],
    "docs": []
  },
  "audience": "repository-default",
  "volatility": "operational"
}
---

# Daniel CASE model configuration

## Applicability

This repository-adjacent operations contract applies to Daniel's OpenClaw
`case-agent` (CASE), workspace `/Users/xavier/.openclaw/workspace-case`, and
Matrix account label `case`.

## Invariants

As last verified on July 18, 2026, CASE primary, sub-agent, heartbeat, and
stored-session overrides used `openai/gpt-5.6-sol`; Claude was the per-agent
fallback. Treat that version as a checked snapshot to verify, not an eternal
latest-model claim.

A model upgrade must cover every inheritance surface together:

- `models.providers.openai` and `agents.defaults.models`;
- CASE `model`, `subagents.model`, and `heartbeat.model`;
- existing CASE session `modelOverride` and `providerOverride`;
- `CODEX_PROXY_MODELS` in
  `/Users/xavier/Library/LaunchAgents/ai.openclaw.openai-codex-api-proxy.plist`.

Changing a launchd plist followed only by `kickstart` does not reload its
environment. Reload with `bootout` plus `bootstrap`.

## Safe verification

Verify `/v1/models`, `openclaw models status --agent case-agent`, provider/model
metadata from a live response, and `openclaw status --deep` Matrix health.

## Pitfall

`openclaw agent --agent case-agent --session-id ...` still uses
`agent:case-agent:main` and appends to Daniel's real main transcript. Prefer
non-mutating checks. If an explicitly authorized live probe is unavoidable,
remove only its exact records and restore prior session metadata.
