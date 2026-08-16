#!/usr/bin/env node

import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

import {
  GRAPH_PATH,
  INDEX_PATH,
  REPO_ROOT,
  ROUTER_BUDGET_BYTES,
  buildImpact,
  buildPack,
  loadRepository,
  renderGraph,
  renderIndex,
  runCheck,
  writeIndex,
} from './agent_context.mjs';

const tests = [];

function test(name, callback) {
  tests.push({ name, callback });
}

function selectedIds(pack) {
  return new Set(pack.selected.map((item) => item.id));
}

function selectedEntry(pack, id) {
  return pack.selected.find((item) => item.id === id);
}

test('cross-domain retrieval follows hard dependencies into a skill', () => {
  const repository = loadRepository();
  const selected = selectedIds(
    buildPack(
      repository,
      'The model picker changed the wrong agent chat; prove the browser fix',
      [],
    ),
  );
  for (const id of [
    'ai.model-switching',
    'architecture.agent-projects',
    'verification.web-e2e',
    'skill:flutter-web-e2e-report',
  ]) {
    assert(selected.has(id), `expected ${id}`);
  }
  assert.equal(
    selectedEntry(
      buildPack(
        repository,
        'The model picker changed the wrong agent chat; prove the browser fix',
        [],
      ),
      'skill:flutter-web-e2e-report',
    ).selection_class,
    'HARD_DEPENDENCY',
  );
});

test('repeated independent queries retain attribution and direct owners', () => {
  const pack = buildPack(
    loadRepository(),
    ['The model picker shows the wrong model', 'Prove the web fix'],
    [],
  );
  assert.equal(selectedEntry(pack, 'ai.model-switching').selection_class, 'DIRECT');
  assert.equal(selectedEntry(pack, 'verification.web-e2e').selection_class, 'DIRECT');
  assert.deepEqual(
    selectedEntry(pack, 'skill:flutter-web-e2e-report').matched_queries.map(
      (query) => query.index,
    ),
    [0, 1],
  );
});

test('path-aware retrieval selects pagination without model switching', () => {
  const repository = loadRepository();
  const selected = selectedIds(
    buildPack(repository, 'Load more encrypted visible history', [
      'lib/utils/matrix_sdk_extensions/filtered_timeline_extension.dart',
    ]),
  );
  assert(selected.has('performance.timeline-pagination'));
  assert(selected.has('verification.mobile-e2e'));
  assert(!selected.has('ai.model-switching'));
  assert(!selected.has('release.android-play'));
});

test('exact node source is stronger than another node ownership glob', () => {
  const pack = buildPack(
    loadRepository(),
    'Inspect context graph source ownership',
    ['docs/agent/nodes/observability/debug-logs.md'],
  );
  const exact = selectedEntry(pack, 'observability.debug-logs');
  const graph = selectedEntry(pack, 'policy.context-graph');
  const exactReason = exact.reasons.find((reason) => reason.type === 'DIRECT');
  const graphReason = graph.reasons.find((reason) => reason.type === 'DIRECT');
  assert(exactReason.signals.some((signal) => signal.startsWith('exact-source:')));
  assert(
    graphReason.signals.some((signal) =>
      signal.startsWith('ownership-path:'),
    ),
  );
  assert(exactReason.score > graphReason.score);
});

test('weak textual routing is classified as a bounded candidate', () => {
  const pack = buildPack(
    loadRepository(),
    'Review isolation identity transport constraints',
    [],
  );
  assert.equal(
    selectedEntry(pack, 'architecture.matrix-free-v2').selection_class,
    'CANDIDATE',
  );
  assert.equal(
    pack.selected.filter((item) => item.selection_class === 'DIRECT').length,
    0,
  );
  assert.equal(pack.has_direct, false);
});

