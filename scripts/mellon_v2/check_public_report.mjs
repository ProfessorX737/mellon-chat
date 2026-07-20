#!/usr/bin/env node

import { readFileSync, readdirSync, statSync } from 'node:fs';
import { extname, join, relative, resolve } from 'node:path';

const reportRoot = resolve(process.argv[2] || '');
if (!process.argv[2] || !statSync(reportRoot).isDirectory()) {
  console.error('usage: check_public_report.mjs <report-directory>');
  process.exit(2);
}

const inspected = new Set(['.html', '.json', '.log', '.txt', '.md', '.vtt', '.srt']);
const forbidden = [
  ['local user path', /\/(?:Users\/[^/\s"']+|private\/tmp|Volumes\/)[^\s"'<]*/i],
  ['authorization credential', /\bAuthorization\s*:\s*Bearer\s+\S+/i],
  ['private token field', /["'](?:access|refresh|host|push)[_-]?token["']\s*:\s*["'][^"']+["']/i],
  ['OAuth code or verifier', /["'](?:code|codeVerifier|code_verifier)["']\s*:\s*["'][A-Za-z0-9._~-]{16,}["']/i],
  ['pairing code value', /["']pairingCode["']\s*:\s*["'][A-Z2-9]{8,32}["']/i],
  ['OpenAI-style key', /\bsk-(?:proj-)?[A-Za-z0-9_-]{20,}\b/],
  ['private key block', /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/],
  ['email address', /\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/i],
  ['cookie header', /\b(?:set-cookie|cookie)\s*:\s*[^\r\n<]+/i],
];
const failures = [];
let count = 0;

function walk(path) {
  for (const entry of readdirSync(path)) {
    const absolute = join(path, entry);
    const stats = statSync(absolute);
    if (stats.isDirectory()) {
      walk(absolute);
      continue;
    }
    if (!inspected.has(extname(entry).toLowerCase())) continue;
    count += 1;
    const text = readFileSync(absolute, 'utf8');
    for (const [label, pattern] of forbidden) {
      const match = text.match(pattern);
      if (!match) continue;
      const line = text.slice(0, match.index).split(/\r?\n/).length;
      failures.push(`${relative(reportRoot, absolute)}:${line}: ${label}`);
    }
  }
}
walk(reportRoot);

for (const required of ['index.html', 'evidence.json', 'hero.png', 'demo.mp4']) {
  try {
    const stats = statSync(join(reportRoot, required));
    if (!stats.isFile() || stats.size === 0) failures.push(`missing or empty ${required}`);
  } catch {
    failures.push(`missing or empty ${required}`);
  }
}

if (failures.length) {
  console.error(failures.map((failure) => `FAIL: ${failure}`).join('\n'));
  process.exit(1);
}
console.log(`Public report privacy gate passed (${count} text evidence files scanned)`);
