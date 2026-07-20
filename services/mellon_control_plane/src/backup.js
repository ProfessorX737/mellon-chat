import {
  createHash,
  createHmac,
  randomUUID,
  timingSafeEqual,
} from 'node:crypto';
import {
  chmodSync,
  closeSync,
  constants,
  existsSync,
  fsyncSync,
  fstatSync,
  lstatSync,
  mkdirSync,
  openSync,
  opendirSync,
  readFileSync,
  readSync,
  readdirSync,
  realpathSync,
  rmSync,
  statSync,
  unlinkSync,
  writeFileSync,
  writeSync,
} from 'node:fs';
import { basename, dirname, isAbsolute, join, parse, relative, resolve, sep } from 'node:path';
import { backup, DatabaseSync } from 'node:sqlite';
import { canonicalJson, createEnvelopeCrypto, safeEqualHex } from './crypto.js';
import { verifyMigrationState } from './database.js';
import { verifyKeySentinel } from './key-sentinel.js';
import { isCommittedMediaStorageKey, sha256Bytes } from './validation.js';

const DATABASE_FILE = 'control-plane.sqlite3';
const MEDIA_DIRECTORY = 'objects';
const MANIFEST_FILE = 'manifest.json';
const OWNERSHIP_MARKER = '.mellon-backup-incomplete';
const MAX_MANIFEST_BYTES = 2 * 1024 * 1024;
const MAX_KEY_FILE_BYTES = 4096;
const MAX_RECOVERY_MEDIA_BYTES = 64 * 1024 * 1024;
const KEY_BYTES = 32;
const MIN_TOKEN_PEPPER_BYTES = 16;
const ROOT_FILES = [DATABASE_FILE, MANIFEST_FILE, MEDIA_DIRECTORY].sort();
const COUNTED_TABLES = [
  'users',
  'devices',
  'device_tokens',
  'hosts',
  'host_credentials',
  'projects',
  'threads',
  'turns',
  'items',
  'host_commands',
  'host_event_receipts',
  'approvals',
  'events',
  'attachments',
  'artifact_manifests',
  'artifact_idempotency_receipts',
  'push_tokens',
  'push_outbox',
  'control_plane_key_sentinel',
];
const ENCRYPTED_JSON_COLUMNS = [
  ['oauth_states', 'state_hash', 'payload_enc', (id) => `oauth-state:${id}`],
  ['host_workspaces', 'id', 'ref_enc', (id) => `host-workspace:${id}:ref`],
  ['projects', 'id', 'workspace_enc', (id) => `project:${id}:workspace`],
  ['turns', 'id', 'prompt_enc', (id) => `turn:${id}:prompt`],
  ['items', 'id', 'payload_enc', (id) => `item:${id}`],
  ['host_commands', 'id', 'payload_enc', (id) => `host-command:${id}`],
  ['approvals', 'id', 'action_enc', (id) => `approval:${id}:action`],
  ['events', 'event_id', 'payload_enc', (id) => `event:${id}`],
  ['artifact_manifests', 'id', 'manifest_enc', (id) => `artifact:${id}:manifest`],
  ['push_tokens', 'id', 'token_enc', (id) => `push-token:${id}`],
  ['push_outbox', 'id', 'payload_enc', (id) => `push:${id}`],
];

function failure(code) {
  const error = new Error(code);
  error.code = code;
  return error;
}

function invariant(value, code) {
  if (!value) throw failure(code);
}

function assertPrivateOwner(info, code) {
  if (process.platform === 'win32') return;
  invariant((info.mode & 0o077) === 0, `${code}_permissions_unsafe`);
  if (typeof process.getuid === 'function') invariant(info.uid === process.getuid(), `${code}_owner_unsafe`);
}

function canonicalExistingFile(value, code, { privateOnly = false } = {}) {
  invariant(typeof value === 'string' && isAbsolute(value), `${code}_must_be_absolute`);
  let supplied;
  try { supplied = lstatSync(value); } catch { throw failure(`${code}_not_found`); }
  invariant(supplied.isFile() && !supplied.isSymbolicLink(), `${code}_not_regular`);
  let canonical;
  try { canonical = realpathSync(value); } catch { throw failure(`${code}_not_found`); }
  const info = lstatSync(canonical);
  invariant(info.isFile() && !info.isSymbolicLink(), `${code}_not_regular`);
  if (privateOnly) assertPrivateOwner(info, code);
  return canonical;
}

