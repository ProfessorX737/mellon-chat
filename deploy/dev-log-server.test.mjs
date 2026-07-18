import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, test } from "node:test";

import {
  appendPrivateEntry,
  createDevLogServer,
  makeRateLimiter,
  preparePrivateLogStorage,
  requestIsLocal,
  sanitizeIncomingPayload,
} from "./dev-log-server.mjs";

const temporaryDirectories = [];

afterEach(async () => {
  await Promise.all(
    temporaryDirectories.splice(0).map((path) => rm(path, { recursive: true })),
  );
});

const validPayload = (overrides = {}) => ({
  source: "mellon-web",
  event: "mellon.project_chat.open_done",
  session_id: "client-session",
  time: "2026-07-18T01:02:03.000Z",
  app_version: "2.4.0+3546",
  build_id: "20260718010203",
  build_time: "2026-07-18T01:02:03Z",
  git_sha: "abcdef012345",
  git_dirty: true,
  ...overrides,
});

async function withServer(options, callback) {
  const server = createDevLogServer(options);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  try {
    return await callback(`http://127.0.0.1:${port}`);
  } finally {
    await new Promise((resolve, reject) =>
      server.close((error) => (error ? reject(error) : resolve())),
    );
  }
}

test("sanitizes identifiers and sensitive text while preserving build identity", () => {
  const sanitized = sanitizeIncomingPayload(
    validPayload({
      room_id: "!private-room:example.test",
      user_id: "@private-user:example.test",
      event_id: "$private-event",
      conversation_key: "!private-room:example.test:thread:$private-event",
      error: "secret failure text",
      stack: "/Users/private/project/main.dart:10",
      body: "private message contents",
      title: "private conversation title",
      uri_path: "/rooms/!private-room:example.test",
      note: "user @private-user:example.test opened a room",
      server_time: "1900-01-01T00:00:00.000Z",
    }),
  );

  const encoded = JSON.stringify(sanitized);
  assert.doesNotMatch(encoded, /private-(?:room|user|event)/);
  assert.doesNotMatch(
    encoded,
    /secret failure|private message|private conversation|\/Users\/private/,
  );
  assert.match(sanitized.room_id, /^room_[a-f0-9]{20}$/);
  assert.match(sanitized.user_id, /^user_[a-f0-9]{20}$/);
  assert.match(sanitized.event_id, /^event_[a-f0-9]{20}$/);
  assert.equal(sanitized.has_error, true);
  assert.equal(sanitized.has_stack, true);
  assert.equal(sanitized.has_body, true);
  assert.equal(sanitized.has_title, true);
  assert.equal(sanitized.has_uri_path, true);
  assert.equal(sanitized.build_id, "20260718010203");
  assert.equal(sanitized.git_sha, "abcdef012345");
  assert.equal(sanitized.server_time, undefined);
});

test("rejects spoofed envelopes and non-scalar values", () => {
  assert.throws(
    () => sanitizeIncomingPayload(validPayload({ source: "attacker" })),
    /Invalid source/,
  );
  assert.throws(
    () => sanitizeIncomingPayload(validPayload({ event: "not valid" })),
    /Invalid event/,
  );
  assert.throws(
    () => sanitizeIncomingPayload(validPayload({ nested: { secret: true } })),
    /Nested or unsupported/,
  );
  assert.throws(
    () => sanitizeIncomingPayload(validPayload({ session_id: "" })),
    /Invalid session_id/,
  );
});

test("accepts the strict OpenClaw Matrix envelope without rehashing refs", () => {
  const sanitized = sanitizeIncomingPayload({
    source: "openclaw-matrix",
    event: "openclaw.matrix.inbound_route",
    time: "2026-07-18T01:02:03.000Z",
    openclaw_version: "2026.7.18",
    openclaw_commit: "abcdef012345",
    room_ref: "room_0123456789abcdef",
    session_ref: "session_fedcba9876543210",
    roomScopedAgentConversation: true,
    elapsed_ms: 17,
  });

  assert.equal(sanitized.source, "openclaw-matrix");
  assert.equal(sanitized.event, "openclaw.matrix.inbound_route");
  assert.equal(sanitized.room_ref, "room_0123456789abcdef");
  assert.equal(sanitized.session_ref, "session_fedcba9876543210");
  assert.equal(sanitized.room_scoped_agent_conversation, true);
  assert.equal(sanitized.elapsed_ms, 17);
  assert.equal(sanitized.session_id, undefined);
});

