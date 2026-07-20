import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { makeHarness, login, provision } from './helpers.js';
import { sha256Bytes } from '../src/validation.js';

function pngBytes(label = 'private-image') {
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    Buffer.from(label),
  ]);
}

test('attachments validate authorization, size, MIME, hash, and encrypted object integrity', (t) => {
  const harness = makeHarness(t, { maxAttachmentBytes: 1024 });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Media' });
  const bytes = pngBytes('secret-pixels-never-plaintext');
  const attachment = cp.storeAttachment(setup.actor, {
    projectId: setup.project.id,
    threadId: thread.id,
    mimeType: 'image/png',
    expectedSha256: sha256Bytes(bytes),
    filename: 'evidence.png',
    bytes,
  });
  assert.equal(attachment.byte_size, bytes.length);
  assert.deepEqual(cp.readAttachment(setup.actor, attachment.id).bytes, bytes);
  const row = cp.db.prepare('SELECT storage_key FROM attachments WHERE id = ?').get(attachment.id);
  const stored = readFileSync(join(harness.config.mediaRoot, row.storage_key));
  assert.equal(stored.includes(Buffer.from('secret-pixels-never-plaintext')), false);
  assert.equal(stored.subarray(0, 4).toString(), 'MLN2');

  assert.throws(() => cp.storeAttachment(setup.actor, {
    projectId: setup.project.id, mimeType: 'image/png', expectedSha256: '0'.repeat(64),
    filename: 'bad.png', bytes,
  }), { code: 'content_hash_mismatch' });
  assert.throws(() => cp.storeAttachment(setup.actor, {
    projectId: setup.project.id, mimeType: 'image/jpeg', expectedSha256: sha256Bytes(bytes),
    filename: 'lie.jpg', bytes,
  }), { code: 'mime_mismatch' });
  const oversized = Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), Buffer.alloc(2000)]);
  assert.throws(() => cp.storeAttachment(setup.actor, {
    projectId: setup.project.id, mimeType: 'image/png', expectedSha256: sha256Bytes(oversized),
    filename: 'large.png', bytes: oversized,
  }), { code: 'attachment_too_large' });

  const other = login(cp, 'anita');
  assert.throws(() => cp.readAttachment(other.actor, attachment.id), { code: 'attachment_not_found' });
});

test('artifact manifests persist independently and host access is scoped to its assigned project', (t) => {
  const cp = makeHarness(t).controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Artifact' });
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: 'Create image', idempotency_key: 'artifact-turn-key' }).turn;
  const bytes = pngBytes('generated-artifact');
  const artifact = cp.createHostArtifact(setup.hostActor, {
    project_id: setup.project.id,
    thread_id: thread.id,
    turn_id: turn.id,
    mime_type: 'image/png',
    content_base64: bytes.toString('base64'),
    sha256: sha256Bytes(bytes),
    filename: 'generated.png',
    kind: 'image',
    idempotency_key: 'artifact-observability-generated',
  });
  const manifest = cp.getArtifact(setup.actor, artifact.artifact_id);
  assert.equal(manifest.sha256, sha256Bytes(bytes));
  assert.equal(manifest.attachment_id, artifact.attachment_id);
  assert.deepEqual(cp.readHostAttachment(setup.hostActor, artifact.attachment_id).bytes, bytes);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM artifact_manifests').get().count, 1);
});

test('authoritative snapshots and thread hydration retain artifacts with chronological items across restart', (t) => {
  const harness = makeHarness(t);
  let cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Durable artifact history' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Create durable evidence', idempotency_key: 'durable-artifact-turn',
  }).turn;
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'artifact-history-item-later', type: 'item.upsert',
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
    item_id: 'item-later', item_type: 'message', payload: { text: 'Later' },
  }]);
  harness.clock.value += 10;
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'artifact-history-item-latest', type: 'item.upsert',
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
    item_id: 'item-latest', item_type: 'message', payload: { text: 'Latest' },
  }]);
  const bytes = pngBytes('durable-snapshot-artifact');
  const artifact = cp.createHostArtifact(setup.hostActor, {
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
    mime_type: 'image/png', content_base64: bytes.toString('base64'),
    sha256: sha256Bytes(bytes), filename: 'durable.png', kind: 'image',
    idempotency_key: 'artifact-observability-durable',
  });

  let snapshot = cp.snapshot(setup.actor);
  assert.deepEqual(snapshot.items.filter((item) => item.thread_id === thread.id).map((item) => item.id),
    ['item-later', 'item-latest']);
  assert.equal(snapshot.artifacts.find((entry) => entry.artifact_id === artifact.artifact_id).filename,
    'durable.png');
  assert.equal(cp.listThreadArtifacts(setup.actor, thread.id)[0].artifact_id, artifact.artifact_id);

  cp = harness.restart();
  snapshot = cp.snapshot(setup.actor);
  assert.equal(snapshot.artifacts.find((entry) => entry.artifact_id === artifact.artifact_id).sha256,
    sha256Bytes(bytes));
  assert.deepEqual(cp.readArtifactContent(setup.actor, artifact.artifact_id).bytes, bytes);
});

