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
-- These registrations are private to the authenticated backend, never the Data API.
ALTER TABLE push_devices ENABLE ROW LEVEL SECURITY;
ALTER TABLE push_outbox ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON push_devices, push_outbox FROM PUBLIC;
DO $$ BEGIN
  IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='anon') THEN REVOKE ALL ON push_devices, push_outbox FROM anon; END IF;
  IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN REVOKE ALL ON push_devices, push_outbox FROM authenticated; END IF;
END $$;
