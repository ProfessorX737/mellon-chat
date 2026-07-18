import { createHash, randomBytes } from "node:crypto";
import { createServer } from "node:http";
import {
  chmod,
  chown,
  mkdir,
  open,
  readFile,
  rename,
  stat,
  unlink,
} from "node:fs/promises";
import { dirname } from "node:path";
import { pathToFileURL } from "node:url";

const defaultPort = Number(process.env.MELLON_DEV_LOG_PORT || "8092");
const defaultHost = process.env.MELLON_DEV_LOG_HOST || "127.0.0.1";
const defaultLogPath =
  process.env.MELLON_DEV_LOG_PATH || "/tmp/mellon-chat/subchat-routing.jsonl";
const defaultAllowedOrigins = new Set(
  (process.env.MELLON_DEV_LOG_ALLOWED_ORIGINS || "https://chat.mellon.chat")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean),
);

const maxBodyBytes = 16 * 1024;
const maxFields = 64;
const maxEntries = 300;
const maxStringLength = 192;
const maxLogBytes = Number(process.env.MELLON_DEV_LOG_MAX_BYTES || 4 * 1024 * 1024);
const maxRotatedFiles = Number(process.env.MELLON_DEV_LOG_ROTATIONS || 3);
const maxRequestsPerMinute = Number(
  process.env.MELLON_DEV_LOG_RATE_PER_MINUTE || 180,
);
const maxTotalRequestsPerMinute = Number(
  process.env.MELLON_DEV_LOG_TOTAL_RATE_PER_MINUTE || 900,
);
const pseudonymSalt = process.env.MELLON_DEV_LOG_PSEUDONYM_SALT
  ? Buffer.from(process.env.MELLON_DEV_LOG_PSEUDONYM_SALT, "utf8")
  : randomBytes(32);

const fieldNamePattern = /^[a-z][a-z0-9_]{0,63}$/;
const sourceEventPatterns = new Map([
  ["mellon-web", /^mellon\.[a-z0-9_.-]{1,95}$/],
  ["openclaw-matrix", /^openclaw\.matrix\.[a-z0-9_.-]{1,95}$/],
]);
const safeTokenPattern = /^[A-Za-z0-9_.+-]{0,96}$/;
const safeBuildIdentifierPattern = /^[A-Za-z0-9_.+-]{1,96}$/;
const safeReferencePattern = /^[a-z]+_[a-f0-9]{16,64}$/;
const matrixIdentifierPattern = /[@!$][^\s:]{1,255}(?::[^\s]{1,255})?/g;
const reservedFields = new Set([
  "source",
  "event",
  "session_id",
  "time",
  "client_time",
  "server_time",
  "app_version",
  "build_id",
  "build_time",
  "git_sha",
  "git_dirty",
]);

const httpError = (statusCode, message) =>
  Object.assign(new Error(message), { statusCode });

const escapeHtml = (value) =>
  String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");

const isLoopbackAddress = (address = "") => {
  const normalized = address.replace(/^::ffff:/, "");
  return normalized === "127.0.0.1" || normalized === "::1";
};

const isLoopbackOrigin = (origin) => {
  try {
    const url = new URL(origin);
    return (
      (url.protocol === "http:" || url.protocol === "https:") &&
      (url.hostname === "127.0.0.1" ||
        url.hostname === "[::1]" ||
        url.hostname === "::1" ||
        url.hostname === "localhost")
    );
  } catch {
    return false;
  }
};

const requestIsLocal = (request) =>
  isLoopbackAddress(request?.socket?.remoteAddress || "");

const originIsAllowed = (origin, allowedOrigins = defaultAllowedOrigins) =>
  typeof origin === "string" &&
  (allowedOrigins.has(origin) || isLoopbackOrigin(origin));

const pseudonymize = (kind, value) => {
  const digest = createHash("sha256")
    .update(pseudonymSalt)
    .update("\0")
    .update(kind)
    .update("\0")
    .update(String(value))
    .digest("hex")
    .slice(0, 20);
  return `${kind}_${digest}`;
};

const identifierKind = (key) => {
  for (const kind of [
    "conversation",
    "session",
    "user",
    "room",
    "event",
    "thread",
    "device",
    "client",
    "matrix",
  ]) {
    if (key.includes(kind)) return kind;
  }
  return "id";
};

