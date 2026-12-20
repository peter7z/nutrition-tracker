import logging
import hashlib
import json
import pathlib
import os
import sqlite3
import psycopg
from psycopg.rows import dict_row
from .db_metrics import active_db_metrics

INTEGRITY_ERRORS = (sqlite3.IntegrityError, psycopg.IntegrityError)

class Record(dict):
    def __getitem__(self, key):
        return list(self.values())[key] if isinstance(key, int) else super().__getitem__(key)

def record_row(cursor):
    factory = dict_row(cursor)
    return lambda values: Record(factory(values))

class PostgresConnection:
    def __init__(self, connection):
        self.connection = connection

    def execute(self, query, parameters=()):
        if query == "BEGIN IMMEDIATE":
            query = "SELECT 1"
        metrics = active_db_metrics.get()
        if metrics is not None:
            metrics.queries += 1
        cursor = self.connection.execute(query.replace("?", "%s").replace("MAX(0,amount-", "GREATEST(0,amount-"), parameters)
        if metrics is not None and cursor.pgresult is not None:
            metrics.add_result(cursor.pgresult)
        return cursor

from contextlib import contextmanager

class Store:
    def __init__(self, path):
        self.on_change = None
        self.path = path
        self.postgres = path.startswith(('postgres://', 'postgresql://'))
        if self.postgres:
            with self.connect() as db:
                db.execute('CREATE TABLE IF NOT EXISTS migrations(version INTEGER PRIMARY KEY)')
                for version, name in ((1, '001_initial.sql'), (2, '002_global_spend.sql'), (3, '003_plugin_oauth.sql'), (4, '004_apple_identity.sql'), (5, '005_health_weights.sql'), (6, '006_diary_push.sql'), (7, '007_widget_push.sql')):
                    if not db.execute('SELECT 1 FROM migrations WHERE version=?', (version,)).fetchone():
                        script = (pathlib.Path(__file__).parent.parent / 'migrations/postgres' / name).read_text()
                        db.connection.execute(script)
                        db.execute('INSERT INTO migrations VALUES(?)', (version,))
            return
        pathlib.Path(path).parent.mkdir(mode=0o700,parents=True,exist_ok=True)
        with self.connect() as db:
            db.execute('CREATE TABLE IF NOT EXISTS migrations(version INTEGER PRIMARY KEY)')
            if not db.execute('SELECT 1 FROM migrations WHERE version=1').fetchone():
                db.executescript((pathlib.Path(__file__).parent.parent / 'migrations/001_initial.sql').read_text())
                db.execute('INSERT INTO migrations VALUES(1)')
            if not db.execute('SELECT 1 FROM migrations WHERE version=2').fetchone():
                db.executescript((pathlib.Path(__file__).parent.parent / 'migrations/002_global_spend.sql').read_text())
                db.execute('INSERT INTO migrations VALUES(2)')
            if not db.execute('SELECT 1 FROM migrations WHERE version=3').fetchone():
                db.executescript((pathlib.Path(__file__).parent.parent / 'migrations/003_plugin_oauth.sql').read_text())
                db.execute('INSERT INTO migrations VALUES(3)')
            if not db.execute('SELECT 1 FROM migrations WHERE version=4').fetchone():
                db.executescript((pathlib.Path(__file__).parent.parent / 'migrations/004_apple_identity.sql').read_text())
                db.execute('INSERT INTO migrations VALUES(4)')
            if not db.execute('SELECT 1 FROM migrations WHERE version=5').fetchone():
                db.executescript((pathlib.Path(__file__).parent.parent / 'migrations/005_health_weights.sql').read_text())
                db.execute('INSERT INTO migrations VALUES(5)')
            if not db.execute('SELECT 1 FROM migrations WHERE version=6').fetchone():
                db.executescript((pathlib.Path(__file__).parent.parent / 'migrations/006_diary_push.sql').read_text())
                db.execute('INSERT INTO migrations VALUES(6)')
            if not db.execute('SELECT 1 FROM migrations WHERE version=7').fetchone():
                db.executescript((pathlib.Path(__file__).parent.parent / 'migrations/007_widget_push.sql').read_text())
                db.execute('INSERT INTO migrations VALUES(7)')
        os.chmod(path,0o600)

    @contextmanager
    def connect(self, notify=None):
        changed = False
        with self._transaction() as db:
            before = db.execute('SELECT revision FROM users WHERE id=?', (notify,)).fetchone() if notify else None
            yield db
            after = db.execute('SELECT revision FROM users WHERE id=?', (notify,)).fetchone() if before else None
            if before and after and after['revision'] > before['revision']:
                # Enqueue in the same transaction as the data. Never notify for a
                # rollback, an idempotent replay, or an unchanged revision.
                db.execute('INSERT INTO push_outbox(user_id,revision) VALUES(?,?) '
                    'ON CONFLICT(user_id) DO UPDATE SET revision=excluded.revision', (notify, after['revision']))
                changed = True
        if changed and self.on_change:
            try: self.on_change(notify)
            except Exception:
                # A push failure must never turn a committed food log into an
                # apparent failure. The pending revision remains for retry.
                logging.getLogger('nutrition.push').warning('Push delivery deferred after committed change')

    @contextmanager
    def _transaction(self):
        if self.postgres:
            with psycopg.connect(self.path, row_factory=record_row, connect_timeout=10) as connection:
                # Preserve SQLite's serialized write semantics for revisions, idempotency
                # and global budget reservations. Released on commit or rollback.
                metrics = active_db_metrics.get()
                if metrics is not None:
                    metrics.transactions += 1
                db = PostgresConnection(connection)
                db.execute('SELECT pg_advisory_xact_lock(727410001)')
                yield db
            return
        db = sqlite3.connect(self.path, timeout=10)
        db.row_factory = sqlite3.Row
        db.execute('PRAGMA foreign_keys=ON')
        db.execute('PRAGMA secure_delete=ON')
        try:
            yield db
            db.commit()
        except BaseException:
            db.rollback()
            raise
        finally:
            db.close()

def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), allow_nan=False)

def digest(value):
    return hashlib.sha256(canonical(value).encode()).hexdigest()

def state(db, owner, *, include_messages=True):
    revision = db.execute('SELECT revision FROM users WHERE id=?', (owner,)).fetchone()['revision']
    records=[]
    for row in db.execute('SELECT id,kind,version,payload FROM records WHERE user_id=? AND deleted=0 ORDER BY id',(owner,)):
        payload=json.loads(row['payload'])
        if row['kind']=='day':
            payload.pop('isClosed',None); payload.pop('status',None)
        elif row['kind']=='historical' and 'isClosed' in payload:
            payload['isComplete']=payload.pop('isClosed')
        records.append(dict(id=row['id'],kind=row['kind'],version=row['version'],payload=payload))
    from .health_weights import weight_records
    records.extend(weight_records(db,owner))
    result = dict(revision=revision, records=records)
    if not include_messages:
        return result
    result['messages'] = [dict(id=r['id'],request_id=r['request_id'],role=r['role'],content=r['content'],day=r['day'],created_at=r['created_at'],proposals=json.loads(r['proposals'])) for r in db.execute('SELECT * FROM messages WHERE user_id=? ORDER BY created_at,id',(owner,))]
    return result
