import { createHash } from 'node:crypto';
import { HttpError, invariant } from './errors.js';

export const ALLOWED_MIME = new Set([
  'image/png',
  'image/jpeg',
  'image/webp',
  'application/pdf',
  'application/json',
  'text/plain',
]);

export const COMMITTED_MEDIA_STORAGE_KEY = /^att_[A-Za-z0-9_-]+\.menc$/;

export function isCommittedMediaStorageKey(value) {
  return typeof value === 'string' && COMMITTED_MEDIA_STORAGE_KEY.test(value);
}

export function requiredString(value, name, { min = 1, max = 512, pattern } = {}) {
  invariant(typeof value === 'string', 400, 'invalid_request', `${name} must be a string`);
  const trimmed = value.trim();
  invariant(trimmed.length >= min && trimmed.length <= max, 400, 'invalid_request', `${name} has an invalid length`);
  if (pattern) invariant(pattern.test(trimmed), 400, 'invalid_request', `${name} has an invalid format`);
  return trimmed;
}

export function optionalString(value, name, options = {}) {
  if (value === undefined || value === null) return null;
  return requiredString(value, name, options);
}

export function object(value, name = 'body') {
  invariant(value && typeof value === 'object' && !Array.isArray(value), 400, 'invalid_request', `${name} must be an object`);
  return value;
}

export function enumValue(value, name, allowed) {
  invariant(allowed.includes(value), 400, 'invalid_request', `${name} must be one of: ${allowed.join(', ')}`);
  return value;
}

export function validateIdempotencyKey(value) {
  return requiredString(value, 'idempotency_key', { min: 8, max: 128, pattern: /^[A-Za-z0-9._:-]+$/ });
}

export function validateMime(buffer, mimeType) {
  invariant(ALLOWED_MIME.has(mimeType), 415, 'unsupported_media_type', 'MIME type is not allowed');
  const starts = (...bytes) => bytes.every((byte, index) => buffer[index] === byte);
  let valid = true;
  if (mimeType === 'image/png') valid = starts(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a);
  if (mimeType === 'image/jpeg') valid = starts(0xff, 0xd8, 0xff);
  if (mimeType === 'image/webp') valid = buffer.subarray(0, 4).toString() === 'RIFF' && buffer.subarray(8, 12).toString() === 'WEBP';
  if (mimeType === 'application/pdf') valid = buffer.subarray(0, 5).toString() === '%PDF-';
  if (mimeType === 'application/json') {
    try { JSON.parse(buffer.toString('utf8')); } catch { valid = false; }
  }
  if (mimeType === 'text/plain') valid = !buffer.includes(0);
  invariant(valid, 415, 'mime_mismatch', 'Content does not match declared MIME type');
}

export function sha256Bytes(buffer) {
  return createHash('sha256').update(buffer).digest('hex');
}

export function parseRange(header, size) {
  if (!header) return null;
  const match = /^bytes=(\d*)-(\d*)$/.exec(header);
  if (!match || (match[1] === '' && match[2] === '')) throw new HttpError(416, 'invalid_range', 'Only one byte range is supported');
  let start;
  let end;
  if (match[1] === '') {
    const suffix = Number.parseInt(match[2], 10);
    if (!Number.isSafeInteger(suffix) || suffix <= 0) throw new HttpError(416, 'invalid_range', 'Invalid suffix range');
    start = Math.max(size - suffix, 0);
    end = size - 1;
  } else {
    start = Number.parseInt(match[1], 10);
    end = match[2] === '' ? size - 1 : Number.parseInt(match[2], 10);
  }
  if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || start >= size || end < start) {
    throw new HttpError(416, 'range_not_satisfiable', 'Requested range cannot be satisfied', { size });
  }
  end = Math.min(end, size - 1);
  return { start, end };
}

const SENSITIVE_KEY = /(authorization|cookie|password|secret|token|prompt|content|output|environment|credential|action|code_verifier)/i;

export function redact(value, depth = 0) {
  if (depth > 8) return '[DEPTH_LIMIT]';
  if (Array.isArray(value)) return value.slice(0, 50).map((item) => redact(item, depth + 1));
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value).map(([key, item]) => [
      key,
      SENSITIVE_KEY.test(key) ? '[REDACTED]' : redact(item, depth + 1),
    ]));
  }
  if (typeof value === 'string' && value.length > 256) return `${value.slice(0, 64)}…[TRUNCATED]`;
  return value;
}
