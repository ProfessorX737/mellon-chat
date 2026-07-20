import {
  createCipheriv,
  createDecipheriv,
  createHash,
  createHmac,
  randomBytes,
  timingSafeEqual,
} from 'node:crypto';

export function base64url(buffer) {
  return Buffer.from(buffer).toString('base64url');
}

export function opaqueToken(prefix, bytes = 32, random = randomBytes) {
  return `${prefix}_${base64url(random(bytes))}`;
}

export function digest(value) {
  return createHash('sha256').update(value).digest('hex');
}

export function tokenDigest(token, pepper) {
  return createHmac('sha256', pepper).update(token).digest('hex');
}

export function safeEqualHex(left, right) {
  if (typeof left !== 'string' || typeof right !== 'string' || left.length !== right.length) return false;
  try {
    return timingSafeEqual(Buffer.from(left, 'hex'), Buffer.from(right, 'hex'));
  } catch {
    return false;
  }
}

function normalized(value) {
  if (Array.isArray(value)) return value.map(normalized);
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.keys(value).sort().map((key) => [key, normalized(value[key])]));
  }
  if (typeof value === 'number' && !Number.isFinite(value)) throw new TypeError('Non-finite numbers are not canonical JSON');
  return value;
}

export function canonicalJson(value) {
  return JSON.stringify(normalized(value));
}

export function canonicalDigest(value) {
  return digest(canonicalJson(value));
}

export function createEnvelopeCrypto(masterKey, random = randomBytes) {
  return {
    encryptJson(value, context) {
      const iv = random(12);
      const cipher = createCipheriv('aes-256-gcm', masterKey, iv);
      cipher.setAAD(Buffer.from(context));
      const ciphertext = Buffer.concat([cipher.update(canonicalJson(value), 'utf8'), cipher.final()]);
      return JSON.stringify({
        v: 1,
        alg: 'A256GCM',
        iv: base64url(iv),
        tag: base64url(cipher.getAuthTag()),
        ciphertext: base64url(ciphertext),
      });
    },
    decryptJson(envelope, context) {
      const parsed = JSON.parse(envelope);
      if (parsed.v !== 1 || parsed.alg !== 'A256GCM') throw new Error('Unsupported encrypted envelope');
      const decipher = createDecipheriv('aes-256-gcm', masterKey, Buffer.from(parsed.iv, 'base64url'));
      decipher.setAAD(Buffer.from(context));
      decipher.setAuthTag(Buffer.from(parsed.tag, 'base64url'));
      const plaintext = Buffer.concat([
        decipher.update(Buffer.from(parsed.ciphertext, 'base64url')),
        decipher.final(),
      ]);
      return JSON.parse(plaintext.toString('utf8'));
    },
    encryptBytes(value, context) {
      const iv = random(12);
      const cipher = createCipheriv('aes-256-gcm', masterKey, iv);
      cipher.setAAD(Buffer.from(context));
      const ciphertext = Buffer.concat([cipher.update(value), cipher.final()]);
      return Buffer.concat([Buffer.from('MLN2'), iv, cipher.getAuthTag(), ciphertext]);
    },
    decryptBytes(value, context) {
      if (value.length < 32 || !value.subarray(0, 4).equals(Buffer.from('MLN2'))) throw new Error('Invalid encrypted object');
      const decipher = createDecipheriv('aes-256-gcm', masterKey, value.subarray(4, 16));
      decipher.setAAD(Buffer.from(context));
      decipher.setAuthTag(value.subarray(16, 32));
      return Buffer.concat([decipher.update(value.subarray(32)), decipher.final()]);
    },
  };
}
