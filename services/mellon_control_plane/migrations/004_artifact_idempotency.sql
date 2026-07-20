CREATE TABLE IF NOT EXISTS artifact_idempotency_receipts (
  host_id TEXT NOT NULL REFERENCES hosts(id) ON DELETE CASCADE,
  idempotency_key TEXT NOT NULL,
  request_hash TEXT NOT NULL,
  artifact_id TEXT NOT NULL UNIQUE REFERENCES artifact_manifests(id) ON DELETE CASCADE,
  event_sequence INTEGER REFERENCES events(sequence) ON DELETE SET NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY(host_id, idempotency_key)
);
