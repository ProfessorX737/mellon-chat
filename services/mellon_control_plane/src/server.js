#!/usr/bin/env node
import { loadConfig } from './config.js';
import { ControlPlane } from './control-plane.js';
import { createHttpServer } from './http.js';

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
    error: error instanceof Error ? error.message : 'unknown startup error',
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
