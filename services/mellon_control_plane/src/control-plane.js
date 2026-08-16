import {
  chmodSync,
  closeSync,
  fsyncSync,
  linkSync,
  mkdirSync,
  openSync,
  readFileSync,
  readdirSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { join } from 'node:path';
import { randomBytes } from 'node:crypto';
import { openDatabase, transaction, json, parseJson, verifyMigrationState } from './database.js';
import {
  canonicalDigest,
  createEnvelopeCrypto,
  digest,
  opaqueToken,
  safeEqualHex,
  tokenDigest,
} from './crypto.js';
import { HttpError, invariant } from './errors.js';
import { verifyKeySentinel, verifyOrInitializeKeySentinel } from './key-sentinel.js';
import {
  enumValue,
  COMMITTED_MEDIA_STORAGE_KEY,
  object,
  optionalString,
  redact,
  requiredString,
  sha256Bytes,
  validateIdempotencyKey,
  validateMime,
} from './validation.js';

const TERMINAL = new Set(['completed', 'failed', 'interrupted']);
const ITEM_TYPES = new Set([
  'message', 'user_message', 'assistant_message', 'reasoning', 'plan', 'command', 'tool', 'file_change', 'diff',
  'approval', 'image', 'artifact', 'error',
]);
const ATTENTION_EVENTS = new Map([
  ['approval.required', 'approval_required'],
  ['turn.completed', 'completed'],
  ['turn.failed', 'failed'],
  ['turn.interrupted', 'interrupted'],
]);
const STAGED_MEDIA_NAME = /^\.pending-att_[A-Za-z0-9_-]+\.menc\.tmp$/;
const MAX_CANONICAL_ARTIFACT_BASE64_BYTES = 64 * 1024 * 1024;

function cleanRow(row) {
  return row ? { ...row } : null;
}

function safeAttachmentFilename(value) {
  return requiredString(value || 'attachment', 'filename', { max: 255 })
    .replace(/[\\/\u0000-\u001f\u007f]/g, '_');
}

function canonicalHostArtifactFilename(value) {
  const supplied = value ?? 'artifact';
  const canonical = safeAttachmentFilename(supplied);
  invariant(supplied === canonical, 400, 'invalid_filename',
    'Artifact filename must already be trimmed and contain no path separators or control characters');
  return canonical;
}

function fsyncDirectory(path) {
  const descriptor = openSync(path, 'r');
  try {
    fsyncSync(descriptor);
  } finally {
    closeSync(descriptor);
  }
}

function unlinkMediaFile(mediaRoot, name) {
  try {
    unlinkSync(join(mediaRoot, name));
    fsyncDirectory(mediaRoot);
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error;
  }
}

function writeDurableMediaFile(mediaRoot, storageKey, bytes) {
  const stagedName = `.pending-${storageKey}.tmp`;
  const stagedPath = join(mediaRoot, stagedName);
  const finalPath = join(mediaRoot, storageKey);
  let descriptor = null;
  let renamed = false;
  try {
    descriptor = openSync(stagedPath, 'wx', 0o600);
    writeFileSync(descriptor, bytes);
    fsyncSync(descriptor);
    closeSync(descriptor);
    descriptor = null;
    // Publish without replacement: an identifier collision must never overwrite a committed
    // encrypted object before the database uniqueness checks run.
    linkSync(stagedPath, finalPath);
    renamed = true;
    unlinkSync(stagedPath);
    fsyncDirectory(mediaRoot);
    return { path: finalPath, storageKey };
  } catch (error) {
    if (descriptor !== null) {
      try { closeSync(descriptor); } catch { /* preserve the write error */ }
    }
    try {
      unlinkMediaFile(mediaRoot, renamed ? storageKey : stagedName);
    } catch { /* startup reconciliation handles a failed cleanup */ }
    throw error;
  }
}

function mergeItemDelta(current, delta) {
  const merged = { ...current, ...delta };
  for (const field of ['text', 'summary', 'output', 'diff']) {
    if (typeof current[field] === 'string' && typeof delta[field] === 'string') {
      merged[field] = `${current[field]}${delta[field]}`;
    }
  }
  return merged;
}

export class ControlPlane {
  constructor(config, { logger = console } = {}) {
    this.config = config;
    this.db = openDatabase(config.dbPath);
    this.logger = logger;
    try {
      this.crypto = createEnvelopeCrypto(config.masterKey, config.randomBytes || randomBytes);
      verifyOrInitializeKeySentinel(this.db, {
        masterKey: config.masterKey,
        tokenPepper: config.tokenPepper,
        random: config.randomBytes || randomBytes,
        now: config.now,
      });
      mkdirSync(config.mediaRoot, { recursive: true, mode: 0o700 });
      try { chmodSync(config.mediaRoot, 0o700); } catch { /* best effort */ }
      this.#reconcileMediaRoot();
      if (config.testMode) {
        this.#ensureTestAccounts();
        if (config.authMode !== 'synthetic-test-oidc') {
          this.#revokeSyntheticSessions();
        }
      }
    } catch (error) {
      this.db.close();
      throw error;
    }
  }

  close() {
    this.db.close();
  }

  now() {
    return this.config.now();
  }

  isReady() {
    try {
      verifyMigrationState(this.db);
      verifyKeySentinel(this.db, {
        masterKey: this.config.masterKey,
        tokenPepper: this.config.tokenPepper,
      });
      this.db.exec('BEGIN IMMEDIATE; ROLLBACK');
      return true;
    } catch {
      this.logger.error({ event: 'control_plane.readiness_failed', error_category: 'storage_or_key_check_failed' });
      return false;
    }
  }

  id(prefix, bytes = 16) {
    return opaqueToken(prefix, bytes, this.config.randomBytes || randomBytes);
  }

  #reconcileMediaRoot() {
    transaction(this.db, () => {
      const referenced = new Set(this.db.prepare('SELECT storage_key FROM attachments').all()
        .map((row) => row.storage_key));
      const present = new Set();
      let removed = false;
      for (const entry of readdirSync(this.config.mediaRoot, { withFileTypes: true })) {
        if (COMMITTED_MEDIA_STORAGE_KEY.test(entry.name)) {
          if (referenced.has(entry.name)) {
            if (!entry.isFile()) throw new Error(`Stored media object is not a regular file: ${entry.name}`);
            present.add(entry.name);
          } else {
            unlinkSync(join(this.config.mediaRoot, entry.name));
            removed = true;
          }
        } else if (STAGED_MEDIA_NAME.test(entry.name)) {
          unlinkSync(join(this.config.mediaRoot, entry.name));
          removed = true;
        }
      }
      for (const storageKey of referenced) {
        if (!present.has(storageKey)) throw new Error(`Stored media object is missing: ${storageKey}`);
      }
      if (removed) fsyncDirectory(this.config.mediaRoot);
    });
  }

  #removeMediaIfUnreferenced(storedMedia) {
    if (!storedMedia) return;
    let referenced;
    try {
      referenced = this.db.prepare('SELECT 1 FROM attachments WHERE storage_key = ?')
        .get(storedMedia.storageKey);
    } catch {
      // An uncertain database outcome must preserve bytes for startup reconciliation.
      return;
    }
    if (referenced) return;
    try {
      unlinkMediaFile(this.config.mediaRoot, storedMedia.storageKey);
    } catch { /* startup reconciliation handles a failed cleanup */ }
  }

  #ensureTestAccounts() {
    const accounts = [
      ['test-admin', 'Admin Test', ['viewer', 'controller', 'approver', 'admin']],
      ['test-controller', 'Controller Test', ['viewer', 'controller']],
      ['test-anita', 'Anita Test', ['viewer']],
    ];
    const now = this.now();
    const statement = this.db.prepare(`
      INSERT INTO users(id, issuer, subject, display_name, roles_json, created_at, updated_at)
      VALUES (?, 'mellon:test', ?, ?, ?, ?, ?)
      ON CONFLICT(issuer, subject) DO UPDATE SET
        display_name = excluded.display_name,
        roles_json = excluded.roles_json,
        updated_at = excluded.updated_at
    `);
    for (const [subject, displayName, roles] of accounts) {
      statement.run(`usr_${subject}`, subject, displayName, json(roles), now, now);
    }
  }

  #revokeSyntheticSessions() {
    const now = this.now();
    transaction(this.db, () => {
      const users = `
        SELECT id FROM users WHERE issuer = 'mellon:test'
      `;
      this.db.prepare(`
        UPDATE device_tokens SET revoked_at = COALESCE(revoked_at, ?)
        WHERE user_id IN (${users})
      `).run(now);
      this.db.prepare(`
        UPDATE devices SET revoked_at = COALESCE(revoked_at, ?)
        WHERE user_id IN (${users})
      `).run(now);
      this.db.prepare(`
        UPDATE oauth_codes SET used_at = COALESCE(used_at, ?)
        WHERE user_id IN (${users})
      `).run(now);
      this.db.prepare(`
        UPDATE pairing_codes SET used_at = COALESCE(used_at, ?)
        WHERE user_id IN (${users})
      `).run(now);
    });
  }

  upsertExternalUser({
    issuer,
    subject,
    displayName,
    roles = ['viewer', 'controller'],
  }) {
    requiredString(issuer, 'issuer', { max: 512 });
    requiredString(subject, 'subject', { max: 512 });
    invariant(
      Array.isArray(roles) &&
        roles.length >= 1 &&
        roles.every((role) =>
          ['viewer', 'controller', 'approver', 'admin'].includes(role)),
      500,
      'invalid_role_configuration',
      'External identity roles are invalid',
    );
    const now = this.now();
    const existing = this.db.prepare('SELECT * FROM users WHERE issuer = ? AND subject = ?').get(issuer, subject);
    if (existing) {
      this.db.prepare('UPDATE users SET display_name = ?, roles_json = ?, updated_at = ? WHERE id = ?')
        .run(
          requiredString(displayName || 'Mellon user', 'display_name', { max: 128 }),
          json(roles),
          now,
          existing.id,
        );
      return existing.id;
    }
    const userId = this.id('usr');
    this.db.prepare(`
      INSERT INTO users(id, issuer, subject, display_name, roles_json, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    `).run(userId, issuer, subject, displayName || 'Mellon user', json(roles), now, now);
    return userId;
  }

  createAuthorizationCode({ account, clientId, redirectUri, codeChallenge }) {
    invariant(this.config.testMode, 404, 'not_found', 'Synthetic identity is unavailable');
    invariant(/^[A-Za-z0-9_-]{43,128}$/.test(codeChallenge || ''), 400, 'invalid_request', 'A valid S256 code_challenge is required');
    const subjects = { admin: 'test-admin', controller: 'test-controller', anita: 'test-anita' };
    const subject = subjects[account];
    invariant(subject, 400, 'invalid_test_account', 'Unknown synthetic account');
    const user = this.db.prepare("SELECT * FROM users WHERE issuer = 'mellon:test' AND subject = ?").get(subject);
    return this.issueAuthorizationCode({ userId: user.id, clientId, redirectUri, codeChallenge });
  }

  issueAuthorizationCode({ userId, clientId, redirectUri, codeChallenge }) {
    const code = this.id('mac', 32);
    const now = this.now();
    this.db.prepare(`
      INSERT INTO oauth_codes(code_hash, user_id, client_id, redirect_uri, code_challenge, expires_at, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    `).run(tokenDigest(code, this.config.tokenPepper), userId, clientId, redirectUri, codeChallenge, now + this.config.authCodeTtlMs, now);
    return code;
  }

  beginExternalAuthorization({ clientId, redirectUri, codeChallenge, appState }) {
    invariant(!this.config.testMode, 404, 'not_found', 'External identity redirect is unavailable in test mode');
    const state = this.id('ost', 32);
    const verifier = this.id('pkc', 48).replace(/^pkc_/, '');
    const nonce = this.id('non', 32);
    const externalChallenge = Buffer.from(digest(verifier), 'hex').toString('base64url');
    const stateHash = tokenDigest(state, this.config.tokenPepper);
    const now = this.now();
    const payload = { clientId, redirectUri, codeChallenge, appState, verifier, nonce };
    this.db.prepare(`
      INSERT INTO oauth_states(state_hash, payload_enc, expires_at, created_at) VALUES (?, ?, ?, ?)
    `).run(stateHash, this.crypto.encryptJson(payload, `oauth-state:${stateHash}`), now + this.config.authCodeTtlMs, now);
    return { state, externalChallenge, nonce };
  }

  consumeExternalState(state) {
    const stateHash = tokenDigest(requiredString(state, 'state', { max: 256 }), this.config.tokenPepper);
    const now = this.now();
    return transaction(this.db, () => {
      const row = this.db.prepare('SELECT * FROM oauth_states WHERE state_hash = ?').get(stateHash);
      invariant(row && !row.used_at && row.expires_at > now, 400, 'invalid_oauth_state', 'OIDC state is invalid, expired, or used');
      this.db.prepare('UPDATE oauth_states SET used_at = ? WHERE state_hash = ?').run(now, stateHash);
      return this.crypto.decryptJson(row.payload_enc, `oauth-state:${stateHash}`);
    });
  }

  exchangeAuthorizationCode({ code, codeVerifier, clientId, redirectUri, deviceName, deviceKind }) {
    requiredString(code, 'code', { max: 256 });
    requiredString(codeVerifier, 'code_verifier', { min: 43, max: 128, pattern: /^[A-Za-z0-9._~-]+$/ });
    const challenge = Buffer.from(digest(codeVerifier), 'hex').toString('base64url');
    const now = this.now();
    return transaction(this.db, () => {
      const row = this.db.prepare(`
        SELECT c.*, u.roles_json, u.disabled_at
        FROM oauth_codes c JOIN users u ON u.id = c.user_id
        WHERE c.code_hash = ?
      `).get(tokenDigest(code, this.config.tokenPepper));
      invariant(row, 400, 'invalid_grant', 'Authorization code is invalid');
      invariant(!row.used_at, 400, 'invalid_grant', 'Authorization code was already used');
      invariant(row.expires_at > now, 400, 'invalid_grant', 'Authorization code expired');
      invariant(row.client_id === clientId && row.redirect_uri === redirectUri, 400, 'invalid_grant', 'Authorization code binding does not match');
      invariant(safeEqualHex(digest(challenge), digest(row.code_challenge)), 400, 'invalid_grant', 'PKCE verification failed');
      invariant(!row.disabled_at, 403, 'account_disabled', 'Account is disabled');
      this.db.prepare('UPDATE oauth_codes SET used_at = ? WHERE code_hash = ?').run(now, row.code_hash);
      const deviceId = this.id('dev');
      const kind = enumValue(deviceKind || 'browser', 'device_kind', ['browser', 'ios', 'android', 'desktop', 'test']);
      this.db.prepare(`
        INSERT INTO devices(id, user_id, name, kind, roles_json, created_at, last_seen_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      `).run(deviceId, row.user_id, requiredString(deviceName || 'Mellon device', 'device_name', { max: 128 }), kind, row.roles_json, now, now);
      return this.#issueDeviceTokenPair(row.user_id, deviceId, this.id('fam'), now);
    });
  }

  #issueDeviceTokenPair(userId, deviceId, familyId, now = this.now()) {
    const accessToken = this.id('mat', 32);
    const refreshToken = this.id('mrt', 48);
    const insert = this.db.prepare(`
      INSERT INTO device_tokens(id, user_id, device_id, token_hash, kind, family_id, expires_at, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)
    `);
    insert.run(this.id('tok'), userId, deviceId, tokenDigest(accessToken, this.config.tokenPepper), 'access', familyId, now + this.config.accessTokenTtlMs, now);
    insert.run(this.id('tok'), userId, deviceId, tokenDigest(refreshToken, this.config.tokenPepper), 'refresh', familyId, now + this.config.refreshTokenTtlMs, now);
    return {
      token_type: 'Bearer',
      access_token: accessToken,
      expires_in: Math.floor(this.config.accessTokenTtlMs / 1000),
      refresh_token: refreshToken,
      refresh_expires_in: Math.floor(this.config.refreshTokenTtlMs / 1000),
      device_id: deviceId,
    };
  }

  refreshDeviceToken(refreshToken) {
    requiredString(refreshToken, 'refresh_token', { max: 256 });
    const now = this.now();
    const result = transaction(this.db, () => {
      const row = this.db.prepare(`
        SELECT t.*, d.revoked_at AS device_revoked_at, u.disabled_at
        FROM device_tokens t
        JOIN devices d ON d.id = t.device_id
        JOIN users u ON u.id = t.user_id
        WHERE t.token_hash = ? AND t.kind = 'refresh'
      `).get(tokenDigest(refreshToken, this.config.tokenPepper));
      invariant(row, 400, 'invalid_grant', 'Refresh credential is invalid');
      if (row.consumed_at) {
        this.db.prepare('UPDATE devices SET revoked_at = COALESCE(revoked_at, ?) WHERE id = ?').run(now, row.device_id);
        this.db.prepare('UPDATE device_tokens SET revoked_at = COALESCE(revoked_at, ?) WHERE family_id = ?').run(now, row.family_id);
        return { refreshReuse: true };
      }
      invariant(!row.revoked_at && !row.device_revoked_at && !row.disabled_at, 401, 'credential_revoked', 'Credential is revoked');
      invariant(row.expires_at > now, 400, 'invalid_grant', 'Refresh credential expired');
      this.db.prepare('UPDATE device_tokens SET consumed_at = ? WHERE id = ?').run(now, row.id);
      this.db.prepare("UPDATE device_tokens SET revoked_at = ? WHERE device_id = ? AND kind = 'access' AND revoked_at IS NULL")
        .run(now, row.device_id);
      return this.#issueDeviceTokenPair(row.user_id, row.device_id, row.family_id, now);
    });
    if (result.refreshReuse) {
      throw new HttpError(400, 'refresh_reuse_detected', 'Refresh credential reuse revoked the device session');
    }
    return result;
  }

  authenticateAccess(token) {
    if (!token) throw new HttpError(401, 'authentication_required', 'Bearer access token is required');
    const now = this.now();
    const row = this.db.prepare(`
      SELECT t.user_id, t.device_id, t.expires_at, t.revoked_at,
             d.roles_json, d.revoked_at AS device_revoked_at,
             u.display_name, u.disabled_at
      FROM device_tokens t
      JOIN devices d ON d.id = t.device_id
      JOIN users u ON u.id = t.user_id
      WHERE t.token_hash = ? AND t.kind = 'access'
    `).get(tokenDigest(token, this.config.tokenPepper));
    invariant(row && !row.revoked_at && !row.device_revoked_at && !row.disabled_at && row.expires_at > now,
      401, 'invalid_token', 'Access token is invalid, expired, or revoked');
    this.db.prepare('UPDATE devices SET last_seen_at = ? WHERE id = ?').run(now, row.device_id);
    return {
      userId: row.user_id,
      deviceId: row.device_id,
      displayName: row.display_name,
      roles: parseJson(row.roles_json, []),
    };
  }

  authenticateHost(token) {
    if (!token) throw new HttpError(401, 'authentication_required', 'Host bearer credential is required');
    const now = this.now();
    const row = this.db.prepare(`
      SELECT h.*, c.expires_at, c.revoked_at AS credential_revoked_at
      FROM host_credentials c JOIN hosts h ON h.id = c.host_id
      WHERE c.token_hash = ?
    `).get(tokenDigest(token, this.config.tokenPepper));
    invariant(row && !row.revoked_at && !row.credential_revoked_at && row.expires_at > now,
      401, 'invalid_host_token', 'Host credential is invalid, expired, or revoked');
    transaction(this.db, () => {
      this.db.prepare("UPDATE hosts SET last_seen_at = ?, status = CASE WHEN status = 'offline' THEN 'online' ELSE status END WHERE id = ?")
        .run(now, row.id);
      if (row.status === 'offline') this.#emitHostStatus({ ...row, status: 'online', last_seen_at: now });
    });
    return { hostId: row.id, userId: row.user_id };
  }

  requireRole(actor, role) {
    invariant(actor.roles.includes(role) || actor.roles.includes('admin'), 403, 'insufficient_role', `${role} role is required`);
  }

  listDevices(actor) {
    return this.db.prepare(`
      SELECT id, name, kind, roles_json, created_at, last_seen_at, revoked_at
      FROM devices WHERE user_id = ? ORDER BY created_at
    `).all(actor.userId).map((row) => ({ ...row, roles: parseJson(row.roles_json, []), roles_json: undefined }));
  }

  revokeDevice(actor, deviceId) {
    const row = this.db.prepare('SELECT * FROM devices WHERE id = ? AND user_id = ?').get(deviceId, actor.userId);
    invariant(row, 404, 'device_not_found', 'Device was not found');
    const now = this.now();
    transaction(this.db, () => {
      this.db.prepare('UPDATE devices SET revoked_at = COALESCE(revoked_at, ?) WHERE id = ?').run(now, deviceId);
      this.db.prepare('UPDATE device_tokens SET revoked_at = COALESCE(revoked_at, ?) WHERE device_id = ?').run(now, deviceId);
      this.db.prepare('UPDATE push_tokens SET revoked_at = COALESCE(revoked_at, ?) WHERE device_id = ?').run(now, deviceId);
      this.#emitEvent({
        userId: actor.userId,
        eventType: 'device.revoked',
        payload: {
          id: row.id,
          display_name: row.name,
          platform: row.kind,
          roles: parseJson(row.roles_json, []),
          created_at: row.created_at,
          last_seen_at: row.last_seen_at,
          revoked_at: row.revoked_at || now,
        },
      });
    });
    return { device_id: deviceId, revoked_at: row.revoked_at || now };
  }

  createPairingCode(actor) {
    this.requireRole(actor, 'controller');
    const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    const bytes = (this.config.randomBytes || randomBytes)(10);
    let code = '';
    for (const byte of bytes) code += alphabet[byte % alphabet.length];
    const now = this.now();
    this.db.prepare(`
      INSERT INTO pairing_codes(code_hash, user_id, created_by_device_id, expires_at, created_at)
      VALUES (?, ?, ?, ?, ?)
    `).run(tokenDigest(code, this.config.tokenPepper), actor.userId, actor.deviceId, now + this.config.pairingCodeTtlMs, now);
    return { code, expires_at: now + this.config.pairingCodeTtlMs };
  }

  pairHost({ code, name, platform, clientBucket = 'direct-client' }) {
    requiredString(code, 'code', { min: 8, max: 32, pattern: /^[A-Z2-9]+$/ });
    const now = this.now();
    const bucketHash = tokenDigest(requiredString(clientBucket, 'client_bucket', { max: 256 }), this.config.tokenPepper);
    const result = transaction(this.db, () => {
      this.db.prepare('DELETE FROM pairing_rate_limits WHERE window_started_at < ? AND blocked_until IS NULL')
        .run(now - this.config.pairingAttemptWindowMs * 2);
      this.db.prepare('DELETE FROM pairing_codes WHERE expires_at < ? AND used_at IS NOT NULL')
        .run(now - this.config.pairingAttemptWindowMs);
      let rate = this.db.prepare('SELECT * FROM pairing_rate_limits WHERE bucket_hash = ?').get(bucketHash);
      if (!rate || rate.window_started_at + this.config.pairingAttemptWindowMs <= now) {
        this.db.prepare(`
          INSERT INTO pairing_rate_limits(bucket_hash, window_started_at, attempts, blocked_until)
          VALUES (?, ?, 0, NULL)
          ON CONFLICT(bucket_hash) DO UPDATE SET window_started_at = excluded.window_started_at, attempts = 0, blocked_until = NULL
        `).run(bucketHash, now);
        rate = { attempts: 0, blocked_until: null };
      }
      if (rate.blocked_until && rate.blocked_until > now) return { rateLimited: true };
      const attempts = rate.attempts + 1;
      const blockedUntil = attempts > this.config.pairingAttemptLimit
        ? now + this.config.pairingAttemptWindowMs
        : null;
      this.db.prepare('UPDATE pairing_rate_limits SET attempts = ?, blocked_until = ? WHERE bucket_hash = ?')
        .run(attempts, blockedUntil, bucketHash);
      if (blockedUntil) return { rateLimited: true };
      const pairing = this.db.prepare('SELECT * FROM pairing_codes WHERE code_hash = ?')
        .get(tokenDigest(code, this.config.tokenPepper));
      if (!pairing || pairing.used_at || pairing.expires_at <= now || pairing.locked_at) {
        if (pairing) {
          const failures = pairing.failed_attempts + 1;
          this.db.prepare('UPDATE pairing_codes SET failed_attempts = ?, locked_at = ? WHERE code_hash = ?')
            .run(failures, failures >= this.config.pairingCodeFailureLimit ? now : pairing.locked_at, pairing.code_hash);
        }
        return { invalid: true };
      }
      this.db.prepare('UPDATE pairing_codes SET used_at = ? WHERE code_hash = ?').run(now, pairing.code_hash);
      const hostId = this.id('hst');
      this.db.prepare(`
        INSERT INTO hosts(id, user_id, name, platform, status, last_seen_at, created_at)
        VALUES (?, ?, ?, ?, 'online', ?, ?)
      `).run(hostId, pairing.user_id, requiredString(name, 'name', { max: 128 }),
        enumValue(platform, 'platform', ['macos', 'linux', 'windows', 'test']), now, now);
      const credential = this.id('mht', 48);
      this.db.prepare(`
        INSERT INTO host_credentials(id, host_id, token_hash, expires_at, created_at)
        VALUES (?, ?, ?, ?, ?)
      `).run(this.id('hcr'), hostId, tokenDigest(credential, this.config.tokenPepper), now + this.config.hostTokenTtlMs, now);
      this.#emitHostStatus({
        id: hostId, user_id: pairing.user_id, name, platform, status: 'online',
        last_seen_at: now, revoked_at: null,
      });
      return { value: { host_id: hostId, host_token: credential, expires_at: now + this.config.hostTokenTtlMs } };
    });
    if (result.rateLimited) throw new HttpError(429, 'pairing_rate_limited', 'Pairing is temporarily unavailable');
    if (result.invalid) throw new HttpError(400, 'invalid_pairing_code', 'Pairing code is invalid or unavailable');
    return result.value;
  }

  listHosts(actor) {
    return this.db.prepare(`
      SELECT id, name, platform, status, last_seen_at, created_at, revoked_at
      FROM hosts WHERE user_id = ? ORDER BY created_at
    `).all(actor.userId).map(cleanRow);
  }

  revokeHost(actor, hostId) {
    this.requireRole(actor, 'controller');
    const host = this.#ownedHost(actor.userId, hostId);
    const now = this.now();
    transaction(this.db, () => {
      this.db.prepare("UPDATE hosts SET status = 'revoked', revoked_at = COALESCE(revoked_at, ?) WHERE id = ?").run(now, hostId);
      this.db.prepare('UPDATE host_credentials SET revoked_at = COALESCE(revoked_at, ?) WHERE host_id = ?').run(now, hostId);
      this.#emitHostStatus({ ...host, status: 'revoked', revoked_at: host.revoked_at || now });
      const active = this.db.prepare("SELECT * FROM turns WHERE host_id = ? AND status IN ('queued', 'running', 'waitingForApproval')").all(hostId);
      for (const turn of active) this.#terminalTurn(turn, 'failed', 'host_revoked', now);
    });
    return { host_id: host.id, status: 'revoked', revoked_at: host.revoked_at || now };
  }

  registerHostWorkspace(hostActor, input) {
    const workspaceRef = requiredString(input.workspace_ref, 'workspace_ref', {
      min: 8, max: 160, pattern: /^[A-Za-z0-9_.:-]+$/,
    });
    const workspaceLabel = requiredString(input.workspace_label, 'workspace_label', {
      max: 160, pattern: /^[^\u0000-\u001f\u007f]+$/,
    });
    const refHash = tokenDigest(workspaceRef, this.config.tokenPepper);
    const now = this.now();
    const existing = this.db.prepare('SELECT * FROM host_workspaces WHERE host_id = ? AND ref_hash = ?')
      .get(hostActor.hostId, refHash);
    if (existing) {
      invariant(!existing.revoked_at, 409, 'workspace_revoked', 'Host workspace reference was revoked');
      this.db.prepare('UPDATE host_workspaces SET label = ? WHERE id = ?').run(workspaceLabel, existing.id);
      return { id: existing.id, workspace_label: workspaceLabel, created_at: existing.created_at };
    }
    const id = this.id('wsp');
    this.db.prepare(`
      INSERT INTO host_workspaces(id, host_id, user_id, ref_hash, ref_enc, label, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    `).run(id, hostActor.hostId, hostActor.userId, refHash,
      this.crypto.encryptJson({ reference: workspaceRef }, `host-workspace:${id}:ref`), workspaceLabel, now);
    return { id, workspace_label: workspaceLabel, created_at: now };
  }

  listHostWorkspaces(actor, hostId) {
    this.#ownedHost(actor.userId, hostId);
    return this.db.prepare(`
      SELECT * FROM host_workspaces WHERE host_id = ? AND user_id = ? AND revoked_at IS NULL ORDER BY label
    `).all(hostId, actor.userId).map((row) => ({
      id: row.id,
      host_id: row.host_id,
      workspace_label: row.label,
      created_at: row.created_at,
    }));
  }

  #ownedHost(userId, hostId) {
    const row = this.db.prepare('SELECT * FROM hosts WHERE id = ? AND user_id = ?').get(hostId, userId);
    invariant(row, 404, 'host_not_found', 'Host was not found');
    return row;
  }

  #emitHostStatus(host) {
    return this.#emitEvent({
      userId: host.user_id,
      eventType: 'host.status',
      payload: {
        id: host.id,
        display_name: host.name,
        platform: host.platform,
        status: host.status,
        last_seen_at: host.last_seen_at,
        revoked_at: host.revoked_at || null,
      },
    });
  }

  #applyHostStatus(host, status, now = this.now()) {
    this.db.prepare('UPDATE hosts SET status = ?, last_seen_at = ? WHERE id = ?').run(status, now, host.id);
    const result = { terminal_turns: 0 };
    if (host.status !== status) {
      result.sequence = this.#emitHostStatus({ ...host, status, last_seen_at: now });
    }
    if (status === 'offline') {
      const active = this.db.prepare(`
        SELECT * FROM turns
        WHERE host_id = ? AND status IN ('queued', 'running', 'waitingForApproval')
        ORDER BY created_at, id
      `).all(host.id);
      for (const turn of active) this.#terminalTurn(turn, 'failed', 'host_unavailable', now);
      result.terminal_turns = active.length;
    }
    if (result.sequence === undefined && result.terminal_turns === 0) result.state_replay = true;
    return result;
  }

  createProject(actor, input) {
    this.requireRole(actor, 'controller');
    object(input);
    const host = this.#ownedHost(actor.userId, requiredString(input.host_id, 'host_id', { max: 128 }));
    invariant(!host.revoked_at, 409, 'host_revoked', 'Host has been revoked');
    const now = this.now();
    const projectId = this.id('prj');
    let registeredWorkspace;
    let workspaceRef;
    if (input.workspace_id !== undefined) {
      const workspaceId = requiredString(input.workspace_id, 'workspace_id', { max: 128 });
      registeredWorkspace = this.db.prepare(`
        SELECT * FROM host_workspaces
        WHERE id = ? AND host_id = ? AND user_id = ? AND revoked_at IS NULL
      `).get(workspaceId, host.id, actor.userId);
      if (registeredWorkspace) {
        workspaceRef = this.crypto.decryptJson(
          registeredWorkspace.ref_enc,
          `host-workspace:${registeredWorkspace.id}:ref`,
        ).reference;
      }
    } else {
      workspaceRef = requiredString(input.workspace_ref, 'workspace_ref', {
        min: 8, max: 160, pattern: /^[A-Za-z0-9_.:-]+$/,
      });
      registeredWorkspace = this.db.prepare(`
        SELECT * FROM host_workspaces
        WHERE host_id = ? AND user_id = ? AND ref_hash = ? AND revoked_at IS NULL
      `).get(host.id, actor.userId, tokenDigest(workspaceRef, this.config.tokenPepper));
    }
    invariant(registeredWorkspace, 404, 'workspace_not_found', 'Opaque workspace reference is not registered to this host');
    workspaceRef = requiredString(workspaceRef, 'workspace_ref', {
      min: 8, max: 160, pattern: /^[A-Za-z0-9_.:-]+$/,
    });
    const workspaceLabel = requiredString(registeredWorkspace.label, 'workspace_label', {
      max: 160, pattern: /^[^\u0000-\u001f\u007f]+$/,
    });
    const workspace = {
      reference: workspaceRef,
      registered_workspace_id: registeredWorkspace.id,
      approved_by_device_id: actor.deviceId,
      approved_at: now,
    };
    transaction(this.db, () => {
      this.db.prepare(`
        INSERT INTO projects(id, user_id, host_id, name, workspace_label, workspace_enc, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      `).run(projectId, actor.userId, host.id, requiredString(input.name, 'name', { max: 128 }), workspaceLabel,
        this.crypto.encryptJson(workspace, `project:${projectId}:workspace`), now, now);
      this.#emitEvent({
        userId: actor.userId,
        projectId,
        eventType: 'project.created',
        payload: this.getProject(actor, projectId),
      });
    });
    return this.getProject(actor, projectId);
  }

  listProjects(actor) {
    return this.db.prepare(`
      SELECT p.id, p.host_id, p.name, p.workspace_label, p.archived_at, p.created_at, p.updated_at,
             h.status AS host_status, h.last_seen_at AS host_last_seen_at
      FROM projects p JOIN hosts h ON h.id = p.host_id
      WHERE p.user_id = ? ORDER BY p.updated_at DESC
    `).all(actor.userId).map(cleanRow);
  }

  getProject(actor, projectId) {
    const row = this.db.prepare(`
      SELECT p.id, p.host_id, p.name, p.workspace_label, p.archived_at, p.created_at, p.updated_at,
             h.status AS host_status, h.last_seen_at AS host_last_seen_at
      FROM projects p JOIN hosts h ON h.id = p.host_id
      WHERE p.id = ? AND p.user_id = ?
    `).get(projectId, actor.userId);
    invariant(row, 404, 'project_not_found', 'Project was not found');
    return cleanRow(row);
  }

  updateProject(actor, projectId, input) {
    this.requireRole(actor, 'controller');
    const existing = this.getProject(actor, projectId);
    const now = this.now();
    const name = input.name === undefined ? existing.name : requiredString(input.name, 'name', { max: 128 });
    const workspaceLabel = input.workspace_label === undefined
      ? existing.workspace_label
      : requiredString(input.workspace_label, 'workspace_label', {
        max: 160, pattern: /^[^\u0000-\u001f\u007f]+$/,
      });
    const archivedAt = input.archived === undefined ? existing.archived_at : (input.archived ? now : null);
    this.db.prepare('UPDATE projects SET name = ?, workspace_label = ?, archived_at = ?, updated_at = ? WHERE id = ?')
      .run(name, workspaceLabel, archivedAt, now, projectId);
    const updated = this.getProject(actor, projectId);
    this.#emitEvent({
      userId: actor.userId, projectId, eventType: 'project.updated',
      payload: updated,
    });
    return updated;
  }

  deleteProject(actor, projectId) {
    this.requireRole(actor, 'controller');
    const existing = this.getProject(actor, projectId);
    const count = this.db.prepare('SELECT COUNT(*) AS count FROM threads WHERE project_id = ?').get(projectId).count;
    invariant(count === 0, 409, 'project_not_empty', 'Archive a project with conversations instead of deleting it');
    this.db.prepare('DELETE FROM projects WHERE id = ?').run(projectId);
    return { project_id: existing.id, deleted: true };
  }

  createThread(actor, projectId, input) {
    this.requireRole(actor, 'controller');
    const project = this.getProject(actor, projectId);
    invariant(!project.archived_at, 409, 'project_archived', 'Project is archived');
    const now = this.now();
    const threadId = this.id('thr');
    const title = requiredString(input.title || 'New conversation', 'title', { max: 200 });
    this.db.prepare(`
      INSERT INTO threads(id, project_id, user_id, host_id, title, model, created_at, updated_at, last_activity_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(threadId, projectId, actor.userId, project.host_id, title,
      optionalString(input.model, 'model', { max: 128 }), now, now, now);
    const created = this.getThread(actor, threadId);
    this.#emitEvent({ userId: actor.userId, projectId, threadId, eventType: 'thread.created', payload: created });
    return created;
  }

  listThreads(actor, projectId) {
    this.getProject(actor, projectId);
    return this.db.prepare(`
      SELECT id, project_id, host_id, title, model, codex_thread_id,
             archived_at, created_at, updated_at, last_activity_at
      FROM threads WHERE project_id = ? AND user_id = ? ORDER BY last_activity_at DESC
    `).all(projectId, actor.userId).map(cleanRow);
  }

  getThread(actor, threadId) {
    const row = this.db.prepare(`
      SELECT id, project_id, host_id, title, model, codex_thread_id,
             archived_at, created_at, updated_at, last_activity_at
      FROM threads WHERE id = ? AND user_id = ?
    `).get(threadId, actor.userId);
    invariant(row, 404, 'thread_not_found', 'Conversation was not found');
    return cleanRow(row);
  }

  updateThread(actor, threadId, input) {
    this.requireRole(actor, 'controller');
    object(input);
    invariant(input.hostId === undefined && input.host_id === undefined, 409, 'thread_host_immutable',
      'Conversation host assignment is immutable; create a new conversation to use another host');
    const existing = this.getThread(actor, threadId);
    const now = this.now();
    const title = input.title === undefined ? existing.title : requiredString(input.title, 'title', { max: 200 });
    const model = input.model === undefined ? existing.model : optionalString(input.model, 'model', { max: 128 });
    const archivedAt = input.archived === undefined ? existing.archived_at : (input.archived ? now : null);
    this.db.prepare('UPDATE threads SET title = ?, model = ?, archived_at = ?, updated_at = ? WHERE id = ?')
      .run(title, model, archivedAt, now, threadId);
    const updated = this.getThread(actor, threadId);
    this.#emitEvent({ userId: actor.userId, projectId: existing.project_id, threadId,
      eventType: 'thread.updated', payload: updated });
    return updated;
  }

  deleteThread(actor, threadId) {
    this.requireRole(actor, 'controller');
    const existing = this.getThread(actor, threadId);
    const active = this.db.prepare(`
      SELECT 1 FROM turns
      WHERE thread_id = ? AND status IN ('queued', 'running', 'waitingForApproval')
      LIMIT 1
    `).get(threadId);
    invariant(!active, 409, 'thread_active', 'Stop the active response before permanently deleting this conversation');
    const storedMedia = this.db.prepare('SELECT storage_key FROM attachments WHERE thread_id = ?')
      .all(threadId).map((row) => ({ storageKey: row.storage_key }));
    transaction(this.db, () => {
      // This command deliberately has no thread foreign key so the cleanup survives the
      // cascade that removes the control-plane copy of the conversation.
      this.#queueHostCommand({
        hostId: existing.host_id,
        userId: actor.userId,
        deviceId: actor.deviceId,
        projectId: existing.project_id,
        commandType: 'thread.delete',
        commandKey: `thread-delete:${threadId}`,
        payload: {
          thread_id: threadId,
          codex_thread_id: existing.codex_thread_id,
        },
      });
      this.db.prepare('DELETE FROM threads WHERE id = ?').run(threadId);
      // The deleted ID stays in the encrypted payload while the nullable foreign key remains
      // clear, allowing every enrolled device to remove its local copy without retaining the row.
      this.#emitEvent({
        userId: actor.userId,
        projectId: existing.project_id,
        eventType: 'thread.deleted',
        payload: { id: existing.id, thread_id: existing.id },
      });
    });
    for (const media of storedMedia) this.#removeMediaIfUnreferenced(media);
    return { thread_id: existing.id, deleted: true };
  }

  createTurn(actor, threadId, input, idempotencyHeader) {
    this.requireRole(actor, 'controller');
    object(input);
    const thread = this.getThread(actor, threadId);
    invariant(!thread.archived_at, 409, 'thread_archived', 'Conversation is archived');
    const idempotencyKey = validateIdempotencyKey(idempotencyHeader || input.idempotency_key);
    const prompt = requiredString(input.prompt, 'prompt', { max: this.config.maxFrameBytes });
    const attachmentIds = input.attachment_ids || [];
    invariant(Array.isArray(attachmentIds) && attachmentIds.length <= 10, 400, 'invalid_request', 'attachment_ids must contain at most 10 entries');
    const requestHash = canonicalDigest({
      operation: 'startTurn', thread_id: threadId, prompt,
      attachment_ids: [...attachmentIds],
    });
    const existing = this.db.prepare(`
      SELECT * FROM turns WHERE device_id = ? AND thread_id = ? AND idempotency_key = ?
    `).get(actor.deviceId, threadId, idempotencyKey);
    if (existing) {
      invariant(safeEqualHex(existing.request_hash, requestHash), 409, 'idempotency_conflict',
        'Idempotency key was already used with a different start-turn request');
      return { turn: this.#publicTurn(existing), idempotent_replay: true };
    }
    const attachmentManifests = [];
    for (const attachmentId of attachmentIds) {
      const attachment = this.db.prepare(`
        SELECT * FROM attachments WHERE id = ? AND user_id = ? AND project_id = ? AND thread_id = ?
      `).get(attachmentId, actor.userId, thread.project_id, threadId);
      invariant(attachment, 404, 'attachment_not_found', 'Attachment was not found in this project');
      attachmentManifests.push(this.#hostAttachmentManifest(attachment));
    }

    const now = this.now();
    const turnId = this.id('trn');
    const projectRow = this.db.prepare('SELECT workspace_enc FROM projects WHERE id = ?').get(thread.project_id);
    const workspace = this.crypto.decryptJson(projectRow.workspace_enc, `project:${thread.project_id}:workspace`);
    transaction(this.db, () => {
      this.db.prepare(`
        INSERT INTO turns(
          id, project_id, thread_id, user_id, device_id, host_id, idempotency_key,
          request_hash, prompt_enc, status, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'queued', ?, ?)
      `).run(turnId, thread.project_id, threadId, actor.userId, actor.deviceId, thread.host_id, idempotencyKey,
        requestHash,
        this.crypto.encryptJson({ prompt, attachment_ids: attachmentIds }, `turn:${turnId}:prompt`), now, now);
      this.db.prepare('UPDATE threads SET updated_at = ?, last_activity_at = ? WHERE id = ?').run(now, now, threadId);
      this.#queueHostCommand({
        hostId: thread.host_id,
        userId: actor.userId,
        projectId: thread.project_id,
        threadId,
        turnId,
        commandType: 'turn.start',
        commandKey: `turn:${turnId}:start`,
        deviceId: actor.deviceId,
        requestHash,
        payload: {
          protocol_version: this.config.protocolVersion,
          project_id: thread.project_id,
          thread_id: threadId,
          turn_id: turnId,
          text: prompt,
          attachments: attachmentManifests,
          model: thread.model,
          workspace_ref: workspace.reference,
        },
      });
      this.#emitEvent({
        userId: actor.userId, projectId: thread.project_id, threadId, turnId,
        eventType: 'turn.queued', payload: this.#turnEventPayload({
          id: turnId, thread_id: threadId, idempotency_key: idempotencyKey, created_at: now,
        }, 'queued'),
      });
    });
    return { turn: this.getTurn(actor, turnId), idempotent_replay: false };
  }

  getTurn(actor, turnId) {
    const row = this.db.prepare('SELECT * FROM turns WHERE id = ? AND user_id = ?').get(turnId, actor.userId);
    invariant(row, 404, 'turn_not_found', 'Turn was not found');
    return this.#publicTurn(row);
  }

  listTurns(actor, threadId) {
    this.getThread(actor, threadId);
    return this.db.prepare('SELECT * FROM turns WHERE thread_id = ? AND user_id = ? ORDER BY created_at')
      .all(threadId, actor.userId).map((row) => this.#publicTurn(row));
  }

  listItems(actor, turnId) {
    this.getTurn(actor, turnId);
    return this.db.prepare('SELECT * FROM items WHERE turn_id = ? ORDER BY created_at, id').all(turnId).map((row) => ({
      id: row.id,
      turn_id: row.turn_id,
      project_id: row.project_id,
      thread_id: row.thread_id,
      item_type: row.item_type,
      status: row.status,
      payload: this.crypto.decryptJson(row.payload_enc, `item:${row.id}`),
      created_at: row.created_at,
      updated_at: row.updated_at,
    }));
  }

  listThreadItems(actor, threadId) {
    this.getThread(actor, threadId);
    return this.db.prepare('SELECT * FROM items WHERE thread_id = ? ORDER BY created_at, id').all(threadId).map((row) => ({
      id: row.id,
      turn_id: row.turn_id,
      project_id: row.project_id,
      thread_id: row.thread_id,
      item_type: row.item_type,
      status: row.status,
      payload: this.crypto.decryptJson(row.payload_enc, `item:${row.id}`),
      created_at: row.created_at,
      updated_at: row.updated_at,
    }));
  }

  listThreadArtifacts(actor, threadId) {
    this.getThread(actor, threadId);
    return this.db.prepare(`
      SELECT * FROM artifact_manifests
      WHERE user_id = ? AND thread_id = ?
      ORDER BY created_at, id
    `).all(actor.userId, threadId).map((row) => this.#publicArtifact(row));
  }

  #publicTurn(row) {
    return {
      id: row.id,
      project_id: row.project_id,
      thread_id: row.thread_id,
      host_id: row.host_id,
      status: row.status,
      idempotency_key: row.idempotency_key,
      codex_turn_id: row.codex_turn_id || null,
      terminal_error_category: row.terminal_error_category,
      created_at: row.created_at,
      started_at: row.started_at || null,
      updated_at: row.updated_at,
      terminal_at: row.terminal_at,
    };
  }

  commandTurn(actor, turnId, input, idempotencyHeader) {
    this.requireRole(actor, 'controller');
    object(input);
    const row = this.db.prepare('SELECT * FROM turns WHERE id = ? AND user_id = ?').get(turnId, actor.userId);
    invariant(row, 404, 'turn_not_found', 'Turn was not found');
    invariant(!TERMINAL.has(row.status), 409, 'turn_terminal', 'Turn has already reached a terminal state');
    const action = enumValue(input.action, 'action', ['steer', 'interrupt']);
    const idempotencyKey = validateIdempotencyKey(idempotencyHeader || input.idempotency_key);
    const attachmentIds = input.attachment_ids || [];
    invariant(Array.isArray(attachmentIds) && attachmentIds.length <= 10,
      400, 'invalid_request', 'attachment_ids must contain at most 10 entries');
    const normalizedPrompt = action === 'steer'
      ? requiredString(input.prompt, 'prompt', { max: this.config.maxFrameBytes })
      : null;
    const requestHash = canonicalDigest({
      operation: `turn.${action}`, turn_id: turnId,
      prompt: normalizedPrompt, attachment_ids: [...attachmentIds],
    });
    const commandKey = `${actor.deviceId}:turn:${turnId}:${action}:${idempotencyKey}`;
    const existing = this.db.prepare('SELECT * FROM host_commands WHERE user_id = ? AND command_key = ?')
      .get(actor.userId, commandKey);
    if (existing) {
      invariant(safeEqualHex(existing.request_hash, requestHash), 409, 'idempotency_conflict',
        'Idempotency key was already used with a different turn command');
      return { command_id: existing.id, status: existing.status, idempotent_replay: true };
    }
    const payload = { action, turn_id: turnId };
    if (action === 'steer') {
      payload.text = normalizedPrompt;
      payload.attachments = attachmentIds.map((attachmentId) => {
        const attachment = this.db.prepare(`
          SELECT * FROM attachments WHERE id = ? AND user_id = ? AND project_id = ? AND thread_id = ?
        `).get(attachmentId, actor.userId, row.project_id, row.thread_id);
        invariant(attachment, 404, 'attachment_not_found', 'Attachment was not found in this conversation');
        return this.#hostAttachmentManifest(attachment);
      });
    }
    const command = this.#queueHostCommand({
      hostId: row.host_id, userId: actor.userId, projectId: row.project_id,
      threadId: row.thread_id, turnId, commandType: `turn.${action}`,
      commandKey, payload, deviceId: actor.deviceId, requestHash,
    });
    this.#emitEvent({
      userId: actor.userId, projectId: row.project_id, threadId: row.thread_id, turnId,
      eventType: `turn.${action}_requested`,
      payload: { ...this.#turnEventPayload(row, row.status), command_id: command.id },
    });
    return { command_id: command.id, status: command.status, idempotent_replay: false };
  }

  #queueHostCommand({
    hostId, userId, deviceId = null, projectId = null, threadId = null, turnId = null,
    commandType, commandKey, requestHash = null, payload,
  }) {
    const effectiveRequestHash = requestHash || canonicalDigest(payload);
    const encodedSize = Buffer.byteLength(JSON.stringify(payload));
    invariant(encodedSize <= this.config.maxFrameBytes, 413, 'frame_too_large', 'Host command exceeds the maximum frame size');
    const id = this.id('cmd');
    const now = this.now();
    this.db.prepare(`
      INSERT INTO host_commands(
        id, host_id, user_id, device_id, project_id, thread_id, turn_id,
        command_type, command_key, request_hash, payload_enc, status, created_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'queued', ?)
    `).run(id, hostId, userId, deviceId, projectId, threadId, turnId, commandType, commandKey, effectiveRequestHash,
      this.crypto.encryptJson(payload, `host-command:${id}`), now);
    return { id, status: 'queued' };
  }

  pollHostCommands(hostActor, { limit = 50 } = {}) {
    const boundedLimit = Math.max(1, Math.min(Number(limit) || 50, this.config.maxBatchFrames));
    const rows = this.db.prepare(`
      SELECT * FROM host_commands
      WHERE host_id = ? AND status IN ('queued', 'delivered')
      ORDER BY created_at, id LIMIT ?
    `).all(hostActor.hostId, boundedLimit);
    const commands = [];
    let bytes = 64;
    const now = this.now();
    transaction(this.db, () => {
      for (const row of rows) {
        const command = {
          command_id: row.id,
          command_key: row.command_key,
          type: row.command_type,
          host_id: row.host_id,
          project_id: row.project_id,
          thread_id: row.thread_id,
          turn_id: row.turn_id,
          payload: this.crypto.decryptJson(row.payload_enc, `host-command:${row.id}`),
          created_at: row.created_at,
        };
        const commandBytes = Buffer.byteLength(JSON.stringify(command));
        if (commands.length && bytes + commandBytes > this.config.maxResponseBytes) break;
        invariant(commandBytes <= this.config.maxResponseBytes, 413, 'frame_too_large', 'Stored host command exceeds response bound');
        bytes += commandBytes;
        commands.push(command);
        this.db.prepare("UPDATE host_commands SET status = 'delivered', delivered_at = COALESCE(delivered_at, ?) WHERE id = ?")
          .run(now, row.id);
      }
    });
    return { commands, retry_after_ms: commands.length ? 0 : 1000 };
  }

  heartbeatHost(hostActor, input = {}) {
    const status = enumValue(input.status || 'online', 'status', ['online', 'busy', 'offline']);
    const now = this.now();
    const host = this.db.prepare('SELECT * FROM hosts WHERE id = ? AND user_id = ?').get(hostActor.hostId, hostActor.userId);
    const transition = transaction(this.db, () => this.#applyHostStatus(host, status, now));
    return {
      host_id: hostActor.hostId,
      status,
      last_seen_at: now,
      terminal_turns: transition.terminal_turns,
    };
  }

  acknowledgeHostCommand(hostActor, commandId, input) {
    const state = enumValue(input.state, 'state', ['accepted', 'completed', 'failed']);
    const row = this.db.prepare('SELECT * FROM host_commands WHERE id = ? AND host_id = ?').get(commandId, hostActor.hostId);
    invariant(row, 404, 'command_not_found', 'Host command was not found');
    const rank = { queued: 0, delivered: 1, accepted: 2, completed: 3, failed: 3 };
    invariant(rank[state] >= rank[row.status], 409, 'command_state_regression', 'Host command state cannot move backwards');
    if (row.status === 'completed' || row.status === 'failed') {
      invariant(row.status === state, 409, 'command_already_terminal', 'Host command has another terminal state');
      return { command_id: row.id, state: row.status, idempotent_replay: true };
    }
    this.db.prepare('UPDATE host_commands SET status = ?, acked_at = ? WHERE id = ?').run(state, this.now(), row.id);
    return { command_id: row.id, state, idempotent_replay: false };
  }

  ingestHostEvents(hostActor, frames) {
    invariant(Array.isArray(frames), 400, 'invalid_request', 'events must be an array');
    invariant(frames.length > 0 && frames.length <= this.config.maxBatchFrames,
      413, 'too_many_frames', `A batch may contain at most ${this.config.maxBatchFrames} frames`);
    const results = [];
    transaction(this.db, () => {
      for (const raw of frames) {
        object(raw, 'event');
        invariant(Buffer.byteLength(JSON.stringify(raw)) <= this.config.maxFrameBytes,
          413, 'frame_too_large', 'Host event exceeds the maximum frame size');
        const hostEventId = requiredString(raw.host_event_id, 'host_event_id', {
          min: 8, max: 128, pattern: /^[A-Za-z0-9._:-]+$/,
        });
        const receipt = this.db.prepare(`
          INSERT OR IGNORE INTO host_event_receipts(host_id, host_event_id, received_at) VALUES (?, ?, ?)
        `).run(hostActor.hostId, hostEventId, this.now());
        if (receipt.changes === 0) {
          results.push({ host_event_id: hostEventId, duplicate: true });
          continue;
        }
        const hostSequence = Number(raw.host_sequence);
        if (raw.host_sequence !== undefined) {
          const host = this.db.prepare('SELECT last_event_sequence FROM hosts WHERE id = ?').get(hostActor.hostId);
          invariant(Number.isSafeInteger(hostSequence) && hostSequence > host.last_event_sequence,
            409, 'host_event_reordered', 'Host event sequence must increase monotonically');
          this.db.prepare('UPDATE hosts SET last_event_sequence = ? WHERE id = ?').run(hostSequence, hostActor.hostId);
        }
        const result = this.#applyHostEvent(hostActor, raw);
        results.push({ host_event_id: hostEventId, duplicate: false, ...result });
      }
    });
    return { accepted: results };
  }

  #hostTurn(hostActor, frame) {
    const turnId = requiredString(frame.turn_id, 'turn_id', { max: 128 });
    const turn = this.db.prepare('SELECT * FROM turns WHERE id = ? AND host_id = ? AND user_id = ?')
      .get(turnId, hostActor.hostId, hostActor.userId);
    invariant(turn, 404, 'turn_not_found', 'Turn was not found for this host');
    if (frame.project_id !== undefined) invariant(frame.project_id === turn.project_id, 409, 'binding_mismatch', 'project_id does not match turn');
    if (frame.thread_id !== undefined) invariant(frame.thread_id === turn.thread_id, 409, 'binding_mismatch', 'thread_id does not match turn');
    return turn;
  }

  #applyHostEvent(hostActor, frame) {
    const type = enumValue(frame.type, 'type', [
      'thread.updated',
      'turn.started', 'turn.completed', 'turn.failed', 'turn.interrupted',
      'item.upsert', 'item.delta', 'assistant.delta', 'reasoning.delta',
      'approval.required', 'approval.resolved', 'artifact.created', 'host.status',
    ]);
    if (type === 'host.status') {
      const status = enumValue(frame.payload?.status || frame.payload?.state, 'status', ['online', 'busy', 'offline']);
      const host = this.db.prepare('SELECT * FROM hosts WHERE id = ? AND user_id = ?').get(hostActor.hostId, hostActor.userId);
      const now = this.now();
      return this.#applyHostStatus(host, status, now);
    }
    if (type === 'thread.updated') {
      const threadId = requiredString(frame.thread_id, 'thread_id', {
        max: 128, pattern: /^[A-Za-z0-9._:-]+$/,
      });
      const thread = this.db.prepare('SELECT * FROM threads WHERE id = ? AND host_id = ? AND user_id = ?')
        .get(threadId, hostActor.hostId, hostActor.userId);
      invariant(thread, 404, 'thread_not_found', 'Conversation was not found for this host');
      if (frame.project_id !== undefined) {
        invariant(frame.project_id === thread.project_id, 409, 'binding_mismatch', 'project_id does not match conversation');
      }
      const codexThreadId = requiredString(frame.codex_thread_id, 'codex_thread_id', {
        max: 160, pattern: /^[A-Za-z0-9._:-]+$/,
      });
      invariant(!thread.codex_thread_id || thread.codex_thread_id === codexThreadId,
        409, 'codex_thread_binding_mismatch', 'Conversation is already bound to another Codex thread');
      const collision = this.db.prepare(`
        SELECT id FROM threads WHERE host_id = ? AND codex_thread_id = ? AND id <> ?
      `).get(hostActor.hostId, codexThreadId, thread.id);
      invariant(!collision, 409, 'codex_thread_collision', 'Codex thread is already bound to another conversation');
      const now = this.now();
      this.db.prepare('UPDATE threads SET codex_thread_id = ?, updated_at = ? WHERE id = ?')
        .run(codexThreadId, now, thread.id);
      const updated = { ...thread, codex_thread_id: codexThreadId, updated_at: now };
      const sequence = this.#emitEvent({
        userId: thread.user_id, projectId: thread.project_id, threadId: thread.id,
        eventType: 'thread.updated',
        payload: {
          id: thread.id,
          project_id: thread.project_id,
          title: thread.title,
          model: thread.model,
          host_id: thread.host_id,
          codex_thread_id: codexThreadId,
          created_at: thread.created_at,
          updated_at: now,
          last_activity_at: thread.last_activity_at,
          archived_at: thread.archived_at,
          resumed: Boolean(frame.payload?.resumed),
        },
      });
      return { sequence, codex_thread_id: updated.codex_thread_id };
    }
    const turn = this.#hostTurn(hostActor, frame);
    const now = this.now();
    if (type === 'turn.started') {
      invariant(['queued', 'running', 'waitingForApproval'].includes(turn.status), 409, 'invalid_turn_transition', 'Terminal turn cannot start');
      const boundTurn = this.#bindCodexTurn(turn, frame.codex_turn_id, now);
      if (boundTurn.status !== 'running' || !turn.started_at ||
          (!turn.codex_turn_id && boundTurn.codex_turn_id)) {
        this.db.prepare("UPDATE turns SET status = 'running', started_at = COALESCE(started_at, ?), updated_at = ? WHERE id = ?")
          .run(now, now, turn.id);
        const updated = this.db.prepare('SELECT * FROM turns WHERE id = ?').get(turn.id);
        const sequence = this.#emitEvent({
          userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id, turnId: turn.id,
          eventType: type, payload: this.#turnEventPayload(updated, 'running'),
        });
        return { sequence };
      }
      return { state_replay: true };
    }
    if (type === 'turn.completed' || type === 'turn.failed' || type === 'turn.interrupted') {
      const status = type.slice('turn.'.length);
      const boundTurn = this.#bindCodexTurn(turn, frame.codex_turn_id, now);
      if (TERMINAL.has(turn.status)) {
        invariant(turn.status === status, 409, 'terminal_state_conflict', 'Turn already has another terminal state');
        return { state_replay: true };
      }
      const category = status === 'failed'
        ? requiredString(frame.error_category || 'upstream_error', 'error_category', { max: 128 })
        : null;
      const sequence = this.#terminalTurn(boundTurn, status, category, now);
      return { sequence };
    }
    if (type === 'artifact.created') {
      const artifactId = requiredString(frame.payload?.artifact_id, 'artifact_id', { max: 160 });
      const artifact = this.db.prepare(`
        SELECT id FROM artifact_manifests WHERE id = ? AND turn_id = ? AND thread_id = ? AND project_id = ?
      `).get(artifactId, turn.id, turn.thread_id, turn.project_id);
      invariant(artifact, 404, 'artifact_not_found', 'Host artifact manifest must be persisted before announcing it');
      return { artifact_id: artifactId, state_replay: true };
    }
    invariant(!TERMINAL.has(turn.status), 409, 'turn_terminal', 'Cannot append events to a terminal turn');
    if (type === 'item.upsert') return this.#upsertItem(turn, frame);
    if (type === 'item.delta' && frame.item_id && frame.item_type) return this.#appendItemDelta(turn, frame);
    if (type === 'approval.required') return this.#createApproval(turn, frame);
    if (type === 'approval.resolved') return this.#confirmApprovalResolution(turn, frame);

    const payload = object(frame.payload || {}, 'payload');
    const itemId = optionalString(frame.item_id, 'item_id', { max: 128 });
    const sequence = this.#emitEvent({
      userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id,
      turnId: turn.id, itemId, eventType: type, payload: { turn_id: turn.id, item_id: itemId, ...payload },
    });
    return { sequence };
  }

  #bindCodexTurn(turn, value, now) {
    if (value === undefined || value === null || value === '') return turn;
    const codexTurnId = requiredString(value, 'codex_turn_id', {
      max: 160, pattern: /^[A-Za-z0-9._:-]+$/,
    });
    invariant(!turn.codex_turn_id || turn.codex_turn_id === codexTurnId,
      409, 'codex_turn_binding_mismatch', 'Turn is already bound to another Codex turn');
    const collision = this.db.prepare(`
      SELECT id FROM turns WHERE host_id = ? AND codex_turn_id = ? AND id <> ?
    `).get(turn.host_id, codexTurnId, turn.id);
    invariant(!collision, 409, 'codex_turn_collision', 'Codex turn is already bound to another Mellon turn');
    if (!turn.codex_turn_id) {
      this.db.prepare('UPDATE turns SET codex_turn_id = ?, updated_at = ? WHERE id = ?')
        .run(codexTurnId, now, turn.id);
    }
    return { ...turn, codex_turn_id: codexTurnId, updated_at: Math.max(turn.updated_at, now) };
  }

  #upsertItem(turn, frame) {
    const itemId = requiredString(frame.item_id, 'item_id', { max: 128, pattern: /^[A-Za-z0-9._:-]+$/ });
    const itemType = requiredString(frame.item_type, 'item_type', { max: 64 });
    invariant(ITEM_TYPES.has(itemType), 400, 'invalid_item_type', 'Unknown item type');
    const itemStatus = enumValue(frame.item_status || 'completed', 'item_status', ['running', 'completed', 'failed']);
    const payload = object(frame.payload || {}, 'payload');
    const now = this.now();
    const existing = this.db.prepare('SELECT * FROM items WHERE id = ?').get(itemId);
    if (existing) {
      invariant(existing.turn_id === turn.id, 409, 'item_binding_mismatch', 'Item belongs to another turn');
      this.db.prepare('UPDATE items SET item_type = ?, status = ?, payload_enc = ?, updated_at = ? WHERE id = ?')
        .run(itemType, itemStatus, this.crypto.encryptJson(payload, `item:${itemId}`), now, itemId);
    } else {
      this.db.prepare(`
        INSERT INTO items(id, turn_id, project_id, thread_id, item_type, status, payload_enc, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      `).run(itemId, turn.id, turn.project_id, turn.thread_id, itemType, itemStatus,
        this.crypto.encryptJson(payload, `item:${itemId}`), now, now);
    }
    const sequence = this.#emitEvent({
      userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id, turnId: turn.id,
      itemId, eventType: existing ? 'item.updated' : 'item.created',
      payload: { turn_id: turn.id, item_id: itemId, item_type: itemType, status: itemStatus, payload },
    });
    return { sequence, item_id: itemId };
  }

  #appendItemDelta(turn, frame) {
    const itemId = requiredString(frame.item_id, 'item_id', { max: 128, pattern: /^[A-Za-z0-9._:-]+$/ });
    const itemType = requiredString(frame.item_type, 'item_type', { max: 64 });
    invariant(ITEM_TYPES.has(itemType), 400, 'invalid_item_type', 'Unknown item type');
    const delta = object(frame.payload || {}, 'payload');
    const now = this.now();
    const existing = this.db.prepare('SELECT * FROM items WHERE id = ?').get(itemId);
    let merged = delta;
    if (existing) {
      invariant(existing.turn_id === turn.id, 409, 'item_binding_mismatch', 'Item belongs to another turn');
      invariant(existing.item_type === itemType || existing.item_type === 'message',
        409, 'item_type_mismatch', 'Item delta kind does not match the stored item');
      const current = this.crypto.decryptJson(existing.payload_enc, `item:${itemId}`);
      merged = mergeItemDelta(current, delta);
      this.db.prepare('UPDATE items SET item_type = ?, status = ?, payload_enc = ?, updated_at = ? WHERE id = ?')
        .run(itemType, 'running', this.crypto.encryptJson(merged, `item:${itemId}`), now, itemId);
    } else {
      this.db.prepare(`
        INSERT INTO items(id, turn_id, project_id, thread_id, item_type, status, payload_enc, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, 'running', ?, ?, ?)
      `).run(itemId, turn.id, turn.project_id, turn.thread_id, itemType,
        this.crypto.encryptJson(merged, `item:${itemId}`), now, now);
    }
    const sequence = this.#emitEvent({
      userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id, turnId: turn.id,
      itemId, eventType: 'item.delta',
      payload: { turn_id: turn.id, item_id: itemId, item_type: itemType, status: 'running', payload: delta },
    });
    return { sequence, item_id: itemId };
  }

  #createApproval(turn, frame) {
    const itemId = requiredString(frame.item_id, 'item_id', { max: 128, pattern: /^[A-Za-z0-9._:-]+$/ });
    const existingItem = this.db.prepare('SELECT * FROM items WHERE id = ?').get(itemId);
    if (existingItem) {
      invariant(existingItem.turn_id === turn.id && existingItem.project_id === turn.project_id &&
        existingItem.thread_id === turn.thread_id,
      409, 'approval_item_binding_mismatch', 'Approval target item belongs to another conversation or turn');
    }
    invariant(!this.db.prepare("SELECT id FROM approvals WHERE item_id = ? AND status = 'pending'").get(itemId),
      409, 'approval_already_pending', 'A pending approval already targets this item');
    const action = object(frame.action, 'action');
    const hostApprovalId = requiredString(frame.host_approval_id, 'host_approval_id', {
      min: 1, max: 160, pattern: /^[A-Za-z0-9._:-]+$/,
    });
    const hostActionDigest = requiredString(frame.host_action_digest, 'host_action_digest', {
      min: 64, max: 64, pattern: /^[a-f0-9]{64}$/,
    });
    const requiredRole = enumValue(frame.required_role || 'approver', 'required_role', ['approver']);
    const now = this.now();
    const requestedExpiry = Number(frame.expires_at || (now + this.config.approvalTtlMs));
    invariant(Number.isSafeInteger(requestedExpiry) && requestedExpiry > now && requestedExpiry <= now + this.config.approvalTtlMs,
      400, 'invalid_approval_expiry', 'Approval expiry is outside the permitted window');
    const approvalId = this.id('apr');
    const binding = {
      version: 1,
      project_id: turn.project_id,
      thread_id: turn.thread_id,
      turn_id: turn.id,
      item_id: itemId,
      host_id: turn.host_id,
      host_approval_id: hostApprovalId,
      host_action_digest: hostActionDigest,
      action,
      required_role: requiredRole,
      expires_at: requestedExpiry,
    };
    const actionDigest = canonicalDigest(binding);
    const payload = this.#approvalEventPayload(approvalId, binding, actionDigest, 'pending');
    if (!existingItem) {
      this.db.prepare(`
        INSERT INTO items(id, turn_id, project_id, thread_id, item_type, payload_enc, created_at, updated_at)
        VALUES (?, ?, ?, ?, 'approval', ?, ?, ?)
      `).run(itemId, turn.id, turn.project_id, turn.thread_id,
        this.crypto.encryptJson(payload, `item:${itemId}`), now, now);
    }
    this.db.prepare(`
      INSERT INTO approvals(
        id, project_id, thread_id, turn_id, item_id, host_id, required_role,
        digest, action_enc, status, expires_at, created_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?)
    `).run(approvalId, turn.project_id, turn.thread_id, turn.id, itemId, turn.host_id,
      requiredRole, actionDigest, this.crypto.encryptJson(binding, `approval:${approvalId}:action`), requestedExpiry, now);
    this.db.prepare("UPDATE turns SET status = 'waitingForApproval', updated_at = ? WHERE id = ?")
      .run(now, turn.id);
    this.#emitEvent({
      userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id, turnId: turn.id,
      eventType: 'turn.status', payload: this.#turnEventPayload(turn, 'waitingForApproval'),
    });
    const sequence = this.#emitEvent({
      userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id, turnId: turn.id,
      itemId, eventType: 'approval.required', payload,
    });
    return { sequence, item_id: itemId, approval_id: approvalId, digest: actionDigest };
  }

  #approvalEventPayload(approvalId, binding, actionDigest, status) {
    return {
      approval_id: approvalId,
      project_id: binding.project_id,
      thread_id: binding.thread_id,
      turn_id: binding.turn_id,
      item_id: binding.item_id,
      host_id: binding.host_id,
      action_type: String(binding.action.kind || binding.action.type || 'action'),
      action_digest: actionDigest,
      expires_at: binding.expires_at,
      status,
      action: {
        ...binding.action,
        host_approval_id: binding.host_approval_id,
        host_action_digest: binding.host_action_digest,
      },
    };
  }

  #confirmApprovalResolution(turn, frame) {
    const suppliedApprovalId = optionalString(frame.payload?.approval_id, 'approval_id', { max: 160 });
    const status = enumValue(frame.payload?.status, 'status', ['accepted', 'declined']);
    const digestValue = optionalString(frame.payload?.digest, 'digest', {
      min: 64, max: 64, pattern: /^[a-f0-9]{64}$/,
    });
    const hostApprovalId = requiredString(frame.payload?.host_approval_id || frame.host_approval_id,
      'host_approval_id', { max: 160, pattern: /^[A-Za-z0-9._:-]+$/ });
    const hostActionDigest = requiredString(frame.payload?.host_action_digest || frame.host_action_digest,
      'host_action_digest', { min: 64, max: 64, pattern: /^[a-f0-9]{64}$/ });
    let approval;
    let binding;
    if (suppliedApprovalId) {
      approval = this.db.prepare('SELECT * FROM approvals WHERE id = ? AND turn_id = ? AND host_id = ?')
        .get(suppliedApprovalId, turn.id, turn.host_id);
      if (approval) binding = this.crypto.decryptJson(approval.action_enc, `approval:${approval.id}:action`);
    } else {
      const matches = [];
      const candidates = this.db.prepare('SELECT * FROM approvals WHERE turn_id = ? AND host_id = ?')
        .all(turn.id, turn.host_id);
      for (const candidate of candidates) {
        const candidateBinding = this.crypto.decryptJson(candidate.action_enc, `approval:${candidate.id}:action`);
        if (candidateBinding.host_approval_id === hostApprovalId &&
            safeEqualHex(candidateBinding.host_action_digest, hostActionDigest)) {
          matches.push({ approval: candidate, binding: candidateBinding });
        }
      }
      invariant(matches.length <= 1, 409, 'host_approval_collision', 'Host approval identity is ambiguous');
      approval = matches[0]?.approval;
      binding = matches[0]?.binding;
    }
    invariant(approval, 404, 'approval_not_found', 'Approval was not found for this host turn');
    if (digestValue) {
      invariant(safeEqualHex(approval.digest, digestValue), 409, 'approval_digest_mismatch', 'Host resolution digest does not match');
    }
    invariant(hostApprovalId === binding.host_approval_id &&
      safeEqualHex(hostActionDigest, binding.host_action_digest),
    409, 'host_approval_binding_mismatch', 'Host approval identity or digest does not match');
    if (approval.status === status) return { approval_id: approval.id, state_replay: true };
    invariant(approval.status === 'pending', 409, 'approval_state_mismatch',
      'Host resolution does not match the recorded client decision');

    const now = this.now();
    this.db.prepare('UPDATE approvals SET status = ?, resolved_at = ? WHERE id = ?')
      .run(status, now, approval.id);
    this.db.prepare("UPDATE turns SET status = 'running', updated_at = ? WHERE id = ? AND status = 'waitingForApproval'")
      .run(now, turn.id);
    const resolvedPayload = {
      ...this.#approvalEventPayload(approval.id, binding, approval.digest, status),
      reason: optionalString(frame.payload?.reason, 'reason', { max: 160 }),
    };
    const approvalItem = this.db.prepare("SELECT item_type FROM items WHERE id = ? AND turn_id = ?")
      .get(approval.item_id, turn.id);
    if (approvalItem?.item_type === 'approval') {
      this.db.prepare('UPDATE items SET payload_enc = ?, updated_at = ? WHERE id = ?')
        .run(this.crypto.encryptJson(resolvedPayload, `item:${approval.item_id}`), now, approval.item_id);
    }
    const sequence = this.#emitEvent({
      userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id,
      turnId: turn.id, itemId: approval.item_id, eventType: `approval.${status}`,
      payload: resolvedPayload,
    });
    const updatedTurn = this.db.prepare('SELECT * FROM turns WHERE id = ?').get(turn.id);
    const turnSequence = this.#emitEvent({
      userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id, turnId: turn.id,
      eventType: 'turn.status', payload: this.#turnEventPayload(updatedTurn, updatedTurn.status),
    });
    return { approval_id: approval.id, sequence, turn_sequence: turnSequence };
  }

  #terminalTurn(turn, status, errorCategory, now = this.now()) {
    this.db.prepare(`
      UPDATE turns SET status = ?, terminal_error_category = ?, updated_at = ?, terminal_at = ? WHERE id = ?
    `).run(status, errorCategory, now, now, turn.id);
    this.db.prepare('UPDATE threads SET updated_at = ?, last_activity_at = ? WHERE id = ?').run(now, now, turn.thread_id);
    return this.#emitEvent({
      userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id, turnId: turn.id,
      eventType: `turn.${status}`,
      payload: this.#turnEventPayload({ ...turn, terminal_at: now }, status, errorCategory),
    });
  }

  #turnEventPayload(turn, status, errorCategory = null) {
    return {
      id: turn.id,
      thread_id: turn.thread_id,
      client_idempotency_key: turn.idempotency_key,
      status,
      codex_turn_id: turn.codex_turn_id || null,
      created_at: turn.created_at,
      started_at: status === 'queued' ? null : (turn.started_at || turn.updated_at || turn.created_at),
      completed_at: TERMINAL.has(status) ? (turn.terminal_at || this.now()) : null,
      error_category: errorCategory,
    };
  }

  decideApproval(actor, approvalId, input) {
    object(input);
    this.requireRole(actor, 'approver');
    const decisionInput = input.decision === 'reject' ? 'decline' : input.decision;
    const decision = enumValue(decisionInput, 'decision', ['accept', 'decline']);
    const suppliedDigest = requiredString(input.digest, 'digest', { min: 64, max: 64, pattern: /^[a-f0-9]{64}$/ });
    const row = this.db.prepare(`
      SELECT a.*, t.user_id FROM approvals a JOIN turns t ON t.id = a.turn_id
      WHERE a.id = ? AND t.user_id = ?
    `).get(approvalId, actor.userId);
    invariant(row, 404, 'approval_not_found', 'Approval was not found');
    invariant(row.status === 'pending', 409, 'approval_replayed', 'Approval is no longer pending');
    const now = this.now();
    if (row.expires_at <= now) {
      this.db.prepare("UPDATE approvals SET status = 'expired' WHERE id = ? AND status = 'pending'").run(approvalId);
      throw new HttpError(410, 'approval_expired', 'Approval expired');
    }
    invariant(safeEqualHex(row.digest, suppliedDigest), 409, 'approval_digest_mismatch', 'Approval digest does not match the canonical action');
    const commandKey = `approval:${approvalId}:decision`;
    return transaction(this.db, () => {
      const binding = this.crypto.decryptJson(row.action_enc, `approval:${approvalId}:action`);
      const command = this.#queueHostCommand({
        hostId: row.host_id, userId: actor.userId, deviceId: actor.deviceId, projectId: row.project_id,
        threadId: row.thread_id, turnId: row.turn_id, commandType: 'approval.decision', commandKey,
        payload: {
          approval_id: approvalId,
          project_id: row.project_id,
          thread_id: row.thread_id,
          turn_id: row.turn_id,
          item_id: row.item_id,
          digest: row.digest,
          host_approval_id: binding.host_approval_id,
          host_action_digest: binding.host_action_digest,
          decision,
        },
      });
      const status = decision === 'accept' ? 'accepted' : 'declined';
      this.db.prepare(`
        UPDATE approvals
        SET status = ?, resolved_at = ?, resolved_by_device_id = ?, decision_command_id = ?
        WHERE id = ?
      `).run(status, now, actor.deviceId, command.id, approvalId);
      this.db.prepare("UPDATE turns SET status = 'running', updated_at = ? WHERE id = ? AND status = 'waitingForApproval'")
        .run(now, row.turn_id);
      const sequence = this.#emitEvent({
        userId: actor.userId, projectId: row.project_id, threadId: row.thread_id,
        turnId: row.turn_id, itemId: row.item_id, eventType: `approval.${status}`,
        payload: this.#approvalEventPayload(approvalId, binding, row.digest, status),
      });
      const turn = this.db.prepare('SELECT * FROM turns WHERE id = ?').get(row.turn_id);
      this.#emitEvent({
        userId: actor.userId, projectId: row.project_id, threadId: row.thread_id, turnId: row.turn_id,
        eventType: 'turn.status', payload: this.#turnEventPayload(turn, 'running'),
      });
      return { approval_id: approvalId, status, action_digest: row.digest, command_id: command.id, sequence };
    });
  }

  #emitEvent({ userId, projectId = null, threadId = null, turnId = null, itemId = null, eventType, payload }) {
    const eventId = this.id('evt');
    const now = this.now();
    const result = this.db.prepare(`
      INSERT INTO events(event_id, user_id, project_id, thread_id, turn_id, item_id, event_type, payload_enc, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(eventId, userId, projectId, threadId, turnId, itemId, eventType,
      this.crypto.encryptJson(payload, `event:${eventId}`), now);
    const sequence = Number(result.lastInsertRowid);
    const attention = ATTENTION_EVENTS.get(eventType);
    if (attention) {
      const devices = this.db.prepare(`
        SELECT DISTINCT d.id FROM devices d JOIN push_tokens p ON p.device_id = d.id
        WHERE d.user_id = ? AND d.revoked_at IS NULL AND p.revoked_at IS NULL
      `).all(userId);
      for (const device of devices) {
        const outboxId = this.id('psh');
        const opaquePayload = { event_id: eventId, attention };
        this.db.prepare(`
          INSERT INTO push_outbox(id, user_id, device_id, event_sequence, attention_state, payload_enc, status, created_at)
          VALUES (?, ?, ?, ?, ?, ?, 'pending', ?)
        `).run(outboxId, userId, device.id, sequence, attention,
          this.crypto.encryptJson(opaquePayload, `push:${outboxId}`), now);
      }
    }
    if (sequence % 100 === 0) {
      const threshold = sequence - this.config.eventRetention;
      if (threshold > 0) this.db.prepare('DELETE FROM events WHERE sequence <= ?').run(threshold);
    }
    return sequence;
  }

  replayEvents(actor, { cursor = 0, limit = 100 } = {}) {
    this.reconcileHostTimeouts();
    const parsedCursor = Number(cursor);
    invariant(Number.isSafeInteger(parsedCursor) && parsedCursor >= 0, 400, 'invalid_cursor', 'cursor must be a non-negative integer');
    const boundedLimit = Math.max(1, Math.min(Number(limit) || 100, this.config.maxReplayEvents));
    const bounds = this.db.prepare('SELECT MIN(sequence) AS earliest, MAX(sequence) AS high_water FROM events').get();
    const highWater = Number(bounds.high_water || 0);
    if (parsedCursor > 0 && bounds.earliest !== null && parsedCursor < bounds.earliest - 1) {
      throw new HttpError(410, 'cursor_expired', 'Replay cursor predates retained events', {
        snapshot_cursor: highWater,
        snapshot_path: '/v1/snapshot',
      });
    }
    const rows = this.db.prepare(`
      SELECT * FROM events WHERE user_id = ? AND sequence > ? ORDER BY sequence LIMIT ?
    `).all(actor.userId, parsedCursor, boundedLimit + 1);
    const selected = rows.slice(0, boundedLimit);
    const events = [];
    let bytes = 64;
    for (const row of selected) {
      const event = {
        sequence: row.sequence,
        event_id: row.event_id,
        user_id: row.user_id,
        type: row.event_type,
        project_id: row.project_id,
        thread_id: row.thread_id,
        turn_id: row.turn_id,
        item_id: row.item_id,
        payload: this.crypto.decryptJson(row.payload_enc, `event:${row.event_id}`),
        created_at: row.created_at,
      };
      const eventBytes = Buffer.byteLength(JSON.stringify(event));
      if (events.length && bytes + eventBytes > this.config.maxResponseBytes) break;
      invariant(eventBytes <= this.config.maxResponseBytes, 500, 'stored_frame_too_large', 'Stored event exceeds response bound');
      events.push(event);
      bytes += eventBytes;
    }
    const lastAuthorizedCursor = events.length ? events.at(-1).sequence : parsedCursor;
    const more = this.db.prepare('SELECT 1 FROM events WHERE user_id = ? AND sequence > ? LIMIT 1')
      .get(actor.userId, lastAuthorizedCursor);
    const hasMore = Boolean(more);
    const nextCursor = hasMore ? lastAuthorizedCursor : Math.max(parsedCursor, highWater);
    return { events, next_cursor: nextCursor, high_water_cursor: highWater, has_more: hasMore };
  }

  eventHighWaterCursor() {
    return Number(this.db.prepare('SELECT MAX(sequence) AS sequence FROM events').get().sequence || 0);
  }

  snapshot(actor) {
    this.reconcileHostTimeouts();
    const maximum = 1000;
    const projects = this.listProjects(actor).slice(0, maximum);
    const threads = this.db.prepare(`
      SELECT id, project_id, host_id, title, model, codex_thread_id,
             archived_at, created_at, updated_at, last_activity_at
      FROM threads WHERE user_id = ? ORDER BY last_activity_at DESC LIMIT ?
    `).all(actor.userId, maximum).map(cleanRow);
    const turns = this.db.prepare(`
      SELECT * FROM turns WHERE user_id = ? AND status IN ('queued', 'running', 'waitingForApproval')
      ORDER BY updated_at DESC LIMIT ?
    `).all(actor.userId, maximum).map((row) => this.#publicTurn(row));
    const items = this.db.prepare(`
      SELECT * FROM (
        SELECT i.* FROM items i JOIN turns t ON t.id = i.turn_id
        WHERE t.user_id = ? ORDER BY i.created_at DESC, i.id DESC LIMIT ?
      ) ORDER BY created_at, id
    `).all(actor.userId, maximum).map((row) => ({
      id: row.id,
      turn_id: row.turn_id,
      project_id: row.project_id,
      thread_id: row.thread_id,
      item_type: row.item_type,
      status: row.status,
      payload: this.crypto.decryptJson(row.payload_enc, `item:${row.id}`),
      created_at: row.created_at,
      updated_at: row.updated_at,
    }));
    const artifacts = this.db.prepare(`
      SELECT * FROM (
        SELECT * FROM artifact_manifests
        WHERE user_id = ? ORDER BY created_at DESC, id DESC LIMIT ?
      ) ORDER BY created_at, id
    `).all(actor.userId, maximum).map((row) => this.#publicArtifact(row));
    const approvals = this.db.prepare(`
      SELECT a.* FROM approvals a JOIN turns t ON t.id = a.turn_id
      WHERE t.user_id = ? ORDER BY a.created_at DESC LIMIT ?
    `).all(actor.userId, maximum).map((row) => {
      const binding = this.crypto.decryptJson(row.action_enc, `approval:${row.id}:action`);
      return {
        ...row,
        action_type: String(binding.action.kind || binding.action.type || 'action'),
        action_digest: row.digest,
        action: {
          ...binding.action,
          host_approval_id: binding.host_approval_id,
          host_action_digest: binding.host_action_digest,
        },
      };
    });
    const highWaterCursor = this.eventHighWaterCursor();
    const collectionCounts = {
      projects: Number(this.db.prepare('SELECT COUNT(*) AS count FROM projects WHERE user_id = ?').get(actor.userId).count),
      threads: Number(this.db.prepare('SELECT COUNT(*) AS count FROM threads WHERE user_id = ?').get(actor.userId).count),
      active_turns: Number(this.db.prepare("SELECT COUNT(*) AS count FROM turns WHERE user_id = ? AND status IN ('queued', 'running', 'waitingForApproval')").get(actor.userId).count),
      items: Number(this.db.prepare(`
        SELECT COUNT(*) AS count FROM items i JOIN turns t ON t.id = i.turn_id WHERE t.user_id = ?
      `).get(actor.userId).count),
      artifacts: Number(this.db.prepare('SELECT COUNT(*) AS count FROM artifact_manifests WHERE user_id = ?').get(actor.userId).count),
      approvals: Number(this.db.prepare(`
        SELECT COUNT(*) AS count FROM approvals a JOIN turns t ON t.id = a.turn_id WHERE t.user_id = ?
      `).get(actor.userId).count),
      hosts: Number(this.db.prepare('SELECT COUNT(*) AS count FROM hosts WHERE user_id = ?').get(actor.userId).count),
      devices: Number(this.db.prepare('SELECT COUNT(*) AS count FROM devices WHERE user_id = ?').get(actor.userId).count),
    };
    const truncatedCollections = Object.entries(collectionCounts)
      .filter(([, count]) => count > maximum)
      .map(([name]) => name);
    return {
      projects,
      threads,
      active_turns: turns,
      items,
      artifacts,
      approvals,
      hosts: this.listHosts(actor).slice(0, maximum),
      devices: this.listDevices(actor).slice(0, maximum),
      high_water_cursor: highWaterCursor,
      bounded_limit: maximum,
      truncated_collections: truncatedCollections,
    };
  }

  reconcileHostTimeouts(limit = 100) {
    const now = this.now();
    const threshold = now - this.config.hostOfflineMs;
    const hosts = this.db.prepare(`
      SELECT * FROM hosts WHERE revoked_at IS NULL AND status IN ('online', 'busy') AND last_seen_at < ?
      ORDER BY last_seen_at LIMIT ?
    `).all(threshold, Math.max(1, Math.min(Number(limit) || 100, 100)));
    if (!hosts.length) return { offline_hosts: 0, terminal_turns: 0 };
    let terminalTurns = 0;
    transaction(this.db, () => {
      for (const host of hosts) {
        this.db.prepare("UPDATE hosts SET status = 'offline' WHERE id = ?").run(host.id);
        this.#emitHostStatus({ ...host, status: 'offline' });
        const turns = this.db.prepare("SELECT * FROM turns WHERE host_id = ? AND status IN ('queued', 'running', 'waitingForApproval')").all(host.id);
        for (const turn of turns) {
          this.#terminalTurn(turn, 'failed', 'host_unavailable', now);
          terminalTurns += 1;
        }
      }
    });
    return { offline_hosts: hosts.length, terminal_turns: terminalTurns };
  }

  storeAttachment(actor, { projectId, threadId = null, turnId = null, mimeType, expectedSha256, filename, bytes }) {
    projectId = requiredString(projectId, 'project_id', { max: 128 });
    const project = this.getProject(actor, projectId);
    if (threadId) {
      const thread = this.getThread(actor, threadId);
      invariant(thread.project_id === project.id, 409, 'binding_mismatch', 'Conversation does not belong to project');
    }
    if (turnId) {
      const turn = this.getTurn(actor, turnId);
      invariant(turn.project_id === project.id && (!threadId || turn.thread_id === threadId),
        409, 'binding_mismatch', 'Turn does not belong to the selected project and conversation');
    }
    let storedMedia = null;
    try {
      return transaction(this.db, () => this.#storeAttachment({
        userId: actor.userId, projectId, threadId, turnId, mimeType, expectedSha256, filename, bytes,
        onMediaStored: (media) => { storedMedia = media; },
      }));
    } catch (error) {
      this.#removeMediaIfUnreferenced(storedMedia);
      throw error;
    }
  }

  #storeAttachment({
    userId,
    projectId,
    threadId = null,
    turnId = null,
    mimeType,
    expectedSha256,
    filename,
    bytes,
    onMediaStored = () => {},
  }) {
    invariant(Buffer.isBuffer(bytes), 400, 'invalid_request', 'Attachment body is required');
    invariant(bytes.length > 0, 400, 'empty_attachment', 'Attachment is empty');
    invariant(bytes.length <= this.config.maxAttachmentBytes, 413, 'attachment_too_large', 'Attachment exceeds the size limit');
    validateMime(bytes, mimeType);
    const actualSha256 = sha256Bytes(bytes);
    invariant(typeof expectedSha256 === 'string' && /^[a-f0-9]{64}$/.test(expectedSha256),
      400, 'invalid_content_hash', 'x-content-sha256 must be a lowercase SHA-256 digest');
    invariant(safeEqualHex(actualSha256, expectedSha256), 422, 'content_hash_mismatch', 'Attachment hash does not match');
    const id = this.id('att');
    const storageKey = `${id}.menc`;
    const encrypted = this.crypto.encryptBytes(bytes, `attachment:${id}`);
    const storedMedia = writeDurableMediaFile(this.config.mediaRoot, storageKey, encrypted);
    onMediaStored(storedMedia);
    const now = this.now();
    const safeFilename = safeAttachmentFilename(filename);
    this.db.prepare(`
      INSERT INTO attachments(
        id, user_id, project_id, thread_id, turn_id, sha256, mime_type,
        byte_size, storage_key, metadata_enc, created_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(id, userId, projectId, threadId, turnId, actualSha256, mimeType, bytes.length, storageKey,
      this.crypto.encryptJson({ filename: safeFilename }, `attachment:${id}:metadata`), now);
    return this.#publicAttachment(this.db.prepare('SELECT * FROM attachments WHERE id = ?').get(id));
  }

  #publicAttachment(row) {
    const metadata = this.crypto.decryptJson(row.metadata_enc, `attachment:${row.id}:metadata`);
    return {
      id: row.id,
      project_id: row.project_id,
      thread_id: row.thread_id,
      turn_id: row.turn_id,
      sha256: row.sha256,
      mime_type: row.mime_type,
      byte_size: row.byte_size,
      filename: metadata.filename,
      created_at: row.created_at,
    };
  }

  #hostAttachmentManifest(row) {
    const metadata = this.crypto.decryptJson(row.metadata_enc, `attachment:${row.id}:metadata`);
    return {
      id: row.id,
      sha256: row.sha256,
      mime_type: row.mime_type,
      size: row.byte_size,
      name: metadata.filename,
    };
  }

  readAttachment(actor, attachmentId) {
    const row = this.db.prepare('SELECT * FROM attachments WHERE id = ? AND user_id = ?').get(attachmentId, actor.userId);
    invariant(row, 404, 'attachment_not_found', 'Attachment was not found');
    return this.#readAttachmentRow(row);
  }

  readHostAttachment(hostActor, attachmentId) {
    const row = this.db.prepare(`
      SELECT a.* FROM attachments a JOIN projects p ON p.id = a.project_id
      WHERE a.id = ? AND p.host_id = ? AND p.user_id = ?
    `).get(attachmentId, hostActor.hostId, hostActor.userId);
    invariant(row, 404, 'attachment_not_found', 'Attachment was not found for this host');
    return this.#readAttachmentRow(row);
  }

  readArtifactContent(actor, artifactId) {
    const row = this.db.prepare(`
      SELECT a.* FROM artifact_manifests m
      JOIN attachments a ON a.id = m.attachment_id
      WHERE m.id = ? AND m.user_id = ?
    `).get(artifactId, actor.userId);
    invariant(row, 404, 'artifact_not_found', 'Artifact was not found');
    return this.#readAttachmentRow(row);
  }

  #readAttachmentRow(row) {
    const encrypted = readFileSync(join(this.config.mediaRoot, row.storage_key));
    const bytes = this.crypto.decryptBytes(encrypted, `attachment:${row.id}`);
    invariant(bytes.length === row.byte_size && safeEqualHex(sha256Bytes(bytes), row.sha256),
      500, 'object_integrity_failure', 'Stored attachment failed integrity validation');
    return { metadata: this.#publicAttachment(row), bytes };
  }

  #artifactReceipt(hostId, idempotencyKey) {
    return this.db.prepare(`
      SELECT * FROM artifact_idempotency_receipts WHERE host_id = ? AND idempotency_key = ?
    `).get(hostId, idempotencyKey);
  }

  #replayHostArtifactReceipt(receipt, requestHash, hostActor, turn) {
    invariant(safeEqualHex(receipt.request_hash, requestHash), 409, 'idempotency_conflict',
      'Artifact idempotency key was already used with different content or bindings');
    const row = this.db.prepare(`
      SELECT * FROM artifact_manifests
      WHERE id = ? AND user_id = ? AND project_id = ? AND thread_id = ? AND turn_id = ?
    `).get(receipt.artifact_id, hostActor.userId, turn.project_id, turn.thread_id, turn.id);
    invariant(row, 500, 'artifact_receipt_missing', 'Artifact idempotency receipt is inconsistent');
    return { ...this.#publicArtifact(row), sequence: receipt.event_sequence, idempotent_replay: true };
  }

  createHostArtifact(hostActor, input) {
    object(input);
    const turn = this.#hostTurn(hostActor, input);
    const idempotencyKey = validateIdempotencyKey(input.idempotency_key);
    const mimeType = requiredString(input.mime_type, 'mime_type', { max: 128 });
    const expectedSha256 = requiredString(input.sha256, 'sha256', { min: 64, max: 64 });
    const kind = requiredString(input.kind || 'file', 'kind', { max: 64 });
    const filename = canonicalHostArtifactFilename(input.filename);
    let bytes;
    let encoded;
    try {
      encoded = requiredString(input.content_base64, 'content_base64', {
        max: MAX_CANONICAL_ARTIFACT_BASE64_BYTES,
      });
      invariant(/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(encoded),
        400, 'invalid_base64', 'Artifact content is not valid base64');
      bytes = Buffer.from(encoded, 'base64');
      invariant(bytes.toString('base64') === encoded, 400, 'invalid_base64', 'Artifact content is not canonical base64');
    }
    catch { throw new HttpError(400, 'invalid_base64', 'Artifact content is not valid base64'); }
    invariant(bytes.length > 0, 400, 'empty_attachment', 'Artifact is empty');
    invariant(/^[a-f0-9]{64}$/.test(expectedSha256), 400, 'invalid_content_hash', 'Artifact SHA-256 is invalid');
    const actualSha256 = sha256Bytes(bytes);
    invariant(safeEqualHex(actualSha256, expectedSha256), 422, 'content_hash_mismatch', 'Artifact hash does not match');
    const itemId = optionalString(input.item_id, 'item_id', { max: 128 });
    const requestHash = canonicalDigest({
      protocol_version: '1.0', operation: 'host.artifact.create',
      host_id: hostActor.hostId, user_id: hostActor.userId,
      project_id: turn.project_id, thread_id: turn.thread_id, turn_id: turn.id,
      item_id: itemId, mime_type: mimeType, filename, kind,
      declared_sha256: expectedSha256, actual_sha256: actualSha256, byte_size: bytes.length,
    });
    const replay = this.#artifactReceipt(hostActor.hostId, idempotencyKey);
    if (replay) {
      return this.#replayHostArtifactReceipt(replay, requestHash, hostActor, turn);
    }

    let storedMedia = null;
    try {
      return transaction(this.db, () => {
        const racedReceipt = this.#artifactReceipt(hostActor.hostId, idempotencyKey);
        if (racedReceipt) {
          return this.#replayHostArtifactReceipt(racedReceipt, requestHash, hostActor, turn);
        }
        invariant(bytes.length <= this.config.maxAttachmentBytes, 413, 'attachment_too_large',
          'Artifact exceeds the size limit');
        validateMime(bytes, mimeType);
        if (itemId) {
          const item = this.db.prepare('SELECT * FROM items WHERE id = ? AND turn_id = ?').get(itemId, turn.id);
          invariant(item, 404, 'item_not_found', 'Artifact item was not found in this turn');
        }
        const attachment = this.#storeAttachment({
          userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id, turnId: turn.id,
          mimeType, expectedSha256, filename, bytes,
          onMediaStored: (media) => { storedMedia = media; },
        });
        const artifactId = this.id('art');
        const manifest = {
          artifact_id: artifactId,
          attachment_id: attachment.id,
          media_type: mimeType,
          filename: attachment.filename,
          sha256: attachment.sha256,
          byte_size: attachment.byte_size,
          kind,
        };
        const now = this.now();
        this.db.prepare(`
          INSERT INTO artifact_manifests(
            id, attachment_id, user_id, project_id, thread_id, turn_id, item_id, manifest_enc, created_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        `).run(artifactId, attachment.id, turn.user_id, turn.project_id, turn.thread_id, turn.id, itemId,
          this.crypto.encryptJson(manifest, `artifact:${artifactId}:manifest`), now);
        const sequence = this.#emitEvent({
          userId: turn.user_id, projectId: turn.project_id, threadId: turn.thread_id, turnId: turn.id,
          itemId, eventType: 'artifact.created', payload: manifest,
        });
        this.db.prepare(`
          INSERT INTO artifact_idempotency_receipts(
            host_id, idempotency_key, request_hash, artifact_id, event_sequence, created_at
          ) VALUES (?, ?, ?, ?, ?, ?)
        `).run(hostActor.hostId, idempotencyKey, requestHash, artifactId, sequence, now);
        return {
          ...manifest,
          project_id: turn.project_id,
          thread_id: turn.thread_id,
          turn_id: turn.id,
          item_id: itemId,
          sequence,
          created_at: now,
          idempotent_replay: false,
        };
      });
    } catch (error) {
      let postErrorReceipt = null;
      try {
        postErrorReceipt = this.#artifactReceipt(hostActor.hostId, idempotencyKey);
      } catch {
        // Preserve media when the database outcome cannot be established.
      }
      this.#removeMediaIfUnreferenced(storedMedia);
      if (postErrorReceipt) {
        return this.#replayHostArtifactReceipt(postErrorReceipt, requestHash, hostActor, turn);
      }
      throw error;
    }
  }

  getArtifact(actor, artifactId) {
    const row = this.db.prepare('SELECT * FROM artifact_manifests WHERE id = ? AND user_id = ?')
      .get(artifactId, actor.userId);
    invariant(row, 404, 'artifact_not_found', 'Artifact was not found');
    return this.#publicArtifact(row);
  }

  #publicArtifact(row) {
    return {
      ...this.crypto.decryptJson(row.manifest_enc, `artifact:${row.id}:manifest`),
      project_id: row.project_id,
      thread_id: row.thread_id,
      turn_id: row.turn_id,
      item_id: row.item_id,
      created_at: row.created_at,
    };
  }

  registerPushToken(actor, deviceId, input) {
    invariant(deviceId === actor.deviceId, 403, 'device_binding_mismatch', 'A device may only register its own push token');
    const device = this.db.prepare('SELECT * FROM devices WHERE id = ? AND user_id = ? AND revoked_at IS NULL')
      .get(deviceId, actor.userId);
    invariant(device, 404, 'device_not_found', 'Active device was not found');
    const provider = enumValue(input.provider, 'provider', ['apns', 'fcm']);
    const token = requiredString(input.token, 'token', { min: 16, max: 4096 });
    const now = this.now();
    const tokenHash = tokenDigest(token, this.config.tokenPepper);
    return transaction(this.db, () => {
      const existing = this.db.prepare(`
        SELECT * FROM push_tokens WHERE token_hash = ?
      `).get(tokenHash);
      invariant(!existing || (existing.device_id === deviceId && existing.provider === provider),
        409, 'push_token_binding_mismatch', 'Push token is already bound to another device or provider');
      this.db.prepare(`
        UPDATE push_tokens SET revoked_at = ?
        WHERE device_id = ? AND provider = ? AND revoked_at IS NULL
          AND (? IS NULL OR id <> ?)
      `).run(now, deviceId, provider, existing?.id || null, existing?.id || null);
      if (existing) {
        this.db.prepare(`
          UPDATE push_tokens
          SET token_enc = ?, created_at = ?, revoked_at = NULL
          WHERE id = ?
        `).run(this.crypto.encryptJson({ token }, `push-token:${existing.id}`), now, existing.id);
        return { push_token_id: existing.id, device_id: deviceId, provider, registered_at: now };
      }
      const id = this.id('ptk');
      this.db.prepare(`
        INSERT INTO push_tokens(id, device_id, provider, token_hash, token_enc, created_at)
        VALUES (?, ?, ?, ?, ?, ?)
      `).run(id, deviceId, provider, tokenHash,
        this.crypto.encryptJson({ token }, `push-token:${id}`), now);
      return { push_token_id: id, device_id: deviceId, provider, registered_at: now };
    });
  }

  testPushOutbox() {
    invariant(this.config.testMode, 404, 'not_found', 'Fixture endpoints are disabled');
    return this.db.prepare('SELECT * FROM push_outbox ORDER BY created_at').all().map((row) => ({
      id: row.id,
      device_id: row.device_id,
      event_sequence: row.event_sequence,
      attention_state: row.attention_state,
      payload: this.crypto.decryptJson(row.payload_enc, `push:${row.id}`),
      status: row.status,
    }));
  }

  recordDiagnostic({ requestId, level = 'info', category, fields = {} }) {
    const safe = redact(fields);
    const now = this.now();
    const id = this.id('log');
    this.db.prepare(`
      INSERT INTO diagnostics(id, request_id, level, category, fields_json, created_at)
      VALUES (?, ?, ?, ?, ?, ?)
    `).run(id, requestId, level, category, json(safe), now);
    const entry = { timestamp: now, request_id: requestId, level, category, ...safe };
    if (typeof this.logger[level] === 'function') this.logger[level](entry);
    else if (typeof this.logger.log === 'function') this.logger.log(entry);
    return entry;
  }

  diagnosticContext(actor = null, values = {}) {
    return {
      ...(actor ? {
        device_id_hash: digest(actor.deviceId).slice(0, 16),
        user_id_hash: digest(actor.userId).slice(0, 16),
      } : {}),
      protocol_version: this.config.protocolVersion,
      codex_version: this.config.codexVersion,
      ...values,
    };
  }

  testDiagnostics() {
    invariant(this.config.testMode, 404, 'not_found', 'Fixture endpoints are disabled');
    return this.db.prepare('SELECT request_id, level, category, fields_json, created_at FROM diagnostics ORDER BY created_at')
      .all().map((row) => ({ ...row, fields: parseJson(row.fields_json), fields_json: undefined }));
  }
}
