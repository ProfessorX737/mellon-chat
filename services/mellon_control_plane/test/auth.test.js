import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { loadConfig } from '../src/config.js';
import { digest } from '../src/crypto.js';
import { makeHarness, login } from './helpers.js';

test('production startup fails closed without complete external OIDC and encryption configuration', () => {
  assert.throws(() => loadConfig({}), /missing external OIDC configuration/);
  assert.throws(() => loadConfig({
    MELLON_V2_OIDC_ISSUER: 'https://identity.example',
    MELLON_V2_OIDC_AUTHORIZATION_ENDPOINT: 'https://identity.example/authorize',
    MELLON_V2_OIDC_TOKEN_ENDPOINT: 'https://identity.example/token',
    MELLON_V2_OIDC_USERINFO_ENDPOINT: 'https://identity.example/userinfo',
    MELLON_V2_OIDC_JWKS_URI: 'https://identity.example/.well-known/jwks.json',
    MELLON_V2_OIDC_CLIENT_ID: 'client',
    MELLON_V2_OIDC_CALLBACK_URI: 'https://control.example/oauth/callback',
    MELLON_V2_OIDC_ALLOWED_EMAILS: 'allowed@example.test',
    MELLON_V2_ALLOWED_REDIRECT_URIS: 'https://app.example/oauth/callback',
    MELLON_V2_DB_PATH: '/tmp/mellon-v2-production-test.sqlite3',
    MELLON_V2_MEDIA_ROOT: '/tmp/mellon-v2-production-test-media',
  }), /MASTER_KEY is required/);
  assert.throws(() => loadConfig({
    MELLON_V2_MASTER_KEY: Buffer.alloc(32).toString('base64'),
    MELLON_V2_TOKEN_PEPPER: Buffer.alloc(32, 1).toString('base64'),
    MELLON_V2_OIDC_ISSUER: 'http://identity.example',
    MELLON_V2_OIDC_AUTHORIZATION_ENDPOINT: 'https://identity.example/authorize',
    MELLON_V2_OIDC_TOKEN_ENDPOINT: 'https://identity.example/token',
    MELLON_V2_OIDC_USERINFO_ENDPOINT: 'https://identity.example/userinfo',
    MELLON_V2_OIDC_JWKS_URI: 'https://identity.example/.well-known/jwks.json',
    MELLON_V2_OIDC_CLIENT_ID: 'client',
    MELLON_V2_OIDC_CALLBACK_URI: 'https://control.example/oauth/callback',
    MELLON_V2_OIDC_ALLOWED_EMAILS: 'allowed@example.test',
    MELLON_V2_ALLOWED_REDIRECT_URIS: 'https://app.example/oauth/callback',
  }), /must use HTTPS/);

  const master = Buffer.alloc(32, 3).toString('base64');
  const production = {
    MELLON_V2_MASTER_KEY: master,
    MELLON_V2_OIDC_ISSUER: 'https://identity.example',
    MELLON_V2_OIDC_AUTHORIZATION_ENDPOINT: 'https://identity.example/authorize',
    MELLON_V2_OIDC_TOKEN_ENDPOINT: 'https://identity.example/token',
    MELLON_V2_OIDC_USERINFO_ENDPOINT: 'https://identity.example/userinfo',
    MELLON_V2_OIDC_JWKS_URI: 'https://identity.example/.well-known/jwks.json',
    MELLON_V2_OIDC_CLIENT_ID: 'client',
    MELLON_V2_OIDC_CALLBACK_URI: 'https://control.example/oauth/callback',
    MELLON_V2_OIDC_ALLOWED_EMAILS: 'allowed@example.test',
    MELLON_V2_ALLOWED_REDIRECT_URIS: 'https://app.example/oauth/callback',
    MELLON_V2_DB_PATH: '/tmp/mellon-v2-production-test.sqlite3',
    MELLON_V2_MEDIA_ROOT: '/tmp/mellon-v2-production-test-media',
  };
  assert.throws(() => loadConfig(production), /TOKEN_PEPPER is required/);
  assert.throws(() => loadConfig({ ...production, MELLON_V2_TOKEN_PEPPER: master }), /must not equal/);
  assert.throws(() => loadConfig({
    ...production,
    MELLON_V2_TOKEN_PEPPER: Buffer.alloc(32, 4).toString('base64'),
    MELLON_V2_OIDC_ALLOWED_EMAILS: '',
  }), /missing external OIDC configuration:.*allowedEmails/);
  const configured = loadConfig({
    ...production,
    MELLON_V2_TOKEN_PEPPER: Buffer.alloc(32, 4).toString('base64'),
  });
  assert.equal(configured.testMode, false);
  assert.equal(configured.protocolVersion, '1.0');
  assert.throws(() => loadConfig({
    ...production,
    MELLON_V2_TOKEN_PEPPER: Buffer.alloc(32, 4).toString('base64'),
    MELLON_V2_PROTOCOL_VERSION: '2.0',
  }), /exactly 1\.0/);
});

