import { createServer as createNodeServer } from 'node:http';
import { URL } from 'node:url';
import { digest } from './crypto.js';
import { HttpError, invariant } from './errors.js';
import { validateOAuthClient } from './config.js';
import {
  createCloudflareAccessVerifier,
  createOidcVerifier,
} from './oidc.js';
import { object, parseRange, requiredString } from './validation.js';
import {
  PROTOCOL_VERSION,
  camelMetadata,
  envelope,
  unwrapEnvelope,
  wireArtifact,
  wireAttachment,
  wireApproval,
  wireDevice,
  wireEvent,
  wireHost,
  wireHostCommand,
  wireItem,
  wireProject,
  wireThread,
  wireTurn,
  wireWorkspace,
} from './wire.js';

const CORS_METHODS = ['GET', 'POST', 'PATCH', 'PUT', 'DELETE', 'HEAD', 'OPTIONS'];
const CORS_HEADERS = [
  'Authorization', 'Content-Type', 'Idempotency-Key', 'X-Mellon-Protocol-Version',
  'X-Project-Id', 'X-Thread-Id', 'X-Turn-Id', 'X-Content-Sha256', 'X-Filename',
  'X-Filename-Display-B64', 'X-Request-Id',
  'Range',
];
const CORS_HEADER_SET = new Set(CORS_HEADERS.map((header) => header.toLowerCase()));

function bearer(request) {
  const value = request.headers.authorization;
  if (!value) return null;
  const match = /^Bearer ([A-Za-z0-9._~-]+)$/.exec(value);
  if (!match) throw new HttpError(401, 'invalid_authorization', 'Authorization header must use one Bearer credential');
  return match[1];
}

function attachmentFilename(request) {
  const fallback = String(request.headers['x-filename'] || 'attachment');
  const encoded = request.headers['x-filename-display-b64'];
  if (encoded === undefined) return fallback;
  invariant(
    typeof encoded === 'string' && /^[A-Za-z0-9_-]{1,2048}$/.test(encoded),
    400,
    'invalid_filename',
    'Encoded display filename is invalid',
  );
  const decodedBytes = Buffer.from(encoded, 'base64url');
  invariant(
    decodedBytes.toString('base64url') === encoded,
    400,
    'invalid_filename',
    'Encoded display filename is not canonical base64url',
  );
  const decoded = decodedBytes.toString('utf8');
  invariant(
    !decoded.includes('\uFFFD'),
    400,
    'invalid_filename',
    'Encoded display filename is not valid UTF-8',
  );
  return decoded;
}

async function readBody(request, maximum) {
  const chunks = [];
  let size = 0;
  let overflow = false;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > maximum) {
      overflow = true;
      continue;
    }
    chunks.push(chunk);
  }
  if (overflow) throw new HttpError(413, 'request_too_large', `Request body exceeds ${maximum} bytes`);
  return Buffer.concat(chunks);
}

async function readJson(request, maximum) {
  const contentType = String(request.headers['content-type'] || '').split(';')[0].trim();
  invariant(contentType === 'application/json', 415, 'unsupported_media_type', 'Content-Type must be application/json');
  const bytes = await readBody(request, maximum);
  invariant(bytes.length > 0, 400, 'invalid_json', 'JSON request body is required');
  try {
    const parsed = object(JSON.parse(bytes.toString('utf8')));
    const headerVersion = request.headers['x-mellon-protocol-version'];
    if (headerVersion !== undefined && headerVersion !== PROTOCOL_VERSION) {
      throw new HttpError(400, 'unsupported_protocol_version', `X-Mellon-Protocol-Version must be ${PROTOCOL_VERSION}`);
    }
    return object(unwrapEnvelope(parsed));
  }
  catch (error) {
    if (error instanceof HttpError) throw error;
    throw new HttpError(400, 'invalid_json', 'Request body is not valid JSON');
  }
}

async function readFormOrJson(request, maximum) {
  const contentType = String(request.headers['content-type'] || '').split(';')[0].trim();
  if (contentType === 'application/json') return readJson(request, maximum);
  invariant(contentType === 'application/x-www-form-urlencoded', 415, 'unsupported_media_type',
    'OAuth token requests must be form encoded or JSON');
  const body = await readBody(request, maximum);
  return Object.fromEntries(new URLSearchParams(body.toString('utf8')));
}

function commonHeaders(extra = {}) {
  return {
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    'referrer-policy': 'no-referrer',
    ...extra,
  };
}

function responseEnvelope(response, status, value) {
  const requestId = String(response.getHeader('x-request-id') || '');
  if (value && value.protocolVersion === PROTOCOL_VERSION && value.data !== undefined) {
    return value;
  }
  if (status >= 400 && value?.error) {
    return envelope({
      code: String(status),
      category: value.error.code || 'request_failed',
      message: value.error.message || 'The request could not be completed.',
      requestId,
      ...(value.error.details && typeof value.error.details === 'object'
        ? { fields: Object.fromEntries(Object.entries(value.error.details).slice(0, 32).map(([key, item]) => [
          key.replace(/_([a-z])/g, (_, letter) => letter.toUpperCase()), String(item).slice(0, 200),
        ])) }
        : {}),
    }, requestId);
  }
  return envelope(camelMetadata(value), requestId);
}

function responseLength(response, status, value) {
  return Buffer.byteLength(JSON.stringify(responseEnvelope(response, status, value)));
}

function sendJson(response, status, value, maximum) {
  const data = responseEnvelope(response, status, value);
  const body = Buffer.from(JSON.stringify(data));
  if (body.length > maximum) throw new HttpError(500, 'response_too_large', 'Response exceeded the configured bound');
  response.writeHead(status, commonHeaders({
    'content-type': 'application/json; charset=utf-8',
    'content-length': String(body.length),
  }));
  response.end(body);
}

