import {
  createPublicKey,
  timingSafeEqual,
  verify as verifySignature,
} from 'node:crypto';
import { HttpError, invariant } from './errors.js';

const MAX_ID_TOKEN_BYTES = 32 * 1024;
const MAX_JWKS_KEYS = 100;
const JWKS_CACHE_TTL_MS = 5 * 60 * 1000;

function invalidIdToken() {
  return new HttpError(502, 'oidc_invalid_id_token', 'External identity provider returned an invalid ID token');
}

function invalidAccessToken() {
  return new HttpError(401, 'invalid_access_identity', 'Cloudflare Access identity is invalid');
}

function decodeSegment(segment, maximum, invalid = invalidIdToken) {
  if (typeof segment !== 'string' || segment.length === 0 || segment.length > maximum ||
      !/^[A-Za-z0-9_-]+$/.test(segment)) {
    throw invalid();
  }
  const bytes = Buffer.from(segment, 'base64url');
  if (bytes.toString('base64url') !== segment) throw invalid();
  return bytes;
}

function decodeJsonSegment(segment, maximum, invalid = invalidIdToken) {
  const bytes = decodeSegment(segment, maximum, invalid);
  let value;
  try {
    value = JSON.parse(bytes.toString('utf8'));
  } catch {
    throw invalid();
  }
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw invalid();
  return value;
}

function safeEqualString(left, right) {
  if (typeof left !== 'string' || typeof right !== 'string') return false;
  const leftBytes = Buffer.from(left);
  const rightBytes = Buffer.from(right);
  return leftBytes.length === rightBytes.length && timingSafeEqual(leftBytes, rightBytes);
}

function audienceIncludes(audience, clientId) {
  if (typeof audience === 'string') return audience === clientId;
  return Array.isArray(audience) && audience.length > 0 && audience.length <= 8 &&
    audience.every((value) => typeof value === 'string') && audience.includes(clientId);
}

function matchingKey(keys, header) {
  return keys.find((key) =>
    key && typeof key === 'object' &&
    key.kid === header.kid &&
    key.kty === 'RSA' &&
    (key.use === undefined || key.use === 'sig') &&
    (key.alg === undefined || key.alg === 'RS256') &&
    (key.key_ops === undefined || (Array.isArray(key.key_ops) && key.key_ops.includes('verify'))));
}

