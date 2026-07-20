import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  appendFileSync,
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { ControlPlane } from '../src/control-plane.js';
import {
  controlPlaneBackupLayout,
  createControlPlaneBackup,
  restoreControlPlaneBackup,
  verifyControlPlaneBackup,
} from '../src/backup.js';
import { sha256Bytes } from '../src/validation.js';
import { listen, login, makeHarness, provision } from './helpers.js';

function pngBytes(label) {
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    Buffer.from(label),
  ]);
}

function privateMode(path) {
  return statSync(path).mode & 0o777;
}

test('online backup and isolated restore preserve authoritative encrypted state', async (t) => {
  const tokenPepper = Buffer.alloc(32, 23);
  const harness = makeHarness(t, { tokenPepper });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const authenticationKey = Buffer.alloc(32, 19);
  const masterKey = harness.config.masterKey;
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Restore drill' });
  const request = { prompt: 'Persist once', idempotency_key: 'backup-restore-turn-0001' };
  const turn = cp.createTurn(setup.actor, thread.id, request).turn;
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'backup-restore-started', type: 'turn.started', turn_id: turn.id,
  }]);
  const bytes = pngBytes('encrypted-restore-artifact');
  const attachmentBytes = pngBytes('encrypted-user-attachment');
  const attachment = cp.storeAttachment(setup.actor, {
    projectId: setup.project.id,
    threadId: thread.id,
    mimeType: 'image/png',
    expectedSha256: sha256Bytes(attachmentBytes),
    filename: 'input.png',
    bytes: attachmentBytes,
  });
  const artifactInput = {
    project_id: setup.project.id,
    thread_id: thread.id,
    turn_id: turn.id,
    mime_type: 'image/png',
    content_base64: bytes.toString('base64'),
    sha256: sha256Bytes(bytes),
    filename: 'restore.png',
    kind: 'image',
    idempotency_key: 'backup-restore-artifact-0001',
  };
  const artifact = cp.createHostArtifact(setup.hostActor, artifactInput);
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'backup-restore-completed', type: 'turn.completed', turn_id: turn.id,
  }]);
  const pendingTurn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Preserve pending approval', idempotency_key: 'backup-restore-pending-0001',
  }).turn;
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'backup-restore-pending-started', type: 'turn.started', turn_id: pendingTurn.id,
  }]);
  const pendingApproval = cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'backup-restore-approval',
    type: 'approval.required',
    turn_id: pendingTurn.id,
    item_id: 'backup-restore-approval-item',
    host_approval_id: 'backup-restore-host-approval',
    host_action_digest: 'd'.repeat(64),
    expires_at: harness.clock.value + 1000,
    action: { kind: 'command', command: ['git', 'status'] },
  }]).accepted[0];
  const revoked = login(cp, 'admin', 'Revoked restore device');
  cp.revokeDevice(setup.actor, revoked.actor.deviceId);
  const cursor = cp.replayEvents(setup.actor, { cursor: 0, limit: 100 }).next_cursor;

  const operationsRoot = mkdtempSync(join(tmpdir(), 'mellon-backup-restore-test-'));
  t.after(() => rmSync(operationsRoot, { recursive: true, force: true }));
  const bundle = join(operationsRoot, 'bundle');
  const restore = join(operationsRoot, 'isolated-restore');
  const created = await createControlPlaneBackup({
    databasePath: harness.config.dbPath,
    mediaRoot: harness.config.mediaRoot,
    backupRoot: bundle,
    authenticationKey,
    masterKey,
    tokenPepper,
    now: () => harness.clock.value,
  });
  assert.equal(created.status, 'verified');
  assert.equal(created.authenticated, true);
  assert.equal(created.mediaCount, 2);
  assert.equal(created.lastEventSequence, cursor);
  assert.equal(created.rowCounts.turns, 2);
  assert.equal(created.rowCounts.approvals, 1);
  assert.equal(created.rowCounts.host_commands, 2);
  assert.equal(created.rowCounts.artifact_idempotency_receipts, 1);
  assert.equal(JSON.stringify(created).includes(operationsRoot), false, 'results do not log private paths');
  assert.equal(privateMode(bundle), 0o700);
  assert.equal(privateMode(join(bundle, controlPlaneBackupLayout.databaseFile)), 0o600);
  assert.equal(privateMode(join(bundle, controlPlaneBackupLayout.mediaDirectory)), 0o700);
  assert.equal(privateMode(join(bundle, controlPlaneBackupLayout.manifestFile)), 0o600);
  const manifest = JSON.parse(readFileSync(join(bundle, controlPlaneBackupLayout.manifestFile), 'utf8'));
  assert.equal(manifest.privacy.keyMaterialIncluded, false);
  assert.equal(manifest.privacy.databaseContainsPlaintextOperationalMetadata, true);
  assert.equal(manifest.privacy.independentEncryptedEnvelopeRequiredOffHost, true);
  assert.equal(manifest.media.count, 2);
  assert.match(manifest.media.indexSha256, /^[a-f0-9]{64}$/);
  assert.match(manifest.recovery.tokenPepperId, /^[a-f0-9]{16}$/);
  assert.equal(manifest.media.files, undefined, 'manifest size does not grow with attachment count');
  assert.match(manifest.authentication.tag, /^[a-f0-9]{64}$/);
  assert.equal(JSON.stringify(manifest).includes('Persist once'), false);
  assert.equal(JSON.stringify(manifest).includes(setup.tokens.access_token), false);
  const wrongPepperBundle = join(operationsRoot, 'wrong-pepper-bundle');
  await assert.rejects(() => createControlPlaneBackup({
    databasePath: harness.config.dbPath,
    mediaRoot: harness.config.mediaRoot,
    backupRoot: wrongPepperBundle,
    authenticationKey,
    masterKey,
    tokenPepper: Buffer.alloc(32, 22),
  }), { code: 'backup_key_sentinel_mismatch' });
  assert.equal(existsSync(wrongPepperBundle), false);
  const wrongMasterBundle = join(operationsRoot, 'wrong-master-bundle');
  await assert.rejects(() => createControlPlaneBackup({
    databasePath: harness.config.dbPath,
    mediaRoot: harness.config.mediaRoot,
    backupRoot: wrongMasterBundle,
    authenticationKey,
    masterKey: Buffer.alloc(32, 21),
    tokenPepper,
  }), { code: 'backup_key_sentinel_mismatch' });
  assert.equal(existsSync(wrongMasterBundle), false);
  const authenticationKeyFile = join(operationsRoot, 'authentication-key.b64');
  const masterKeyFile = join(operationsRoot, 'master-key.b64');
  const tokenPepperFile = join(operationsRoot, 'token-pepper.b64');
  writeFileSync(authenticationKeyFile, `${authenticationKey.toString('base64')}\n`, { mode: 0o600, flag: 'wx' });
  writeFileSync(masterKeyFile, `${masterKey.toString('base64')}\n`, { mode: 0o600, flag: 'wx' });
  writeFileSync(tokenPepperFile, `${tokenPepper.toString('base64')}\n`, { mode: 0o600, flag: 'wx' });
  const cli = spawnSync('npm', [
    'run', '--silent', 'backup', '--', 'verify', '--bundle', bundle,
  ], {
    encoding: 'utf8',
    cwd: fileURLToPath(new URL('..', import.meta.url)),
    env: {
      ...process.env,
      MELLON_V2_BACKUP_AUTH_KEY_FILE: authenticationKeyFile,
      MELLON_V2_MASTER_KEY_FILE: masterKeyFile,
      MELLON_V2_TOKEN_PEPPER_FILE: tokenPepperFile,
    },
  });
  assert.equal(cli.status, 0, cli.stderr);
  assert.equal(JSON.parse(cli.stdout).authenticated, true);
  assert.equal(cli.stdout.includes(operationsRoot), false);
  if (process.platform !== 'win32') {
    const unsafeSecretParent = join(operationsRoot, 'unsafe-secret-parent');
    mkdirSync(unsafeSecretParent, { mode: 0o700 });
    chmodSync(unsafeSecretParent, 0o777);
    const unsafeAuthenticationKeyFile = join(unsafeSecretParent, 'authentication-key.b64');
    writeFileSync(unsafeAuthenticationKeyFile, `${authenticationKey.toString('base64')}\n`, {
      mode: 0o600, flag: 'wx',
    });
    const unsafeKeyCli = spawnSync(process.execPath, [
      fileURLToPath(new URL('../src/backup-cli.js', import.meta.url)),
      'verify', '--bundle', bundle,
    ], {
      encoding: 'utf8',
      env: {
        ...process.env,
        MELLON_V2_BACKUP_AUTH_KEY_FILE: unsafeAuthenticationKeyFile,
        MELLON_V2_MASTER_KEY_FILE: masterKeyFile,
        MELLON_V2_TOKEN_PEPPER_FILE: tokenPepperFile,
      },
    });
    assert.equal(unsafeKeyCli.status, 1);
    assert.match(unsafeKeyCli.stderr,
      /"errorCategory":"backup_authentication_key_file_parent_permissions_unsafe"/);
    assert.equal(unsafeKeyCli.stderr.includes(operationsRoot), false);
  }
  const invalidCli = spawnSync(process.execPath, [
    fileURLToPath(new URL('../src/backup-cli.js', import.meta.url)),
    'verify', '--bundle', bundle, '--target', join(operationsRoot, 'not-allowed'),
  ], {
    encoding: 'utf8',
    env: {
      ...process.env,
      MELLON_V2_BACKUP_AUTH_KEY_FILE: authenticationKeyFile,
      MELLON_V2_MASTER_KEY_FILE: masterKeyFile,
      MELLON_V2_TOKEN_PEPPER_FILE: tokenPepperFile,
    },
  });
  assert.equal(invalidCli.status, 1);
  assert.match(invalidCli.stderr, /"errorCategory":"invalid_argument_set"/);
  assert.equal(invalidCli.stderr.includes(operationsRoot), false);

  await assert.rejects(() => createControlPlaneBackup({
    databasePath: harness.config.dbPath,
    mediaRoot: harness.config.mediaRoot,
    backupRoot: bundle,
    authenticationKey,
    masterKey,
    tokenPepper,
  }), { code: 'backup_target_exists' });
  assert.throws(() => restoreControlPlaneBackup({
    backupRoot: bundle, restoreRoot: restore, authenticationKey, masterKey, tokenPepper,
  }),
    { code: 'restore_requires_isolated_confirmation' });
  assert.throws(() => verifyControlPlaneBackup({
    backupRoot: bundle,
    authenticationKey: Buffer.alloc(32, 20),
    masterKey,
    tokenPepper,
  }), { code: 'backup_manifest_authentication_failed' });
  assert.throws(() => verifyControlPlaneBackup({
    backupRoot: bundle,
    authenticationKey,
    masterKey: Buffer.alloc(32, 21),
    tokenPepper,
  }), { code: 'backup_master_key_mismatch' });
  assert.throws(() => verifyControlPlaneBackup({
    backupRoot: bundle,
    authenticationKey,
    masterKey,
    tokenPepper: Buffer.alloc(32, 22),
  }), { code: 'backup_token_pepper_mismatch' });
  const unexpected = join(bundle, 'unexpected-key-material');
  writeFileSync(unexpected, 'must be rejected', { mode: 0o600, flag: 'wx' });
  assert.throws(() => verifyControlPlaneBackup({
    backupRoot: bundle, authenticationKey, masterKey, tokenPepper,
  }),
    { code: 'backup_bundle_shape_invalid' });
  unlinkSync(unexpected);

  const restoredResult = restoreControlPlaneBackup({
    backupRoot: bundle,
    restoreRoot: restore,
    authenticationKey,
    masterKey,
    tokenPepper,
    isolated: true,
  });
  assert.equal(restoredResult.status, 'restored');
  assert.equal(restoredResult.databaseSha256, created.databaseSha256);
  assert.equal(privateMode(restore), 0o700);
  assert.throws(() => restoreControlPlaneBackup({
    backupRoot: bundle,
    restoreRoot: restore,
    authenticationKey,
    masterKey,
    tokenPepper,
    isolated: true,
  }), { code: 'restore_target_exists' });
  assert.equal(existsSync(join(restore, controlPlaneBackupLayout.databaseFile)), true,
    'existing restore is preserved on overwrite refusal');

  const restoredConfig = {
    ...harness.config,
    dbPath: join(restore, controlPlaneBackupLayout.databaseFile),
    mediaRoot: join(restore, controlPlaneBackupLayout.mediaDirectory),
  };
  assert.throws(() => new ControlPlane({
    ...restoredConfig,
    masterKey: Buffer.alloc(32, 21),
  }, { logger: { info() {}, warn() {}, error() {} } }), { code: 'key_sentinel_mismatch' });
  assert.throws(() => new ControlPlane({
    ...restoredConfig,
    tokenPepper: Buffer.alloc(32, 22),
  }, { logger: { info() {}, warn() {}, error() {} } }), { code: 'key_sentinel_mismatch' });
  const restored = new ControlPlane({
    ...restoredConfig,
  }, { logger: { info() {}, warn() {}, error() {} } });
  t.after(() => restored.close());
  const actor = restored.authenticateAccess(setup.tokens.access_token);
  assert.throws(() => restored.authenticateAccess(revoked.tokens.access_token), { code: 'invalid_token' });
  const replay = restored.createTurn(actor, thread.id, request);
  assert.equal(replay.idempotent_replay, true);
  assert.equal(replay.turn.id, turn.id);
  assert.equal(replay.turn.status, 'completed');
  assert.equal(restored.replayEvents(actor, { cursor, limit: 100 }).events.length, 0);
  assert.deepEqual(restored.readArtifactContent(actor, artifact.artifact_id).bytes, bytes);
  assert.deepEqual(restored.readAttachment(actor, attachment.id).bytes, attachmentBytes);
  assert.equal(restored.db.prepare("SELECT COUNT(*) AS count FROM events WHERE event_type = 'turn.completed'").get().count, 1);
  assert.equal(restored.db.prepare('SELECT COUNT(*) AS count FROM artifact_idempotency_receipts').get().count, 1);
  assert.equal(restored.db.prepare('SELECT COUNT(*) AS count FROM host_commands').get().count, 2,
    'idempotent replay does not duplicate host dispatch');
  const terminalCount = (turnId) => Number(restored.db.prepare(`
    SELECT COUNT(*) AS count FROM events
    WHERE turn_id = ? AND event_type IN ('turn.completed', 'turn.failed', 'turn.interrupted')
  `).get(turnId).count);
  assert.equal(terminalCount(turn.id), 1);
  assert.equal(terminalCount(pendingTurn.id), 0);
  const postRestoreThread = restored.createThread(actor, setup.project.id, { title: 'Post-restore cursor proof' });
  const continuedReplay = restored.replayEvents(actor, { cursor, limit: 100 });
  assert.equal(continuedReplay.events.length, 1);
  assert.equal(continuedReplay.events[0].type, 'thread.created');
  assert.equal(continuedReplay.events[0].payload.id, postRestoreThread.id);
  assert.ok(continuedReplay.events[0].sequence > cursor);
  const restoredHost = restored.authenticateHost(setup.host.host_token);
  const mediaCountBeforeReplay = readdirSync(join(restore, controlPlaneBackupLayout.mediaDirectory)).length;
  const artifactReplay = restored.createHostArtifact(restoredHost, artifactInput);
  assert.equal(artifactReplay.idempotent_replay, true);
  assert.equal(artifactReplay.artifact_id, artifact.artifact_id);
  assert.equal(restored.db.prepare('SELECT COUNT(*) AS count FROM artifact_manifests').get().count, 1);
  assert.equal(restored.db.prepare("SELECT COUNT(*) AS count FROM events WHERE event_type = 'artifact.created'").get().count, 1);
  assert.equal(readdirSync(join(restore, controlPlaneBackupLayout.mediaDirectory)).length, mediaCountBeforeReplay);
  assert.equal(restored.db.prepare('PRAGMA quick_check').get().quick_check, 'ok');
  const { baseUrl } = await listen(t, restored);
  const range = await fetch(`${baseUrl}/v1/artifacts/${artifact.artifact_id}/content`, {
    headers: { authorization: `Bearer ${setup.tokens.access_token}`, range: 'bytes=0-7' },
  });
  assert.equal(range.status, 206);
  assert.equal(range.headers.get('content-range'), `bytes 0-7/${bytes.length}`);
  assert.deepEqual(Buffer.from(await range.arrayBuffer()), bytes.subarray(0, 8));

  harness.clock.value += 1001;
  assert.throws(() => restored.decideApproval(actor, pendingApproval.approval_id, {
    decision: 'reject', digest: pendingApproval.digest,
  }), { code: 'approval_expired' });
  assert.equal(restored.db.prepare('SELECT status FROM approvals WHERE id = ?')
    .get(pendingApproval.approval_id).status, 'expired');
  harness.clock.value += harness.config.hostOfflineMs;
  restored.reconcileHostTimeouts();
  assert.equal(restored.getTurn(actor, pendingTurn.id).status, 'failed');
  assert.equal(restored.getTurn(actor, pendingTurn.id).terminal_error_category, 'host_unavailable');
  assert.equal(terminalCount(pendingTurn.id), 1);
  assert.equal(terminalCount(turn.id), 1);
  restored.db.prepare("UPDATE control_plane_key_sentinel SET envelope_enc = '{}' WHERE id = 1").run();
  const unhealthy = await fetch(`${baseUrl}/healthz`);
  assert.equal(unhealthy.status, 503);
  const unhealthyBody = await unhealthy.json();
  assert.equal(unhealthyBody.protocolVersion, '1.0');
  assert.equal(unhealthyBody.data.ok, false);
  assert.equal(unhealthyBody.data.protocolVersion, '1.0');
  assert.equal(unhealthyBody.data.authMode, 'synthetic-test-oidc');

  const liveStorageKey = cp.db.prepare('SELECT storage_key FROM attachments WHERE id = ?').get(attachment.id).storage_key;
  appendFileSync(join(bundle, controlPlaneBackupLayout.mediaDirectory, liveStorageKey), Buffer.from([0]));
  assert.throws(() => verifyControlPlaneBackup({
    backupRoot: bundle, authenticationKey, masterKey, tokenPepper,
  }), { code: 'backup_media_index_mismatch' });

  appendFileSync(join(harness.config.mediaRoot, liveStorageKey), Buffer.from([0]));
  const rejectedBundle = join(operationsRoot, 'rejected-corrupt-bundle');
  await assert.rejects(() => createControlPlaneBackup({
    databasePath: harness.config.dbPath,
    mediaRoot: harness.config.mediaRoot,
    backupRoot: rejectedBundle,
    authenticationKey,
    masterKey,
    tokenPepper,
  }), { code: 'backup_encrypted_media_size_mismatch' });
  assert.equal(existsSync(rejectedBundle), false, 'failed self-verification removes only its marked target');
});
