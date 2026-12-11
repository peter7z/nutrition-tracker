CREATE TABLE IF NOT EXISTS push_devices (
    environment TEXT NOT NULL CHECK(environment IN ('sandbox','production')),
    token TEXT NOT NULL,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    session_hash TEXT NOT NULL REFERENCES sessions(hash) ON DELETE CASCADE,
    last_revision INTEGER NOT NULL DEFAULT -1,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(environment,token)
);
CREATE INDEX IF NOT EXISTS push_devices_owner ON push_devices(user_id);
CREATE TABLE IF NOT EXISTS push_outbox (
    user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    revision INTEGER NOT NULL,
    lease_until INTEGER NOT NULL DEFAULT 0
);
