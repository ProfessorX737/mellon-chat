# Mellon protocol

`schema/mellon-v1.schema.json` is the stable public protocol used by Mellon
clients, the control plane, and host agents. Codex app-server JSON-RPC is not
exposed through this schema; it is translated at the host boundary.

Compatibility rules:

- `protocolVersion` is required on every top-level envelope.
- Minor additions use optional fields or new enum values after tolerant-reader
  tests. Removing, renaming, or changing the meaning of a field requires a new
  major protocol version.
- Commands are at-least-once. `idempotencyKey` identifies the logical effect.
- Durable events have a server-assigned monotonically increasing `sequence`.
- A turn ends only as `completed`, `failed`, or `interrupted`.
- Opaque identifiers never imply authorization.

The generated Codex directories are snapshots produced with:

```sh
codex app-server generate-json-schema --out <stable>
codex app-server generate-ts --out <typescript-stable>
codex app-server generate-json-schema --experimental --out <experimental>
codex app-server generate-ts --experimental --out <typescript-experimental>
```

They are upstream bridge inputs, not the Mellon client protocol.