function canonicalExistingDirectory(value, code, { privateOnly = false } = {}) {
  invariant(typeof value === 'string' && isAbsolute(value), `${code}_must_be_absolute`);
  let supplied;
  try { supplied = lstatSync(value); } catch { throw failure(`${code}_not_found`); }
  invariant(supplied.isDirectory() && !supplied.isSymbolicLink(), `${code}_not_directory`);
  let canonical;
  try { canonical = realpathSync(value); } catch { throw failure(`${code}_not_found`); }
  const info = lstatSync(canonical);
  invariant(info.isDirectory() && !info.isSymbolicLink(), `${code}_not_directory`);
  if (privateOnly) assertPrivateOwner(info, code);
  return canonical;
}

function canonicalNewDirectory(value, code) {
  invariant(typeof value === 'string' && isAbsolute(value), `${code}_must_be_absolute`);
  const requested = resolve(value);
  invariant(requested !== parse(requested).root, `${code}_too_broad`);
  invariant(!existsSync(requested), `${code}_exists`);
  const name = basename(requested);
  invariant(name && name !== '.' && name !== '..', `${code}_invalid`);
  let parent;
  try { parent = realpathSync(dirname(requested)); } catch { throw failure(`${code}_parent_not_found`); }
  const parentInfo = lstatSync(parent);
  invariant(parentInfo.isDirectory() && !parentInfo.isSymbolicLink(), `${code}_parent_not_directory`);
  invariant(parent !== parse(parent).root, `${code}_too_broad`);
  assertPrivateOwner(parentInfo, `${code}_parent`);
  const canonical = join(parent, name);
  invariant(!existsSync(canonical), `${code}_exists`);
  return canonical;
}

function containsPath(parent, child) {
  const nested = relative(parent, child);
  return nested === '' || (nested !== '..' && !nested.startsWith(`..${sep}`) && !isAbsolute(nested));
}

function assertSeparated(target, sources) {
  for (const source of sources) {
    invariant(!containsPath(source, target) && !containsPath(target, source), 'backup_paths_overlap');
  }
}

function validateStorageKey(value) {
  invariant(isCommittedMediaStorageKey(value) && basename(value) === value, 'backup_storage_key_invalid');
  return value;
}

function validatedKey(value, code) {
  invariant(Buffer.isBuffer(value) || value instanceof Uint8Array, `${code}_missing`);
  const key = Buffer.from(value);
  invariant(key.length === KEY_BYTES, `${code}_invalid`);
  return key;
}

function validatedTokenPepper(value) {
  invariant(Buffer.isBuffer(value) || value instanceof Uint8Array, 'backup_token_pepper_missing');
  const pepper = Buffer.from(value);
  invariant(pepper.length >= MIN_TOKEN_PEPPER_BYTES, 'backup_token_pepper_invalid');
  return pepper;
}

function equalBytes(left, right) {
  return left.length === right.length && timingSafeEqual(left, right);
}

function validatedKeys(authenticationKey, masterKey, tokenPepper) {
  const authentication = validatedKey(authenticationKey, 'backup_authentication_key');
  const master = validatedKey(masterKey, 'backup_master_key');
  const pepper = validatedTokenPepper(tokenPepper);
  invariant(!equalBytes(authentication, master)
    && !equalBytes(authentication, pepper)
    && !equalBytes(master, pepper), 'backup_keys_must_be_independent');
  return { authentication, master, pepper };
}

function keyId(key, context) {
  return createHmac('sha256', key).update(context).digest('hex').slice(0, 16);
}

function openReadOnly(path, code) {
  let descriptor;
  try {
    descriptor = openSync(path, constants.O_RDONLY | (constants.O_NOFOLLOW || 0));
  } catch {
    throw failure(`${code}_open_failed`);
  }
  const info = fstatSync(descriptor);
  if (!info.isFile()) {
    closeSync(descriptor);
    throw failure(`${code}_not_regular`);
  }
  return { descriptor, info };
}

