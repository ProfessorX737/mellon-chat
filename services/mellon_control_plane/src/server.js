#!/usr/bin/env node
import { loadConfig } from './config.js';
import { ControlPlane } from './control-plane.js';
import { createHttpServer } from './http.js';

function startupErrorCategory(error) {
  const code = error && typeof error === 'object' ? error.code : undefined;
  return typeof code === 'string' && /^[A-Za-z][A-Za-z0-9_]{0,63}$/.test(code)
    ? code
    : 'startup_failed';
}

let controlPlane;
let server;
try {
  const config = loadConfig();
  controlPlane = new ControlPlane(config);
  server = createHttpServer(controlPlane);
  server.listen(config.port, config.host, () => {
    const address = server.address();
    console.info(JSON.stringify({
      level: 'info',
      category: 'control_plane.started',
      host: config.host,
      port: typeof address === 'object' ? address.port : config.port,
      auth_mode: config.testMode ? 'synthetic-test-oidc' : 'external-oidc',
      protocol_version: config.protocolVersion,
    }));
  });
} catch (error) {
  console.error(JSON.stringify({
    level: 'fatal',
    category: 'control_plane.start_failed',
    error_category: startupErrorCategory(error),
  }));
  process.exitCode = 1;
}

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    if (!server) return;
    server.close(() => {
      controlPlane?.close();
      process.exit(0);
    });
  });
}
