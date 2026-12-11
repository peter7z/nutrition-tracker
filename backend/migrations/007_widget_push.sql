CREATE TABLE push_devices_v2 (
    environment TEXT NOT NULL CHECK(environment IN ('sandbox','production')),
    token TEXT NOT NULL,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    session_hash TEXT NOT NULL REFERENCES sessions(hash) ON DELETE CASCADE,
    last_revision INTEGER NOT NULL DEFAULT -1,
    updated_at TEXT NOT NULL,
    kind TEXT NOT NULL DEFAULT 'app' CHECK(kind IN ('app','widgets')),
    PRIMARY KEY(environment,token,kind)
);
INSERT INTO push_devices_v2(environment,token,user_id,session_hash,last_revision,updated_at)
    SELECT environment,token,user_id,session_hash,last_revision,updated_at FROM push_devices;
DROP TABLE push_devices;
ALTER TABLE push_devices_v2 RENAME TO push_devices;
CREATE INDEX push_devices_owner ON push_devices(user_id);
CREATE TABLE widget_credentials (
    hash TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    session_hash TEXT NOT NULL UNIQUE REFERENCES sessions(hash) ON DELETE CASCADE,
    expires_at TEXT NOT NULL,
    last_fetch_at TEXT,
    last_revision INTEGER
);
