import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readdirSync, writeFileSync } from 'node:fs';
import { once } from 'node:events';
import { join } from 'node:path';
import { api, listen, makeHarness, provision } from './helpers.js';
import { ControlPlane } from '../src/control-plane.js';
import { sha256Bytes } from '../src/validation.js';

function pngBytes(label = 'durable artifact') {
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    Buffer.from(label),
  ]);
}

function artifactBody(setup, thread, turn, bytes, overrides = {}) {
  return {
    projectId: setup.project.id,
    threadId: thread.id,
    turnId: turn.id,
    mediaType: 'image/png',
    contentBase64: bytes.toString('base64'),
    sha256: sha256Bytes(bytes),
    fileName: 'generated.png',
    kind: 'image',
    idempotencyKey: 'artifact-timeout-restart-0001',
    ...overrides,
  };
}

function directArtifactInput(setup, thread, turn, bytes, overrides = {}) {
  return {
    project_id: setup.project.id,
    thread_id: thread.id,
    turn_id: turn.id,
    mime_type: 'image/png',
    content_base64: bytes.toString('base64'),
    sha256: sha256Bytes(bytes),
    filename: 'generated.png',
    kind: 'image',
    idempotency_key: 'artifact-direct-retry-0001',
    ...overrides,
  };
}