function readBytes(path, code, maximum = Number.MAX_SAFE_INTEGER) {
  const { descriptor, info } = openReadOnly(path, code);
  try {
    invariant(info.size <= maximum, `${code}_too_large`);
    return readFileSync(descriptor);
  } finally {
    closeSync(descriptor);
  }
}

function sha256File(path) {
  const hash = createHash('sha256');
  const { descriptor } = openReadOnly(path, 'backup_file');
  const buffer = Buffer.alloc(1024 * 1024);
  try {
    let bytesRead;
    do {
      bytesRead = readSync(descriptor, buffer, 0, buffer.length, null);
      if (bytesRead) hash.update(buffer.subarray(0, bytesRead));
    } while (bytesRead);
  } finally {
    closeSync(descriptor);
  }
  return hash.digest('hex');
}

function fsyncFile(path) {
  const { descriptor } = openReadOnly(path, 'backup_file');
  try { fsyncSync(descriptor); } finally { closeSync(descriptor); }
}

function fsyncDirectory(path) {
  const descriptor = openSync(path, 'r');
  try { fsyncSync(descriptor); } finally { closeSync(descriptor); }
}

function copyPrivateFile(source, target) {
  const sourceFile = openReadOnly(source, 'backup_source_file');
  let targetDescriptor;
  try {
    targetDescriptor = openSync(target, constants.O_CREAT | constants.O_EXCL | constants.O_WRONLY
      | (constants.O_NOFOLLOW || 0), 0o600);
    const buffer = Buffer.alloc(1024 * 1024);
    let bytesRead;
    do {
      bytesRead = readSync(sourceFile.descriptor, buffer, 0, buffer.length, null);
      let written = 0;
      while (written < bytesRead) {
        const count = writeSync(targetDescriptor, buffer, written, bytesRead - written);
        invariant(count > 0, 'backup_target_write_failed');
        written += count;
      }
    } while (bytesRead);
    fsyncSync(targetDescriptor);
  } finally {
    closeSync(sourceFile.descriptor);
    if (targetDescriptor !== undefined) closeSync(targetDescriptor);
  }
  chmodSync(target, 0o600);
}

function writePrivateBytes(path, bytes) {
  const descriptor = openSync(path, constants.O_CREAT | constants.O_EXCL | constants.O_WRONLY
    | (constants.O_NOFOLLOW || 0), 0o600);
  try {
    writeFileSync(descriptor, bytes);
    fsyncSync(descriptor);
  } finally {
    closeSync(descriptor);
  }
}

function writePrivateJson(path, value) {
  writePrivateBytes(path, `${JSON.stringify(value, null, 2)}\n`);
}

function createOwnedTarget(target) {
  const token = randomUUID();
  let created = false;
  try {
    mkdirSync(target, { mode: 0o700 });
    created = true;
    fsyncDirectory(dirname(target));
    writePrivateBytes(join(target, OWNERSHIP_MARKER), token);
    fsyncDirectory(target);
    return token;
  } catch (error) {
    if (created) {
      try {
        rmSync(target, { recursive: true, force: true });
        fsyncDirectory(dirname(target));
      } catch { /* preserve the creation failure */ }
    }
    throw error;
  }
}

function ownershipMarkerMatches(target, token) {
  try {
    const info = lstatSync(target);
    if (!info.isDirectory() || info.isSymbolicLink()) return false;
    const stored = readBytes(join(target, OWNERSHIP_MARKER), 'backup_ownership_marker', 128).toString('utf8');
    return stored === token;
  } catch {
    return false;
  }
}

function cleanupOwnedTarget(target, token) {
  if (!ownershipMarkerMatches(target, token)) return;
  rmSync(target, { recursive: true, force: true });
  fsyncDirectory(dirname(target));
}