function parsePageOffset(pageCursor, highWater, total) {
  if (!pageCursor) return 0;
  const match = /^(\d+):(\d+)$/.exec(pageCursor);
  invariant(match, 400, 'invalid_page_cursor', 'pageCursor is invalid');
  const pinnedHighWater = Number(match[1]);
  const offset = Number(match[2]);
  invariant(Number.isSafeInteger(pinnedHighWater) && Number.isSafeInteger(offset) && offset >= 0,
    400, 'invalid_page_cursor', 'pageCursor is invalid');
  invariant(pinnedHighWater === highWater, 409, 'snapshot_changed', 'State changed while the bounded snapshot was being read');
  invariant(offset <= total, 400, 'invalid_page_cursor', 'pageCursor is outside the bounded snapshot');
  return offset;
}

function truncateBoundedRecord(record, collection) {
  const compact = Object.fromEntries(Object.entries(record).map(([key, value]) => {
    if (key === 'data' || key === 'action') return [key, {
      contentTruncated: true,
      message: 'Content was omitted because this record exceeded the response byte bound.',
    }];
    if (typeof value === 'string' && value.length > 256 && !/^(id|.*Id|.*Digest|sha256)$/.test(key)) {
      return [key, `${value.slice(0, 253)}...`];
    }
    return [key, value];
  }));
  compact.contentTruncated = true;
  compact.truncatedCollection = collection;
  return compact;
}

function boundedCollectionPage({ response, maximum, highWater, pageCursor, base, collections }) {
  const entries = Object.entries(collections).flatMap(([collection, values]) => (
    values.map((value) => ({ collection, value }))
  ));
  const offset = parsePageOffset(pageCursor, highWater, entries.length);
  const page = {
    ...base,
    ...Object.fromEntries(Object.keys(collections).map((key) => [key, []])),
    hasMore: offset < entries.length,
    nextPageCursor: offset < entries.length ? `${highWater}:${offset}` : null,
  };
  let nextOffset = offset;
  while (nextOffset < entries.length) {
    const entry = entries[nextOffset];
    const candidateValue = entry.value;
    const candidateOffset = nextOffset + 1;
    const candidate = {
      ...page,
      [entry.collection]: [...page[entry.collection], candidateValue],
      hasMore: candidateOffset < entries.length,
      nextPageCursor: candidateOffset < entries.length ? `${highWater}:${candidateOffset}` : null,
    };
    if (responseLength(response, 200, candidate) <= maximum) {
      Object.assign(page, candidate);
      nextOffset = candidateOffset;
      continue;
    }
    if (nextOffset > offset) break;

    const truncated = truncateBoundedRecord(candidateValue, entry.collection);
    const truncatedCandidate = {
      ...candidate,
      [entry.collection]: [truncated],
    };
    invariant(responseLength(response, 200, truncatedCandidate) <= maximum,
      500, 'stored_record_too_large', 'A stored record cannot fit in a bounded response');
    Object.assign(page, truncatedCandidate);
    nextOffset = candidateOffset;
  }
  invariant(responseLength(response, 200, page) <= maximum,
    500, 'response_too_large', 'Bounded response metadata exceeded the configured limit');
  return page;
}

function sendOAuthJson(response, status, value, maximum) {
  const body = Buffer.from(JSON.stringify(value));
  if (body.length > maximum) throw new HttpError(500, 'response_too_large', 'OAuth response exceeded the configured bound');
  response.writeHead(status, commonHeaders({
    'content-type': 'application/json; charset=utf-8',
    'content-length': String(body.length),
    pragma: 'no-cache',
  }));
  response.end(body);
}

function redirect(response, location) {
  response.writeHead(302, commonHeaders({ location, 'content-length': '0' }));
  response.end();
}

function routeMatch(pathname, pattern) {
  const match = pattern.exec(pathname);
  return match ? match.slice(1).map(decodeURIComponent) : null;
}

async function completeExternalOidc(controlPlane, oidcVerifier, url) {
  const config = controlPlane.config;
  const oidcFetch = config.oidcFetch || globalThis.fetch;
  const statePayload = controlPlane.consumeExternalState(url.searchParams.get('state'));
  if (url.searchParams.has('error')) {
    const destination = new URL(statePayload.redirectUri);
    destination.searchParams.set('error', 'access_denied');
    if (statePayload.appState) destination.searchParams.set('state', statePayload.appState);
    return destination.toString();
  }
  const code = requiredString(url.searchParams.get('code'), 'code', { max: 4096 });
  const form = new URLSearchParams({
    grant_type: 'authorization_code',
    code,
    client_id: config.oidc.clientId,
    redirect_uri: config.oidc.callbackUri,
    code_verifier: statePayload.verifier,
  });
  const headers = { 'content-type': 'application/x-www-form-urlencoded' };
  if (config.oidc.clientSecret) {
    headers.authorization = `Basic ${Buffer.from(`${config.oidc.clientId}:${config.oidc.clientSecret}`).toString('base64')}`;
  }
  const tokenResponse = await oidcFetch(config.oidc.tokenEndpoint, {
    method: 'POST', headers, body: form, signal: AbortSignal.timeout(config.requestTimeoutMs),
  });
  invariant(tokenResponse.ok, 502, 'oidc_token_exchange_failed', 'External identity token exchange failed');
  const tokens = await tokenResponse.json();
  invariant(typeof tokens.access_token === 'string' && tokens.access_token.length >= 16,
    502, 'oidc_invalid_response', 'External identity provider returned no access token');
  invariant(typeof tokens.id_token === 'string',
    502, 'oidc_invalid_response', 'External identity provider returned no ID token');
  const identity = await oidcVerifier.verify(tokens.id_token, statePayload.nonce);
  const userResponse = await oidcFetch(config.oidc.userinfoEndpoint, {
    headers: { authorization: `Bearer ${tokens.access_token}` },
    signal: AbortSignal.timeout(config.requestTimeoutMs),
  });
  invariant(userResponse.ok, 502, 'oidc_userinfo_failed', 'External identity user lookup failed');
  const profile = await userResponse.json();
  const subject = requiredString(profile.sub, 'sub', { max: 512 });
  invariant(subject === identity.subject, 502, 'oidc_subject_mismatch', 'External identity subject did not match');
  if (profile.iss !== undefined) invariant(profile.iss === config.oidc.issuer, 502, 'oidc_issuer_mismatch', 'External identity issuer did not match');
  const userId = controlPlane.upsertExternalUser({
    issuer: config.oidc.issuer,
    subject: identity.subject,
    displayName: profile.name || profile.preferred_username ||
      identity.name || identity.preferredUsername || 'Mellon user',
  });
  const downstreamCode = controlPlane.issueAuthorizationCode({
    userId,
    clientId: statePayload.clientId,
    redirectUri: statePayload.redirectUri,
    codeChallenge: statePayload.codeChallenge,
  });
  const destination = new URL(statePayload.redirectUri);
  destination.searchParams.set('code', downstreamCode);
  if (statePayload.appState) destination.searchParams.set('state', statePayload.appState);
  return destination.toString();
}