test('start and steer commands carry immutable attachment manifests and reject cross-project or tampered IDs', (t) => {
  const cp = makeHarness(t).controlPlane;
  const setup = provision(cp);
  const first = cp.createThread(setup.actor, setup.project.id, { title: 'Attached' });
  cp.registerHostWorkspace(setup.hostActor, {
    workspace_ref: 'workspace-test-other', workspace_label: 'Other workspace',
  });
  const secondProject = cp.createProject(setup.actor, {
    host_id: setup.host.host_id, name: 'Other project', workspace_ref: 'workspace-test-other',
    workspace_label: 'Other workspace',
  });
  const second = cp.createThread(setup.actor, secondProject.id, { title: 'Other' });
  const bytes = pngBytes('command-attachment');
  const attachment = cp.storeAttachment(setup.actor, {
    projectId: setup.project.id, threadId: first.id, mimeType: 'image/png',
    expectedSha256: sha256Bytes(bytes), filename: '../safe-name.png', bytes,
  });
  assert.throws(() => cp.createTurn(setup.actor, second.id, {
    prompt: 'Cross project', attachment_ids: [attachment.id], idempotency_key: 'cross-project-attachment',
  }), { code: 'attachment_not_found' });
  assert.throws(() => cp.createTurn(setup.actor, first.id, {
    prompt: 'Tampered', attachment_ids: [`${attachment.id}tamper`], idempotency_key: 'tampered-attachment-id',
  }), { code: 'attachment_not_found' });

  const turn = cp.createTurn(setup.actor, first.id, {
    prompt: 'Use image', attachment_ids: [attachment.id], idempotency_key: 'valid-attachment-turn',
  }).turn;
  const start = cp.pollHostCommands(setup.hostActor, { limit: 100 }).commands
    .find((command) => command.turn_id === turn.id && command.type === 'turn.start');
  assert.deepEqual(Object.keys(start.payload.attachments[0]).sort(),
    ['id', 'mime_type', 'name', 'sha256', 'size']);
  assert.equal(start.payload.attachments[0].name.includes('/'), false);
  assert.equal(JSON.stringify(start.payload.attachments).includes('/approved/'), false);

  cp.commandTurn(setup.actor, turn.id, {
    action: 'steer', prompt: 'Inspect again', attachment_ids: [attachment.id],
    idempotency_key: 'steer-with-attachment',
  });
  const steer = cp.pollHostCommands(setup.hostActor, { limit: 100 }).commands
    .find((command) => command.type === 'turn.steer');
  assert.equal(steer.payload.attachments[0].id, attachment.id);
  assert.equal(steer.payload.text, 'Inspect again');
});

test('push registration rotates with the device and outbox content remains opaque', (t) => {
  const cp = makeHarness(t).controlPlane;
  const setup = provision(cp);
  const firstRegistration = cp.registerPushToken(setup.actor, setup.actor.deviceId, {
    provider: 'apns', token: 'opaque-apns-registration-token-0001',
  });
  const repeatedRegistration = cp.registerPushToken(setup.actor, setup.actor.deviceId, {
    provider: 'apns', token: 'opaque-apns-registration-token-0001',
  });
  assert.equal(repeatedRegistration.push_token_id, firstRegistration.push_token_id);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM push_tokens').get().count, 1);
  cp.registerPushToken(setup.actor, setup.actor.deviceId, {
    provider: 'apns', token: 'opaque-apns-registration-token-0002',
  });
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM push_tokens WHERE revoked_at IS NULL').get().count, 1);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Push' });
  const secretPrompt = 'the push payload must never contain this prompt';
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: secretPrompt, idempotency_key: 'push-turn-key' }).turn;
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'push-terminal-event-01', type: 'turn.completed', turn_id: turn.id,
  }]);
  const outbox = cp.testPushOutbox();
  assert.equal(outbox.length, 1);
  assert.equal(outbox[0].attention_state, 'completed');
  assert.deepEqual(Object.keys(outbox[0].payload).sort(), ['attention', 'event_id']);
  assert.equal(JSON.stringify(outbox).includes(secretPrompt), false);
  cp.revokeDevice(setup.actor, setup.actor.deviceId);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM push_tokens WHERE revoked_at IS NULL').get().count, 0);
});

test('structured diagnostics hash actor identifiers and redact tokens, prompts, credentials, and output', (t) => {
  const harness = makeHarness(t);
  const cp = harness.controlPlane;
  const identity = login(cp, 'admin');
  const secret = 'secret-value-that-must-not-appear';
  cp.recordDiagnostic({
    requestId: 'request-redaction-001',
    category: 'test.redaction',
    fields: cp.diagnosticContext(identity.actor, {
      accessToken: secret,
      prompt: secret,
      nested: { toolOutput: secret, safe: 'visible' },
    }),
  });
  const serializedLogs = JSON.stringify(harness.logs);
  const serializedRows = JSON.stringify(cp.testDiagnostics());
  assert.equal(serializedLogs.includes(secret), false);
  assert.equal(serializedRows.includes(secret), false);
  assert.equal(serializedRows.includes(identity.actor.userId), false);
  assert.match(serializedRows, /user_id_hash/);
});