function completeOwnedTarget(target, token) {
  invariant(ownershipMarkerMatches(target, token), 'backup_ownership_marker_mismatch');
  fsyncDirectory(target);
  fsyncDirectory(dirname(target));
  unlinkSync(join(target, OWNERSHIP_MARKER));
  try {
    fsyncDirectory(target);
    fsyncDirectory(dirname(target));
  } catch (error) {
    // Restore the ownership marker so the caller's guarded cleanup can remove only
    // the directory created by this operation after a failed completion fsync.
    try {
      writePrivateBytes(join(target, OWNERSHIP_MARKER), token);
      fsyncDirectory(target);
    } catch { /* preserve the completion failure */ }
    throw error;
  }
}

function normalizeBackupDatabase(path) {
  const db = new DatabaseSync(path);
  try {
    db.exec('PRAGMA wal_checkpoint(TRUNCATE)');
    const mode = db.prepare('PRAGMA journal_mode = DELETE').get().journal_mode;
    invariant(mode === 'delete', 'backup_database_journal_mode_failed');
  } finally {
    db.close();
  }
  fsyncFile(path);
}

function databaseSnapshot(path) {
  const db = new DatabaseSync(path, { readOnly: true });
  try {
    db.exec('PRAGMA foreign_keys = ON');
    const quickCheck = db.prepare('PRAGMA quick_check').all();
    invariant(quickCheck.length === 1 && quickCheck[0].quick_check === 'ok', 'backup_database_integrity_failed');
    invariant(db.prepare('PRAGMA foreign_key_check').all().length === 0, 'backup_database_foreign_key_failed');
    let migrations;
    try {
      migrations = verifyMigrationState(db).map(({ sql: _sql, ...migration }) => migration);
    } catch {
      throw failure('backup_database_migration_drift');
    }
    const rowCounts = Object.fromEntries(COUNTED_TABLES.map((table) => [
      table,
      Number(db.prepare(`SELECT COUNT(*) AS count FROM ${table}`).get().count),
    ]));
    return {
      quickCheck: 'ok',
      foreignKeyViolations: 0,
      lastEventSequence: Number(db.prepare('SELECT COALESCE(MAX(sequence), 0) AS value FROM events').get().value),
      activeTurns: Number(db.prepare(`
        SELECT COUNT(*) AS count FROM turns WHERE status IN ('queued', 'running', 'waitingForApproval')
      `).get().count),
      terminalTurns: Number(db.prepare(`
        SELECT COUNT(*) AS count FROM turns WHERE status IN ('completed', 'failed', 'interrupted')
      `).get().count),
      pendingApprovals: Number(db.prepare("SELECT COUNT(*) AS count FROM approvals WHERE status = 'pending'").get().count),
      revokedDevices: Number(db.prepare('SELECT COUNT(*) AS count FROM devices WHERE revoked_at IS NOT NULL').get().count),
      idempotencyReceipts: rowCounts.artifact_idempotency_receipts,
      rowCounts,
      migrations,
    };
  } finally {
    db.close();
  }
}

function verifyEncryptedState(databasePath, mediaRoot, masterKey, tokenPepper) {
  const db = new DatabaseSync(databasePath, { readOnly: true });
  const crypto = createEnvelopeCrypto(masterKey);
  let encryptedJsonRecords = 1;
  let mediaObjects = 0;
  try {
    verifyKeySentinel(db, { masterKey, tokenPepper });
    for (const [table, idColumn, encryptedColumn, context] of ENCRYPTED_JSON_COLUMNS) {
      const rows = db.prepare(`SELECT ${idColumn} AS id, ${encryptedColumn} AS encrypted FROM ${table}`).iterate();
      for (const row of rows) {
        crypto.decryptJson(row.encrypted, context(row.id));
        encryptedJsonRecords += 1;
      }
    }
    const attachments = db.prepare(`
      SELECT id, sha256, byte_size, storage_key, metadata_enc FROM attachments ORDER BY storage_key
    `).iterate();
    for (const row of attachments) {
      validateStorageKey(row.storage_key);
      invariant(Number.isSafeInteger(Number(row.byte_size)) && Number(row.byte_size) >= 0
        && Number(row.byte_size) <= MAX_RECOVERY_MEDIA_BYTES, 'backup_media_size_invalid');
      crypto.decryptJson(row.metadata_enc, `attachment:${row.id}:metadata`);
      encryptedJsonRecords += 1;
      const encrypted = readBytes(
        join(mediaRoot, row.storage_key), 'backup_media_object', MAX_RECOVERY_MEDIA_BYTES + 32,
      );
      invariant(encrypted.length === Number(row.byte_size) + 32, 'backup_encrypted_media_size_mismatch');
      const plaintext = crypto.decryptBytes(encrypted, `attachment:${row.id}`);
      invariant(plaintext.length === Number(row.byte_size) && safeEqualHex(sha256Bytes(plaintext), row.sha256),
        'backup_encrypted_media_integrity_failed');
      mediaObjects += 1;
    }
    return { encryptedJsonRecords, mediaObjects };
  } catch (error) {
    if (error?.code?.startsWith('backup_')) throw error;
    if (error?.code?.startsWith('key_sentinel_')) throw failure('backup_key_sentinel_mismatch');
    throw failure('backup_encrypted_state_invalid');
  } finally {
    db.close();
  }
}

