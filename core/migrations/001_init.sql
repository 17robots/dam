PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;

CREATE TABLE IF NOT EXISTS state_lock (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  holder TEXT NOT NULL,
  acquired_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS resources (
  address TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  provider TEXT NOT NULL,
  provider_id TEXT NOT NULL,
  props_dcf TEXT NOT NULL,
  props_hash TEXT NOT NULL,
  outputs_dcf TEXT NOT NULL,
  status TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS outputs (
  name TEXT PRIMARY KEY,
  value_dcf TEXT NOT NULL,
  sensitive INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS runs (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  stack_name TEXT NOT NULL,
  action TEXT NOT NULL,
  summary TEXT NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_runs_stack_name ON runs(stack_name);

CREATE TABLE IF NOT EXISTS secrets (
  name TEXT PRIMARY KEY,
  ciphertext TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS state_snapshots (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  stack_name TEXT NOT NULL,
  reason TEXT NOT NULL,
  resource_count INTEGER NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS snapshot_resources (
  snapshot_id INTEGER NOT NULL,
  address TEXT NOT NULL,
  kind TEXT NOT NULL,
  provider TEXT NOT NULL,
  provider_id TEXT NOT NULL,
  props_dcf TEXT NOT NULL,
  props_hash TEXT NOT NULL,
  outputs_dcf TEXT NOT NULL,
  status TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (snapshot_id, address)
);

CREATE TABLE IF NOT EXISTS snapshot_outputs (
  snapshot_id INTEGER NOT NULL,
  name TEXT NOT NULL,
  value_dcf TEXT NOT NULL,
  sensitive INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (snapshot_id, name)
);