const isIdentifierKey = (key) =>
  key === "session_id" ||
  key === "conversation_key" ||
  (key.endsWith("_id") && key !== "build_id") ||
  key === "user_id" ||
  key === "room_id" ||
  key === "event_id" ||
  key === "thread_id" ||
  key === "device_id" ||
  key === "client_id" ||
  key === "matrix_id" ||
  key.endsWith("_user_id") ||
  key.endsWith("_room_id") ||
  key.endsWith("_event_id") ||
  key.endsWith("_thread_id") ||
  key.endsWith("_device_id") ||
  key.endsWith("_client_id") ||
  key.endsWith("_matrix_id");

const isSensitiveTextKey = (key) => {
  if (
    key === "error_type" ||
    key === "exception_type" ||
    key.endsWith("_error_type")
  ) {
    return false;
  }
  return (
    key === "error" ||
    key.includes("exception") ||
    key.includes("stack") ||
    key === "title" ||
    key.endsWith("_title") ||
    key === "path" ||
    key.endsWith("_path") ||
    key === "url" ||
    key.endsWith("_url") ||
    key === "uri" ||
    key.startsWith("uri_") ||
    key.endsWith("_uri") ||
    key.includes("query") ||
    key.includes("fragment") ||
    key.includes("homeserver") ||
    key.includes("password") ||
    key.includes("token") ||
    key.includes("cookie") ||
    key.includes("secret") ||
    key === "text" ||
    key === "body" ||
    key.endsWith("_body") ||
    key === "prompt" ||
    key.endsWith("_prompt") ||
    key === "content" ||
    key.endsWith("_content") ||
    key === "message" ||
    key.endsWith("_message") ||
    key === "caption" ||
    key === "description" ||
    key.endsWith("_description") ||
    key === "details" ||
    key.endsWith("_details") ||
    key === "info" ||
    key === "filename" ||
    key.endsWith("_filename") ||
    key === "file_name" ||
    key === "label" ||
    key === "current_word" ||
    key === "mention" ||
    key === "emoji" ||
    key === "displayname" ||
    key === "name" ||
    key.endsWith("_name")
  );
};

const sanitizeString = (value) => {
  let sanitized = value.replace(matrixIdentifierPattern, (match) =>
    pseudonymize("matrix", match),
  );
  if (sanitized.includes("://")) return "url_present";
  sanitized = sanitized.replace(/[\r\n\t]/g, " ");
  return sanitized.slice(0, maxStringLength);
};

const sanitizeBuildValue = (key, value) => {
  if (key === "git_dirty") return typeof value === "boolean" ? value : false;
  if (typeof value !== "string") return "invalid";
  const limited = value.slice(0, 96);
  if (key === "build_time") {
    return limited === "unknown" || Number.isFinite(Date.parse(limited))
      ? limited
      : "invalid";
  }
  if (key === "git_sha") {
    return /^(?:unknown|[a-fA-F0-9]{7,64})$/.test(limited) ? limited : "invalid";
  }
  return safeBuildIdentifierPattern.test(limited) ? limited : "invalid";
};

const sanitizeScalar = (key, value) => {
  if (value === null || typeof value === "boolean") return value;
  if (typeof value === "number") {
    if (!Number.isFinite(value)) throw httpError(400, `Invalid number for ${key}`);
    return Math.max(-1e12, Math.min(1e12, value));
  }
  if (typeof value !== "string") {
    throw httpError(400, `Nested or unsupported value for ${key}`);
  }
  if (key.endsWith("_ref")) {
    if (!safeReferencePattern.test(value)) {
      throw httpError(400, `Invalid reference for ${key}`);
    }
    return value;
  }
  if (isIdentifierKey(key)) return pseudonymize(identifierKind(key), value);
  if (key.endsWith("_type") || key === "level") {
    return safeTokenPattern.test(value) ? value.slice(0, 96) : "invalid";
  }
  return sanitizeString(value);
};