function manifestDatabaseView(snapshot) {
  return snapshot;
}

function forEachStorageKey(databasePath, operation) {
  const db = new DatabaseSync(databasePath, { readOnly: true });
  try {
    for (const row of db.prepare('SELECT storage_key FROM attachments ORDER BY storage_key').iterate()) {
      operation(validateStorageKey(row.storage_key));
    }
  } finally {
    db.close();
  }
}

function mediaIndexEntry(storageKey, file) {
  const info = statSync(file);
  return { storageKey, bytes: info.size, sha256: sha256File(file) };
}

function addMediaIndexEntry(hash, entry) {
  hash.update(canonicalJson(entry));
  hash.update('\n');
}

function copyReferencedMedia(databasePath, sourceRoot, targetRoot) {
  const hash = createHash('sha256');
  let count = 0;
  forEachStorageKey(databasePath, (storageKey) => {
    const sourcePath = join(sourceRoot, storageKey);
    let sourceInfo;
    try { sourceInfo = lstatSync(sourcePath); } catch { throw failure('backup_media_missing'); }
    invariant(sourceInfo.isFile() && !sourceInfo.isSymbolicLink(), 'backup_media_not_regular');
    const targetPath = join(targetRoot, storageKey);
    copyPrivateFile(sourcePath, targetPath);
    addMediaIndexEntry(hash, mediaIndexEntry(storageKey, targetPath));
    count += 1;
  });
  return { count, indexSha256: hash.digest('hex') };
}

function countMediaDirectory(mediaRoot) {
  const directory = opendirSync(mediaRoot);
  let count = 0;
  try {
    let entry;
    while ((entry = directory.readSync()) !== null) {
      invariant(entry.isFile() && !entry.isSymbolicLink() && isCommittedMediaStorageKey(entry.name),
        'backup_media_directory_invalid');
      count += 1;
    }
  } finally {
    directory.closeSync();
  }
  return count;
}

function verifyReferencedMedia(databasePath, mediaRoot) {
  const hash = createHash('sha256');
  let count = 0;
  forEachStorageKey(databasePath, (storageKey) => {
    const file = canonicalExistingFile(join(mediaRoot, storageKey), 'backup_bundle_media_file', { privateOnly: true });
    const entry = mediaIndexEntry(storageKey, file);
    invariant(entry.bytes >= 32, 'backup_media_manifest_invalid');
    addMediaIndexEntry(hash, entry);
    count += 1;
  });
  invariant(countMediaDirectory(mediaRoot) === count, 'backup_media_directory_mismatch');
  return { count, indexSha256: hash.digest('hex') };
}

function sameJson(left, right) {
  return canonicalJson(left) === canonicalJson(right);
}

function unsignedManifest(manifest) {
  const { authentication, ...content } = manifest;
  return {
    ...content,
    authentication: {
      algorithm: authentication.algorithm,
      keyId: authentication.keyId,
    },
  };
}

function authenticateManifest(manifest, authenticationKey) {
  const authentication = {
    algorithm: 'HMAC-SHA256',
    keyId: keyId(authenticationKey, 'mellon-v2-backup-authentication-key-v1'),
  };
  const content = { ...manifest, authentication };
  return {
    ...content,
    authentication: {
      ...authentication,
      tag: createHmac('sha256', authenticationKey).update(canonicalJson(content)).digest('hex'),
    },
  };
}

