import test from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { openDatabase } from '../src/database.js';
import { makeHarness } from './helpers.js';

test('fresh database applies checksummed migrations once and restart is a no-op', (t) => {
  const harness = makeHarness(t);
  const before = harness.controlPlane.db.prepare('SELECT * FROM schema_migrations ORDER BY version').all();
  assert.equal(before.length, 5);
  assert.equal(before[0].name, '001_initial.sql');
  assert.equal(before[1].name, '002_codex_mappings.sql');
  assert.equal(before[2].name, '003_item_status.sql');
  assert.equal(before[3].name, '004_artifact_idempotency.sql');
  assert.equal(before[4].name, '005_key_sentinel.sql');
  assert.match(before[0].checksum, /^[a-f0-9]{64}$/);
  const status = harness.controlPlane.db.prepare('PRAGMA table_info(items)').all()
    .find((column) => column.name === 'status');
  assert.equal(status.notnull, 1);
  assert.equal(status.dflt_value, "'completed'");
  harness.restart();
  const after = harness.controlPlane.db.prepare('SELECT * FROM schema_migrations ORDER BY version').all();
  assert.deepEqual(after, before);
});

test('nonempty pre-sentinel state refuses blind key enrollment', (t) => {
  const harness = makeHarness(t);
  harness.controlPlane.db.prepare('DELETE FROM control_plane_key_sentinel WHERE id = 1').run();
  assert.throws(() => harness.restart(), { code: 'key_sentinel_uninitialized' });
});

test('item status and artifact idempotency migrations upgrade an existing database in order', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'mellon-item-status-upgrade-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const migrations = join(root, 'migrations');
  mkdirSync(migrations, { mode: 0o700 });
  const source = (name) => readFileSync(new URL(`../migrations/${name}`, import.meta.url), 'utf8');
  for (const name of ['001_initial.sql', '002_codex_mappings.sql']) {
    writeFileSync(join(migrations, name), source(name), { mode: 0o600 });
  }
  const database = join(root, 'control-plane.sqlite3');
  let db = openDatabase(database, { migrationDirectory: migrations });
  assert.equal(db.prepare('SELECT COUNT(*) AS count FROM schema_migrations').get().count, 2);
  assert.equal(db.prepare('PRAGMA table_info(items)').all().some((column) => column.name === 'status'), false);
  db.close();

  writeFileSync(join(migrations, '003_item_status.sql'), source('003_item_status.sql'), { mode: 0o600 });
  db = openDatabase(database, { migrationDirectory: migrations });
  assert.equal(db.prepare('SELECT COUNT(*) AS count FROM schema_migrations').get().count, 3);
  const status = db.prepare('PRAGMA table_info(items)').all().find((column) => column.name === 'status');
  assert.equal(status.notnull, 1);
  assert.equal(status.dflt_value, "'completed'");
  db.close();

  writeFileSync(join(migrations, '004_artifact_idempotency.sql'), source('004_artifact_idempotency.sql'), { mode: 0o600 });
  db = openDatabase(database, { migrationDirectory: migrations });
  assert.equal(db.prepare('SELECT COUNT(*) AS count FROM schema_migrations').get().count, 4);
  assert.equal(db.prepare(`
    SELECT COUNT(*) AS count FROM sqlite_schema
    WHERE type = 'table' AND name = 'artifact_idempotency_receipts'
  `).get().count, 1);
  db.close();
});

test('migration checksum drift and non-contiguous order fail closed', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'mellon-migrations-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const migrations = join(root, 'migrations');
  mkdirSync(migrations, { mode: 0o700 });
  const database = join(root, 'db.sqlite3');
  const migration = join(migrations, '001_initial.sql');
  writeFileSync(migration, 'CREATE TABLE example(id INTEGER PRIMARY KEY);\n', { mode: 0o600 });
  openDatabase(database, { migrationDirectory: migrations }).close();
  writeFileSync(migration, 'CREATE TABLE example(id INTEGER PRIMARY KEY, changed TEXT);\n', { mode: 0o600 });
  assert.throws(() => openDatabase(database, { migrationDirectory: migrations }), /migration drift/i);

  const broken = join(root, 'broken');
  mkdirSync(broken, { mode: 0o700 });
  writeFileSync(join(broken, '002_second.sql'), 'SELECT 1;\n', { mode: 0o600 });
  assert.throws(() => openDatabase(join(root, 'broken.sqlite3'), { migrationDirectory: broken }), /not contiguous/i);
});

test('persistent database, WAL directory, and encrypted-object directory are owner-only on POSIX', (t) => {
  if (process.platform === 'win32') return;
  const harness = makeHarness(t);
  // Force a write after WAL mode initialization.
  harness.controlPlane.db.exec('CREATE TABLE IF NOT EXISTS permission_probe(id INTEGER)');
  const mode = (path) => statSync(path).mode & 0o777;
  assert.equal(mode(harness.root) & 0o077, 0);
  assert.equal(mode(harness.config.dbPath) & 0o077, 0);
  assert.equal(mode(harness.config.mediaRoot) & 0o077, 0);
});
