import test from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, sign } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { makeHarness, api, listen, login, provision } from './helpers.js';
import { sha256Bytes } from '../src/validation.js';
import { digest } from '../src/crypto.js';

const allowedOrigin = 'http://127.0.0.1:43210';

function pngBytes() {
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    Buffer.from('authenticated ranged object'),
  ]);
}

function assertDefinition(schema, name, value) {
  const definition = schema.$defs[name];
  assert.ok(definition, `schema definition ${name} exists`);
  for (const required of definition.required || []) {
    assert.notEqual(value[required], undefined, `${name}.${required} is required`);
  }
  if (definition.additionalProperties === false) {
    const allowed = new Set(Object.keys(definition.properties || {}));
    assert.deepEqual(Object.keys(value).filter((key) => !allowed.has(key)), [], `${name} has no undeclared fields`);
  }
  for (const [key, property] of Object.entries(definition.properties || {})) {
    if (value[key] === undefined || value[key] === null) continue;
    if (property.enum) assert.ok(property.enum.includes(value[key]), `${name}.${key} is in enum`);
    if (property.pattern) assert.match(value[key], new RegExp(property.pattern), `${name}.${key} matches pattern`);
    if (property.$ref?.endsWith('/timestamp')) assert.ok(Number.isFinite(Date.parse(value[key])), `${name}.${key} is ISO-8601`);
  }
}

function signedProviderIdToken(privateKey, kid, claims) {
  const header = Buffer.from(JSON.stringify({ alg: 'RS256', typ: 'JWT', kid })).toString('base64url');
  const payload = Buffer.from(JSON.stringify(claims)).toString('base64url');
  const input = `${header}.${payload}`;
  return `${input}.${sign('RSA-SHA256', Buffer.from(input), privateKey).toString('base64url')}`;
}

async function readBoundedPages(baseUrl, path, token, maximum) {
  const pages = [];
  let pageCursor = null;
  const seen = new Set();
  do {
    const separator = path.includes('?') ? '&' : '?';
    const page = await api(baseUrl,
      `${path}${pageCursor === null ? '' : `${separator}pageCursor=${encodeURIComponent(pageCursor)}`}`,
      { token });
    assert.equal(page.response.status, 200);
    assert.ok(Number(page.response.headers.get('content-length')) <= maximum);
    pages.push(page.value.data);
    if (!page.value.data.hasMore) break;
    pageCursor = page.value.data.nextPageCursor;
    assert.ok(pageCursor && !seen.has(pageCursor), 'bounded cursor advances');
    seen.add(pageCursor);
  } while (pages.length < 100);
  assert.ok(pages.length < 100, 'bounded pagination terminates');
  return pages;
}

test('HTTP boundary uses protocol 1.0 envelopes, camelCase domain shapes, ISO timestamps, and canonical host commands', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Wire contract' });
  cp.createTurn(setup.actor, thread.id, { prompt: 'Contract', idempotency_key: 'wire-contract-turn' });
  const { baseUrl } = await listen(t, cp);
  const schema = JSON.parse(readFileSync(new URL('../../../packages/mellon_protocol/schema/mellon-v1.schema.json', import.meta.url)));

  const projects = await api(baseUrl, '/v1/projects', { token: setup.tokens.access_token });
  assert.equal(projects.response.status, 200);
  assert.equal(projects.value.protocolVersion, '1.0');
  assert.match(projects.value.requestId, /^req_/);
  const project = projects.value.data.projects[0];
  assertDefinition(schema, 'project', project);
  assert.equal(project.hostId, setup.host.host_id);
  assert.equal('host_id' in project, false);

  const threads = await api(baseUrl, `/v1/projects/${setup.project.id}/threads`, { token: setup.tokens.access_token });
  assertDefinition(schema, 'thread', threads.value.data.threads[0]);
  assert.equal(threads.value.data.threads[0].projectId, setup.project.id);

  const hosts = await api(baseUrl, '/v1/hosts', { token: setup.tokens.access_token });
  assertDefinition(schema, 'host', hosts.value.data.hosts[0]);
  const devices = await api(baseUrl, '/v1/devices', { token: setup.tokens.access_token });
  assertDefinition(schema, 'device', devices.value.data.devices[0]);

  const poll = await api(baseUrl, '/v1/host/commands', { token: setup.host.host_token });
  assert.equal(poll.value.protocolVersion, '1.0');
  const command = poll.value.data.commands.find((candidate) => candidate.kind === 'startTurn');
  assertDefinition(schema, 'hostCommand', command);
  assert.equal(command.payload.protocolVersion, '1.0');
  assert.equal(command.payload.text, 'Contract');
  assert.equal('prompt' in command.payload, false);
});

test('workspace discovery exposes only opaque IDs and safe labels for project creation', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const { baseUrl } = await listen(t, cp);

  const listed = await api(baseUrl, `/v1/hosts/${setup.host.host_id}/workspaces`, {
    token: setup.tokens.access_token,
  });
  assert.equal(listed.response.status, 200);
  assert.equal(listed.value.data.workspaces.length, 1);
  const workspace = listed.value.data.workspaces[0];
  assert.deepEqual(Object.keys(workspace).sort(), ['createdAt', 'hostId', 'id', 'workspaceLabel']);
  assert.equal(workspace.workspaceLabel, 'Test workspace');
  assert.equal(JSON.stringify(workspace).includes('workspace-test-primary'), false);

  const created = await api(baseUrl, '/v1/projects', {
    token: setup.tokens.access_token,
    method: 'POST',
    json: {
      name: 'Opaque selection',
      hostId: setup.host.host_id,
      workspaceId: workspace.id,
    },
  });
  assert.equal(created.response.status, 201);
  assert.equal(created.value.data.workspaceLabel, 'Test workspace');
  assert.equal(JSON.stringify(created.value).includes('workspace-test-primary'), false);
});