export function createHttpServer(controlPlane) {
  const config = controlPlane.config;
  const oidcVerifier = config.authMode === 'external-oidc'
    ? createOidcVerifier(config)
    : null;
  const cloudflareAccessVerifier = config.authMode === 'cloudflare-access'
    ? createCloudflareAccessVerifier(config)
    : null;
  const server = createNodeServer(async (request, response) => {
    const started = Date.now();
    const requestIdHeader = request.headers['x-request-id'];
    const requestId = typeof requestIdHeader === 'string' && /^[A-Za-z0-9._:-]{8,128}$/.test(requestIdHeader)
      ? requestIdHeader
      : controlPlane.id('req');
    response.setHeader('x-request-id', requestId);
    let actor = null;
    let status = 500;
    let category = 'request.failed';
    let pathname = '/';
    try {
      const url = new URL(request.url, 'http://control-plane.invalid');
      pathname = url.pathname;
      const method = request.method || 'GET';
      let match;
      const origin = request.headers.origin;
      if (origin !== undefined) {
        invariant(typeof origin === 'string' && config.allowedOrigins.includes(origin),
          403, 'cors_origin_denied', 'Browser origin is not allowed');
        response.setHeader('access-control-allow-origin', origin);
        response.setHeader('access-control-allow-credentials', 'true');
        response.setHeader('vary', 'Origin');
        response.setHeader('access-control-expose-headers',
          'Location, X-Request-Id, Content-Range, Accept-Ranges, ETag');
      }
      if (method === 'OPTIONS') {
        invariant(typeof origin === 'string', 400, 'invalid_preflight', 'CORS preflight requires an Origin');
        const requestedMethod = request.headers['access-control-request-method'];
        invariant(typeof requestedMethod === 'string' && CORS_METHODS.includes(requestedMethod.toUpperCase()),
          400, 'invalid_preflight', 'Requested CORS method is not allowed');
        const requestedHeaders = String(request.headers['access-control-request-headers'] || '')
          .split(',').map((header) => header.trim().toLowerCase()).filter(Boolean);
        invariant(requestedHeaders.every((header) => CORS_HEADER_SET.has(header)),
          400, 'invalid_preflight', 'Requested CORS header is not allowed');
        response.writeHead(204, commonHeaders({
          'access-control-allow-methods': CORS_METHODS.join(', '),
          'access-control-allow-headers': CORS_HEADERS.join(', '),
          'access-control-max-age': '600',
          'content-length': '0',
        }));
        response.end();
        status = 204;
        category = 'cors.preflight';
        return;
      }

      if (method === 'GET' && pathname === '/healthz') {
        const ready = controlPlane.isReady();
        status = ready ? 200 : 503;
        category = 'request.completed';
        return sendJson(response, status, {
          ok: ready,
          protocol_version: config.protocolVersion,
          auth_mode: config.authMode,
        }, config.maxResponseBytes);
      }

      if (method === 'GET' && pathname === '/oauth/authorize') {
        const responseType = url.searchParams.get('response_type');
        const clientId = url.searchParams.get('client_id');
        const redirectUri = url.searchParams.get('redirect_uri');
        const codeChallenge = url.searchParams.get('code_challenge');
        const codeChallengeMethod = url.searchParams.get('code_challenge_method');
        const appState = url.searchParams.get('state');
        invariant(responseType === 'code', 400, 'unsupported_response_type', 'Only authorization code response_type is supported');
        invariant(codeChallengeMethod === 'S256', 400, 'invalid_request', 'Only S256 PKCE is supported');
        invariant(typeof appState === 'string' && appState.length >= 8 && appState.length <= 512,
          400, 'invalid_request', 'OAuth state is required');
        validateOAuthClient(config, clientId, redirectUri);
        if (config.authMode === 'cloudflare-access') {
          const assertion = request.headers['cf-access-jwt-assertion'];
          invariant(
            typeof assertion === 'string' && assertion.length > 0,
            401,
            'access_identity_missing',
            'Cloudflare Access identity is required',
          );
          const identity = await cloudflareAccessVerifier.verify(assertion);
          const isAdmin = config.cloudflareAccess.adminEmails
            .includes(identity.email);
          const userId = controlPlane.upsertExternalUser({
            issuer: config.cloudflareAccess.issuer,
            subject: identity.subject,
            displayName: identity.name || identity.email,
            roles: isAdmin
              ? ['viewer', 'controller', 'approver', 'admin']
              : ['viewer', 'controller'],
          });
          const code = controlPlane.issueAuthorizationCode({
            userId,
            clientId,
            redirectUri,
            codeChallenge,
          });
          const destination = new URL(redirectUri);
          destination.searchParams.set('code', code);
          destination.searchParams.set('state', appState);
          status = 302;
          category = 'oauth.access_authorized';
          return redirect(response, destination.toString());
        }
        if (config.authMode === 'synthetic-test-oidc') {
          const code = controlPlane.createAuthorizationCode({
            account: url.searchParams.get('account'), clientId, redirectUri, codeChallenge,
          });
          const destination = new URL(redirectUri);
          destination.searchParams.set('code', code);
          destination.searchParams.set('state', appState);
          status = 302;
          category = 'oauth.authorized';
          return redirect(response, destination.toString());
        }
        const external = controlPlane.beginExternalAuthorization({ clientId, redirectUri, codeChallenge, appState });
        const destination = new URL(config.oidc.authorizationEndpoint);
        destination.searchParams.set('response_type', 'code');
        destination.searchParams.set('client_id', config.oidc.clientId);
        destination.searchParams.set('redirect_uri', config.oidc.callbackUri);
        destination.searchParams.set('scope', 'openid profile email');
        destination.searchParams.set('state', external.state);
        destination.searchParams.set('nonce', external.nonce);
        destination.searchParams.set('code_challenge', external.externalChallenge);
        destination.searchParams.set('code_challenge_method', 'S256');
        status = 302;
        category = 'oauth.external_redirect';
        return redirect(response, destination.toString());
      }

      if (method === 'GET' && pathname === '/oauth/callback' &&
          config.authMode === 'external-oidc') {
        const destination = await completeExternalOidc(controlPlane, oidcVerifier, url);
        status = 302;
        category = 'oauth.external_completed';
        return redirect(response, destination);
      }

      if (method === 'POST' && pathname === '/oauth/token') {
        const input = await readFormOrJson(request, Math.min(config.maxBodyBytes, 64 * 1024));
        let result;
        if (input.grant_type === 'authorization_code') {
          validateOAuthClient(config, input.client_id, input.redirect_uri);
          result = controlPlane.exchangeAuthorizationCode({
            code: input.code,
            codeVerifier: input.code_verifier,
            clientId: input.client_id,
            redirectUri: input.redirect_uri,
            deviceName: input.device_name,
            deviceKind: input.device_kind,
          });
        } else if (input.grant_type === 'refresh_token') {
          result = controlPlane.refreshDeviceToken(input.refresh_token);
        } else {
          throw new HttpError(400, 'unsupported_grant_type', 'Only authorization_code and refresh_token grants are supported');
        }
        status = 200;
        category = 'oauth.token_issued';
        return sendOAuthJson(response, 200, result, config.maxResponseBytes);
      }

      if (method === 'POST' && pathname === '/v1/hosts/pair') {
        const input = await readJson(request, config.maxBodyBytes);
        const result = controlPlane.pairHost({
          code: input.pairingCode || input.code,
          name: input.displayName || input.name || `${input.platform || 'Mellon'} host`,
          platform: String(input.platform || '').toLowerCase(),
          clientBucket: `${request.socket.remoteAddress || 'unknown'}|${String(request.headers['user-agent'] || '').slice(0, 120)}`,
        });
        status = 201;
        category = 'host.paired';
        return sendJson(response, 201, result, config.maxResponseBytes);
      }

      if (pathname.startsWith('/v1/host/')) {
        actor = controlPlane.authenticateHost(bearer(request));
        if (method === 'POST' && pathname === '/v1/host/heartbeat') {
          const input = await readJson(request, config.maxBodyBytes);
          const result = controlPlane.heartbeatHost(actor, {
            status: input.status === 'degraded' ? 'busy' : (input.status === 'reconnecting' ? 'online' : input.status),
          });
          status = 200; category = 'host.heartbeat';
          return sendJson(response, 200, result, config.maxResponseBytes);
        }
        if (method === 'POST' && pathname === '/v1/host/workspaces') {
          const input = await readJson(request, config.maxBodyBytes);
          const result = controlPlane.registerHostWorkspace(actor, {
            workspace_ref: input.workspaceRef || input.workspace_ref,
            workspace_label: input.workspaceLabel || input.workspace_label,
          });
          status = 201; category = 'host.workspace_registered';
          return sendJson(response, 201, result, config.maxResponseBytes);
        }
        if (method === 'GET' && pathname === '/v1/host/commands') {
          const result = controlPlane.pollHostCommands(actor, { limit: url.searchParams.get('limit') });
          status = 200; category = 'host.commands_polled';
          return sendJson(response, 200, {
            commands: result.commands.map(wireHostCommand),
            retryAfterMs: result.retry_after_ms,
          }, config.maxResponseBytes);
        }
        if (method === 'POST' && (match = routeMatch(pathname, /^\/v1\/host\/commands\/([^/]+)\/ack$/))) {
          const input = await readJson(request, config.maxBodyBytes);
          const ackState = {
            succeeded: 'completed', failed: 'failed', rejected: 'failed',
            accepted: 'accepted', completed: 'completed',
          }[input.status || input.state];
          const result = controlPlane.acknowledgeHostCommand(actor, match[0], { state: ackState });
          status = 200; category = 'host.command_acknowledged';
          return sendJson(response, 200, result, config.maxResponseBytes);
        }
        if (method === 'POST' && pathname === '/v1/host/events') {
          const input = await readJson(request, config.maxBodyBytes);
          const result = controlPlane.ingestHostEvents(actor, (input.events || []).map(normalizeHostEvent));
          status = 202; category = 'host.events_ingested';
          return sendJson(response, 202, result, config.maxResponseBytes);
        }
        if ((method === 'GET' || method === 'HEAD') && (match = routeMatch(pathname, /^\/v1\/host\/attachments\/([^/]+)$/))) {
          const result = controlPlane.readHostAttachment(actor, match[0]);
          status = sendMedia(request, response, result, method === 'HEAD');
          category = 'host.attachment_read';
          return;
        }
        if (method === 'POST' && pathname === '/v1/host/artifacts') {
          const input = await readJson(request, config.maxBodyBytes);
          const result = controlPlane.createHostArtifact(actor, {
            project_id: input.projectId || input.project_id,
            thread_id: input.threadId || input.thread_id,
            turn_id: input.turnId || input.turn_id,
            item_id: input.itemId || input.item_id,
            mime_type: input.mediaType || input.mimeType || input.mime_type,
            content_base64: input.contentBase64 || input.content_base64,
            sha256: input.sha256,
            filename: input.fileName || input.filename,
            kind: input.kind,
            idempotency_key: input.idempotencyKey || input.idempotency_key,
          });
          status = result.idempotent_replay ? 200 : 201; category = 'host.artifact_created';
          return sendJson(response, status, wireArtifact(result), config.maxResponseBytes);
        }
        throw new HttpError(404, 'not_found', 'Host endpoint was not found');
      }

      if (pathname.startsWith('/_test/')) {
        invariant(config.testMode, 404, 'not_found', 'Fixture endpoints are disabled');
        if (method === 'GET' && pathname === '/_test/push-outbox') {
          status = 200; category = 'fixture.push_outbox';
          return sendJson(response, 200, { entries: controlPlane.testPushOutbox() }, config.maxResponseBytes);
        }
        if (method === 'GET' && pathname === '/_test/diagnostics') {
          status = 200; category = 'fixture.diagnostics';
          return sendJson(response, 200, { entries: controlPlane.testDiagnostics() }, config.maxResponseBytes);
        }
        throw new HttpError(404, 'not_found', 'Fixture endpoint was not found');
      }

      actor = controlPlane.authenticateAccess(bearer(request));

      if (method === 'GET' && pathname === '/v1/me') {
        status = 200; category = 'request.completed';
        return sendJson(response, 200, {
          user: { display_name: actor.displayName, roles: actor.roles },
          device_id: actor.deviceId,
        }, config.maxResponseBytes);
      }
      if (method === 'GET' && pathname === '/v1/devices') {
        status = 200; category = 'device.listed';
        return sendJson(response, 200, { devices: controlPlane.listDevices(actor).map(wireDevice) }, config.maxResponseBytes);
      }
      if (method === 'DELETE' && (match = routeMatch(pathname, /^\/v1\/devices\/([^/]+)$/))) {
        const result = controlPlane.revokeDevice(actor, match[0]);
        status = 200; category = 'device.revoked';
        return sendJson(response, 200, result, config.maxResponseBytes);
      }
      if (method === 'PUT' && (match = routeMatch(pathname, /^\/v1\/devices\/([^/]+)\/push-token$/))) {
        const result = controlPlane.registerPushToken(actor, match[0], await readJson(request, config.maxBodyBytes));
        status = 200; category = 'push.registered';
        return sendJson(response, 200, result, config.maxResponseBytes);
      }
      if (method === 'POST' && pathname === '/v1/pairing-codes') {
        const result = controlPlane.createPairingCode(actor);
        status = 201; category = 'pairing.created';
        return sendJson(response, 201, result, config.maxResponseBytes);
      }
      if (method === 'GET' && pathname === '/v1/hosts') {
        status = 200; category = 'host.listed';
        return sendJson(response, 200, { hosts: controlPlane.listHosts(actor).map(wireHost) }, config.maxResponseBytes);
      }
      if (method === 'GET' && (match = routeMatch(pathname, /^\/v1\/hosts\/([^/]+)\/workspaces$/))) {
        status = 200; category = 'host.workspace_listed';
        return sendJson(response, 200, {
          workspaces: controlPlane.listHostWorkspaces(actor, match[0]).map(wireWorkspace),
        }, config.maxResponseBytes);
      }
      if (method === 'DELETE' && (match = routeMatch(pathname, /^\/v1\/hosts\/([^/]+)$/))) {
        const result = controlPlane.revokeHost(actor, match[0]);
        status = 200; category = 'host.revoked';
        return sendJson(response, 200, result, config.maxResponseBytes);
      }
      if (method === 'GET' && pathname === '/v1/projects') {
        status = 200; category = 'project.listed';
        return sendJson(response, 200, { projects: controlPlane.listProjects(actor).map(wireProject) }, config.maxResponseBytes);
      }
      if (method === 'POST' && pathname === '/v1/projects') {
        const input = await readJson(request, config.maxBodyBytes);
        const result = controlPlane.createProject(actor, {
          host_id: input.hostId || input.host_id,
          name: input.name,
          workspace_id: input.workspaceId || input.workspace_id,
          workspace_ref: input.workspaceRef || input.workspace_ref,
          workspace_label: input.workspaceLabel || input.workspace_label,
        });
        status = 201; category = 'project.created';
        return sendJson(response, 201, wireProject(result), config.maxResponseBytes);
      }
      if ((match = routeMatch(pathname, /^\/v1\/projects\/([^/]+)$/))) {
        if (method === 'GET') {
          status = 200; category = 'project.read';
          return sendJson(response, 200, wireProject(controlPlane.getProject(actor, match[0])), config.maxResponseBytes);
        }
        if (method === 'PATCH') {
          const input = await readJson(request, config.maxBodyBytes);
          const result = controlPlane.updateProject(actor, match[0], {
            name: input.name,
            workspace_label: input.workspaceLabel || input.workspace_label,
            archived: input.archived,
          });
          status = 200; category = 'project.updated';
          return sendJson(response, 200, wireProject(result), config.maxResponseBytes);
        }
        if (method === 'DELETE') {
          const result = controlPlane.deleteProject(actor, match[0]);
          status = 200; category = 'project.deleted';
          return sendJson(response, 200, result, config.maxResponseBytes);
        }
      }
      if ((match = routeMatch(pathname, /^\/v1\/projects\/([^/]+)\/threads$/))) {
        if (method === 'GET') {
          status = 200; category = 'thread.listed';
          return sendJson(response, 200, { threads: controlPlane.listThreads(actor, match[0]).map(wireThread) }, config.maxResponseBytes);
        }
        if (method === 'POST') {
          const input = await readJson(request, config.maxBodyBytes);
          const result = controlPlane.createThread(actor, match[0], {
            title: input.title,
            model: input.model,
            host_id: input.hostId || input.host_id,
          });
          status = 201; category = 'thread.created';
          return sendJson(response, 201, wireThread(result), config.maxResponseBytes);
        }
      }
      if ((match = routeMatch(pathname, /^\/v1\/threads\/([^/]+)$/))) {
        if (method === 'GET') {
          status = 200; category = 'thread.read';
          const thread = controlPlane.getThread(actor, match[0]);
          const highWater = controlPlane.eventHighWaterCursor();
          const result = boundedCollectionPage({
            response,
            maximum: config.maxResponseBytes,
            highWater,
            pageCursor: url.searchParams.get('pageCursor'),
            base: { ...wireThread(thread), highWaterCursor: highWater },
            collections: {
              items: controlPlane.listThreadItems(actor, match[0]).map(wireItem),
              artifacts: controlPlane.listThreadArtifacts(actor, match[0]).map(wireArtifact),
            },
          });
          return sendJson(response, 200, result, config.maxResponseBytes);
        }
        if (method === 'PATCH') {
          const result = controlPlane.updateThread(actor, match[0], await readJson(request, config.maxBodyBytes));
          status = 200; category = 'thread.updated';
          return sendJson(response, 200, wireThread(result), config.maxResponseBytes);
        }
        if (method === 'DELETE') {
          const result = controlPlane.deleteThread(actor, match[0]);
          status = 200; category = 'thread.deleted';
          return sendJson(response, 200, result, config.maxResponseBytes);
        }
      }
      if ((match = routeMatch(pathname, /^\/v1\/threads\/([^/]+)\/turns$/))) {
        if (method === 'GET') {
          status = 200; category = 'turn.listed';
          return sendJson(response, 200, { turns: controlPlane.listTurns(actor, match[0]).map(wireTurn) }, config.maxResponseBytes);
        }
        if (method === 'POST') {
          const input = await readJson(request, config.maxBodyBytes);
          const result = controlPlane.createTurn(actor, match[0], {
            prompt: input.prompt,
            attachment_ids: input.attachmentIds || input.attachment_ids || [],
            idempotency_key: input.idempotencyKey || input.idempotency_key,
          }, request.headers['idempotency-key']);
          status = result.idempotent_replay ? 200 : 201; category = 'turn.created';
          return sendJson(response, status, wireTurn(result.turn), config.maxResponseBytes);
        }
      }
      if (method === 'GET' && (match = routeMatch(pathname, /^\/v1\/turns\/([^/]+)$/))) {
        status = 200; category = 'turn.read';
        return sendJson(response, 200, wireTurn(controlPlane.getTurn(actor, match[0])), config.maxResponseBytes);
      }
      if (method === 'GET' && (match = routeMatch(pathname, /^\/v1\/turns\/([^/]+)\/items$/))) {
        status = 200; category = 'item.listed';
        return sendJson(response, 200, { items: controlPlane.listItems(actor, match[0]).map(wireItem) }, config.maxResponseBytes);
      }
      if (method === 'POST' && (match = routeMatch(pathname, /^\/v1\/turns\/([^/]+)\/commands$/))) {
        const input = await readJson(request, config.maxBodyBytes);
        const result = controlPlane.commandTurn(actor, match[0], {
          action: input.action,
          prompt: input.text || input.prompt,
          attachment_ids: input.attachmentIds || input.attachment_ids || [],
          idempotency_key: input.idempotencyKey || input.idempotency_key,
        }, request.headers['idempotency-key']);
        status = result.idempotent_replay ? 200 : 202; category = 'turn.commanded';
        return sendJson(response, status, result, config.maxResponseBytes);
      }
      if (method === 'GET' && pathname === '/v1/events') {
        const result = controlPlane.replayEvents(actor, { cursor: url.searchParams.get('cursor') || 0, limit: url.searchParams.get('limit') });
        status = 200; category = 'events.replayed';
        return sendJson(response, 200, {
          events: result.events.map(wireEvent),
          nextCursor: result.next_cursor,
          highWaterCursor: result.high_water_cursor,
          hasMore: result.has_more,
        }, config.maxResponseBytes);
      }
      if (method === 'GET' && pathname === '/v1/snapshot') {
        const result = controlPlane.snapshot(actor);
        status = 200; category = 'snapshot.read';
        const page = boundedCollectionPage({
          response,
          maximum: config.maxResponseBytes,
          highWater: result.high_water_cursor,
          pageCursor: url.searchParams.get('pageCursor'),
          base: {
            highWaterCursor: result.high_water_cursor,
            boundedLimit: result.bounded_limit,
            truncatedCollections: result.truncated_collections,
          },
          collections: {
            projects: result.projects.map(wireProject),
            threads: result.threads.map(wireThread),
            activeTurns: result.active_turns.map(wireTurn),
            items: result.items.map(wireItem),
            artifacts: result.artifacts.map(wireArtifact),
            approvals: result.approvals.map(wireApproval),
            hosts: result.hosts.map(wireHost),
            devices: result.devices.map(wireDevice),
          },
        });
        return sendJson(response, 200, page, config.maxResponseBytes);
      }
      if (method === 'POST' && (match = routeMatch(pathname, /^\/v1\/approvals\/([^/]+)\/decisions$/))) {
        const input = await readJson(request, config.maxBodyBytes);
        const result = controlPlane.decideApproval(actor, match[0], {
          decision: { accepted: 'accept', denied: 'decline', rejected: 'decline' }[input.decision] || input.decision,
          digest: input.actionDigest || input.digest,
        });
        status = 202; category = 'approval.decided';
        return sendJson(response, 202, result, config.maxResponseBytes);
      }
      if (method === 'POST' && pathname === '/v1/attachments') {
        const mimeType = String(request.headers['content-type'] || '').split(';')[0].trim();
        let attachment;
        if (mimeType === 'application/json') {
          const input = await readJson(request, config.maxBodyBytes);
          let bytes;
          try { bytes = Buffer.from(input.contentBase64 || '', 'base64'); }
          catch { throw new HttpError(400, 'invalid_base64', 'Attachment content is not valid base64'); }
          invariant(bytes.length === Number(input.size), 422, 'attachment_size_mismatch', 'Attachment size does not match');
          attachment = {
            projectId: input.projectId,
            threadId: input.threadId || null,
            turnId: input.turnId || null,
            mimeType: input.mimeType,
            expectedSha256: input.sha256,
            filename: input.name || 'attachment',
            bytes,
          };
        } else {
          const bytes = await readBody(request, config.maxAttachmentBytes);
          attachment = {
            projectId: request.headers['x-project-id'],
            threadId: request.headers['x-thread-id'] || null,
            turnId: request.headers['x-turn-id'] || null,
            mimeType,
            expectedSha256: request.headers['x-content-sha256'],
            filename: attachmentFilename(request),
            bytes,
          };
        }
        const result = controlPlane.storeAttachment(actor, attachment);
        status = 201; category = 'attachment.created';
        return sendJson(response, 201, wireAttachment(result), config.maxResponseBytes);
      }
      if ((method === 'GET' || method === 'HEAD') && (match = routeMatch(pathname, /^\/v1\/attachments\/([^/]+)$/))) {
        const result = controlPlane.readAttachment(actor, match[0]);
        status = sendMedia(request, response, result, method === 'HEAD');
        category = 'attachment.read';
        return;
      }
      if ((method === 'GET' || method === 'HEAD') &&
          (match = routeMatch(pathname, /^\/v1\/artifacts\/([^/]+)\/content$/))) {
        const result = controlPlane.readArtifactContent(actor, match[0]);
        status = sendMedia(request, response, result, method === 'HEAD');
        category = 'artifact.content_read';
        return;
      }
      if (method === 'GET' && (match = routeMatch(pathname, /^\/v1\/artifacts\/([^/]+)$/))) {
        status = 200; category = 'artifact.read';
        return sendJson(response, 200, wireArtifact(controlPlane.getArtifact(actor, match[0])), config.maxResponseBytes);
      }
      throw new HttpError(404, 'not_found', 'Endpoint was not found');
    } catch (error) {
      const httpError = error instanceof HttpError
        ? error
        : new HttpError(500, 'internal_error', 'The control plane could not complete the request');
      status = httpError.status;
      category = status === 401 || status === 403 ? 'authorization.failed' : 'request.failed';
      if (!response.headersSent && pathname.startsWith('/oauth/')) {
        sendOAuthJson(response, status, {
          error: httpError.code,
          error_description: httpError.message,
        }, config.maxResponseBytes);
      } else if (!response.headersSent) {
        const details = httpError.details === undefined ? {} : { details: httpError.details };
        sendJson(response, status, { error: { code: httpError.code, message: httpError.message, ...details }, request_id: requestId }, config.maxResponseBytes);
      } else {
        response.destroy();
      }
    } finally {
      try {
        controlPlane.recordDiagnostic({
          requestId,
          level: status >= 500 ? 'error' : (status >= 400 ? 'warn' : 'info'),
          category,
          fields: controlPlane.diagnosticContext(actor && actor.deviceId ? actor : null, {
            method: request.method,
            path: pathname,
            status,
            duration_ms: Date.now() - started,
          }),
        });
      } catch { /* diagnostics must never affect the request */ }
    }
  });
  server.requestTimeout = config.requestTimeoutMs;
  server.headersTimeout = Math.min(config.requestTimeoutMs, 30_000);
  server.keepAliveTimeout = 5_000;
  server.maxHeadersCount = 100;
  const sweepTimer = setInterval(() => {
    try {
      const result = controlPlane.reconcileHostTimeouts(100);
      if (result.offline_hosts || result.terminal_turns) {
        controlPlane.recordDiagnostic({
          requestId: controlPlane.id('sweep'),
          category: 'host.offline_sweep',
          fields: controlPlane.diagnosticContext(null, result),
        });
      }
    } catch {
      // The sweep is best-effort and must never crash the request server.
    }
  }, config.hostSweepIntervalMs);
  sweepTimer.unref();
  server.once('close', () => clearInterval(sweepTimer));
  return server;
}