test('Cloudflare Access configuration requires exact allowed and admin emails', () => {
  const base = {
    MELLON_V2_TEST_MODE: '1',
    MELLON_V2_CLOUDFLARE_ACCESS_TEAM_DOMAIN:
      'silent-poetry-5035.cloudflareaccess.com',
    MELLON_V2_CLOUDFLARE_ACCESS_AUD: 'audience_tag_1234567890',
    MELLON_V2_CLOUDFLARE_ACCESS_ALLOWED_EMAILS:
      'owner@example.test,guest@gmail.com',
    MELLON_V2_CLOUDFLARE_ACCESS_ADMIN_EMAILS: 'owner@example.test',
  };
  const configured = loadConfig(base);
  assert.equal(configured.authMode, 'cloudflare-access');
  assert.equal(
    configured.cloudflareAccess.jwksUri,
    'https://silent-poetry-5035.cloudflareaccess.com/cdn-cgi/access/certs',
  );
  assert.deepEqual(
    configured.cloudflareAccess.adminEmails,
    ['owner@example.test'],
  );
  assert.throws(
    () => loadConfig({
      ...base,
      MELLON_V2_CLOUDFLARE_ACCESS_ADMIN_EMAILS: 'stranger@example.test',
    }),
    /admin emails must also be allowed/,
  );
  assert.throws(
    () => loadConfig({
      ...base,
      MELLON_V2_CLOUDFLARE_ACCESS_ALLOWED_EMAILS: '@gmail.com',
    }),
    /unique valid email addresses/,
  );
  assert.throws(
    () => loadConfig({
      ...base,
      MELLON_V2_OIDC_ISSUER: 'https://identity.example',
    }),
    /exactly one external authentication mode/,
  );
});

test('switching to Cloudflare Access revokes every synthetic session', (t) => {
  const harness = makeHarness(t);
  const synthetic = login(harness.controlPlane, 'admin');
  assert.equal(
    harness.controlPlane.authenticateAccess(
      synthetic.tokens.access_token,
    ).userId,
    'usr_test-admin',
  );

  harness.config.authMode = 'cloudflare-access';
  harness.restart();
  assert.throws(
    () => harness.controlPlane.authenticateAccess(
      synthetic.tokens.access_token,
    ),
    { code: 'invalid_token' },
  );
  assert.throws(
    () => harness.controlPlane.refreshDeviceToken(
      synthetic.tokens.refresh_token,
    ),
    { code: 'credential_revoked' },
  );
});

test('startup failures log only an allowlisted category without private paths', () => {
  const privateMarker = 'AUDIT_PRIVATE_PATH_MUST_NOT_LOG';
  const result = spawnSync(process.execPath, [
    fileURLToPath(new URL('../src/server.js', import.meta.url)),
  ], {
    encoding: 'utf8',
    env: {
      ...process.env,
      MELLON_V2_TEST_MODE: '1',
      MELLON_V2_DB_PATH: ':memory:',
      MELLON_V2_MEDIA_ROOT: `/dev/null/${privateMarker}`,
      MELLON_V2_PORT: '0',
    },
  });
  assert.equal(result.status, 1);
  assert.equal(result.stderr.includes(privateMarker), false);
  const record = result.stderr.split('\n').find((line) => line.startsWith('{'));
  assert.ok(record);
  assert.deepEqual(JSON.parse(record), {
    level: 'fatal',
    category: 'control_plane.start_failed',
    error_category: 'ENOTDIR',
  });
});

test('fixture-only operations remain unavailable when test mode is disabled', (t) => {
  const cp = makeHarness(t, { testMode: false }).controlPlane;
  assert.throws(() => cp.testPushOutbox(), { code: 'not_found' });
  assert.throws(() => cp.testDiagnostics(), { code: 'not_found' });
});

test('authorization code requires S256 PKCE, is one-time, and creates device-scoped hashed credentials', (t) => {
  const harness = makeHarness(t);
  const cp = harness.controlPlane;
  const verifier = 'v'.repeat(64);
  const challenge = Buffer.from(digest(verifier), 'hex').toString('base64url');
  const code = cp.createAuthorizationCode({
    account: 'controller', clientId: 'mellon-v2-test',
    redirectUri: 'http://127.0.0.1/callback', codeChallenge: challenge,
  });
  assert.throws(() => cp.exchangeAuthorizationCode({
    code, codeVerifier: 'x'.repeat(64), clientId: 'mellon-v2-test',
    redirectUri: 'http://127.0.0.1/callback', deviceName: 'Browser', deviceKind: 'browser',
  }), { code: 'invalid_grant' });
  const tokens = cp.exchangeAuthorizationCode({
    code, codeVerifier: verifier, clientId: 'mellon-v2-test',
    redirectUri: 'http://127.0.0.1/callback', deviceName: 'Browser', deviceKind: 'browser',
  });
  assert.match(tokens.access_token, /^mat_/);
  assert.match(tokens.refresh_token, /^mrt_/);
  const actor = cp.authenticateAccess(tokens.access_token);
  assert.deepEqual(actor.roles, ['viewer', 'controller']);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM device_tokens WHERE token_hash IN (?, ?)')
    .get(tokens.access_token, tokens.refresh_token).count, 0, 'opaque credentials are never stored verbatim');
  assert.throws(() => cp.exchangeAuthorizationCode({
    code, codeVerifier: verifier, clientId: 'mellon-v2-test',
    redirectUri: 'http://127.0.0.1/callback', deviceName: 'Replay', deviceKind: 'browser',
  }), { code: 'invalid_grant' });
});