test('OAuth endpoints remain RFC-shaped while synthetic identities still require authorization-code S256 PKCE', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  const { baseUrl } = await listen(t, harness.controlPlane);
  const verifier = 'p'.repeat(64);
  const challenge = Buffer.from(digest(verifier), 'hex').toString('base64url');
  const authorize = new URL(`${baseUrl}/oauth/authorize`);
  authorize.search = new URLSearchParams({
    response_type: 'code',
    client_id: 'mellon-v2-test',
    redirect_uri: 'http://127.0.0.1/callback',
    code_challenge_method: 'S256',
    code_challenge: challenge,
    state: 'oauth-state-0001',
    account: 'admin',
  });
  const redirect = await fetch(authorize, { redirect: 'manual' });
  assert.equal(redirect.status, 302);
  const code = new URL(redirect.headers.get('location')).searchParams.get('code');
  assert.ok(code);
  const form = new URLSearchParams({
    grant_type: 'authorization_code', code, code_verifier: verifier,
    client_id: 'mellon-v2-test', redirect_uri: 'http://127.0.0.1/callback',
    device_name: 'HTTP browser', device_kind: 'browser',
  });
  const token = await fetch(`${baseUrl}/oauth/token`, {
    method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded' }, body: form,
  });
  const body = await token.json();
  assert.equal(token.status, 200);
  assert.equal(body.token_type, 'Bearer');
  assert.match(body.access_token, /^mat_/);
  assert.equal(body.protocolVersion, undefined);
  assert.equal(token.headers.get('cache-control'), 'no-store');
  assert.equal(token.headers.get('pragma'), 'no-cache');

  const invalid = await fetch(`${baseUrl}/oauth/token`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grant_type: 'password' }),
  });
  assert.equal(invalid.status, 400);
  assert.deepEqual(Object.keys(await invalid.json()).sort(), ['error', 'error_description']);
});

test('Cloudflare Access assertion becomes the app identity with server-owned roles', async (t) => {
  const issuer = 'https://team.cloudflareaccess.com';
  const audience = 'access-audience-tag';
  const pair = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const publicJwk = {
    ...pair.publicKey.export({ format: 'jwk' }),
    kid: 'access-key',
    alg: 'RS256',
    use: 'sig',
  };
  const harness = makeHarness(t, {
    authMode: 'cloudflare-access',
    cloudflareAccess: {
      issuer,
      audience,
      jwksUri: `${issuer}/cdn-cgi/access/certs`,
      allowedEmails: ['owner@example.test'],
      adminEmails: ['owner@example.test'],
      clockSkewMs: 60_000,
    },
    cloudflareAccessFetch: async () => new Response(
      JSON.stringify({ keys: [publicJwk] }),
      { status: 200, headers: { 'content-type': 'application/json' } },
    ),
  });
  const { baseUrl } = await listen(t, harness.controlPlane);
  const verifier = 'c'.repeat(64);
  const challenge = Buffer.from(digest(verifier), 'hex').toString('base64url');
  const authorize = new URL(`${baseUrl}/oauth/authorize`);
  authorize.search = new URLSearchParams({
    response_type: 'code',
    client_id: 'mellon-v2-test',
    redirect_uri: 'http://127.0.0.1/callback',
    code_challenge_method: 'S256',
    code_challenge: challenge,
    state: 'access-state-0001',
    account: 'admin',
  });

  const missing = await fetch(authorize, { redirect: 'manual' });
  assert.equal(missing.status, 401);
  assert.equal((await missing.json()).error, 'access_identity_missing');

  const nowSeconds = Math.floor(harness.clock.value / 1000);
  const header = Buffer.from(JSON.stringify({
    alg: 'RS256',
    typ: 'JWT',
    kid: 'access-key',
  })).toString('base64url');
  const claims = Buffer.from(JSON.stringify({
    iss: issuer,
    sub: 'cloudflare-subject-001',
    aud: audience,
    exp: nowSeconds + 300,
    iat: nowSeconds,
    email: 'owner@example.test',
    name: 'Access Owner',
  })).toString('base64url');
  const signingInput = `${header}.${claims}`;
  const assertion = `${signingInput}.${sign(
    'RSA-SHA256',
    Buffer.from(signingInput),
    pair.privateKey,
  ).toString('base64url')}`;
  const authorized = await fetch(authorize, {
    redirect: 'manual',
    headers: { 'cf-access-jwt-assertion': assertion },
  });
  assert.equal(authorized.status, 302);
  const code = new URL(
    authorized.headers.get('location'),
  ).searchParams.get('code');
  assert.ok(code);

  const tokenResponse = await fetch(`${baseUrl}/oauth/token`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'authorization_code',
      code,
      code_verifier: verifier,
      client_id: 'mellon-v2-test',
      redirect_uri: 'http://127.0.0.1/callback',
      device_name: 'Access browser',
      device_kind: 'browser',
    }),
  });
  assert.equal(tokenResponse.status, 200);
  const tokens = await tokenResponse.json();
  const me = await api(baseUrl, '/v1/me', { token: tokens.access_token });
  assert.equal(me.response.status, 200);
  assert.equal(me.value.data.user.displayName, 'Access Owner');
  assert.deepEqual(
    me.value.data.user.roles,
    ['viewer', 'controller', 'approver', 'admin'],
  );
});