test("keeps browser and OpenClaw event namespaces source-specific", () => {
  assert.throws(
    () =>
      sanitizeIncomingPayload(
        validPayload({
          source: "openclaw-matrix",
          event: "mellon.project_chat.open_done",
        }),
      ),
    /Invalid event/,
  );
  assert.throws(
    () =>
      sanitizeIncomingPayload(
        validPayload({ event: "openclaw.matrix.inbound_route" }),
      ),
    /Invalid event/,
  );
  assert.throws(
    () =>
      sanitizeIncomingPayload({
        source: "openclaw-matrix",
        event: "openclaw.matrix.inbound_route",
        room_ref: "!raw-room:example.test",
      }),
    /Invalid|Nested|unsupported/,
  );
});

test("POST writes an authoritative timestamp to a private file and local GET works", async () => {
  const directory = await mkdtemp(join(tmpdir(), "mellon-log-test-"));
  temporaryDirectories.push(directory);
  const logPath = join(directory, "debug.jsonl");

  await withServer({ logPath }, async (baseUrl) => {
    const post = await fetch(baseUrl, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(
        validPayload({
          server_time: "1900-01-01T00:00:00.000Z",
          room_id: "!private-room:example.test",
        }),
      ),
    });
    assert.equal(post.status, 204);

    const get = await fetch(`${baseUrl}/?format=json`);
    assert.equal(get.status, 200);
    const body = await get.json();
    assert.equal(body.entries.length, 1);
    assert.notEqual(body.entries[0].server_time, "1900-01-01T00:00:00.000Z");
    assert.equal(Number.isFinite(Date.parse(body.entries[0].server_time)), true);
    assert.equal(body.logPath, undefined);
  });

  const mode = (await stat(logPath)).mode & 0o777;
  assert.equal(mode, 0o600);
});

test("invalid origins, schemas, and excess requests are refused", async () => {
  const directory = await mkdtemp(join(tmpdir(), "mellon-log-test-"));
  temporaryDirectories.push(directory);
  const logPath = join(directory, "debug.jsonl");
  const rateLimiter = makeRateLimiter({ perKey: 1, total: 2 });

  await withServer({ logPath, rateLimiter }, async (baseUrl) => {
    const blocked = await fetch(baseUrl, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        origin: "https://attacker.example",
      },
      body: JSON.stringify(validPayload()),
    });
    assert.equal(blocked.status, 403);

    const first = await fetch(baseUrl, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(validPayload()),
    });
    assert.equal(first.status, 204);
    const second = await fetch(baseUrl, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(validPayload()),
    });
    assert.equal(second.status, 429);
  });
});

test("rotation caps the active private log and retains bounded generations", async () => {
  const directory = await mkdtemp(join(tmpdir(), "mellon-log-test-"));
  temporaryDirectories.push(directory);
  const logPath = join(directory, "debug.jsonl");
  const entry = { server_time: new Date().toISOString(), value: "x".repeat(60) };

  await appendPrivateEntry(logPath, entry, { maxBytes: 160, rotations: 2 });
  await appendPrivateEntry(logPath, entry, { maxBytes: 160, rotations: 2 });
  await appendPrivateEntry(logPath, entry, { maxBytes: 160, rotations: 2 });

  assert.equal((await readFile(logPath, "utf8")).split("\n").filter(Boolean).length, 1);
  assert.equal((await readFile(`${logPath}.1`, "utf8")).length > 0, true);
  assert.equal((await readFile(`${logPath}.2`, "utf8")).length > 0, true);
  assert.equal((await stat(`${logPath}.1`)).size <= 160, true);
  assert.equal((await stat(`${logPath}.2`)).size <= 160, true);
  assert.equal((await stat(logPath)).mode & 0o777, 0o600);
});

test("startup hardens an existing log and its rotations", async () => {
  const directory = await mkdtemp(join(tmpdir(), "mellon-log-test-"));
  temporaryDirectories.push(directory);
  const logPath = join(directory, "debug.jsonl");
  await writeFile(logPath, "{}\n", { mode: 0o644 });
  await writeFile(`${logPath}.1`, "{}\n", { mode: 0o644 });

  await preparePrivateLogStorage(logPath, { rotations: 2 });

  assert.equal((await stat(directory)).mode & 0o777, 0o700);
  assert.equal((await stat(logPath)).mode & 0o777, 0o600);
  assert.equal((await stat(`${logPath}.1`)).mode & 0o777, 0o600);
});

test("public socket addresses are not eligible for the GET reader", () => {
  assert.equal(requestIsLocal({ socket: { remoteAddress: "127.0.0.1" } }), true);
  assert.equal(requestIsLocal({ socket: { remoteAddress: "::ffff:127.0.0.1" } }), true);
  assert.equal(requestIsLocal({ socket: { remoteAddress: "172.18.0.2" } }), false);
  assert.equal(requestIsLocal({ socket: { remoteAddress: "203.0.113.10" } }), false);
});