function verifyManifestAuthentication(manifest, authenticationKey) {
  invariant(manifest?.authentication?.algorithm === 'HMAC-SHA256'
    && /^[a-f0-9]{16}$/.test(manifest.authentication.keyId)
    && /^[a-f0-9]{64}$/.test(manifest.authentication.tag), 'backup_manifest_authentication_invalid');
  invariant(manifest.authentication.keyId
    === keyId(authenticationKey, 'mellon-v2-backup-authentication-key-v1'),
  'backup_manifest_authentication_failed');
  const expected = createHmac('sha256', authenticationKey)
    .update(canonicalJson(unsignedManifest(manifest))).digest('hex');
  invariant(safeEqualHex(expected, manifest.authentication.tag), 'backup_manifest_authentication_failed');
}

function assertRootShape(root, ownershipToken) {
  const expected = ownershipToken ? [...ROOT_FILES, OWNERSHIP_MARKER].sort() : ROOT_FILES;
  invariant(sameJson(readdirSync(root).sort(), expected), 'backup_bundle_shape_invalid');
  if (ownershipToken) invariant(ownershipMarkerMatches(root, ownershipToken), 'backup_ownership_marker_mismatch');
}

function readManifest(root, authenticationKey) {
  const path = join(root, MANIFEST_FILE);
  const info = lstatSync(path);
  invariant(info.isFile() && !info.isSymbolicLink() && info.size <= MAX_MANIFEST_BYTES,
    'backup_manifest_invalid');
  assertPrivateOwner(info, 'backup_manifest');
  let manifest;
  try { manifest = JSON.parse(readBytes(path, 'backup_manifest', MAX_MANIFEST_BYTES).toString('utf8')); }
  catch { throw failure('backup_manifest_invalid'); }
  invariant(manifest?.schemaVersion === 1 && manifest?.protocolVersion === '1.0', 'backup_manifest_incompatible');
  const createdAt = Date.parse(manifest.createdAt);
  invariant(typeof manifest.createdAt === 'string' && Number.isFinite(createdAt)
    && new Date(createdAt).toISOString() === manifest.createdAt, 'backup_manifest_invalid');
  invariant(manifest?.privacy?.keyMaterialIncluded === false
    && manifest.privacy.databaseContainsPlaintextOperationalMetadata === true
    && manifest.privacy.encryptedColumnsAndMediaRemainEncrypted === true
    && manifest.privacy.independentEncryptedEnvelopeRequiredOffHost === true,
  'backup_manifest_invalid');
  invariant(manifest?.database?.file === DATABASE_FILE && manifest?.media?.directory === MEDIA_DIRECTORY
    && Number.isSafeInteger(manifest?.media?.count) && manifest.media.count >= 0
    && /^[a-f0-9]{64}$/.test(manifest.media.indexSha256)
    && /^[a-f0-9]{16}$/.test(manifest?.recovery?.masterKeyId)
    && /^[a-f0-9]{16}$/.test(manifest?.recovery?.tokenPepperId)
    && Number.isSafeInteger(manifest?.recovery?.encryptedJsonRecords)
    && Number.isSafeInteger(manifest?.recovery?.mediaObjects),
  'backup_manifest_invalid');
  verifyManifestAuthentication(manifest, authenticationKey);
  return manifest;
}