test('external OIDC denial consumes state and redirects only to the bound app callback without reflected detail', async (t) => {
  const trustedCallback = 'https://app.example/oauth/callback';
  const otherRegisteredCallback = 'https://other.example/oauth/callback';
  const harness = makeHarness(t, {
    testMode: false,
    allowedRedirectUris: [trustedCallback, otherRegisteredCallback],
    oauthClientIds: ['mellon-v2'],
    oidc: {
      issuer: 'https://identity.example',
      authorizationEndpoint: 'https://identity.example/authorize',
      tokenEndpoint: 'https://identity.example/token',
      userinfoEndpoint: 'https://identity.example/userinfo',
      jwksUri: 'https://identity.example/.well-known/jwks.json',
      clientId: 'external-client',
      callbackUri: 'https://control.example/oauth/callback',
      allowedEmails: ['allowed@example.test'],
      clockSkewMs: 60_000,
    },
  });
  const { baseUrl } = await listen(t, harness.controlPlane);
  const verifier = 'e'.repeat(64);
  const challenge = Buffer.from(digest(verifier), 'hex').toString('base64url');
  const appState = 'app-state-bound-to-attempt';
  const authorize = new URL(`${baseUrl}/oauth/authorize`);
  authorize.search = new URLSearchParams({
    response_type: 'code',
    client_id: 'mellon-v2',
    redirect_uri: trustedCallback,
    code_challenge_method: 'S256',
    code_challenge: challenge,
    state: appState,
  });

  const externalRedirect = await fetch(authorize, { redirect: 'manual' });
  assert.equal(externalRedirect.status, 302);
  const providerDestination = new URL(externalRedirect.headers.get('location'));
  const externalState = providerDestination.searchParams.get('state');
  assert.ok(externalState);

  const providerDetail = 'user cancelled: secret@example.test';
  const callback = new URL(`${baseUrl}/oauth/callback`);
  callback.search = new URLSearchParams({
    error: 'provider_specific_private_error',
    error_description: providerDetail,
    state: externalState,
    redirect_uri: otherRegisteredCallback,
  });
  const denied = await fetch(callback, { redirect: 'manual' });
  assert.equal(denied.status, 302);
  const appDestination = new URL(denied.headers.get('location'));
  assert.equal(appDestination.origin + appDestination.pathname, trustedCallback);
  assert.equal(appDestination.searchParams.get('error'), 'access_denied');
  assert.equal(appDestination.searchParams.get('state'), appState);
  assert.equal(appDestination.searchParams.has('error_description'), false);
  assert.equal(appDestination.toString().includes(providerDetail), false);
  assert.equal(appDestination.toString().includes('provider_specific_private_error'), false);
  assert.equal(appDestination.toString().includes(otherRegisteredCallback), false);

  const replay = await fetch(callback, { redirect: 'manual' });
  assert.equal(replay.status, 400);
  assert.equal(replay.headers.has('location'), false);
  assert.deepEqual(await replay.json(), {
    error: 'invalid_oauth_state',
    error_description: 'OIDC state is invalid, expired, or used',
  });
});

test('external OIDC verifies a signed nonce-bound allowlisted identity before issuing an app code', async (t) => {
  const trustedCallback = 'https://app.example/oauth/callback';
  const issuer = 'https://identity.example';
  const pair = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const kid = 'provider-key-001';
  const publicJwk = {
    ...pair.publicKey.export({ format: 'jwk' }),
    kid,
    alg: 'RS256',
    use: 'sig',
  };
  let providerNonce;
  const oidcFetch = async (input, init = {}) => {
    const url = String(input);
    if (url === `${issuer}/token`) {
      assert.equal(init.method, 'POST');
      assert.ok(String(init.body).includes('code_verifier='));
      const nowSeconds = Math.floor(1_800_000_000_000 / 1000);
      return new Response(JSON.stringify({
        access_token: 'provider-access-token-001',
        token_type: 'Bearer',
        id_token: signedProviderIdToken(pair.privateKey, kid, {
          iss: issuer,
          sub: 'external-subject-001',
          aud: 'external-client',
          exp: nowSeconds + 300,
          iat: nowSeconds,
          nonce: providerNonce,
          email: 'allowed@example.test',
          email_verified: true,
          name: 'Allowed User',
        }),
      }), { status: 200, headers: { 'content-type': 'application/json' } });
    }
    if (url === `${issuer}/userinfo`) {
      assert.equal(init.headers.authorization, 'Bearer provider-access-token-001');
      return new Response(JSON.stringify({
        iss: issuer,
        sub: 'external-subject-001',
        name: 'Allowed User',
      }), { status: 200, headers: { 'content-type': 'application/json' } });
    }
    if (url === `${issuer}/.well-known/jwks.json`) {
      return new Response(JSON.stringify({ keys: [publicJwk] }), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      });
    }
    throw new Error('Unexpected identity-provider URL');
  };
  const harness = makeHarness(t, {
    testMode: false,
    allowedRedirectUris: [trustedCallback],
    oauthClientIds: ['mellon-v2'],
    oidcFetch,
    oidc: {
      issuer,
      authorizationEndpoint: `${issuer}/authorize`,
      tokenEndpoint: `${issuer}/token`,
      userinfoEndpoint: `${issuer}/userinfo`,
      jwksUri: `${issuer}/.well-known/jwks.json`,
      clientId: 'external-client',
      callbackUri: 'https://control.example/oauth/callback',
      allowedEmails: ['allowed@example.test'],
      clockSkewMs: 60_000,
    },
  });
  const { baseUrl } = await listen(t, harness.controlPlane);
  const verifier = 's'.repeat(64);
  const challenge = Buffer.from(digest(verifier), 'hex').toString('base64url');
  const authorize = new URL(`${baseUrl}/oauth/authorize`);
  authorize.search = new URLSearchParams({
    response_type: 'code',
    client_id: 'mellon-v2',
    redirect_uri: trustedCallback,
    code_challenge_method: 'S256',
    code_challenge: challenge,
    state: 'app-state-signed-identity',
  });

  const providerRedirect = await fetch(authorize, { redirect: 'manual' });
  assert.equal(providerRedirect.status, 302);
  const providerDestination = new URL(providerRedirect.headers.get('location'));
  providerNonce = providerDestination.searchParams.get('nonce');
  assert.ok(providerNonce);
  assert.equal(providerDestination.searchParams.get('scope'), 'openid profile email');

  const callback = new URL(`${baseUrl}/oauth/callback`);
  callback.search = new URLSearchParams({
    code: 'provider-authorization-code',
    state: providerDestination.searchParams.get('state'),
  });
  const completed = await fetch(callback, { redirect: 'manual' });
  assert.equal(completed.status, 302);
  const appDestination = new URL(completed.headers.get('location'));
  assert.equal(appDestination.origin + appDestination.pathname, trustedCallback);
  assert.equal(appDestination.searchParams.get('state'), 'app-state-signed-identity');
  const appCode = appDestination.searchParams.get('code');
  assert.ok(appCode);

  const token = await fetch(`${baseUrl}/oauth/token`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'authorization_code',
      code: appCode,
      code_verifier: verifier,
      client_id: 'mellon-v2',
      redirect_uri: trustedCallback,
      device_name: 'OIDC browser',
      device_kind: 'browser',
    }),
  });
  const tokens = await token.json();
  assert.equal(token.status, 200);
  assert.match(tokens.access_token, /^mat_/);
  const user = harness.controlPlane.db.prepare(
    'SELECT issuer, subject, roles_json FROM users WHERE issuer = ? AND subject = ?',
  ).get(issuer, 'external-subject-001');
  assert.equal(user.issuer, issuer);
  assert.equal(user.subject, 'external-subject-001');
  assert.deepEqual(JSON.parse(user.roles_json), ['viewer', 'controller']);
});