export function createOidcVerifier(config) {
  const fetchImpl = config.oidcFetch || globalThis.fetch;
  let cachedJwks = null;

  async function fetchJwks(forceRefresh = false) {
    const now = config.now();
    if (!forceRefresh && cachedJwks && cachedJwks.expiresAt > now) return cachedJwks.keys;
    let response;
    try {
      response = await fetchImpl(config.oidc.jwksUri, {
        headers: { accept: 'application/json' },
        signal: AbortSignal.timeout(config.requestTimeoutMs),
      });
    } catch {
      throw new HttpError(502, 'oidc_jwks_unavailable', 'External identity signing keys are unavailable');
    }
    invariant(response?.ok, 502, 'oidc_jwks_unavailable', 'External identity signing keys are unavailable');
    let body;
    try {
      body = await response.json();
    } catch {
      throw new HttpError(502, 'oidc_invalid_jwks', 'External identity signing keys are invalid');
    }
    invariant(
      body && Array.isArray(body.keys) && body.keys.length > 0 && body.keys.length <= MAX_JWKS_KEYS,
      502,
      'oidc_invalid_jwks',
      'External identity signing keys are invalid',
    );
    cachedJwks = { keys: body.keys, expiresAt: now + JWKS_CACHE_TTL_MS };
    return body.keys;
  }

  async function signatureIsValid(header, signingInput, signature, forceRefresh = false) {
    const keys = await fetchJwks(forceRefresh);
    const jwk = matchingKey(keys, header);
    if (!jwk) return false;
    try {
      const key = createPublicKey({ key: jwk, format: 'jwk' });
      if ((key.asymmetricKeyDetails?.modulusLength || 0) < 2048) return false;
      return verifySignature('RSA-SHA256', Buffer.from(signingInput), key, signature);
    } catch {
      return false;
    }
  }

  return {
    async verify(idToken, expectedNonce) {
      if (typeof idToken !== 'string' || Buffer.byteLength(idToken) > MAX_ID_TOKEN_BYTES) {
        throw invalidIdToken();
      }
      const segments = idToken.split('.');
      if (segments.length !== 3) throw invalidIdToken();
      const [encodedHeader, encodedClaims, encodedSignature] = segments;
      const header = decodeJsonSegment(encodedHeader, 4096);
      const claims = decodeJsonSegment(encodedClaims, MAX_ID_TOKEN_BYTES);
      const signature = decodeSegment(encodedSignature, 16 * 1024);
      invariant(
        header.alg === 'RS256' && typeof header.kid === 'string' && header.kid.length >= 1 &&
          header.kid.length <= 256 && (header.typ === undefined || header.typ === 'JWT'),
        502,
        'oidc_invalid_id_token',
        'External identity provider returned an invalid ID token',
      );
      const signingInput = `${encodedHeader}.${encodedClaims}`;
      let validSignature = await signatureIsValid(header, signingInput, signature);
      if (!validSignature) validSignature = await signatureIsValid(header, signingInput, signature, true);
      if (!validSignature) throw invalidIdToken();

      const now = config.now();
      const skewMs = config.oidc.clockSkewMs ?? 60_000;
      invariant(claims.iss === config.oidc.issuer, 502, 'oidc_issuer_mismatch', 'External identity issuer did not match');
      invariant(audienceIncludes(claims.aud, config.oidc.clientId),
        502, 'oidc_audience_mismatch', 'External identity audience did not match');
      if (Array.isArray(claims.aud) && claims.aud.length > 1) {
        invariant(claims.azp === config.oidc.clientId,
          502, 'oidc_audience_mismatch', 'External identity authorized party did not match');
      }
      invariant(Number.isFinite(claims.exp) && claims.exp * 1000 > now - skewMs,
        502, 'oidc_id_token_expired', 'External identity ID token expired');
      invariant(Number.isFinite(claims.iat) && claims.iat * 1000 <= now + skewMs,
        502, 'oidc_invalid_id_token', 'External identity provider returned an invalid ID token');
      invariant(claims.iat > 0 && claims.exp > claims.iat,
        502, 'oidc_invalid_id_token', 'External identity provider returned an invalid ID token');
      if (claims.nbf !== undefined) {
        invariant(Number.isFinite(claims.nbf) && claims.nbf * 1000 <= now + skewMs,
          502, 'oidc_invalid_id_token', 'External identity ID token is not active');
      }
      invariant(safeEqualString(claims.nonce, expectedNonce),
        502, 'oidc_nonce_mismatch', 'External identity nonce did not match');

      const subject = typeof claims.sub === 'string' ? claims.sub : '';
      const email = typeof claims.email === 'string' ? claims.email.trim().toLowerCase() : '';
      invariant(subject.length >= 1 && subject.length <= 512,
        502, 'oidc_invalid_id_token', 'External identity provider returned an invalid subject');
      invariant(claims.email_verified === true && email.length >= 3 && email.length <= 254,
        403, 'oidc_email_unverified', 'A verified email address is required');
      invariant(config.oidc.allowedEmails.includes(email),
        403, 'oidc_identity_not_allowed', 'This identity is not allowed to use Mellon');

      return {
        subject,
        email,
        name: typeof claims.name === 'string' ? claims.name : null,
        preferredUsername: typeof claims.preferred_username === 'string'
          ? claims.preferred_username
          : null,
      };
    },
  };
}

