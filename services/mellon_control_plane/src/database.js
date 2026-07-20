import { chmodSync, mkdirSync, readFileSync, readdirSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { DatabaseSync } from 'node:sqlite';

export const migrationsPath = fileURLToPath(new URL('../migrations', import.meta.url));

function checksum(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

export function migrationManifest(directory = migrationsPath) {
  const files = readdirSync(directory)
    .filter((name) => name.endsWith('.sql'))
    .sort();
  if (!files.length) throw new Error('No database migrations were found');
  const migrations = files.map((name, index) => {
    const match = /^(\d{3})_([a-z0-9_]+)\.sql$/.exec(name);
    if (!match) throw new Error(`Invalid migration filename: ${name}`);
    const version = Number.parseInt(match[1], 10);
    if (version !== index + 1) throw new Error(`Migration order is not contiguous at ${name}`);
    const sql = readFileSync(join(directory, name), 'utf8');
    return { version, name, sql, checksum: checksum(sql) };
  });
  return migrations;
}

export function verifyMigrationState(db, directory = migrationsPath, { allowPending = false } = {}) {
  const migrations = migrationManifest(directory);
  const applied = db.prepare('SELECT version, name, checksum FROM schema_migrations ORDER BY version').all();
  for (const row of applied) {
    const migration = migrations[row.version - 1];
    if (!migration || migration.name !== row.name || migration.checksum !== row.checksum) {
      throw new Error(`Database migration drift detected at version ${row.version}`);
    }
  }
  if (!allowPending && applied.length !== migrations.length) {
    throw new Error(`Database migration state is incomplete: ${applied.length}/${migrations.length}`);
  }
  return migrations;
}

export function runMigrations(db, directory = migrationsPath, now = Date.now()) {
  db.exec(`
    CREATE TABLE IF NOT EXISTS schema_migrations (
      version INTEGER PRIMARY KEY,
      name TEXT NOT NULL UNIQUE,
      checksum TEXT NOT NULL,
      applied_at INTEGER NOT NULL
    )
  `);
  const migrations = verifyMigrationState(db, directory, { allowPending: true });
  const applied = db.prepare('SELECT version FROM schema_migrations ORDER BY version').all();
  for (const migration of migrations.slice(applied.length)) {
    db.exec('BEGIN IMMEDIATE');
    try {
      db.exec(migration.sql);
      db.prepare(`
        INSERT INTO schema_migrations(version, name, checksum, applied_at) VALUES (?, ?, ?, ?)
      `).run(migration.version, migration.name, migration.checksum, now);
      db.exec('COMMIT');
    } catch (error) {
      try { db.exec('ROLLBACK'); } catch { /* preserve migration failure */ }
      throw error;
    }
  }
  return migrations.map(({ sql: _sql, ...migration }) => migration);
}

export function openDatabase(path, { migrationDirectory = migrationsPath } = {}) {
  // Keep this process owner-only so SQLite can never recreate -wal/-shm with broad modes.
  process.umask(0o077);
  if (path !== ':memory:') {
    const dataDirectory = dirname(path);
    mkdirSync(dataDirectory, { recursive: true, mode: 0o700 });
    chmodSync(dataDirectory, 0o700);
  }
  const db = new DatabaseSync(path, { enableForeignKeyConstraints: true });
  try {
    db.exec('PRAGMA foreign_keys = ON; PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL; PRAGMA busy_timeout = 5000;');
    runMigrations(db, migrationDirectory);
    if (path !== ':memory:') chmodSync(path, 0o600);
    return db;
  } catch (error) {
    db.close();
    throw error;
  }
}

export function transaction(db, operation) {
  db.exec('BEGIN IMMEDIATE');
  try {
    const result = operation();
    db.exec('COMMIT');
    return result;
  } catch (error) {
    try { db.exec('ROLLBACK'); } catch { /* preserve original failure */ }
    throw error;
  }
}

export function json(value) {
  return JSON.stringify(value);
}

export function parseJson(value, fallback = null) {
  if (value === null || value === undefined) return fallback;
  return JSON.parse(value);
}