test('canonical host event envelopes enforce monotonic order and produce schema-shaped replay events', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Host events' });
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: 'Run', idempotency_key: 'host-event-turn' }).turn;
  const { baseUrl } = await listen(t, cp);
  const body = {
    protocolVersion: '1.0',
    data: {
      events: [{
        protocolVersion: '1.0',
        eventId: 'canonical-host-event-001',
        sequence: 1,
        hostId: setup.host.host_id,
        kind: 'threadUpdated',
        projectId: setup.project.id,
        threadId: thread.id,
        occurredAtMs: harness.clock.value,
        payload: { codexThreadId: 'codex-thread-canonical', resumed: false },
      }, {
        protocolVersion: '1.0',
        eventId: 'canonical-host-event-002',
        sequence: 2,
        hostId: setup.host.host_id,
        kind: 'turnStarted',
        projectId: setup.project.id,
        threadId: thread.id,
        turnId: turn.id,
        occurredAtMs: harness.clock.value,
        payload: { codexTurnId: 'codex-turn-canonical' },
      }],
    },
  };
  const ingested = await api(baseUrl, '/v1/host/events', { token: setup.host.host_token, method: 'POST', json: body });
  assert.equal(ingested.response.status, 202);
  assert.equal(ingested.value.protocolVersion, '1.0');
  assert.equal(cp.getThread(setup.actor, thread.id).codex_thread_id, 'codex-thread-canonical');
  assert.equal(cp.getTurn(setup.actor, turn.id).codex_turn_id, 'codex-turn-canonical');

  const reordered = structuredClone(body);
  reordered.data.events[0].eventId = 'canonical-host-event-000';
  reordered.data.events[0].sequence = 0;
  const rejected = await api(baseUrl, '/v1/host/events', { token: setup.host.host_token, method: 'POST', json: reordered });
  assert.equal(rejected.response.status, 409);
  assert.equal(rejected.value.data.category, 'host_event_reordered');

  const replay = await api(baseUrl, '/v1/events?cursor=0&limit=100', { token: setup.tokens.access_token });
  const schema = JSON.parse(readFileSync(new URL('../../../packages/mellon_protocol/schema/mellon-v1.schema.json', import.meta.url)));
  for (const event of replay.value.data.events) assertDefinition(schema, 'durableEvent', event);
  assert.ok(replay.value.data.events.some((event) => event.kind === 'turnStarted'));
});

test('every canonical host event kind is mapped or confirmed and unknown kinds fail closed', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'All host events' });
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: 'Events', idempotency_key: 'all-host-events' }).turn;
  const { baseUrl } = await listen(t, cp);
  const hostEvent = (sequence, kind, payload = {}, extra = {}) => ({
    protocolVersion: '1.0', eventId: `all-kind-event-${String(sequence).padStart(3, '0')}`,
    sequence, hostId: setup.host.host_id, kind, projectId: setup.project.id,
    threadId: thread.id, turnId: turn.id, occurredAtMs: harness.clock.value,
    payload, ...extra,
  });
  const firstBatch = [
    hostEvent(1, 'turnStarted'),
    hostEvent(2, 'itemStarted', { id: 'host-item-001', kind: 'command', data: { command: ['pwd'] } }, { itemId: 'host-item-001' }),
    hostEvent(3, 'itemDelta', { delta: 'partial' }, { itemId: 'host-item-001' }),
    hostEvent(4, 'itemCompleted', { id: 'host-item-001', kind: 'command', data: { command: ['pwd'], exitCode: 0 } }, { itemId: 'host-item-001' }),
    hostEvent(5, 'approvalRequested', {
      approvalId: 'origin-approval-001', actionDigest: 'a'.repeat(64),
      action: { kind: 'command', command: ['git', 'status'] },
      expiresAt: new Date(harness.clock.value + 60_000).toISOString(),
    }, { itemId: 'host-item-001' }),
  ];
  const accepted = await api(baseUrl, '/v1/host/events', {
    token: setup.host.host_token, method: 'POST',
    json: { protocolVersion: '1.0', data: { events: firstBatch } },
  });
  assert.equal(accepted.response.status, 202);
  const approval = accepted.value.data.accepted.at(-1);
  cp.decideApproval(setup.actor, approval.approvalId, { decision: 'accept', digest: approval.digest });

  const artifactBytes = pngBytes();
  const artifact = cp.createHostArtifact(setup.hostActor, {
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
    mime_type: 'image/png', content_base64: artifactBytes.toString('base64'),
    sha256: sha256Bytes(artifactBytes), filename: 'all-kinds.png', kind: 'image',
    idempotency_key: 'artifact-contract-all-kinds',
  });
  const secondBatch = [
    hostEvent(6, 'approvalResolved', {
      approvalId: approval.approvalId, status: 'accepted', actionDigest: approval.digest,
      hostApprovalId: 'origin-approval-001', hostActionDigest: 'a'.repeat(64),
    }, { itemId: 'host-item-001' }),
    hostEvent(7, 'turnStatusChanged', { status: 'completed' }),
    hostEvent(8, 'artifactCreated', { artifactId: artifact.artifact_id }),
    hostEvent(9, 'hostStatusChanged', { status: 'busy' }),
  ];
  const confirmed = await api(baseUrl, '/v1/host/events', {
    token: setup.host.host_token, method: 'POST',
    json: { protocolVersion: '1.0', data: { events: secondBatch } },
  });
  assert.equal(confirmed.response.status, 202);
  assert.equal(cp.listItems(setup.actor, turn.id).find((item) => item.id === 'host-item-001').item_type, 'command',
    'approval metadata does not overwrite the typed target item');

  const replay = await api(baseUrl, '/v1/events?cursor=0&limit=200', { token: setup.tokens.access_token });
  const kinds = new Set(replay.value.data.events.map((event) => event.kind));
  for (const kind of [
    'turnStarted', 'itemStarted', 'itemDelta', 'itemCompleted',
    'approvalRequested', 'approvalResolved', 'artifactCreated', 'turnStatusChanged', 'hostStatusChanged',
  ]) assert.ok(kinds.has(kind), `${kind} reached durable client replay`);

  const unknown = await api(baseUrl, '/v1/host/events', {
    token: setup.host.host_token, method: 'POST',
    json: { protocolVersion: '1.0', data: { events: [hostEvent(10, 'madeUpEvent')] } },
  });
  assert.equal(unknown.response.status, 400);
  assert.equal(unknown.value.data.category, 'invalid_request');
});

