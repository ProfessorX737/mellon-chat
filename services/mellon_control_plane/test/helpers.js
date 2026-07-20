import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { once } from 'node:events';
import { loadConfig } from '../src/config.js';
import { ControlPlane } from '../src/control-plane.js';
import { createHttpServer } from '../src/http.js';
import { digest } from '../src/crypto.js';

export function makeHarness(t, overrides = {}) {
  const root = mkdtempSync(join(tmpdir(), 'mellon-control-plane-test-'));
  const clock = { value: 1_800_000_000_000 };
  const logs = [];
  const logger = {
    info: (entry) => logs.push(entry),
    warn: (entry) => logs.push(entry),
    error: (entry) => logs.push(entry),
  };
  const config = loadConfig({
    MELLON_V2_TEST_MODE: '1',
    MELLON_V2_DB_PATH: join(root, 'control-plane.sqlite3'),
    MELLON_V2_MEDIA_ROOT: join(root, 'objects'),
    MELLON_V2_ACCESS_TOKEN_TTL_SECONDS: '300',
    MELLON_V2_REFRESH_TOKEN_TTL_SECONDS: '3600',
    MELLON_V2_HOST_OFFLINE_SECONDS: '30',
    MELLON_V2_EVENT_RETENTION: '100',
  }, { now: () => clock.value, ...overrides });
  let controlPlane = new ControlPlane(config, { logger });
  t.after(() => {
    try { controlPlane.close(); } catch { /* already closed */ }
    rmSync(root, { recursive: true, force: true });
  });
  return {
    root,
    clock,
    logs,
    config,
    get controlPlane() { return controlPlane; },
    restart() {
      controlPlane.close();
      controlPlane = new ControlPlane(config, { logger });
      return controlPlane;
    },
  };
}

export function login(controlPlane, account = 'admin', deviceName = `${account} device`) {
  const verifier = `${account[0] || 'x'}`.repeat(64);
  const challenge = Buffer.from(digest(verifier), 'hex').toString('base64url');
  const code = controlPlane.createAuthorizationCode({
    account,
    clientId: 'mellon-v2-test',
    redirectUri: 'http://127.0.0.1/callback',
    codeChallenge: challenge,
  });
  const tokens = controlPlane.exchangeAuthorizationCode({
    code,
    codeVerifier: verifier,
    clientId: 'mellon-v2-test',
    redirectUri: 'http://127.0.0.1/callback',
    deviceName,
    deviceKind: 'test',
  });
  return { tokens, actor: controlPlane.authenticateAccess(tokens.access_token) };
}

export function provision(controlPlane, account = 'admin') {
  const identity = login(controlPlane, account);
  const pairing = controlPlane.createPairingCode(identity.actor);
  const host = controlPlane.pairHost({ code: pairing.code, name: 'Test host', platform: 'test' });
  const hostActor = controlPlane.authenticateHost(host.host_token);
  controlPlane.registerHostWorkspace(hostActor, {
    workspace_ref: 'workspace-test-primary',
    workspace_label: 'Test workspace',
  });
  const project = controlPlane.createProject(identity.actor, {
    name: 'Test project',
    host_id: host.host_id,
    workspace_ref: 'workspace-test-primary',
    workspace_label: 'Test workspace',
  });
  return { ...identity, host, hostActor, project };
}

export async function listen(t, controlPlane) {
  const server = createHttpServer(controlPlane);
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(async () => {
    if (server.listening) {
      server.close();
      await once(server, 'close');
    }
  });
  const address = server.address();
  return { server, baseUrl: `http://127.0.0.1:${address.port}` };
}

export async function api(baseUrl, path, { token, method = 'GET', json, body, headers = {}, redirect } = {}) {
  const requestHeaders = { ...headers };
  if (token) requestHeaders.authorization = `Bearer ${token}`;
  let requestBody = body;
  if (json !== undefined) {
    requestHeaders['content-type'] = 'application/json';
    requestBody = JSON.stringify(json);
  }
  const response = await fetch(`${baseUrl}${path}`, {
    method,
    headers: requestHeaders,
    body: requestBody,
    redirect: redirect || 'manual',
  });
  const contentType = response.headers.get('content-type') || '';
  const value = contentType.startsWith('application/json') ? await response.json() : Buffer.from(await response.arrayBuffer());
  return { response, value };
}
