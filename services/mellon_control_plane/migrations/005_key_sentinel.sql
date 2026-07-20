CREATE TABLE control_plane_key_sentinel (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  envelope_enc TEXT NOT NULL,
  created_at INTEGER NOT NULL
) STRICT;