test('message direction and file-change cards survive durable replay, REST snapshots, and restart', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  let cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Stable item cards' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Preserve item kinds', idempotency_key: 'stable-item-card-turn',
  }).turn;
  let endpoint = await listen(t, cp);
  const hostEvent = (sequence, kind, itemId, itemKind, data, status) => ({
    protocolVersion: '1.0', eventId: `stable-card-${String(sequence).padStart(3, '0')}`,
    sequence, hostId: setup.host.host_id, kind, projectId: setup.project.id,
    threadId: thread.id, turnId: turn.id, itemId, itemKind,
    occurredAt: new Date(harness.clock.value + sequence).toISOString(),
    payload: { id: itemId, kind: itemKind, status, data },
  });
  const events = [
    hostEvent(1, 'itemStarted', 'user-card', 'userMessage', { text: 'Please inspect the contract.' }, 'running'),
    hostEvent(2, 'itemCompleted', 'user-card', 'userMessage', { text: 'Please inspect the contract.' }, 'completed'),
    hostEvent(3, 'itemStarted', 'assistant-card', 'assistantMessage', { text: '' }, 'running'),
    hostEvent(4, 'itemDelta', 'assistant-card', 'assistantMessage', { text: 'Contract checked. ' }, 'running'),
    hostEvent(5, 'itemCompleted', 'assistant-card', 'assistantMessage', { text: 'Contract checked. It is stable.' }, 'completed'),
    hostEvent(6, 'itemStarted', 'file-card', 'fileChange', {
      path: 'lib/card.dart', status: 'inProgress',
      changes: [{ path: 'lib/card.dart', kind: 'update', diff: '+stable' }],
    }, 'running'),
    hostEvent(7, 'itemCompleted', 'file-card', 'fileChange', {
      path: 'lib/card.dart', status: 'completed',
      changes: [{ path: 'lib/card.dart', kind: 'update', diff: '+stable' }],
    }, 'completed'),
  ];
  const ingested = await api(endpoint.baseUrl, '/v1/host/events', {
    token: setup.host.host_token, method: 'POST',
    json: { protocolVersion: '1.0', data: { events } },
  });
  assert.equal(ingested.response.status, 202);
  assert.deepEqual(
    cp.db.prepare('SELECT id, item_type, status FROM items ORDER BY id').all().map((row) => ({ ...row })),
    [
      { id: 'assistant-card', item_type: 'assistant_message', status: 'completed' },
      { id: 'file-card', item_type: 'file_change', status: 'completed' },
      { id: 'user-card', item_type: 'user_message', status: 'completed' },
    ],
  );

  const assertStableRepresentations = async (baseUrl) => {
    const replay = await api(baseUrl, '/v1/events?cursor=0&limit=200', { token: setup.tokens.access_token });
    const itemEvents = replay.value.data.events.filter((event) =>
      ['user-card', 'assistant-card', 'file-card'].includes(event.itemId));
    assert.ok(itemEvents.length >= events.length);
    assert.equal(itemEvents.find((event) => event.itemId === 'user-card').payload.kind, 'userMessage');
    assert.equal(itemEvents.find((event) => event.kind === 'itemDelta').payload.kind, 'assistantMessage');
    assert.equal(itemEvents.find((event) => event.itemId === 'file-card').payload.kind, 'fileChange');
    assert.equal(itemEvents.some((event) => ['message', 'file_change'].includes(event.payload.kind)), false);

    const opened = await api(baseUrl, `/v1/threads/${thread.id}`, { token: setup.tokens.access_token });
    const byId = Object.fromEntries(opened.value.data.items.map((item) => [item.id, item]));
    assert.equal(byId['user-card'].kind, 'userMessage');
    assert.equal(byId['user-card'].data.text, 'Please inspect the contract.');
    assert.equal(byId['assistant-card'].kind, 'assistantMessage');
    assert.equal(byId['assistant-card'].data.text, 'Contract checked. It is stable.');
    assert.equal(byId['file-card'].kind, 'fileChange');
    assert.equal(byId['file-card'].data.path, 'lib/card.dart');

    const snapshot = await api(baseUrl, '/v1/snapshot', { token: setup.tokens.access_token });
    const snapshotById = Object.fromEntries(snapshot.value.data.items.map((item) => [item.id, item]));
    assert.equal(snapshotById['user-card'].kind, 'userMessage');
    assert.equal(snapshotById['assistant-card'].kind, 'assistantMessage');
    assert.equal(snapshotById['file-card'].kind, 'fileChange');
  };
  await assertStableRepresentations(endpoint.baseUrl);

  cp = harness.restart();
  endpoint = await listen(t, cp);
  await assertStableRepresentations(endpoint.baseUrl);
});

