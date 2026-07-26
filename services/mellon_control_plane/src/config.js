import { HttpError } from './errors.js';

const DEFAULT_TEST_MASTER_KEY = Buffer.alloc(32, 7).toString('base64');
const DEFAULT_TEST_TOKEN_PEPPER = Buffer.alloc(32, 11).toString('base64');

function integer(value, fallback, minimum, maximum) {
  const parsed = value === undefined ? fallback : Number.parseInt(value, 10);
  if (!Number.isSafeInteger(parsed) || parsed < minimum || parsed > maximum) {
    throw new Error(`Invalid integer configuration (expected ${minimum}..${maximum})`);
  }
  return parsed;
}

function list(value, fallback = []) {
  if (!value) return fallback;
  return value.split(',').map((entry) => entry.trim()).filter(Boolean);
}

function parseMasterKey(value, testMode) {
  const encoded = value || (testMode ? DEFAULT_TEST_MASTER_KEY : '');
  if (!encoded) throw new Error('MELLON_V2_MASTER_KEY is required');
  let key;
  try {
    key = Buffer.from(encoded, 'base64');
  } catch {
    throw new Error('MELLON_V2_MASTER_KEY must be base64');
  }
  if (key.length !== 32) throw new Error('MELLON_V2_MASTER_KEY must decode to exactly 32 bytes');
  return key;
}