const sanitizeIncomingPayload = (payload) => {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    throw httpError(400, "JSON body must be an object");
  }
  const entries = Object.entries(payload);
  if (entries.length > maxFields) throw httpError(400, "Too many fields");
  const eventPattern = sourceEventPatterns.get(payload.source);
  if (!eventPattern) throw httpError(400, "Invalid source");
  if (typeof payload.event !== "string" || !eventPattern.test(payload.event)) {
    throw httpError(400, "Invalid event");
  }
  const isMellonWeb = payload.source === "mellon-web";
  if (isMellonWeb && (
    typeof payload.session_id !== "string" ||
    payload.session_id.length === 0 ||
    payload.session_id.length > maxStringLength
  )) {
    throw httpError(400, "Invalid session_id");
  }

  const sanitized = {};
  for (const [rawKey, value] of entries) {
    const key = rawKey
      .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
      .toLowerCase();
    if (!fieldNamePattern.test(key)) throw httpError(400, "Invalid field name");
    if (
      value !== null &&
      typeof value !== "string" &&
      typeof value !== "number" &&
      typeof value !== "boolean"
    ) {
      throw httpError(400, `Nested or unsupported value for ${key}`);
    }
    if (reservedFields.has(key)) continue;
    if (typeof value === "boolean") {
      sanitized[key] = value;
    } else if (isSensitiveTextKey(key)) {
      if (value !== null && String(value).length > 0) sanitized[`has_${key}`] = true;
    } else {
      sanitized[key] = sanitizeScalar(key, value);
    }
  }

  const clientTime =
    typeof payload.time === "string" &&
    payload.time.length <= 40 &&
    Number.isFinite(Date.parse(payload.time))
      ? new Date(payload.time).toISOString()
      : undefined;

  const envelope = {
    ...sanitized,
    source: payload.source,
    event: payload.event,
    ...(clientTime ? { client_time: clientTime } : {}),
  };
  if (!isMellonWeb) return envelope;
  return {
    ...envelope,
    app_version: sanitizeBuildValue("app_version", payload.app_version),
    build_id: sanitizeBuildValue("build_id", payload.build_id),
    build_time: sanitizeBuildValue("build_time", payload.build_time),
    git_sha: sanitizeBuildValue("git_sha", payload.git_sha),
    git_dirty: sanitizeBuildValue("git_dirty", payload.git_dirty),
    session_id: pseudonymize("session", payload.session_id),
  };
};

async function readRecentEntries(logPath = defaultLogPath) {
  try {
    const raw = await readFile(logPath, "utf8");
    return raw
      .split("\n")
      .filter(Boolean)
      .slice(-maxEntries)
      .map((line) => {
        try {
          return JSON.parse(line);
        } catch {
          return { malformed: true };
        }
      });
  } catch (error) {
    if (error?.code === "ENOENT") return [];
    throw error;
  }
}

function renderHtml(entries) {
  const rows = entries
    .slice()
    .reverse()
    .map((entry) => {
      const timestamp = entry.server_time || "";
      const source = entry.source || "";
      const event = entry.event || "";
      return `<tr>
  <td>${escapeHtml(timestamp)}</td>
  <td>${escapeHtml(source)}</td>
  <td>${escapeHtml(event)}</td>
  <td><pre>${escapeHtml(JSON.stringify(entry, null, 2))}</pre></td>
</tr>`;
    })
    .join("\n");

  return `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta http-equiv="refresh" content="5">
  <title>Mellon debug logs</title>
  <style>
    body { margin: 0; background: #0c1117; color: #dbe7f3; font: 13px ui-monospace, SFMono-Regular, Menlo, monospace; }
    header { position: sticky; top: 0; padding: 14px 18px; background: #111a24; border-bottom: 1px solid #283442; }
    h1 { margin: 0; font: 600 16px system-ui, sans-serif; }
    p { margin: 6px 0 0; color: #8ea1b3; font: 13px system-ui, sans-serif; }
    table { width: 100%; border-collapse: collapse; }
    td, th { vertical-align: top; padding: 10px 12px; border-bottom: 1px solid #1e2a36; }
    th { text-align: left; color: #9fb2c5; background: #101820; position: sticky; top: 65px; }
    pre { margin: 0; white-space: pre-wrap; color: #d7e5f5; }
    a { color: #7cc7ff; }
  </style>
</head>
<body>
  <header>
    <h1>Mellon debug logs (local access only)</h1>
    <p>Auto-refreshes every 5 seconds. JSON view: <a href="?format=json">?format=json</a></p>
  </header>
  <table>
    <thead><tr><th>Time</th><th>Source</th><th>Event</th><th>Payload</th></tr></thead>
    <tbody>${rows || '<tr><td colspan="4">No debug logs yet.</td></tr>'}</tbody>
  </table>
</body>
</html>`;
}