test('host-origin approval expiry resolves by host binding without a control-plane approval id', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Host expiry' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Request then expire', idempotency_key: 'host-expiry-turn',
  }).turn;
  const { baseUrl } = await listen(t, cp);
  const event = (sequence, kind, payload, extra = {}) => ({
    protocolVersion: '1.0', eventId: `host-expiry-${sequence}`, sequence,
    hostId: setup.host.host_id, kind, projectId: setup.project.id,
    threadId: thread.id, turnId: turn.id, occurredAtMs: harness.clock.value,
    payload, ...extra,
  });
  const hostApprovalId = 'host-expiring-approval';
  const hostDigest = 'c'.repeat(64);
  const requested = await api(baseUrl, '/v1/host/events', {
    token: setup.host.host_token, method: 'POST', json: {
      protocolVersion: '1.0', data: { events: [
        event(1, 'turnStarted', { codexTurnId: 'codex-turn-expiry' }),
        event(2, 'approvalRequested', {
          approvalId: hostApprovalId, actionDigest: hostDigest,
          action: { kind: 'command', command: ['pwd'] },
          expiresAt: new Date(harness.clock.value + 60_000).toISOString(),
        }, { itemId: 'expiry-approval-item' }),
      ] },
    },
  });
  assert.equal(requested.response.status, 202);
  const approvalId = requested.value.data.accepted.at(-1).approvalId;

  const expired = await api(baseUrl, '/v1/host/events', {
    token: setup.host.host_token, method: 'POST', json: {
      protocolVersion: '1.0', data: { events: [event(3, 'approvalResolved', {
        hostApprovalId, hostActionDigest: hostDigest, status: 'declined', reason: 'expired',
      }, { itemId: 'expiry-approval-item' })] },
    },
  });
  assert.equal(expired.response.status, 202);
  assert.equal(expired.value.data.accepted[0].approvalId, approvalId);
  assert.equal(cp.db.prepare('SELECT status FROM approvals WHERE id = ?').get(approvalId).status, 'declined');
  assert.equal(cp.listItems(setup.actor, turn.id).find((item) => item.id === 'expiry-approval-item').payload.status,
    'declined');
  const replay = await api(baseUrl, '/v1/events?cursor=0&limit=100', { token: setup.tokens.access_token });
  assert.ok(replay.value.data.events.some((candidate) =>
    candidate.kind === 'approvalResolved' && candidate.payload.approvalId === approvalId &&
    candidate.payload.status === 'declined'));
});

test('authenticated media supports HTTP 200, HEAD, and 206 ranges without cross-account access', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin], maxAttachmentBytes: 1024 });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const other = login(cp, 'anita');
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Range' });
  const { baseUrl } = await listen(t, cp);
  const bytes = pngBytes();
  const displayFilename = 'résumé 🚀.png';
  const uploaded = await api(baseUrl, '/v1/attachments', {
    token: setup.tokens.access_token,
    method: 'POST',
    body: bytes,
    headers: {
      'content-type': 'image/png',
      'x-project-id': setup.project.id,
      'x-thread-id': thread.id,
      'x-content-sha256': sha256Bytes(bytes),
      'x-filename': 'r_sum_.png',
      'x-filename-display-b64': Buffer.from(displayFilename).toString('base64url'),
      'x-mellon-protocol-version': '1.0',
    },
  });
  assert.equal(uploaded.response.status, 201);
  assert.equal(uploaded.value.protocolVersion, '1.0');
  assert.equal(uploaded.value.data.name, displayFilename);
  const attachmentId = uploaded.value.data.id;

  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Inspect the attached image',
    attachment_ids: [attachmentId],
    idempotency_key: 'wire-attachment-manifest',
  }).turn;
  const hostPoll = await api(baseUrl, '/v1/host/commands', { token: setup.host.host_token });
  const start = hostPoll.value.data.commands.find((candidate) => candidate.turnId === turn.id);
  const manifest = start.payload.attachments[0];
  assert.deepEqual(Object.keys(manifest).sort(), ['id', 'mimeType', 'name', 'sha256', 'size']);
  assert.equal(manifest.mimeType, 'image/png');
  assert.equal(manifest.size, bytes.length);
  assert.equal(manifest.name, uploaded.value.data.name);

  const full = await api(baseUrl, `/v1/attachments/${attachmentId}`, { token: setup.tokens.access_token });
  assert.equal(full.response.status, 200);
  assert.deepEqual(full.value, bytes);
  assert.equal(full.response.headers.get('accept-ranges'), 'bytes');
  assert.match(full.response.headers.get('etag'), /^"sha256-/);

  const ranged = await api(baseUrl, `/v1/attachments/${attachmentId}`, {
    token: setup.tokens.access_token,
    headers: { range: 'bytes=2-8' },
  });
  assert.equal(ranged.response.status, 206);
  assert.equal(ranged.response.headers.get('content-range'), `bytes 2-8/${bytes.length}`);
  assert.deepEqual(ranged.value, bytes.subarray(2, 9));

  const head = await fetch(`${baseUrl}/v1/attachments/${attachmentId}`, {
    method: 'HEAD', headers: { authorization: `Bearer ${setup.tokens.access_token}` },
  });
  assert.equal(head.status, 200);
  assert.equal(head.headers.get('content-length'), String(bytes.length));

  const denied = await api(baseUrl, `/v1/attachments/${attachmentId}`, { token: other.tokens.access_token });
  assert.equal(denied.response.status, 404);
});

