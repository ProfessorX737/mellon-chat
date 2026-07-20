#!/usr/bin/env node

import { createHash } from 'node:crypto';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { resolve } from 'node:path';

const root = resolve(import.meta.dirname, '../..');
const failures = [];
const required = [
  'Cargo.lock',
  'apps/mellon_v2_flutter/pubspec.lock',
  'packages/mellon_protocol_dart/pubspec.lock',
  'packages/mellon_protocol/generated/codex/0.144.6/metadata.json',
  'third_party/openai-codex/LICENSE',
  'third_party/openai-codex/NOTICE',
  'docs/mellon_v2/sbom.cdx.json',
];
for (const relative of required) {
  const path = resolve(root, relative);
  if (!existsSync(path) || statSync(path).size === 0) failures.push(`missing or empty ${relative}`);
}

const metadataPath = resolve(root, 'packages/mellon_protocol/generated/codex/0.144.6/metadata.json');
if (existsSync(metadataPath)) {
  const metadata = JSON.parse(readFileSync(metadataPath, 'utf8'));
  const expected = {
    codex_version: '0.144.6',
    source_commit: '5d1fbf26c43abc65a203928b2e31561cb039e06d',
    release_archive_sha256: '023590f828bc9507ac61132ee35e74d3c5d33fb5ba3e1ca4fc2e013a2f71a3d7',
    verified_executable_sha256: '80a3933d11a9d13ef806aa24f7bb8afc9169cfe4e9b09d6da6a92922cbde9cff',
  };
  for (const [name, value] of Object.entries(expected)) {
    if (metadata[name] !== value) failures.push(`Codex ${name} drifted: ${metadata[name]}`);
  }
}

const schemaPath = resolve(root, 'packages/mellon_protocol/schema/mellon-v1.schema.json');
if (existsSync(schemaPath)) {
  const schema = JSON.parse(readFileSync(schemaPath, 'utf8'));
  if (schema.$id !== 'https://protocol.mellon.chat/v1/mellon-v1.schema.json') {
    failures.push(`unexpected Mellon schema id ${schema.$id}`);
  }
}

const bomPath = resolve(root, 'docs/mellon_v2/sbom.cdx.json');
if (existsSync(bomPath)) {
  const bom = JSON.parse(readFileSync(bomPath, 'utf8'));
  if (bom.bomFormat !== 'CycloneDX' || bom.specVersion !== '1.6') failures.push('SBOM is not CycloneDX 1.6');
  if (!Array.isArray(bom.components) || bom.components.length < 5) failures.push('SBOM component inventory is unexpectedly small');
  const codex = bom.components?.find((entry) => entry.name === 'codex-aarch64-apple-darwin');
  if (!codex?.hashes?.some((entry) => entry.content === '80a3933d11a9d13ef806aa24f7bb8afc9169cfe4e9b09d6da6a92922cbde9cff')) {
    failures.push('SBOM does not bind the verified Codex executable hash');
  }
}

const forbidden = /\b(matrix_sdk|matrix-dart-sdk|vodozemac|olm|libolm)\b/i;
for (const relative of ['Cargo.lock', 'apps/mellon_v2_flutter/pubspec.lock', 'packages/mellon_protocol_dart/pubspec.lock']) {
  const path = resolve(root, relative);
  if (existsSync(path) && forbidden.test(readFileSync(path, 'utf8'))) failures.push(`Matrix dependency in ${relative}`);
}

if (failures.length) {
  console.error(failures.map((failure) => `FAIL: ${failure}`).join('\n'));
  process.exit(1);
}
const bomDigest = existsSync(bomPath)
  ? createHash('sha256').update(readFileSync(bomPath)).digest('hex')
  : 'not-generated';
console.log(`Supply-chain gate passed; SBOM sha256=${bomDigest}`);