export function createCloudflareAccessVerifier(config) {
  const fetchImpl = config.cloudflareAccessFetch || globalThis.fetch;
  let cachedJwks = null;

  async function fetchJwks(forceRefresh = false) {
    const now = config.now();
    if (!forceRefresh && cachedJwks && cachedJwks.expiresAt > now) {
      return cachedJwks.keys;
    }
    let response;
    try {
      response = await fetchImpl(config.cloudflareAccess.jwksUri, {
        headers: { accept: 'application/json' },
        signal: AbortSignal.timeout(config.requestTimeoutMs),
      });
    } catch {
      throw new HttpError(
        502,
        'access_jwks_unavailable',
        'Cloudflare Access signing keys are unavailable',
      );
    }
    invariant(
      response?.ok,
      502,
      'access_jwks_unavailable',
      'Cloudflare Access signing keys are unavailable',
    );
    let body;
    try {
      body = await response.json();
    } catch {
      throw new HttpError(
        502,
        'access_invalid_jwks',
        'Cloudflare Access signing keys are invalid',
      );
    }
    invariant(
      body && Array.isArray(body.keys) &&
        body.keys.length > 0 && body.keys.length <= MAX_JWKS_KEYS,
      502,
      'access_invalid_jwks',
      'Cloudflare Access signing keys are invalid',
    );
    cachedJwks = {
      keys: body.keys,
      expiresAt: now + JWKS_CACHE_TTL_MS,
    };
    return body.keys;
  }

  async function signatureIsValid(
    header,
    signingInput,
    signature,
    forceRefresh = false,
  ) {
    const keys = await fetchJwks(forceRefresh);
    const jwk = matchingKey(keys, header);
    if (!jwk) return false;
    try {
      const key = createPublicKey({ key: jwk, format: 'jwk' });
      if ((key.asymmetricKeyDetails?.modulusLength || 0) < 2048) return false;
      return verifySignature(
        'RSA-SHA256',
        Buffer.from(signingInput),
        key,
        signature,
      );
    } catch {
      return false;
    }
  }

  return {
    async verify(accessToken) {
      if (typeof accessToken !== 'string' ||
          Buffer.byteLength(accessToken) > MAX_ID_TOKEN_BYTES) {
        throw invalidAccessToken();
      }
      const segments = accessToken.split('.');
      if (segments.length !== 3) throw invalidAccessToken();
      const [encodedHeader, encodedClaims, encodedSignature] = segments;
      const header = decodeJsonSegment(
        encodedHeader,
        4096,
        invalidAccessToken,
      );
      const claims = decodeJsonSegment(
        encodedClaims,
        MAX_ID_TOKEN_BYTES,
        invalidAccessToken,
      );
      const signature = decodeSegment(
        encodedSignature,
        16 * 1024,
        invalidAccessToken,
      );
      invariant(
        header.alg === 'RS256' &&
          typeof header.kid === 'string' &&
          header.kid.length >= 1 &&
          header.kid.length <= 256 &&
          (header.typ === undefined || header.typ === 'JWT'),
        401,
        'invalid_access_identity',
        'Cloudflare Access identity is invalid',
      );
      const signingInput = `${encodedHeader}.${encodedClaims}`;
      let validSignature = await signatureIsValid(
        header,
        signingInput,
        signature,
      );
      if (!validSignature) {
        validSignature = await signatureIsValid(
          header,
          signingInput,
          signature,
          true,
        );
      }
      if (!validSignature) throw invalidAccessToken();

      const now = config.now();
      const skewMs = config.cloudflareAccess.clockSkewMs ?? 60_000;
      invariant(
        claims.iss === config.cloudflareAccess.issuer,
        401,
        'access_issuer_mismatch',
        'Cloudflare Access identity issuer did not match',
      );
      invariant(
        audienceIncludes(claims.aud, config.cloudflareAccess.audience),
        401,
        'access_audience_mismatch',
        'Cloudflare Access identity audience did not match',
      );
      invariant(
        Number.isFinite(claims.exp) && claims.exp * 1000 > now - skewMs,
        401,
        'access_identity_expired',
        'Cloudflare Access identity expired',
      );
      invariant(
        Number.isFinite(claims.iat) &&
          claims.iat > 0 &&
          claims.iat * 1000 <= now + skewMs &&
          claims.exp > claims.iat,
        401,
        'invalid_access_identity',
        'Cloudflare Access identity is invalid',
      );
      if (claims.nbf !== undefined) {
        invariant(
          Number.isFinite(claims.nbf) && claims.nbf * 1000 <= now + skewMs,
          401,
          'invalid_access_identity',
          'Cloudflare Access identity is not active',
        );
      }

      const subject = typeof claims.sub === 'string' ? claims.sub : '';
      const email = typeof claims.email === 'string'
        ? claims.email.trim().toLowerCase()
        : '';
      invariant(
        subject.length >= 1 && subject.length <= 512,
        401,
        'invalid_access_identity',
        'Cloudflare Access identity is invalid',
      );
      invariant(
        email.length >= 3 &&
          email.length <= 254 &&
          /^[^@\s]+@[^@\s]+$/.test(email),
        403,
        'access_email_missing',
        'Cloudflare Access must provide a valid email address',
      );
      invariant(
        config.cloudflareAccess.allowedEmails.includes(email),
        403,
        'access_identity_not_allowed',
        'This identity is not allowed to use Mellon',
      );

      return {
        subject,
        email,
        name: typeof claims.name === 'string' ? claims.name : null,
      };
    },
  };
}
