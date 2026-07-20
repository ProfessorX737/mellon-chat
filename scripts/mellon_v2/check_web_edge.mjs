#!/usr/bin/env node

import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const root = resolve(import.meta.dirname, '../..');
const template = readFileSync(
  resolve(root, 'deploy/mellon_v2/nginx.conf.template'),
  'utf8',
);
const deployment = readFileSync(resolve(root, 'deploy/mellon_v2/README.md'), 'utf8');

const requiredHeaders = [
  'Content-Security-Policy',
  'Cross-Origin-Opener-Policy',
  'Cross-Origin-Embedder-Policy',
  'X-Content-Type-Options',
  'Referrer-Policy',
  'Permissions-Policy',
];

for (const header of requiredHeaders) {
  if (!template.includes(`add_header ${header} `)) {
    throw new Error(`Web edge is missing required header: ${header}`);
  }
}

if (!template.includes('map $uri $mellon_cache_control')) {
  throw new Error('Web edge cache policy must use the server-level URI map');
}
if (!template.includes('add_header Cache-Control $mellon_cache_control always;')) {
  throw new Error('Web edge must emit mapped cache policy with the shared header set');
}

const firstLocation = template.indexOf('location ');
if (firstLocation < 0) throw new Error('Web edge has no locations');
if (template.slice(firstLocation).includes('add_header ')) {
  throw new Error(
    'Location-level add_header overrides inherited security headers; keep all headers at server scope',
  );
}
if (template.includes('gstatic.com') || template.includes('fonts.googleapis.com')) {
  throw new Error('Web edge CSP must not authorize third-party Flutter resources');
}
if (!template.includes("base-uri 'self'") || template.includes("base-uri 'none'")) {
  throw new Error('Web edge CSP must allow only the same-origin Flutter base href');
}
if (!deployment.includes('--no-web-resources-cdn')) {
  throw new Error('Web release instructions must require self-hosted Flutter resources');
}
if (deployment.includes('MELLON_CONTROL_PLANE_URL')) {
  throw new Error('Web release instructions must use the same-origin control-plane proxy');
}

console.log('Web edge header-inheritance gate passed.');
