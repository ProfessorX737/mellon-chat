#!/usr/bin/env node

import { readFileSync, readdirSync, statSync } from 'node:fs';
import { extname, join, relative, resolve } from 'node:path';

const root = resolve(import.meta.dirname, '../..');
const roots = [
  'apps/mellon_v2_flutter',
  'crates/mellon_host_agent',
  'crates/mellon_protocol',
  'services/mellon_control_plane',
  'packages/mellon_protocol_dart',
  'scripts/mellon_v2',
];
const ignored = new Set(['.dart_tool', '.idea', 'build', 'node_modules', 'target', 'generated']);
const textExtensions = new Set(['.dart', '.js', '.mjs', '.json', '.md', '.rs', '.sql', '.toml', '.yaml', '.yml', '.xml', '.gradle', '.kts', '.plist', '.html']);
const patterns = [
  ['private key block', /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/],
  ['OpenAI-style key', /\bsk-(?:proj-)?[A-Za-z0-9_-]{20,}\b/],
  ['AWS access key', /\bAKIA[0-9A-Z]{16}\b/],
  ['Google API key', /\bAIza[0-9A-Za-z_-]{30,}\b/],
  ['GitHub token', /\b(?:ghp|gho|ghu|ghs|github_pat)_[A-Za-z0-9_]{20,}\b/],
  ['JWT literal', /\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/],
];
const findings = [];

function walk(path) {
  for (const entry of readdirSync(path)) {
    if (ignored.has(entry)) continue;
    const absolute = join(path, entry);
    const stats = statSync(absolute);
    if (stats.isDirectory()) {
      walk(absolute);
      continue;
    }
    if (stats.size > 2 * 1024 * 1024 || !textExtensions.has(extname(entry))) continue;
    const value = readFileSync(absolute, 'utf8');
    for (const [label, pattern] of patterns) {
      const match = value.match(pattern);
      if (!match) continue;
      const line = value.slice(0, match.index).split(/\r?\n/).length;
      findings.push(`${relative(root, absolute)}:${line}: ${label}`);
    }
  }
}
for (const subdir of roots) walk(resolve(root, subdir));

if (findings.length) {
  console.error(findings.map((finding) => `FAIL: ${finding}`).join('\n'));
  process.exit(1);
}
console.log(`Secret-pattern gate passed across ${roots.length} v2 source roots`);
