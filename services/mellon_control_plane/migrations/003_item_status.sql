ALTER TABLE items
  ADD COLUMN status TEXT NOT NULL DEFAULT 'completed'
  CHECK (status IN ('running', 'completed', 'failed'));