export async function createControlPlaneBackup({
  databasePath,
  mediaRoot,
  backupRoot,
  authenticationKey,
  masterKey,
  tokenPepper,
  now = Date.now,
}) {
  const keys = validatedKeys(authenticationKey, masterKey, tokenPepper);
  invariant(databasePath !== ':memory:', 'backup_database_must_be_persistent');
  const sourceDatabase = canonicalExistingFile(databasePath, 'backup_database', { privateOnly: true });
  const sourceMedia = canonicalExistingDirectory(mediaRoot, 'backup_media', { privateOnly: true });
  assertPrivateOwner(lstatSync(dirname(sourceDatabase)), 'backup_database_parent');
  const target = canonicalNewDirectory(backupRoot, 'backup_target');
  assertSeparated(target, [sourceDatabase, sourceMedia]);

  const ownershipToken = createOwnedTarget(target);
  let complete = false;
  try {
    const targetDatabase = join(target, DATABASE_FILE);
    const source = new DatabaseSync(sourceDatabase, { readOnly: true });
    try { await backup(source, targetDatabase); } finally { source.close(); }
    chmodSync(targetDatabase, 0o600);
    normalizeBackupDatabase(targetDatabase);

    const database = databaseSnapshot(targetDatabase);
    const targetMedia = join(target, MEDIA_DIRECTORY);
    mkdirSync(targetMedia, { mode: 0o700 });
    const media = copyReferencedMedia(targetDatabase, sourceMedia, targetMedia);
    fsyncDirectory(targetMedia);
    const recovery = verifyEncryptedState(targetDatabase, targetMedia, keys.master, keys.pepper);

    const manifest = authenticateManifest({
      schemaVersion: 1,
      protocolVersion: '1.0',
      createdAt: new Date(now()).toISOString(),
      privacy: {
        keyMaterialIncluded: false,
        databaseContainsPlaintextOperationalMetadata: true,
        encryptedColumnsAndMediaRemainEncrypted: true,
        independentEncryptedEnvelopeRequiredOffHost: true,
      },
      recovery: {
        masterKeyId: keyId(keys.master, 'mellon-v2-master-key-v1'),
        tokenPepperId: keyId(keys.pepper, 'mellon-v2-token-pepper-v1'),
        ...recovery,
      },
      database: {
        file: DATABASE_FILE,
        bytes: statSync(targetDatabase).size,
        sha256: sha256File(targetDatabase),
        invariants: manifestDatabaseView(database),
      },
      media: { directory: MEDIA_DIRECTORY, ...media },
    }, keys.authentication);
    writePrivateJson(join(target, MANIFEST_FILE), manifest);
    fsyncDirectory(target);
    const verification = verifyControlPlaneBackup({
      backupRoot: target,
      authenticationKey: keys.authentication,
      masterKey: keys.master,
      tokenPepper: keys.pepper,
      ownershipToken,
    });
    completeOwnedTarget(target, ownershipToken);
    complete = true;
    return verification;
  } finally {
    if (!complete) cleanupOwnedTarget(target, ownershipToken);
  }
}

export function verifyControlPlaneBackup({
  backupRoot,
  authenticationKey,
  masterKey,
  tokenPepper,
  ownershipToken,
}) {
  const keys = validatedKeys(authenticationKey, masterKey, tokenPepper);
  const root = canonicalExistingDirectory(backupRoot, 'backup_bundle', { privateOnly: true });
  assertRootShape(root, ownershipToken);
  const manifest = readManifest(root, keys.authentication);
  invariant(manifest.recovery.masterKeyId === keyId(keys.master, 'mellon-v2-master-key-v1'),
    'backup_master_key_mismatch');
  invariant(manifest.recovery.tokenPepperId === keyId(keys.pepper, 'mellon-v2-token-pepper-v1'),
    'backup_token_pepper_mismatch');
  const databasePath = canonicalExistingFile(join(root, DATABASE_FILE), 'backup_bundle_database', { privateOnly: true });
  const databaseInfo = statSync(databasePath);
  invariant(databaseInfo.size === manifest.database.bytes && sha256File(databasePath) === manifest.database.sha256,
    'backup_database_digest_mismatch');
  const database = databaseSnapshot(databasePath);
  invariant(sameJson(manifestDatabaseView(database), manifest.database.invariants),
    'backup_database_invariants_mismatch');

  const bundleMedia = canonicalExistingDirectory(join(root, MEDIA_DIRECTORY), 'backup_bundle_media', { privateOnly: true });
  const media = verifyReferencedMedia(databasePath, bundleMedia);
  invariant(sameJson(media, {
    count: manifest.media.count,
    indexSha256: manifest.media.indexSha256,
  }), 'backup_media_index_mismatch');
  const recovery = verifyEncryptedState(databasePath, bundleMedia, keys.master, keys.pepper);
  invariant(sameJson(recovery, {
    encryptedJsonRecords: manifest.recovery.encryptedJsonRecords,
    mediaObjects: manifest.recovery.mediaObjects,
  }), 'backup_recovery_invariants_mismatch');
  return {
    status: 'verified',
    authenticated: true,
    databaseSha256: manifest.database.sha256,
    mediaCount: media.count,
    lastEventSequence: database.lastEventSequence,
    rowCounts: database.rowCounts,
  };
}