async function readRequestBody(request) {
  const contentType = String(request.headers["content-type"] || "")
    .split(";", 1)[0]
    .trim()
    .toLowerCase();
  if (contentType !== "application/json") {
    throw httpError(415, "Content-Type must be application/json");
  }

  const chunks = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > maxBodyBytes) throw httpError(413, "Request body too large");
    chunks.push(chunk);
  }
  if (size === 0) throw httpError(400, "Request body is required");
  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw httpError(400, "Invalid JSON");
  }
}

async function ensurePrivateLogPath(logPath) {
  await mkdir(dirname(logPath), { recursive: true, mode: 0o700 });
  await chmod(dirname(logPath), 0o700);
}

async function preparePrivateLogStorage(
  logPath,
  { rotations = maxRotatedFiles } = {},
) {
  await ensurePrivateLogPath(logPath);
  const parent = await stat(dirname(logPath));
  for (let index = 0; index <= rotations; index += 1) {
    const path = index === 0 ? logPath : `${logPath}.${index}`;
    await chmod(path, 0o600).catch((error) => {
      if (error?.code !== "ENOENT") throw error;
    });
    await chown(path, parent.uid, parent.gid).catch((error) => {
      if (error?.code !== "ENOENT" && error?.code !== "EPERM") throw error;
    });
  }
  await rotateLogsIfNeeded(logPath, 0, { rotations });
}

async function capLogFile(logPath, maxBytes) {
  let raw;
  try {
    raw = await readFile(logPath);
  } catch (error) {
    if (error?.code === "ENOENT") return;
    throw error;
  }
  if (raw.length <= maxBytes) return;
  const tail = raw.subarray(raw.length - maxBytes);
  const firstNewline = tail.indexOf(0x0a);
  const recentLines = firstNewline < 0 ? tail : tail.subarray(firstNewline + 1);
  const handle = await open(logPath, "w", 0o600);
  try {
    await handle.chmod(0o600);
    await handle.writeFile(recentLines);
  } finally {
    await handle.close();
  }
}

async function rotateLogsIfNeeded(
  logPath,
  incomingBytes,
  { maxBytes = maxLogBytes, rotations = maxRotatedFiles } = {},
) {
  let currentBytes = 0;
  try {
    currentBytes = (await stat(logPath)).size;
  } catch (error) {
    if (error?.code !== "ENOENT") throw error;
  }
  if (currentBytes + incomingBytes <= maxBytes) return;

  if (rotations > 0) {
    await unlink(`${logPath}.${rotations}`).catch((error) => {
      if (error?.code !== "ENOENT") throw error;
    });
    for (let index = rotations - 1; index >= 1; index -= 1) {
      await rename(`${logPath}.${index}`, `${logPath}.${index + 1}`).catch(
        (error) => {
          if (error?.code !== "ENOENT") throw error;
        },
      );
    }
    await rename(logPath, `${logPath}.1`).catch((error) => {
      if (error?.code !== "ENOENT") throw error;
    });
    for (let index = 1; index <= rotations; index += 1) {
      await capLogFile(`${logPath}.${index}`, maxBytes);
      await chmod(`${logPath}.${index}`, 0o600).catch((error) => {
        if (error?.code !== "ENOENT") throw error;
      });
    }
  } else {
    await unlink(logPath).catch((error) => {
      if (error?.code !== "ENOENT") throw error;
    });
  }
}

let appendQueue = Promise.resolve();
const appendPrivateEntry = async (logPath, entry, rotationOptions) => {
  const line = `${JSON.stringify(entry)}\n`;
  const bytes = Buffer.byteLength(line);
  if (bytes > maxBodyBytes) throw httpError(413, "Sanitized entry too large");
  const append = appendQueue.then(async () => {
    await ensurePrivateLogPath(logPath);
    await rotateLogsIfNeeded(logPath, bytes, rotationOptions);
    const parent = await stat(dirname(logPath));
    const handle = await open(logPath, "a", 0o600);
    try {
      // The container runs as root today. Keep the host user's ownership from
      // the mounted parent directory so localhost diagnostics stay readable.
      if (typeof handle.chown === "function") {
        await handle.chown(parent.uid, parent.gid);
      }
      await handle.chmod(0o600);
      await handle.writeFile(line, "utf8");
    } finally {
      await handle.close();
    }
  });
  appendQueue = append.catch(() => {});
  return append;
};