test('artifact response loss replays one durable manifest after server restart', async (t) => {
  const harness = makeHarness(t, { maxAttachmentBytes: 4096 });
  const setup = provision(harness.controlPlane);
  const thread = harness.controlPlane.createThread(setup.actor, setup.project.id, { title: 'Artifact retry' });
  const turn = harness.controlPlane.createTurn(setup.actor, thread.id, {
    prompt: 'Generate a test image', idempotency_key: 'artifact-retry-turn-0001',
  }).turn;
  const bytes = pngBytes();
  const body = artifactBody(setup, thread, turn, bytes);
  const firstListener = await listen(t, harness.controlPlane);

  const first = await fetch(`${firstListener.baseUrl}/v1/host/artifacts`, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${setup.host.host_token}`,
      'content-type': 'application/json',
    },
    body: JSON.stringify(body),
  });
  assert.equal(first.status, 201);
  await first.body?.cancel();
  const committed = harness.controlPlane.db.prepare(`
    SELECT artifact_id FROM artifact_idempotency_receipts
    WHERE host_id = ? AND idempotency_key = ?
  `).get(setup.host.host_id, body.idempotencyKey);
  assert.ok(committed?.artifact_id);
  firstListener.server.close();
  await once(firstListener.server, 'close');

  harness.restart();
  const secondListener = await listen(t, harness.controlPlane);
  const replay = await api(secondListener.baseUrl, '/v1/host/artifacts', {
    method: 'POST', token: setup.host.host_token, json: body,
  });
  assert.equal(replay.response.status, 200);
  assert.equal(replay.value.data.id, committed.artifact_id);
  assert.equal(replay.value.data.sha256, sha256Bytes(bytes));

  assert.equal(harness.controlPlane.db.prepare('SELECT COUNT(*) AS count FROM attachments').get().count, 1);
  assert.equal(harness.controlPlane.db.prepare('SELECT COUNT(*) AS count FROM artifact_manifests').get().count, 1);
  assert.equal(harness.controlPlane.db.prepare('SELECT COUNT(*) AS count FROM artifact_idempotency_receipts').get().count, 1);
  assert.equal(harness.controlPlane.db.prepare("SELECT COUNT(*) AS count FROM events WHERE event_type = 'artifact.created'").get().count, 1);
  assert.equal(readdirSync(harness.config.mediaRoot).length, 1);

  const conflict = await api(secondListener.baseUrl, '/v1/host/artifacts', {
    method: 'POST', token: setup.host.host_token,
    json: { ...body, fileName: 'changed.png' },
  });
  assert.equal(conflict.response.status, 409);
  assert.match(JSON.stringify(conflict.value), /idempotency_conflict/);
  assert.equal(harness.controlPlane.db.prepare('SELECT COUNT(*) AS count FROM artifact_manifests').get().count, 1);
  assert.equal(readdirSync(harness.config.mediaRoot).length, 1);

  const missing = await api(secondListener.baseUrl, '/v1/host/artifacts', {
    method: 'POST', token: setup.host.host_token,
    json: { ...body, idempotencyKey: undefined },
  });
  assert.equal(missing.response.status, 400);
});

test('artifact idempotency keys are scoped to the authenticated host', (t) => {
  const harness = makeHarness(t, { maxAttachmentBytes: 4096 });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const bytes = pngBytes('host one');
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Host one' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'One', idempotency_key: 'host-one-turn-key',
  }).turn;
  const first = cp.createHostArtifact(setup.hostActor, {
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
    mime_type: 'image/png', content_base64: bytes.toString('base64'), sha256: sha256Bytes(bytes),
    filename: 'one.png', kind: 'image', idempotency_key: 'artifact-shared-host-key',
  });

  const pairing = cp.createPairingCode(setup.actor);
  const secondHost = cp.pairHost({ code: pairing.code, name: 'Second host', platform: 'test' });
  const secondActor = cp.authenticateHost(secondHost.host_token);
  cp.registerHostWorkspace(secondActor, {
    workspace_ref: 'workspace-second-host', workspace_label: 'Second workspace',
  });
  const secondProject = cp.createProject(setup.actor, {
    name: 'Second host project', host_id: secondHost.host_id,
    workspace_ref: 'workspace-second-host', workspace_label: 'Second workspace',
  });
  const secondThread = cp.createThread(setup.actor, secondProject.id, { title: 'Host two' });
  const secondTurn = cp.createTurn(setup.actor, secondThread.id, {
    prompt: 'Two', idempotency_key: 'host-two-turn-key',
  }).turn;
  const secondBytes = pngBytes('host two');
  const second = cp.createHostArtifact(secondActor, {
    project_id: secondProject.id, thread_id: secondThread.id, turn_id: secondTurn.id,
    mime_type: 'image/png', content_base64: secondBytes.toString('base64'), sha256: sha256Bytes(secondBytes),
    filename: 'two.png', kind: 'image', idempotency_key: 'artifact-shared-host-key',
  });

  assert.notEqual(second.artifact_id, first.artifact_id);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM artifact_idempotency_receipts').get().count, 2);
});

test('exact artifact replay precedes mutable attachment policy checks', (t) => {
  const harness = makeHarness(t, { maxAttachmentBytes: 4096 });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Policy replay' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Create once', idempotency_key: 'artifact-policy-turn-0001',
  }).turn;
  const bytes = pngBytes('accepted-before-policy-change');
  const input = directArtifactInput(setup, thread, turn, bytes, {
    idempotency_key: 'artifact-policy-replay-0001',
  });
  const first = cp.createHostArtifact(setup.hostActor, input);

  harness.config.maxAttachmentBytes = 1;
  const replay = cp.createHostArtifact(setup.hostActor, input);
  assert.equal(replay.idempotent_replay, true);
  assert.equal(replay.artifact_id, first.artifact_id);
  assert.deepEqual(cp.readArtifactContent(setup.actor, first.artifact_id).bytes, bytes);
});

test('host artifacts reject filenames that would change during canonicalization', (t) => {
  const harness = makeHarness(t, { maxAttachmentBytes: 4096 });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Canonical filename' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Use exact metadata', idempotency_key: 'artifact-filename-turn-0001',
  }).turn;
  const bytes = pngBytes('canonical-name');
  const input = directArtifactInput(setup, thread, turn, bytes, {
    idempotency_key: 'artifact-filename-reject-0001',
  });

  assert.throws(() => cp.createHostArtifact(setup.hostActor, {
    ...input, filename: ' generated.png ',
  }), { code: 'invalid_filename' });
  assert.throws(() => cp.createHostArtifact(setup.hostActor, {
    ...input, filename: 'generated\timage.png',
  }), { code: 'invalid_filename' });
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM artifact_manifests').get().count, 0);
  assert.deepEqual(readdirSync(harness.config.mediaRoot), []);
});

test('startup removes staged and final orphans while preserving committed media', (t) => {
  const harness = makeHarness(t, { maxAttachmentBytes: 4096 });
  let cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Media reconciliation' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Persist media', idempotency_key: 'artifact-reconcile-turn-0001',
  }).turn;
  const bytes = pngBytes('committed-media-survives');
  const artifact = cp.createHostArtifact(setup.hostActor, directArtifactInput(setup, thread, turn, bytes, {
    idempotency_key: 'artifact-reconcile-create-0001',
  }));
  const committed = cp.db.prepare('SELECT storage_key FROM attachments WHERE id = ?')
    .get(artifact.attachment_id).storage_key;
  const committedPath = join(harness.config.mediaRoot, committed);
  const orphanPath = join(harness.config.mediaRoot, 'att_orphan-object.menc');
  const stagedPath = join(harness.config.mediaRoot, '.pending-att_staged-object.menc.tmp');
  writeFileSync(orphanPath, Buffer.from('orphan'), { mode: 0o600, flag: 'wx' });
  writeFileSync(stagedPath, Buffer.from('staged'), { mode: 0o600, flag: 'wx' });

  cp = harness.restart();
  assert.equal(existsSync(orphanPath), false);
  assert.equal(existsSync(stagedPath), false);
  assert.equal(existsSync(committedPath), true);
  assert.deepEqual(cp.readArtifactContent(setup.actor, artifact.artifact_id).bytes, bytes);
});

test('an ambiguous COMMIT result replays the committed receipt without deleting media', (t) => {
  const harness = makeHarness(t, { maxAttachmentBytes: 4096 });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Ambiguous commit' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Commit exactly once', idempotency_key: 'artifact-ambiguous-turn-0001',
  }).turn;
  const bytes = pngBytes('ambiguous-commit-content');
  const input = directArtifactInput(setup, thread, turn, bytes, {
    idempotency_key: 'artifact-ambiguous-create-0001',
  });
  const execute = cp.db.exec.bind(cp.db);
  let injectCommitFailure = true;
  cp.db.exec = (sql) => {
    const result = execute(sql);
    if (sql === 'COMMIT' && injectCommitFailure) {
      injectCommitFailure = false;
      throw new Error('simulated response after successful COMMIT was lost');
    }
    return result;
  };
  let artifact;
  try {
    artifact = cp.createHostArtifact(setup.hostActor, input);
  } finally {
    cp.db.exec = execute;
  }

  assert.equal(artifact.idempotent_replay, true);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM artifact_manifests').get().count, 1);
  assert.equal(readdirSync(harness.config.mediaRoot).length, 1);
  assert.deepEqual(cp.readArtifactContent(setup.actor, artifact.artifact_id).bytes, bytes);
});

test('a receipt committed between preflight and BEGIN is replayed without a second object', (t) => {
  const harness = makeHarness(t, { maxAttachmentBytes: 4096 });
  const first = harness.controlPlane;
  const setup = provision(first);
  const thread = first.createThread(setup.actor, setup.project.id, { title: 'Concurrent receipt' });
  const turn = first.createTurn(setup.actor, thread.id, {
    prompt: 'Race safely', idempotency_key: 'artifact-race-turn-0001',
  }).turn;
  const bytes = pngBytes('race-content');
  const input = directArtifactInput(setup, thread, turn, bytes, {
    idempotency_key: 'artifact-race-create-0001',
  });
  const second = new ControlPlane(harness.config, { logger: { info() {}, warn() {}, error() {} } });
  const secondActor = second.authenticateHost(setup.host.host_token);
  const execute = first.db.exec.bind(first.db);
  let injected = false;
  first.db.exec = (sql) => {
    if (sql === 'BEGIN IMMEDIATE' && !injected) {
      injected = true;
      second.createHostArtifact(secondActor, input);
    }
    return execute(sql);
  };
  let replay;
  try {
    replay = first.createHostArtifact(setup.hostActor, input);
  } finally {
    first.db.exec = execute;
    second.close();
  }

  assert.equal(injected, true);
  assert.equal(replay.idempotent_replay, true);
  assert.equal(first.db.prepare('SELECT COUNT(*) AS count FROM artifact_manifests').get().count, 1);
  assert.equal(first.db.prepare("SELECT COUNT(*) AS count FROM events WHERE event_type = 'artifact.created'").get().count, 1);
  assert.equal(readdirSync(harness.config.mediaRoot).length, 1);
});