test('refresh rotation invalidates access and reuse revokes the entire device family', (t) => {
  const cp = makeHarness(t).controlPlane;
  const { tokens } = login(cp, 'admin');
  const rotated = cp.refreshDeviceToken(tokens.refresh_token);
  assert.throws(() => cp.authenticateAccess(tokens.access_token), { code: 'invalid_token' });
  assert.ok(cp.authenticateAccess(rotated.access_token));
  assert.throws(() => cp.refreshDeviceToken(tokens.refresh_token), { code: 'refresh_reuse_detected' });
  assert.throws(() => cp.authenticateAccess(rotated.access_token), { code: 'invalid_token' });
  assert.throws(() => cp.refreshDeviceToken(rotated.refresh_token), { code: 'credential_revoked' });
});

test('viewer, controller, approver, revocation, and account isolation are enforced', (t) => {
  const cp = makeHarness(t).controlPlane;
  const admin = login(cp, 'admin');
  const anita = login(cp, 'anita');
  assert.deepEqual(anita.actor.roles, ['viewer']);
  assert.throws(() => cp.createPairingCode(anita.actor), { code: 'insufficient_role' });

  const pairing = cp.createPairingCode(admin.actor);
  const host = cp.pairHost({ code: pairing.code, name: 'Admin host', platform: 'test' });
  cp.registerHostWorkspace(cp.authenticateHost(host.host_token), {
    workspace_ref: 'workspace-admin-private', workspace_label: 'Private admin workspace',
  });
  const project = cp.createProject(admin.actor, {
    host_id: host.host_id, name: 'Private', workspace_ref: 'workspace-admin-private',
    workspace_label: 'Private admin workspace',
  });
  assert.throws(() => cp.getProject(anita.actor, project.id), { code: 'project_not_found' });
  assert.throws(() => cp.getThread(anita.actor, 'thr_does-not-exist'), { code: 'thread_not_found' });

  const revoked = cp.revokeDevice(admin.actor, admin.actor.deviceId);
  assert.equal(revoked.device_id, admin.actor.deviceId);
  assert.throws(() => cp.authenticateAccess(admin.tokens.access_token), { code: 'invalid_token' });
});

test('pairing codes are short-lived, single-use, and account-bound without accepting a caller-selected account', (t) => {
  const harness = makeHarness(t);
  const cp = harness.controlPlane;
  const controller = login(cp, 'controller');
  const pairing = cp.createPairingCode(controller.actor);
  assert.match(pairing.code, /^[A-Z2-9]{10}$/);
  const host = cp.pairHost({ code: pairing.code, name: 'Controller host', platform: 'linux', user_id: 'usr_test-admin' });
  assert.equal(cp.authenticateHost(host.host_token).userId, controller.actor.userId);
  assert.throws(() => cp.pairHost({ code: pairing.code, name: 'Replay', platform: 'linux' }), { code: 'invalid_pairing_code' });

  const expiring = cp.createPairingCode(controller.actor);
  harness.clock.value = expiring.expires_at + 1;
  assert.throws(() => cp.pairHost({ code: expiring.code, name: 'Late', platform: 'linux' }), { code: 'invalid_pairing_code' });
});

test('pairing brute-force attempts receive uniform errors and a privacy-bucket lockout', (t) => {
  const cp = makeHarness(t, { pairingAttemptLimit: 3 }).controlPlane;
  for (const code of ['AAAAAAAAAA', 'BBBBBBBBBB', 'CCCCCCCCCC']) {
    assert.throws(() => cp.pairHost({
      code, name: 'Guess', platform: 'test', clientBucket: 'same-network-bucket',
    }), (error) => error.code === 'invalid_pairing_code' && error.status === 400);
  }
  assert.throws(() => cp.pairHost({
    code: 'DDDDDDDDDD', name: 'Guess', platform: 'test', clientBucket: 'same-network-bucket',
  }), (error) => error.code === 'pairing_rate_limited' && error.status === 429);
});