const makeRateLimiter = ({
  perKey = maxRequestsPerMinute,
  total = maxTotalRequestsPerMinute,
  windowMs = 60_000,
} = {}) => {
  let windowStart = Date.now();
  let totalCount = 0;
  const counts = new Map();
  return (key) => {
    const now = Date.now();
    if (now - windowStart >= windowMs) {
      windowStart = now;
      totalCount = 0;
      counts.clear();
    }
    const keyCount = counts.get(key) || 0;
    if (keyCount >= perKey || totalCount >= total) return false;
    counts.set(key, keyCount + 1);
    totalCount += 1;
    return true;
  };
};

async function handlePost(request, response, options) {
  const origin = request.headers.origin;
  if (origin !== undefined && !originIsAllowed(origin, options.allowedOrigins)) {
    throw httpError(403, "Origin not allowed");
  }
  if (origin === undefined && !requestIsLocal(request)) {
    throw httpError(403, "Origin required");
  }

  const forwardedAddress = String(request.headers["x-forwarded-for"] || "")
    .split(",", 1)[0]
    .trim();
  const rateKey = forwardedAddress || request.socket.remoteAddress || "unknown";
  if (!options.rateLimiter(rateKey)) throw httpError(429, "Rate limit exceeded");

  const parsed = await readRequestBody(request);
  const sanitized = sanitizeIncomingPayload(parsed);
  const entry = {
    ...sanitized,
    // Written last and never accepted from the request body.
    server_time: new Date().toISOString(),
  };
  await appendPrivateEntry(options.logPath, entry);
  response.writeHead(204).end();
}

async function handleGet(request, response, logPath) {
  if (!requestIsLocal(request)) throw httpError(404, "Not found");
  const url = new URL(request.url || "/", `http://${request.headers.host || "localhost"}`);
  const entries = await readRecentEntries(logPath);
  if (url.searchParams.get("format") === "json") {
    response.writeHead(200, {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
      "x-content-type-options": "nosniff",
    });
    response.end(JSON.stringify({ entries }, null, 2));
    return;
  }

  response.writeHead(200, {
    "content-type": "text/html; charset=utf-8",
    "cache-control": "no-store",
    "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'",
    "x-content-type-options": "nosniff",
  });
  response.end(renderHtml(entries));
}

const createDevLogServer = ({
  logPath = defaultLogPath,
  allowedOrigins = defaultAllowedOrigins,
  rateLimiter = makeRateLimiter(),
} = {}) =>
  createServer(async (request, response) => {
    response.setHeader("cache-control", "no-store");
    response.setHeader("x-content-type-options", "nosniff");

    const origin = request.headers.origin;
    if (originIsAllowed(origin, allowedOrigins)) {
      response.setHeader("access-control-allow-origin", origin);
      response.setHeader("vary", "Origin");
    }

    if (request.method === "OPTIONS") {
      if (!originIsAllowed(origin, allowedOrigins)) {
        response.writeHead(403).end("Origin not allowed");
        return;
      }
      response.setHeader("access-control-allow-methods", "POST");
      response.setHeader("access-control-allow-headers", "content-type");
      response.setHeader("access-control-max-age", "600");
      response.writeHead(204).end();
      return;
    }

    try {
      if (request.method === "POST") {
        await handlePost(request, response, { logPath, allowedOrigins, rateLimiter });
        return;
      }
      if (request.method === "GET" || request.method === "HEAD") {
        await handleGet(request, response, logPath);
        return;
      }
      response.writeHead(405).end("Method not allowed");
    } catch (error) {
      const statusCode = error?.statusCode || 500;
      response.writeHead(statusCode, {
        "content-type": "text/plain; charset=utf-8",
        "cache-control": "no-store",
      });
      response.end(statusCode >= 500 ? "Internal server error" : String(error.message));
    }
  });

const isMain = process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href;

if (isMain) {
  await preparePrivateLogStorage(defaultLogPath);
  const server = createDevLogServer();
  server.listen(defaultPort, defaultHost, () => {
    console.log(`Mellon dev log server listening on http://${defaultHost}:${defaultPort}`);
    console.log("Debug-log GET access is restricted to the loopback listener.");
  });
}

export {
  createDevLogServer,
  isLoopbackAddress,
  makeRateLimiter,
  originIsAllowed,
  pseudonymize,
  preparePrivateLogStorage,
  requestIsLocal,
  appendPrivateEntry,
  rotateLogsIfNeeded,
  sanitizeIncomingPayload,
};
