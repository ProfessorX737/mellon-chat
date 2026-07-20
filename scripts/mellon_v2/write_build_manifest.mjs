#!/usr/bin/env node

import { createHash } from 'node:crypto';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { execFileSync } from 'node:child_process';

const root = resolve(import.meta.dirname, '../..');
const webRoot = resolve(root, process.argv[2] || 'apps/mellon_v2_flutter/build/web');
const target = resolve(webRoot, 'mellon-v2-build.json');
if (!existsSync(resolve(webRoot, 'index.html'))) {
  console.error(`release web output is missing from ${webRoot}`);
  process.exit(1);
}

const bootstrap = readFileSync(resolve(webRoot, 'flutter_bootstrap.js'), 'utf8');
const fontManifest = JSON.parse(
  readFileSync(resolve(webRoot, 'assets/FontManifest.json'), 'utf8'),
);
const selfHostedCanvasKit =
  bootstrap.includes('"useLocalCanvasKit":true') &&
  existsSync(resolve(webRoot, 'canvaskit/canvaskit.js')) &&
  existsSync(resolve(webRoot, 'canvaskit/canvaskit.wasm'));
const selfHostedRoboto =
  fontManifest.some((entry) => entry.family === 'Roboto') &&
  existsSync(resolve(webRoot, 'assets/assets/fonts/Roboto-Regular.ttf'));
if (!selfHostedCanvasKit || !selfHostedRoboto) {
  console.error(
    'release web must self-host CanvasKit and Roboto; build with --no-web-resources-cdn',
  );
  process.exit(1);
}

function git(...args) {
  return execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim();
}
function sha(path) {
  return createHash('sha256').update(readFileSync(path)).digest('hex');
}

const commit = git('rev-parse', 'HEAD');
const shortCommit = commit.slice(0, 12);
const builtAt = new Date().toISOString();
const manifest = {
  app: 'mellon-chat-v2',
  appVersion: '0.1.0',
  buildId: `v2-${shortCommit}-${builtAt.replace(/[-:.TZ]/g, '').slice(0, 14)}`,
  builtAt,
  source: {
    commit,
    branch: git('branch', '--show-current'),
    dirty: git('status', '--porcelain').length > 0,
  },
  protocolVersion: '1.0',
  codexVersion: '0.144.6',
  flutter: {
    version: '3.41.1',
    frameworkCommit: '582a0e7c5581dc0ca5f7bfd8662bb8db6f59d536',
    dartVersion: '3.11.0',
  },
  assets: {
    indexSha256: sha(resolve(webRoot, 'index.html')),
    mainDartJsSha256: existsSync(resolve(webRoot, 'main.dart.js'))
      ? sha(resolve(webRoot, 'main.dart.js'))
      : null,
    selfHostedCanvasKit,
    selfHostedRoboto,
    robotoSha256: sha(resolve(webRoot, 'assets/assets/fonts/Roboto-Regular.ttf')),
  },
};
writeFileSync(target, `${JSON.stringify(manifest, null, 2)}\n`, { mode: 0o644 });
console.log(`${manifest.buildId} -> ${target}`);