test('artifact manifests expose authenticated ranged content with GET, HEAD, and 416 semantics', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin], maxAttachmentBytes: 1024 });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const other = login(cp, 'anita');
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Artifact content' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Generate image', idempotency_key: 'artifact-content-turn',
  }).turn;
  const bytes = pngBytes();
  const artifact = cp.createHostArtifact(setup.hostActor, {
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
    mime_type: 'image/png', content_base64: bytes.toString('base64'),
    sha256: sha256Bytes(bytes), filename: 'generated.png', kind: 'image',
    idempotency_key: 'artifact-contract-ranged-content',
  });
  const { baseUrl } = await listen(t, cp);
  const manifest = await api(baseUrl, `/v1/artifacts/${artifact.artifact_id}`, {
    token: setup.tokens.access_token,
  });
  assert.equal(manifest.response.status, 200);
  assert.equal(manifest.value.data.downloadPath, `/v1/artifacts/${artifact.artifact_id}/content`);

  const full = await api(baseUrl, manifest.value.data.downloadPath, { token: setup.tokens.access_token });
  assert.equal(full.response.status, 200);
  assert.deepEqual(full.value, bytes);
  assert.equal(full.response.headers.get('content-type'), 'image/png');
  assert.equal(full.response.headers.get('accept-ranges'), 'bytes');
  assert.equal(full.response.headers.get('etag'), `"sha256-${sha256Bytes(bytes)}"`);

  const ranged = await api(baseUrl, manifest.value.data.downloadPath, {
    token: setup.tokens.access_token, headers: { range: 'bytes=2-7' },
  });
  assert.equal(ranged.response.status, 206);
  assert.deepEqual(ranged.value, bytes.subarray(2, 8));
  assert.equal(ranged.response.headers.get('content-range'), `bytes 2-7/${bytes.length}`);

  const head = await fetch(`${baseUrl}${manifest.value.data.downloadPath}`, {
    method: 'HEAD', headers: { authorization: `Bearer ${setup.tokens.access_token}` },
  });
  assert.equal(head.status, 200);
  assert.equal(head.headers.get('content-length'), String(bytes.length));
  assert.equal((await head.arrayBuffer()).byteLength, 0);

  const unsatisfied = await api(baseUrl, manifest.value.data.downloadPath, {
    token: setup.tokens.access_token, headers: { range: `bytes=${bytes.length}-` },
  });
  assert.equal(unsatisfied.response.status, 416);
  assert.equal(unsatisfied.response.headers.get('content-range'), `bytes */${bytes.length}`);
  const denied = await api(baseUrl, manifest.value.data.downloadPath, { token: other.tokens.access_token });
  assert.equal(denied.response.status, 404);
});

test('CORS is exact-origin, credential-safe, preflight-complete, and exposes range diagnostics', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  const { baseUrl } = await listen(t, harness.controlPlane);
  const preflight = await fetch(`${baseUrl}/v1/projects`, {
    method: 'OPTIONS',
    headers: {
      origin: allowedOrigin,
      'access-control-request-method': 'POST',
      'access-control-request-headers': 'Authorization, Content-Type, Idempotency-Key, X-Mellon-Protocol-Version, X-Project-Id, X-Thread-Id, X-Turn-Id, X-Content-Sha256, X-Filename, Range',
    },
  });
  assert.equal(preflight.status, 204);
  assert.equal(preflight.headers.get('access-control-allow-origin'), allowedOrigin);
  assert.equal(preflight.headers.get('access-control-allow-credentials'), 'true');
  assert.notEqual(preflight.headers.get('access-control-allow-origin'), '*');
  assert.match(preflight.headers.get('access-control-expose-headers'), /Content-Range/);
  assert.match(preflight.headers.get('access-control-expose-headers'), /Accept-Ranges/);
  assert.match(preflight.headers.get('access-control-allow-headers'), /Range/);

  const allowed = await fetch(`${baseUrl}/healthz`, { headers: { origin: allowedOrigin } });
  assert.equal(allowed.status, 200);
  assert.equal(allowed.headers.get('access-control-allow-origin'), allowedOrigin);
  const denied = await fetch(`${baseUrl}/healthz`, { headers: { origin: 'https://evil.example' } });
  assert.equal(denied.status, 403);
  assert.equal(denied.headers.get('access-control-allow-origin'), null);
  const deniedBody = await denied.json();
  assert.equal(deniedBody.protocolVersion, '1.0');
  assert.equal(deniedBody.data.category, 'cors_origin_denied');
});

test('periodic host sweep broadcasts offline before terminalizing active turns', async (t) => {
  const harness = makeHarness(t, {
    allowedOrigins: [allowedOrigin], hostOfflineMs: 60, hostSweepIntervalMs: 10,
  });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Automatic sweep' });
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: 'Wait', idempotency_key: 'automatic-sweep-turn' }).turn;
  const before = cp.replayEvents(setup.actor, { cursor: 0, limit: 200 }).next_cursor;
  const { baseUrl } = await listen(t, cp);
  harness.clock.value += 61;
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.equal(cp.getTurn(setup.actor, turn.id).status, 'failed');
  const replay = await api(baseUrl, `/v1/events?cursor=${before}&limit=200`, { token: setup.tokens.access_token });
  const relevant = replay.value.data.events.filter((event) =>
    event.kind === 'hostStatusChanged' || (event.kind === 'turnStatusChanged' && event.turnId === turn.id));
  assert.equal(relevant[0].kind, 'hostStatusChanged');
  assert.equal(relevant[0].payload.status, 'offline');
  assert.equal(relevant[1].kind, 'turnStatusChanged');
  assert.equal(relevant[1].payload.status, 'failed');
});

test('host shutdown heartbeat accepts canonical offline and reconciles active turns', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'HTTP shutdown' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Stop cleanly', idempotency_key: 'http-shutdown-turn',
  }).turn;
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'http-shutdown-start', type: 'turn.started', turn_id: turn.id,
  }]);
  const cursor = cp.replayEvents(setup.actor, { cursor: 0, limit: 200 }).next_cursor;
  const { baseUrl } = await listen(t, cp);

  const shutdown = await api(baseUrl, '/v1/host/heartbeat', {
    token: setup.host.host_token,
    method: 'POST',
    json: { protocolVersion: '1.0', data: { status: 'offline' } },
  });
  assert.equal(shutdown.response.status, 200);
  assert.equal(shutdown.value.data.status, 'offline');
  assert.equal(shutdown.value.data.terminalTurns, 1);

  const replay = await api(baseUrl, `/v1/events?cursor=${cursor}&limit=200`, {
    token: setup.tokens.access_token,
  });
  const relevant = replay.value.data.events.filter((event) =>
    event.kind === 'hostStatusChanged' || (event.kind === 'turnStatusChanged' && event.turnId === turn.id));
  assert.deepEqual(relevant.map((event) => event.kind), ['hostStatusChanged', 'turnStatusChanged']);
  assert.equal(relevant[0].payload.status, 'offline');
  assert.equal(relevant[1].payload.status, 'failed');
  assert.equal(relevant[1].payload.errorCategory, 'host_unavailable');
});