function normalizeHostEvent(raw) {
  if (raw.protocolVersion !== undefined && raw.protocolVersion !== PROTOCOL_VERSION) {
    throw new HttpError(400, 'unsupported_protocol_version', `Host event protocolVersion must be ${PROTOCOL_VERSION}`);
  }
  const payload = raw.payload && typeof raw.payload === 'object' ? raw.payload : {};
  let kind = raw.kind || raw.type;
  const publicKind = kind;
  const aliases = {
    threadUpdated: 'thread.updated',
    turnStarted: 'turn.started',
    turnCompleted: 'turn.completed',
    turnFailed: 'turn.failed',
    turnInterrupted: 'turn.interrupted',
    itemStarted: 'item.upsert',
    itemCompleted: 'item.upsert',
    itemDelta: 'item.delta',
    assistantDelta: 'assistant.delta',
    reasoningDelta: 'reasoning.delta',
    approvalRequested: 'approval.required',
    approvalResolved: 'approval.resolved',
    artifactCreated: 'artifact.created',
    hostStatusChanged: 'host.status',
  };
  kind = aliases[kind] || kind;
  if (kind === 'turnStatusChanged') {
    const status = payload.status || raw.status;
    kind = status === 'running' ? 'turn.started' : `turn.${status}`;
  }
  const itemKind = raw.itemKind || payload.itemKind || payload.kind;
  const itemType = {
    userMessage: 'user_message', assistantMessage: 'assistant_message', reasoning: 'reasoning', plan: 'plan',
    command: 'command', tool: 'tool', fileChange: 'file_change', diff: 'diff',
    approval: 'approval', image: 'image', artifact: 'artifact', error: 'error',
  }[itemKind] || raw.item_type || payload.item_type;
  let normalizedPayload = payload.data && typeof payload.data === 'object' ? payload.data : payload;
  if (kind === 'approval.resolved') {
    const hostInvalidation = !payload.hostApprovalId && !payload.host_approval_id &&
      payload.reason && !payload.status;
    normalizedPayload = {
      approval_id: hostInvalidation ? undefined : (payload.approvalId || payload.approval_id),
      status: payload.status || (hostInvalidation ? 'declined' : undefined),
      digest: payload.actionDigest || payload.digest,
      host_approval_id: payload.hostApprovalId || payload.host_approval_id ||
        (hostInvalidation ? (payload.approvalId || payload.approval_id) : undefined),
      host_action_digest: payload.hostActionDigest || payload.host_action_digest,
      reason: payload.reason,
    };
  } else if (kind === 'artifact.created') {
    normalizedPayload = { ...payload, artifact_id: payload.artifactId || payload.artifact_id };
  }
  return {
    host_event_id: raw.eventId || raw.hostEventId || raw.host_event_id,
    host_sequence: raw.sequence,
    type: kind,
    project_id: raw.projectId || raw.project_id,
    thread_id: raw.threadId || raw.thread_id,
    turn_id: raw.turnId || raw.turn_id,
    item_id: raw.itemId || raw.item_id || payload.id,
    item_type: itemType,
    item_status: payload.status || raw.status || (publicKind === 'itemStarted' || publicKind === 'itemDelta' ? 'running' :
      (publicKind === 'itemCompleted' ? 'completed' : undefined)),
    payload: normalizedPayload,
    codex_thread_id: raw.codexThreadId || raw.codex_thread_id ||
      normalizedPayload.codexThreadId || normalizedPayload.codex_thread_id,
    codex_turn_id: raw.codexTurnId || raw.codex_turn_id ||
      normalizedPayload.codexTurnId || normalizedPayload.codex_turn_id,
    action: raw.action || payload.action,
    required_role: raw.requiredRole || payload.requiredRole,
    expires_at: raw.expiresAt ? Date.parse(raw.expiresAt) : (payload.expiresAt ? Date.parse(payload.expiresAt) : undefined),
    error_category: raw.errorCategory || payload.errorCategory,
    host_approval_id: raw.hostApprovalId || payload.hostApprovalId || payload.approvalId,
    host_action_digest: raw.hostActionDigest || payload.hostActionDigest || payload.actionDigest,
  };
}

