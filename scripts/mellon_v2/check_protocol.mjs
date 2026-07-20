#!/usr/bin/env node

import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import process from "node:process";

const root = resolve(new URL("../..", import.meta.url).pathname);
const load = async (path) => readFile(resolve(root, path), "utf8");
const schema = JSON.parse(
  await load("packages/mellon_protocol/schema/mellon-v1.schema.json"),
);
const metadata = JSON.parse(
  await load("packages/mellon_protocol/generated/codex/0.144.6/metadata.json"),
);

const fail = (message) => {
  console.error(`Protocol compatibility gate failed: ${message}`);
  process.exit(1);
};

if (schema?.properties?.protocolVersion?.const !== "1.0") {
  fail("schema protocolVersion is not 1.0");
}

const requiredTurnStates = ["completed", "failed", "interrupted"];
for (const state of requiredTurnStates) {
  if (!schema.$defs.turnStatus.enum.includes(state)) {
    fail(`missing terminal turn state ${state}`);
  }
}

const dart = await load(
  "packages/mellon_protocol_dart/lib/src/generated/mellon_v1.dart",
);
const rust = await load("crates/mellon_protocol/src/lib.rs");
for (const token of [
  "waitingForApproval",
  "reconnecting",
  "completed",
  "failed",
  "interrupted",
]) {
  if (!dart.includes(token)) fail(`Dart binding missing ${token}`);
}
for (const token of [
  "WaitingForApproval",
  "Reconnecting",
  "Completed",
  "Failed",
  "Interrupted",
]) {
  if (!rust.includes(token)) fail(`Rust binding missing ${token}`);
}

const checks = [
  [
    "packages/mellon_protocol/generated/codex/0.144.6/stable/codex_app_server_protocol.schemas.json",
    metadata.stable_schema_sha256,
  ],
  [
    "packages/mellon_protocol/generated/codex/0.144.6/stable/codex_app_server_protocol.v2.schemas.json",
    metadata.stable_v2_schema_sha256,
  ],
  [
    "packages/mellon_protocol/generated/codex/0.144.6/experimental/codex_app_server_protocol.schemas.json",
    metadata.experimental_schema_sha256,
  ],
  [
    "packages/mellon_protocol/generated/codex/0.144.6/experimental/codex_app_server_protocol.v2.schemas.json",
    metadata.experimental_v2_schema_sha256,
  ],
];

for (const [path, expected] of checks) {
  const bytes = await readFile(resolve(root, path));
  const actual = createHash("sha256").update(bytes).digest("hex");
  if (actual !== expected) fail(`${path} checksum drifted`);
}

if (metadata.codex_version !== "0.144.6") fail("active Codex pin changed");

console.log(
  `Protocol compatibility gate passed (Mellon 1.0, Codex ${metadata.codex_version}).`,
);