test('device revocation is broadcast to other devices and represented in authoritative snapshot', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin] });
  const cp = harness.controlPlane;
  const first = login(cp, 'admin', 'First device');
  const second = login(cp, 'admin', 'Second device');
  const cursor = cp.replayEvents(first.actor, { cursor: 0, limit: 200 }).next_cursor;
  const { baseUrl } = await listen(t, cp);
  const revoked = await api(baseUrl, `/v1/devices/${second.actor.deviceId}`, {
    token: first.tokens.access_token, method: 'DELETE',
  });
  assert.equal(revoked.response.status, 200);
  const events = await api(baseUrl, `/v1/events?cursor=${cursor}&limit=200`, { token: first.tokens.access_token });
  const event = events.value.data.events.find((candidate) => candidate.kind === 'deviceRevoked');
  assert.equal(event.payload.id, second.actor.deviceId);
  const denied = await api(baseUrl, '/v1/me', { token: second.tokens.access_token });
  assert.equal(denied.response.status, 401);
  const snapshot = await api(baseUrl, '/v1/snapshot', { token: first.tokens.access_token });
  const device = snapshot.value.data.devices.find((candidate) => candidate.id === second.actor.deviceId);
  assert.ok(device.revokedAt);
});

test('pruned replay returns 410, authoritative snapshot cursor, and clean resume without duplication', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin], eventRetention: 5 });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Snapshot recovery' });
  for (let index = 0; index < 105; index += 1) {
    cp.updateThread(setup.actor, thread.id, { title: `Snapshot recovery ${index}` });
  }
  const { baseUrl } = await listen(t, cp);
  const expired = await api(baseUrl, '/v1/events?cursor=1&limit=200', { token: setup.tokens.access_token });
  assert.equal(expired.response.status, 410);
  assert.equal(expired.value.data.category, 'cursor_expired');
  assert.equal(expired.value.data.fields.snapshotPath, '/v1/snapshot');

  const snapshot = await api(baseUrl, '/v1/snapshot', { token: setup.tokens.access_token });
  assert.equal(snapshot.response.status, 200);
  assert.equal(snapshot.value.data.highWaterCursor, Number(expired.value.data.fields.snapshotCursor));
  assert.equal(snapshot.value.data.projects.length, 1);
  assert.equal(snapshot.value.data.threads.length, 1);
  cp.updateThread(setup.actor, thread.id, { title: 'After snapshot' });
  const resumed = await api(baseUrl,
    `/v1/events?cursor=${snapshot.value.data.highWaterCursor}&limit=200`,
    { token: setup.tokens.access_token });
  assert.equal(resumed.response.status, 200);
  assert.equal(resumed.value.data.events.length, 1);
  assert.equal(resumed.value.data.events[0].kind, 'threadUpdated');
  assert.ok(resumed.value.data.nextCursor > snapshot.value.data.highWaterCursor);
});

test('snapshot and thread hydration paginate below the byte bound while retaining durable artifacts', async (t) => {
  const maximum = 4096;
  const harness = makeHarness(t, { maxResponseBytes: maximum });
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Bounded hydration' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Build bounded history', idempotency_key: 'bounded-hydration-turn',
  }).turn;
  for (let index = 0; index < 18; index += 1) {
    harness.clock.value += 1;
    cp.ingestHostEvents(setup.hostActor, [{
      host_event_id: `bounded-history-event-${index}`, type: 'item.upsert',
      project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
      item_id: `bounded-item-${String(index).padStart(2, '0')}`, item_type: 'message',
      payload: { text: `${index}:${'x'.repeat(index === 7 ? 10_000 : 600)}` },
    }]);
  }
  const bytes = pngBytes();
  const artifact = cp.createHostArtifact(setup.hostActor, {
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
    mime_type: 'image/png', content_base64: bytes.toString('base64'),
    sha256: sha256Bytes(bytes), filename: 'bounded.png', kind: 'image',
    idempotency_key: 'artifact-contract-bounded-pages',
  });
  const { baseUrl } = await listen(t, cp);

  const snapshotPages = await readBoundedPages(
    baseUrl, '/v1/snapshot', setup.tokens.access_token, maximum,
  );
  assert.ok(snapshotPages.length > 1);
  const snapshotItems = snapshotPages.flatMap((page) => page.items);
  const snapshotArtifacts = snapshotPages.flatMap((page) => page.artifacts);
  assert.equal(snapshotItems.length, 18);
  assert.equal(snapshotArtifacts.some((entry) => entry.id === artifact.artifact_id), true);
  assert.deepEqual(snapshotItems.map((item) => item.createdAt),
    snapshotItems.map((item) => item.createdAt).toSorted());
  assert.equal(snapshotItems.find((item) => item.id === 'bounded-item-07').contentTruncated, true);

  const threadPages = await readBoundedPages(
    baseUrl, `/v1/threads/${thread.id}`, setup.tokens.access_token, maximum,
  );
  assert.ok(threadPages.length > 1);
  assert.equal(threadPages.flatMap((page) => page.items).length, 18);
  assert.equal(threadPages.flatMap((page) => page.artifacts)
    .some((entry) => entry.id === artifact.artifact_id), true);
});

test('malformed and oversized HTTP frames are rejected while the server remains available', async (t) => {
  const harness = makeHarness(t, { allowedOrigins: [allowedOrigin], maxBodyBytes: 1024 });
  const identity = login(harness.controlPlane, 'admin');
  const { baseUrl } = await listen(t, harness.controlPlane);
  const malformed = await api(baseUrl, '/v1/projects', {
    token: identity.tokens.access_token, method: 'POST', body: Buffer.from('{'),
    headers: { 'content-type': 'application/json' },
  });
  assert.equal(malformed.response.status, 400);
  assert.equal(malformed.value.data.category, 'invalid_json');

  const oversized = await api(baseUrl, '/v1/projects', {
    token: identity.tokens.access_token,
    method: 'POST',
    body: Buffer.from(JSON.stringify({ padding: 'x'.repeat(3000) })),
    headers: { 'content-type': 'application/json' },
  });
  assert.equal(oversized.response.status, 413);
  assert.equal(oversized.value.data.category, 'request_too_large');
  const health = await api(baseUrl, '/healthz');
  assert.equal(health.response.status, 200, 'bounded draining preserves server availability/backpressure');
});