test('reverse impact traverses hard dependents transitively', () => {
  const repository = loadRepository();
  const impact = buildImpact(repository, [
    '.agents/skills/flutter-web-e2e-report/SKILL.md',
  ]);
  assert(impact.direct.some((item) => item.id === 'skill:flutter-web-e2e-report'));
  assert(impact.direct.some((item) => item.id === 'verification.web-e2e'));
  const dependents = new Set(impact.dependents.map((item) => item.id));
  for (const id of [
    'architecture.agent-projects',
    'ai.model-switching',
  ]) {
    assert(dependents.has(id), `expected reverse dependent ${id}`);
  }
});

test('reverse impact reports paths with no context owner', () => {
  const impact = buildImpact(loadRepository(), [
    'scratch/context-graph-unowned-example.txt',
  ]);
  assert.deepEqual(impact.direct, []);
  assert.deepEqual(impact.unowned_paths, [
    'scratch/context-graph-unowned-example.txt',
  ]);
});

test('generated index and graph are deterministic and valid', () => {
  const repository = loadRepository();
  writeIndex(repository);
  const firstIndex = fs.readFileSync(path.join(REPO_ROOT, INDEX_PATH), 'utf8');
  const firstGraph = fs.readFileSync(path.join(REPO_ROOT, GRAPH_PATH), 'utf8');
  writeIndex(loadRepository());
  assert.equal(
    fs.readFileSync(path.join(REPO_ROOT, INDEX_PATH), 'utf8'),
    firstIndex,
  );
  assert.equal(
    fs.readFileSync(path.join(REPO_ROOT, GRAPH_PATH), 'utf8'),
    firstGraph,
  );
  assert.equal(firstIndex, renderIndex(loadRepository()));
  assert.equal(firstGraph, renderGraph(loadRepository()));
  const check = runCheck(loadRepository());
  assert.equal(check.ok, true, check.errors.join('\n'));
});

test('audience policy rejects a node outside the allowlist', () => {
  const repository = loadRepository();
  repository.nodes[0].audience = 'restricted-example';
  const check = runCheck(repository);
  assert(
    check.errors.some((error) =>
      error.includes('audience "restricted-example" is not allowed'),
    ),
    check.errors.join('\n'),
  );
});

test('broad generic wording cannot exceed the per-query direct bound', () => {
  const pack = buildPack(loadRepository(), 'Change build verify release', []);
  const directCount = pack.selected.filter(
    (item) => item.selection_class === 'DIRECT',
  ).length;
  assert(directCount <= 4, `selected ${directCount} direct owners`);
});

test('skill mirrors are identical when a mirror convention exists', () => {
  const mirrorRoot = path.join(REPO_ROOT, '.claude/skills');
  if (!fs.existsSync(mirrorRoot)) return;
  for (const entry of fs.readdirSync(mirrorRoot, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const mirror = path.join(mirrorRoot, entry.name, 'SKILL.md');
    if (!fs.existsSync(mirror)) continue;
    const primary = path.join(
      REPO_ROOT,
      '.agents/skills',
      entry.name,
      'SKILL.md',
    );
    assert(fs.existsSync(primary), `missing primary skill ${entry.name}`);
    assert.equal(fs.readFileSync(primary, 'utf8'), fs.readFileSync(mirror, 'utf8'));
  }
});

test('root router stays within its enforced byte budget', () => {
  const size = fs.statSync(path.join(REPO_ROOT, 'AGENTS.md')).size;
  assert(
    size <= ROUTER_BUDGET_BYTES,
    `AGENTS.md is ${size} bytes, budget is ${ROUTER_BUDGET_BYTES}`,
  );
});

let failed = 0;
for (const { name, callback } of tests) {
  try {
    await callback();
    process.stdout.write(`ok - ${name}\n`);
  } catch (error) {
    failed += 1;
    process.stderr.write(`not ok - ${name}\n${error.stack ?? error}\n`);
  }
}

process.stdout.write(
  `${tests.length - failed}/${tests.length} agent context tests passed\n`,
);
if (failed > 0) process.exitCode = 1;