export function restoreControlPlaneBackup({
  backupRoot,
  restoreRoot,
  authenticationKey,
  masterKey,
  tokenPepper,
  isolated = false,
}) {
  const keys = validatedKeys(authenticationKey, masterKey, tokenPepper);
  invariant(isolated === true, 'restore_requires_isolated_confirmation');
  const source = canonicalExistingDirectory(backupRoot, 'backup_bundle', { privateOnly: true });
  const verification = verifyControlPlaneBackup({
    backupRoot: source,
    authenticationKey: keys.authentication,
    masterKey: keys.master,
    tokenPepper: keys.pepper,
  });
  const target = canonicalNewDirectory(restoreRoot, 'restore_target');
  assertSeparated(target, [source]);

  const ownershipToken = createOwnedTarget(target);
  let complete = false;
  try {
    copyPrivateFile(join(source, DATABASE_FILE), join(target, DATABASE_FILE));
    const targetMedia = join(target, MEDIA_DIRECTORY);
    mkdirSync(targetMedia, { mode: 0o700 });
    forEachStorageKey(join(source, DATABASE_FILE), (storageKey) => {
      copyPrivateFile(join(source, MEDIA_DIRECTORY, storageKey), join(targetMedia, storageKey));
    });
    fsyncDirectory(targetMedia);
    copyPrivateFile(join(source, MANIFEST_FILE), join(target, MANIFEST_FILE));
    fsyncDirectory(target);
    const restored = verifyControlPlaneBackup({
      backupRoot: target,
      authenticationKey: keys.authentication,
      masterKey: keys.master,
      tokenPepper: keys.pepper,
      ownershipToken,
    });
    invariant(sameJson(restored, verification), 'restore_verification_mismatch');
    completeOwnedTarget(target, ownershipToken);
    complete = true;
    return { ...restored, status: 'restored' };
  } finally {
    if (!complete) cleanupOwnedTarget(target, ownershipToken);
  }
}

export function readBackupKeyFile(path, code = 'backup_key_file', {
  minimumBytes = KEY_BYTES,
  maximumBytes = KEY_BYTES,
} = {}) {
  invariant(typeof path === 'string' && isAbsolute(path), `${code}_must_be_absolute`);
  const requested = resolve(path);
  const parent = canonicalExistingDirectory(dirname(requested), `${code}_parent`, { privateOnly: true });
  const file = join(parent, basename(requested));
  let supplied;
  try { supplied = lstatSync(file); } catch { throw failure(`${code}_not_found`); }
  invariant(supplied.isFile() && !supplied.isSymbolicLink(), `${code}_not_regular`);
  const opened = openReadOnly(file, code);
  let encoded;
  try {
    assertPrivateOwner(opened.info, code);
    invariant(opened.info.size <= MAX_KEY_FILE_BYTES, `${code}_too_large`);
    encoded = readFileSync(opened.descriptor).toString('utf8').trim();
  } finally {
    closeSync(opened.descriptor);
  }
  invariant(/^[A-Za-z0-9+/]+={0,2}$/.test(encoded), `${code}_invalid`);
  let key;
  try { key = Buffer.from(encoded, 'base64'); } catch { throw failure(`${code}_invalid`); }
  invariant(key.length >= minimumBytes && key.length <= maximumBytes
    && key.toString('base64') === encoded, `${code}_invalid`);
  return key;
}

export const controlPlaneBackupLayout = Object.freeze({
  databaseFile: DATABASE_FILE,
  mediaDirectory: MEDIA_DIRECTORY,
  manifestFile: MANIFEST_FILE,
});