export function loadConfig(env = process.env, overrides = {}) {
  const testMode = env.MELLON_V2_TEST_MODE === '1';
  const protocolVersion = env.MELLON_V2_PROTOCOL_VERSION || '1.0';
  if (protocolVersion !== '1.0') throw new Error('MELLON_V2_PROTOCOL_VERSION must be exactly 1.0');
  const oidc = {
    issuer: env.MELLON_V2_OIDC_ISSUER,
    authorizationEndpoint: env.MELLON_V2_OIDC_AUTHORIZATION_ENDPOINT,
    tokenEndpoint: env.MELLON_V2_OIDC_TOKEN_ENDPOINT,
    userinfoEndpoint: env.MELLON_V2_OIDC_USERINFO_ENDPOINT,
    jwksUri: env.MELLON_V2_OIDC_JWKS_URI,
    clientId: env.MELLON_V2_OIDC_CLIENT_ID,
    clientSecret: env.MELLON_V2_OIDC_CLIENT_SECRET,
    callbackUri: env.MELLON_V2_OIDC_CALLBACK_URI,
    allowedEmails: list(env.MELLON_V2_OIDC_ALLOWED_EMAILS)
      .map((email) => email.toLowerCase()),
    clockSkewMs: integer(env.MELLON_V2_OIDC_CLOCK_SKEW_SECONDS, 60, 0, 300) * 1000,
  };
  if (!testMode) {
    const missing = Object.entries(oidc)
      .filter(([key, value]) =>
        key !== 'clientSecret' && key !== 'clockSkewMs' &&
        (!value || (Array.isArray(value) && value.length === 0)))
      .map(([key]) => key);
    if (missing.length) {
      throw new Error(`Production authentication is disabled: missing external OIDC configuration: ${missing.join(', ')}`);
    }
    for (const name of [
      'issuer', 'authorizationEndpoint', 'tokenEndpoint', 'userinfoEndpoint',
      'jwksUri', 'callbackUri',
    ]) {
      let parsed;
      try { parsed = new URL(oidc[name]); } catch { throw new Error(`External OIDC ${name} must be an absolute URL`); }
      if (parsed.protocol !== 'https:') throw new Error(`External OIDC ${name} must use HTTPS`);
    }
    if (new Set(oidc.allowedEmails).size !== oidc.allowedEmails.length ||
        oidc.allowedEmails.some((email) =>
          email.length < 3 || email.length > 254 || !/^[^@\s]+@[^@\s]+$/.test(email))) {
      throw new Error('MELLON_V2_OIDC_ALLOWED_EMAILS must contain unique valid email addresses');
    }
    if (!env.MELLON_V2_DB_PATH || env.MELLON_V2_DB_PATH === ':memory:') {
      throw new Error('MELLON_V2_DB_PATH must select persistent storage in production');
    }
    if (!env.MELLON_V2_MEDIA_ROOT) {
      throw new Error('MELLON_V2_MEDIA_ROOT is required in production');
    }
  }

  const allowedRedirectUris = list(
    env.MELLON_V2_ALLOWED_REDIRECT_URIS,
    testMode ? ['http://127.0.0.1/callback', 'mellon-v2://auth/callback'] : [],
  );
  if (!allowedRedirectUris.length) throw new Error('At least one OAuth redirect URI is required');

  const masterKey = parseMasterKey(env.MELLON_V2_MASTER_KEY, testMode);
  if (!testMode && !env.MELLON_V2_TOKEN_PEPPER) {
    throw new Error('MELLON_V2_TOKEN_PEPPER is required in production and must be independent from the master key');
  }
  const pepperEncoded = env.MELLON_V2_TOKEN_PEPPER || (testMode ? DEFAULT_TEST_TOKEN_PEPPER : '');
  const tokenPepper = Buffer.from(pepperEncoded, 'base64');
  if (tokenPepper.length < 16) throw new Error('MELLON_V2_TOKEN_PEPPER must provide at least 128 bits');
  if (tokenPepper.equals(masterKey)) {
    throw new Error('MELLON_V2_TOKEN_PEPPER must not equal MELLON_V2_MASTER_KEY');
  }

  const config = {
    testMode,
    oidc,
    masterKey,
    tokenPepper,
    dbPath: env.MELLON_V2_DB_PATH || ':memory:',
    mediaRoot: env.MELLON_V2_MEDIA_ROOT || '/tmp/mellon-v2-media',
    host: env.MELLON_V2_BIND_HOST || '127.0.0.1',
    port: integer(env.MELLON_V2_PORT, 8788, 0, 65535),
    allowedRedirectUris,
    allowedOrigins: list(
      env.MELLON_V2_ALLOWED_ORIGINS,
      testMode ? ['http://127.0.0.1:8080', 'http://localhost:8080'] : [],
    ),
    oauthClientIds: list(env.MELLON_V2_OAUTH_CLIENT_IDS, testMode ? ['mellon-v2-test'] : ['mellon-v2']),
    accessTokenTtlMs: integer(env.MELLON_V2_ACCESS_TOKEN_TTL_SECONDS, 900, 30, 86_400) * 1000,
    refreshTokenTtlMs: integer(env.MELLON_V2_REFRESH_TOKEN_TTL_SECONDS, 2_592_000, 300, 31_536_000) * 1000,
    authCodeTtlMs: integer(env.MELLON_V2_AUTH_CODE_TTL_SECONDS, 300, 30, 600) * 1000,
    pairingCodeTtlMs: integer(env.MELLON_V2_PAIRING_CODE_TTL_SECONDS, 300, 30, 900) * 1000,
    pairingAttemptWindowMs: integer(env.MELLON_V2_PAIRING_ATTEMPT_WINDOW_SECONDS, 60, 10, 3600) * 1000,
    pairingAttemptLimit: integer(env.MELLON_V2_PAIRING_ATTEMPT_LIMIT, 10, 3, 100),
    pairingCodeFailureLimit: integer(env.MELLON_V2_PAIRING_CODE_FAILURE_LIMIT, 5, 1, 20),
    hostTokenTtlMs: integer(env.MELLON_V2_HOST_TOKEN_TTL_SECONDS, 7_776_000, 300, 31_536_000) * 1000,
    approvalTtlMs: integer(env.MELLON_V2_APPROVAL_TTL_SECONDS, 300, 10, 3600) * 1000,
    hostOfflineMs: integer(env.MELLON_V2_HOST_OFFLINE_SECONDS, 90, 5, 3600) * 1000,
    hostSweepIntervalMs: integer(env.MELLON_V2_HOST_SWEEP_INTERVAL_SECONDS, 30, 1, 120) * 1000,
    maxBodyBytes: integer(env.MELLON_V2_MAX_BODY_BYTES, 6 * 1024 * 1024, 1024, 64 * 1024 * 1024),
    maxAttachmentBytes: integer(env.MELLON_V2_MAX_ATTACHMENT_BYTES, 5 * 1024 * 1024, 1, 50 * 1024 * 1024),
    maxFrameBytes: integer(env.MELLON_V2_MAX_FRAME_BYTES, 64 * 1024, 1024, 1024 * 1024),
    maxBatchFrames: integer(env.MELLON_V2_MAX_BATCH_FRAMES, 100, 1, 1000),
    maxResponseBytes: integer(env.MELLON_V2_MAX_RESPONSE_BYTES, 512 * 1024, 4096, 8 * 1024 * 1024),
    maxReplayEvents: integer(env.MELLON_V2_MAX_REPLAY_EVENTS, 200, 1, 1000),
    eventRetention: integer(env.MELLON_V2_EVENT_RETENTION, 50_000, 100, 1_000_000),
    requestTimeoutMs: integer(env.MELLON_V2_REQUEST_TIMEOUT_SECONDS, 30, 1, 120) * 1000,
    protocolVersion,
    codexVersion: env.MELLON_V2_CODEX_VERSION || 'unknown',
    now: () => Date.now(),
    randomBytes: undefined,
    ...overrides,
  };
  config.hostSweepIntervalMs = Math.min(config.hostSweepIntervalMs, Math.max(1, Math.floor(config.hostOfflineMs / 3)));
  for (const origin of config.allowedOrigins) {
    let parsed;
    try { parsed = new URL(origin); } catch { throw new Error(`Invalid allowed CORS origin: ${origin}`); }
    const loopback = parsed.hostname === '127.0.0.1' || parsed.hostname === 'localhost' || parsed.hostname === '::1';
    if (parsed.origin !== origin || (parsed.protocol !== 'https:' && !(testMode && loopback && parsed.protocol === 'http:'))) {
      throw new Error(`Allowed CORS origin must be an exact HTTPS origin (test mode also permits loopback HTTP): ${origin}`);
    }
  }
  return config;
}

export function validateOAuthClient(config, clientId, redirectUri) {
  if (!config.oauthClientIds.includes(clientId)) throw new HttpError(400, 'invalid_client', 'Unknown OAuth client');
  if (!config.allowedRedirectUris.includes(redirectUri)) {
    throw new HttpError(400, 'invalid_redirect_uri', 'Redirect URI is not registered');
  }
}
