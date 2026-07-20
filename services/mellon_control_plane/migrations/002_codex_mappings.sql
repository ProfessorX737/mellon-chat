ALTER TABLE threads ADD COLUMN codex_thread_id TEXT;
ALTER TABLE turns ADD COLUMN codex_turn_id TEXT;
ALTER TABLE turns ADD COLUMN started_at INTEGER;

CREATE UNIQUE INDEX threads_host_codex_thread_idx
  ON threads(host_id, codex_thread_id)
  WHERE codex_thread_id IS NOT NULL;

CREATE UNIQUE INDEX turns_host_codex_turn_idx
  ON turns(host_id, codex_turn_id)
  WHERE codex_turn_id IS NOT NULL;
