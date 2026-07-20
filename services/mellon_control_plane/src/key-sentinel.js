import { createHmac, randomBytes, timingSafeEqual } from 'node:crypto';
import { base64url, createEnvelopeCrypto } from './crypto.js';
import { transaction } from './database.js';

const SENTINEL_ID = 1;
const SENTINEL_VERSION = 1;
const SENTINEL_CONTEXT = 'control-plane:key-sentinel:1';
const PEPPER_CONTEXT = 'mellon-v2-token-pepper-sentinel-v1\0';
const APPLICATION_TABLES = Object.freeze([
  'users',
  'devices',
  'device_tokens',
  'oauth_codes',
  'oauth_states',
  'pairing_codes',
  'pairing_rate_limits',
  'hosts',
  'host_credentials',
  'host_workspaces',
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
  'diagnostics',
]);

function failure(code) {
  const error = new Error(code);
  error.code = code;
  return error;
}

function invariant(value, code) {
  if (!value) throw failure(code);
}

function pepperTag(tokenPepper, challenge) {
  return createHmac('sha256', tokenPepper)
    .update(PEPPER_CONTEXT)
    .update(challenge)
    .digest('hex');
}

function databaseHasApplicationState(db) {
  for (const table of APPLICATION_TABLES) {
    if (db.prepare(`SELECT 1 AS present FROM ${table} LIMIT 1`).get()?.present === 1) return true;
  }
  return false;
}

export function initializeKeySentinel(db, {
  masterKey,
  tokenPepper,
  random = randomBytes,
  now = Date.now,
}) {
  invariant(!databaseHasApplicationState(db), 'key_sentinel_uninitialized');
  const challenge = random(32);
  invariant(Buffer.isBuffer(challenge) && challenge.length === 32, 'key_sentinel_random_invalid');
  const crypto = createEnvelopeCrypto(masterKey, random);
  const envelope = crypto.encryptJson({
    v: SENTINEL_VERSION,
    challenge: base64url(challenge),
    token_pepper_tag: pepperTag(tokenPepper, challenge),
  }, SENTINEL_CONTEXT);
  transaction(db, () => {
    invariant(!db.prepare('SELECT 1 AS present FROM control_plane_key_sentinel WHERE id = 1').get(),
      'key_sentinel_already_initialized');
    db.prepare(`
      INSERT INTO control_plane_key_sentinel(id, envelope_enc, created_at) VALUES (1, ?, ?)
    `).run(envelope, now());
  });
}

export function verifyKeySentinel(db, { masterKey, tokenPepper }) {
  const row = db.prepare(`
    SELECT envelope_enc FROM control_plane_key_sentinel WHERE id = 1
  `).get();
  invariant(row && typeof row.envelope_enc === 'string', 'key_sentinel_missing');
  let payload;
  try {
    payload = createEnvelopeCrypto(masterKey).decryptJson(row.envelope_enc, SENTINEL_CONTEXT);
  } catch {
    throw failure('key_sentinel_mismatch');
  }
  invariant(payload && Object.keys(payload).sort().join(',') === 'challenge,token_pepper_tag,v'
    && payload.v === SENTINEL_VERSION
    && typeof payload.challenge === 'string'
    && /^[A-Za-z0-9_-]{43}$/.test(payload.challenge)
    && typeof payload.token_pepper_tag === 'string'
    && /^[a-f0-9]{64}$/.test(payload.token_pepper_tag), 'key_sentinel_invalid');
  const challenge = Buffer.from(payload.challenge, 'base64url');
  invariant(challenge.length === 32 && base64url(challenge) === payload.challenge, 'key_sentinel_invalid');
  const expected = Buffer.from(pepperTag(tokenPepper, challenge), 'hex');
  const actual = Buffer.from(payload.token_pepper_tag, 'hex');
  invariant(timingSafeEqual(expected, actual), 'key_sentinel_mismatch');
  return true;
}

export function verifyOrInitializeKeySentinel(db, options) {
  const existing = db.prepare('SELECT 1 AS present FROM control_plane_key_sentinel WHERE id = 1').get();
  if (!existing) initializeKeySentinel(db, options);
  return verifyKeySentinel(db, options);
}
