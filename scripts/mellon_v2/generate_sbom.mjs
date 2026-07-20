#!/usr/bin/env node

import { createHash } from 'node:crypto';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';

const root = resolve(import.meta.dirname, '../..');
const output = resolve(root, process.argv[2] || 'docs/mellon_v2/sbom.cdx.json');

function unquote(value) {
  const trimmed = value.trim();
  if (trimmed.startsWith('"') && trimmed.endsWith('"')) {
    return JSON.parse(trimmed);
  }
  return trimmed;
}

function component(type, group, name, version, purl, properties = [], hash) {
  const value = {
    type,
    'bom-ref': purl,
    group,
    name,
    version,
    purl,
    properties,
  };
  if (hash) value.hashes = [{ alg: 'SHA-256', content: hash }];
  return value;
}

function cargoComponents(path) {
  if (!existsSync(path)) return [];
  const text = readFileSync(path, 'utf8');
  return text.split(/\n(?=\[\[package\]\]\n)/).flatMap((block) => {
    if (!block.includes('[[package]]')) return [];
    const get = (key) => {
      const match = block.match(new RegExp(`^${key} = (.+)$`, 'm'));
      return match ? unquote(match[1]) : undefined;
    };
    const name = get('name');
    const version = get('version');
    if (!name || !version) return [];
    const source = get('source') || 'workspace';
    const purl = source.startsWith('registry+')
      ? `pkg:cargo/${encodeURIComponent(name)}@${encodeURIComponent(version)}`
      : `pkg:generic/mellon/${encodeURIComponent(name)}@${encodeURIComponent(version)}`;
    return [component(
      source === 'workspace' ? 'application' : 'library',
      source === 'workspace' ? 'chat.mellon' : 'crates.io',
      name,
      version,
      purl,
      [
        { name: 'mellon:ecosystem', value: 'cargo' },
        { name: 'mellon:source', value: source },
      ],
      get('checksum'),
    )];
  });
}

function dartComponents(path, scope) {
  if (!existsSync(path)) return [];
  const lines = readFileSync(path, 'utf8').split(/\r?\n/);
  const result = [];
  let current;
  for (const line of lines) {
    const packageMatch = line.match(/^  ([A-Za-z0-9_+.\-]+):$/);
    if (packageMatch) {
      if (current) result.push(current);
      current = { name: packageMatch[1] };
      continue;
    }
    if (!current) continue;
    const field = line.match(/^    (dependency|source|version):\s*(.+)$/);
    if (field) current[field[1]] = unquote(field[2]);
    const sha = line.match(/^      sha256:\s*(.+)$/);
    if (sha) current.sha256 = unquote(sha[1]);
  }
  if (current) result.push(current);
  return result.flatMap((entry) => {
    if (!entry.version || !entry.source) return [];
    const hosted = entry.source === 'hosted';
    const purl = hosted
      ? `pkg:pub/${encodeURIComponent(entry.name)}@${encodeURIComponent(entry.version)}`
      : `pkg:generic/dart/${encodeURIComponent(entry.name)}@${encodeURIComponent(entry.version)}?source=${encodeURIComponent(entry.source)}`;
    return [component(
      entry.source === 'path' ? 'application' : 'library',
      hosted ? 'pub.dev' : 'dart-sdk-or-workspace',
      entry.name,
      entry.version,
      purl,
      [
        { name: 'mellon:ecosystem', value: 'dart' },
        { name: 'mellon:dependencyScope', value: entry.dependency || 'unknown' },
        { name: 'mellon:lockfile', value: scope },
        { name: 'mellon:source', value: entry.source },
      ],
      entry.sha256,
    )];
  });
}

const codexMetadataPath = resolve(root, 'packages/mellon_protocol/generated/codex/0.144.6/metadata.json');
const codex = JSON.parse(readFileSync(codexMetadataPath, 'utf8'));
const rawComponents = [
  ...cargoComponents(resolve(root, 'Cargo.lock')),
  ...dartComponents(resolve(root, 'apps/mellon_v2_flutter/pubspec.lock'), 'apps/mellon_v2_flutter/pubspec.lock'),
  ...dartComponents(resolve(root, 'packages/mellon_protocol_dart/pubspec.lock'), 'packages/mellon_protocol_dart/pubspec.lock'),
  component(
    'application',
    'openai',
    'codex-aarch64-apple-darwin',
    codex.codex_version,
    `pkg:github/openai/codex@${codex.source_commit}?tag=${encodeURIComponent(codex.release_tag)}`,
    [
      { name: 'mellon:releaseArchiveSha256', value: codex.release_archive_sha256 },
      { name: 'mellon:sourceCommit', value: codex.source_commit },
      { name: 'mellon:license', value: 'Apache-2.0' },
    ],
    codex.verified_executable_sha256,
  ),
  component(
    'framework',
    'nodejs',
    'node',
    '22.22.0',
    'pkg:generic/nodejs/node@22.22.0',
    [{ name: 'mellon:role', value: 'control-plane-runtime' }],
  ),
  component(
    'framework',
    'flutter.dev',
    'flutter',
    '3.41.1',
    'pkg:generic/flutter/flutter@3.41.1',
    [
      { name: 'mellon:dartVersion', value: '3.11.0' },
      { name: 'mellon:frameworkCommit', value: '582a0e7c5581dc0ca5f7bfd8662bb8db6f59d536' },
    ],
  ),
];

const byRef = new Map();
for (const value of rawComponents) {
  const prior = byRef.get(value['bom-ref']);
  if (!prior) {
    byRef.set(value['bom-ref'], value);
    continue;
  }
  const properties = [...(prior.properties || []), ...(value.properties || [])];
  prior.properties = [...new Map(properties.map((property) => [`${property.name}\0${property.value}`, property])).values()];
}
const components = [...byRef.values()].sort((left, right) => left['bom-ref'].localeCompare(right['bom-ref']));
const digest = createHash('sha256').update(JSON.stringify(components)).digest('hex');
const uuid = `${digest.slice(0, 8)}-${digest.slice(8, 12)}-4${digest.slice(13, 16)}-a${digest.slice(17, 20)}-${digest.slice(20, 32)}`;

const bom = {
  bomFormat: 'CycloneDX',
  specVersion: '1.6',
  serialNumber: `urn:uuid:${uuid}`,
  version: 1,
  metadata: {
    component: {
      type: 'application',
      'bom-ref': 'pkg:generic/mellon/mellon-chat-v2@0.1.0',
      group: 'chat.mellon',
      name: 'mellon-chat-v2',
      version: '0.1.0',
      purl: 'pkg:generic/mellon/mellon-chat-v2@0.1.0',
    },
    properties: [
      { name: 'mellon:protocolVersion', value: '1.0' },
      { name: 'mellon:codexVersion', value: codex.codex_version },
      { name: 'mellon:generatedDeterministically', value: 'true' },
    ],
  },
  components,
};

writeFileSync(output, `${JSON.stringify(bom, null, 2)}\n`, { mode: 0o644 });
console.log(`Wrote ${output} with ${components.length} components (${digest.slice(0, 12)})`);