function sendMedia(request, response, result, headOnly) {
  const { metadata, bytes } = result;
  const displayFilename = String(metadata.filename || 'attachment')
    .replace(/[\\/\u0000-\u001f\u007f]/g, '_');
  const asciiFilename = displayFilename
    .replace(/[^A-Za-z0-9._-]/g, '_')
    .slice(0, 120) || 'attachment';
  let range;
  try { range = parseRange(request.headers.range, bytes.length); }
  catch (error) {
    if (error instanceof HttpError && error.status === 416) {
      response.setHeader('content-range', `bytes */${bytes.length}`);
    }
    throw error;
  }
  const start = range?.start ?? 0;
  const end = range?.end ?? bytes.length - 1;
  const body = bytes.subarray(start, end + 1);
  const status = range ? 206 : 200;
  const headers = commonHeaders({
    'content-type': metadata.mime_type,
    'content-length': String(body.length),
    'accept-ranges': 'bytes',
    etag: `"sha256-${metadata.sha256}"`,
    'content-disposition': `inline; filename="${asciiFilename}"; filename*=UTF-8''${encodeURIComponent(displayFilename)}`,
  });
  if (range) headers['content-range'] = `bytes ${start}-${end}/${bytes.length}`;
  response.writeHead(status, headers);
  response.end(headOnly ? undefined : body);
  return status;
}
