# Official Codex source and reuse assessment

Research snapshot: 2026-07-20. Only official OpenAI repositories and
documentation were used.

## Pins inspected

| Source | Exact revision |
| --- | --- |
| `openai/codex` current main | `678157acaa819d5510adfe359abb5d0392cfe461` |
| Pinned stable Codex | `rust-v0.144.6`, commit `5d1fbf26c43abc65a203928b2e31561cb039e06d` |
| Initially installed alpha | `rust-v0.144.0-alpha.4`, commit `049586f41571e74b44c841868bca3a2233214a71` |
| `openai/codex-universal` | `47f4f0eb5337083e2f610db0d15558932cb4901d` |
| `openai/skills` | `49f948faa9258a0c61caceaf225e179651397431` |

The host pins the stable archive digest and generated protocol checksums in
`packages/mellon_protocol/generated/codex/0.144.6/metadata.json`.

## Reused Apache-2.0 components

- The released Codex CLI/app-server binary, invoked as a supervised local
  process.
- App-server's thread/turn/item engine, model/provider integration, persistence,
  command execution, file patches, approvals callback, and sandbox enforcement.
- Exact generated JSON Schema and TypeScript protocol bindings.
- TUI, Python SDK, TypeScript SDK, app-server client, transport, and protocol
  source as behavioral references only.
- Platform sandbox implementations indirectly through the pinned binary.

Relevant sources:

- [App-server README at the pin](https://github.com/openai/codex/blob/5d1fbf26c43abc65a203928b2e31561cb039e06d/codex-rs/app-server/README.md)
- [Protocol schema exporter](https://github.com/openai/codex/blob/5d1fbf26c43abc65a203928b2e31561cb039e06d/codex-rs/app-server-protocol/src/export.rs)
- [Python app-server SDK](https://github.com/openai/codex/blob/678157acaa819d5510adfe359abb5d0392cfe461/sdk/python/README.md)
- [TypeScript SDK](https://github.com/openai/codex/blob/678157acaa819d5510adfe359abb5d0392cfe461/sdk/typescript/README.md)
- [Sandbox source](https://github.com/openai/codex/tree/678157acaa819d5510adfe359abb5d0392cfe461/codex-rs/sandboxing)
- [Official app-server docs](https://learn.chatgpt.com/docs/app-server)
- [Official sandbox docs](https://learn.chatgpt.com/docs/sandboxing)

The nonexperimental app-server surface is the adapter baseline. Experimental
methods are not remote Mellon commands. Mellon specifically refuses the
unsandboxed `thread/shellCommand`, generic process spawning, and generic remote
filesystem mutation surfaces.

`app-server-daemon` is not reused because it assumes OpenAI's standalone
installer and can update/restart the binary, conflicting with an exact pin.

## Remote-control code is not a self-hostable Mellon relay

The experimental `remoteControl/*` implementation requires ChatGPT
authentication and rejects API-key-only auth. It calls proprietary OpenAI
backend endpoints under `/backend-api/wham/remote/control/server/` for
enrollment, refresh, pairing, status, and the WSS relay. That server is absent
from the repository.

- [Remote-control auth](https://github.com/openai/codex/blob/5d1fbf26c43abc65a203928b2e31561cb039e06d/codex-rs/app-server-transport/src/transport/remote_control/auth.rs)
- [Remote-control protocol/endpoints](https://github.com/openai/codex/blob/5d1fbf26c43abc65a203928b2e31561cb039e06d/codex-rs/app-server-transport/src/transport/remote_control/protocol.rs)
- [Official remote-connections warning](https://learn.chatgpt.com/docs/remote-connections#authentication-and-network-exposure)

The separate exec-server Noise transport is also not a deployable Mellon
protocol. It uses a hybrid IK construction with X25519, ML-KEM768, AES-GCM, and
SHA-256, but its first encrypted message and handshake depend on an authenticated
OpenAI registry and missing relay service. The relay client is internal and
contains implementation-specific limits.

- [Noise channel source](https://github.com/openai/codex/blob/5d1fbf26c43abc65a203928b2e31561cb039e06d/codex-rs/exec-server/src/noise_channel.rs)
- [Relay source](https://github.com/openai/codex/blob/5d1fbf26c43abc65a203928b2e31561cb039e06d/codex-rs/exec-server/src/relay.rs)
- [Registry client](https://github.com/openai/codex/blob/5d1fbf26c43abc65a203928b2e31561cb039e06d/codex-rs/exec-server/src/remote.rs)

These sources are useful architecture references, not evidence that an OpenAI
relay is self-hostable or content blind. Mellon does not copy the relay, fake
its registry, or retype its cryptography.

## Other official repositories

`codex-universal` is a reference environment image, not a model service,
remote-control backend, or relay. Its repository is MIT, but its image contains
many separately licensed packages and an SPDX SBOM.

`openai/skills` has no repository-wide license; individual skills have their
own terms, and the repository is deprecated in favor of `openai/plugins`.
Mellon does not vendor these repositories as a bundle.

## Licence handling

`openai/codex` is Apache-2.0 and includes a NOTICE with a Ratatui MIT
attribution. The exact upstream LICENSE and NOTICE are retained under
`third_party/openai-codex/`. Redistribution must retain applicable notices,
mark modifications, preserve third-party notices, and avoid implying an OpenAI
trademark or product endorsement. This is an engineering summary, not legal
advice.

