import test from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, sign } from 'node:crypto';
import {
  createCloudflareAccessVerifier,
  createOidcVerifier,
} from '../src/oidc.js';

const issuer = 'https://identity.example';
const clientId = 'external-client';
const now = 1_800_000_000_000;

function keyPair(kid) {
  const pair = generateKeyPairSync('rsa', { modulusLength: 2048 });
  return {
    privateKey: pair.privateKey,
    publicJwk: {
      ...pair.publicKey.export({ format: 'jwk' }),
      kid,
      alg: 'RS256',
      use: 'sig',
    },
  };
}

function idToken(privateKey, kid, overrides = {}) {
  const header = Buffer.from(JSON.stringify({ alg: 'RS256', typ: 'JWT', kid })).toString('base64url');
  const claims = Buffer.from(JSON.stringify({
    iss: issuer,
    sub: 'provider-subject-001',
    aud: clientId,
    exp: Math.floor(now / 1000) + 300,
    iat: Math.floor(now / 1000),
    nonce: 'expected-nonce',
    email: 'allowed@example.test',
    email_verified: true,
    name: 'Allowed User',
    ...overrides,
  })).toString('base64url');
  const input = `${header}.${claims}`;
  return `${input}.${sign('RSA-SHA256', Buffer.from(input), privateKey).toString('base64url')}`;
}

function verifierFor(jwksResponses) {
  let fetchCount = 0;
  const verifier = createOidcVerifier({
    now: () => now,
    requestTimeoutMs: 1000,
    oidc: {
      issuer,
      clientId,
      jwksUri: `${issuer}/.well-known/jwks.json`,
      allowedEmails: ['allowed@example.test'],
      clockSkewMs: 60_000,
    },
    oidcFetch: async () => {
      const keys = jwksResponses[Math.min(fetchCount, jwksResponses.length - 1)];
      fetchCount += 1;
      return new Response(JSON.stringify({ keys }), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      });
    },
  });
  return { verifier, fetchCount: () => fetchCount };
}

test('signed OIDC identity requires issuer, audience, expiry, nonce, and an allowed verified email', async () => {
  const trusted = keyPair('trusted-key');
  const { verifier, fetchCount } = verifierFor([[trusted.publicJwk]]);
  const identity = await verifier.verify(
    idToken(trusted.privateKey, 'trusted-key'),
    'expected-nonce',
  );
  assert.deepEqual(identity, {
    subject: 'provider-subject-001',
    email: 'allowed@example.test',
    name: 'Allowed User',
    preferredUsername: null,
  });
  assert.equal(fetchCount(), 1);

  for (const [claims, nonce, code] of [
    [{ iss: 'https://attacker.example' }, 'expected-nonce', 'oidc_issuer_mismatch'],
    [{ aud: 'other-client' }, 'expected-nonce', 'oidc_audience_mismatch'],
    [{ exp: Math.floor(now / 1000) - 120 }, 'expected-nonce', 'oidc_id_token_expired'],
    [{ nbf: Math.floor(now / 1000) + 120 }, 'expected-nonce', 'oidc_invalid_id_token'],
    [{}, 'wrong-nonce', 'oidc_nonce_mismatch'],
    [{ email: 'other@example.test' }, 'expected-nonce', 'oidc_identity_not_allowed'],
    [{ email_verified: false }, 'expected-nonce', 'oidc_email_unverified'],
  ]) {
    await assert.rejects(
      () => verifier.verify(idToken(trusted.privateKey, 'trusted-key', claims), nonce),
      { code },
    );
  }
});

test('OIDC signature verification rejects forgery and refreshes JWKS once for key rotation', async () => {
  const first = keyPair('first-key');
  const rotated = keyPair('rotated-key');
  const forged = keyPair('forged-key');

  const forgeryVerifier = verifierFor([[first.publicJwk]]);
  await assert.rejects(
    () => forgeryVerifier.verifier.verify(
      idToken(forged.privateKey, 'first-key'),
      'expected-nonce',
    ),
    { code: 'oidc_invalid_id_token' },
  );
  assert.equal(forgeryVerifier.fetchCount(), 2);

  const rotationVerifier = verifierFor([[first.publicJwk], [rotated.publicJwk]]);
  const identity = await rotationVerifier.verifier.verify(
    idToken(rotated.privateKey, 'rotated-key'),
    'expected-nonce',
  );
  assert.equal(identity.subject, 'provider-subject-001');
  assert.equal(rotationVerifier.fetchCount(), 2);
});

test('Cloudflare Access identity is signed, audience-bound, and exactly allowlisted', async () => {
  const trusted = keyPair('access-key');
  let fetchCount = 0;
  const config = {
    now: () => now,
    requestTimeoutMs: 1000,
    cloudflareAccess: {
      issuer: 'https://team.cloudflareaccess.com',
      audience: 'access-audience-tag',
      jwksUri: 'https://team.cloudflareaccess.com/cdn-cgi/access/certs',
      allowedEmails: ['allowed@example.test'],
      clockSkewMs: 60_000,
    },
    cloudflareAccessFetch: async () => {
      fetchCount += 1;
      return new Response(JSON.stringify({ keys: [trusted.publicJwk] }), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      });
    },
  };
  const accessToken = (overrides = {}, privateKey = trusted.privateKey) => {
    const header = Buffer.from(JSON.stringify({
      alg: 'RS256',
      typ: 'JWT',
      kid: 'access-key',
    })).toString('base64url');
    const claims = Buffer.from(JSON.stringify({
      iss: config.cloudflareAccess.issuer,
      sub: 'access-subject-001',
      aud: config.cloudflareAccess.audience,
      exp: Math.floor(now / 1000) + 300,
      iat: Math.floor(now / 1000),
      email: 'allowed@example.test',
      name: 'Allowed Access User',
      ...overrides,
    })).toString('base64url');
    const input = `${header}.${claims}`;
    return `${input}.${sign(
      'RSA-SHA256',
      Buffer.from(input),
      privateKey,
    ).toString('base64url')}`;
  };

  const verifier = createCloudflareAccessVerifier(config);
  assert.deepEqual(await verifier.verify(accessToken()), {
    subject: 'access-subject-001',
    email: 'allowed@example.test',
    name: 'Allowed Access User',
  });
  assert.equal(fetchCount, 1);

  for (const [claims, code] of [
    [{ iss: 'https://attacker.example' }, 'access_issuer_mismatch'],
    [{ aud: 'different-audience' }, 'access_audience_mismatch'],
    [{ exp: Math.floor(now / 1000) - 120 }, 'access_identity_expired'],
    [{ email: 'other@example.test' }, 'access_identity_not_allowed'],
    [{ email: '' }, 'access_email_missing'],
  ]) {
    await assert.rejects(
      () => verifier.verify(accessToken(claims)),
      { code },
    );
  }

  const forged = keyPair('forged-key');
  await assert.rejects(
    () => verifier.verify(accessToken({}, forged.privateKey)),
    { code: 'invalid_access_identity' },
  );
});
