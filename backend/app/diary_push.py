"""Silent APNs invalidations, committed revisions and account-scoped device registrations."""
import hashlib
import logging
import time
from datetime import datetime, timezone
import secrets
from typing import Literal
import httpx
import jwt
from fastapi import Depends, Request, HTTPException
from pydantic import BaseModel, ConfigDict, Field, field_validator

logger = logging.getLogger('nutrition.push')


def stamp():
    return datetime.now(timezone.utc).isoformat()


class PushDeviceInput(BaseModel):
    model_config = ConfigDict(extra='forbid')
    token: str = Field(min_length=32, max_length=512, pattern=r'^[a-fA-F0-9]+$')
    environment: Literal['sandbox', 'production']

    @field_validator('token')
    @classmethod
    def token_bytes(cls, value):
        if len(value) % 2: raise ValueError('Invalid token')
        return value.lower()


class DiaryPush:
    def __init__(self, store, settings):
        self.store, self.settings = store, settings
        self._jwt = None
        self._jwt_time = 0

    @property
    def enabled(self):
        return all((self.settings.apns_team_id, self.settings.apns_key_id, self.settings.apns_private_key))

    def register(self, owner, session_hash, body, kind):
        with self.store.connect() as db:
            # Recheck under the write transaction; logout must not leave a usable registration.
            session = db.execute('SELECT 1 FROM sessions WHERE hash=? AND user_id=? AND expires_at>?',
                (session_hash, owner, stamp())).fetchone()
            if not session: raise HTTPException(status_code=401, detail='invalid_session')
            db.execute('DELETE FROM push_devices WHERE user_id=? AND session_hash IN '
                '(SELECT hash FROM sessions WHERE expires_at<=?)', (owner, stamp()))
            db.execute('DELETE FROM push_devices WHERE user_id=? AND session_hash=? AND environment=? AND kind=? AND token<>?',
                (owner, session_hash, body.environment, kind, body.token))
            existing = db.execute('SELECT user_id,session_hash FROM push_devices WHERE environment=? AND token=? AND kind=?',
                (body.environment, body.token, kind)).fetchone()
            count = db.execute('SELECT COUNT(*) AS count FROM push_devices WHERE user_id=? AND kind=?', (owner, kind)).fetchone()['count']
            if count >= 5 and (not existing or existing['user_id'] != owner):
                raise HTTPException(status_code=409, detail='push_device_limit')
            if existing and existing['user_id'] == owner and existing['session_hash'] == session_hash:
                db.execute('UPDATE push_devices SET updated_at=? WHERE environment=? AND token=? AND kind=?',
                    (stamp(), body.environment, body.token, kind))
            else:
                # A token identifies one installation. Account switching atomically
                # transfers the registration; revoking the old session cannot remove it.
                db.execute('INSERT INTO push_devices(environment,token,user_id,session_hash,updated_at,kind) VALUES(?,?,?,?,?,?) '
                    'ON CONFLICT(environment,token,kind) DO UPDATE SET user_id=excluded.user_id,session_hash=excluded.session_hash,'
                    'last_revision=-1,updated_at=excluded.updated_at,kind=excluded.kind',
                    (body.environment, body.token, owner, session_hash, stamp(), kind))

    def provider_token(self):
        now = int(time.time())
        if self._jwt is None or now - self._jwt_time >= 20 * 60:
            self._jwt = jwt.encode({'iss': self.settings.apns_team_id, 'iat': now},
                self.settings.apns_private_key.replace('\\n', '\n'), algorithm='ES256',
                headers={'kid': self.settings.apns_key_id})
            self._jwt_time = now
        return self._jwt

    def send(self, client, device):
        host = 'api.sandbox.push.apple.com' if device['environment'] == 'sandbox' else 'api.push.apple.com'
        widgets = device.get('kind') == 'widgets'
        response = client.post(f"https://{host}/3/device/{device['token']}",
            headers={'authorization': 'bearer ' + self.provider_token(),
                'apns-topic': self.settings.apns_topic + ('.push-type.widgets' if widgets else ''),
                'apns-push-type': 'widgets' if widgets else 'background',
                'apns-priority': '10' if widgets else '5',
                'apns-collapse-id': 'widget-diary-changed' if widgets else 'diary-changed',
                'apns-expiration': str(int(time.time()) + 3600)},
            # Only an invalidation; nutrition and credentials stay out of APNs.
            json={'aps': {'content-changed': True}} if widgets else
                {'aps': {'content-available': 1}, 'bocado': {'event': 'diary-changed'}})
        if response.status_code == 200: return 'sent'
        try: reason = response.json().get('reason', '')
        except (ValueError, AttributeError): reason = ''
        if response.status_code == 410 or (response.status_code == 400 and reason in ('BadDeviceToken', 'DeviceTokenNotForTopic')):
            return 'invalid'
        if reason == 'ExpiredProviderToken': self._jwt = None
        # Do not log request URLs (device tokens) or response bodies.
        logger.warning('APNs delivery deferred (HTTP %s)', response.status_code)
        return 'retry'

    def deliver(self, owner):
        if not self.enabled: return
        # A second pass handles a newer committed revision arriving during a send.
        try:
            for _ in range(2):
                if not self._deliver_once(owner): break
        except Exception:
            logger.warning('APNs delivery deferred')

    def _deliver_once(self, owner):
        now = int(time.time())
        with self.store.connect() as db:
            pending = db.execute('SELECT revision,lease_until FROM push_outbox WHERE user_id=?', (owner,)).fetchone()
            if not pending or pending['lease_until'] > now: return False
            revision = pending['revision']
            db.execute('UPDATE push_outbox SET lease_until=? WHERE user_id=?', (now + 60, owner))
            devices = [dict(row) for row in db.execute(
                'SELECT d.* FROM push_devices d JOIN sessions s ON s.hash=d.session_hash '
                'WHERE d.user_id=? AND s.user_id=? AND s.expires_at>? AND d.last_revision<?',
                (owner, owner, stamp(), revision))]
        try:
            with httpx.Client(http2=True, timeout=httpx.Timeout(2.0)) as client:
                for device in devices:
                    try: result = self.send(client, device)
                    except Exception:
                        # Authentication/transport failures never affect a committed write.
                        logger.warning('APNs delivery deferred')
                        result = 'retry'
                    if result == 'retry': continue
                    with self.store.connect() as db:
                        # Ownership or session may have changed while APNs was in flight.
                        match = (device['environment'], device['token'], owner, device['session_hash'], device['kind'])
                        if result == 'invalid':
                            db.execute('DELETE FROM push_devices WHERE environment=? AND token=? AND user_id=? AND session_hash=? AND kind=?', match)
                        else:
                            db.execute('UPDATE push_devices SET last_revision=CASE WHEN last_revision<? THEN ? ELSE last_revision END '
                                'WHERE environment=? AND token=? AND user_id=? AND session_hash=? AND kind=?', (revision, revision, *match))
        finally:
            with self.store.connect() as db:
                waiting = db.execute('SELECT 1 FROM push_devices d JOIN sessions s ON s.hash=d.session_hash '
                    'WHERE d.user_id=? AND s.user_id=? AND s.expires_at>? AND d.last_revision<?',
                    (owner, owner, stamp(), revision)).fetchone()
                if not waiting:
                    db.execute('DELETE FROM push_outbox WHERE user_id=? AND revision=?', (owner, revision))
                db.execute('UPDATE push_outbox SET lease_until=0 WHERE user_id=?', (owner,))
                pending = db.execute('SELECT revision FROM push_outbox WHERE user_id=?', (owner,)).fetchone()
        return pending is not None and pending['revision'] > revision


def install_diary_push(app, store, settings, identity):
    push = DiaryPush(store, settings)
    app.state.diary_push = push

    def authenticated(request: Request):
        return identity(request)

    def widget_identity(request: Request):
        bearer = request.headers.get('authorization', '')
        if not bearer.startswith('Bearer ') or len(bearer) > 1000:
            raise HTTPException(status_code=401, detail='widget_authentication_required')
        hashed = hashlib.sha256(bearer[7:].encode()).hexdigest()
        with store.connect() as db:
            row = db.execute('SELECT w.hash,w.user_id,w.session_hash FROM widget_credentials w '
                'JOIN sessions s ON s.hash=w.session_hash AND s.user_id=w.user_id '
                'WHERE w.hash=? AND w.expires_at>? AND s.expires_at>?', (hashed, stamp(), stamp())).fetchone()
        if not row: raise HTTPException(status_code=401, detail='invalid_widget_session')
        return dict(row)

    @app.post('/v1/widget/session')
    def widget_session(request: Request, owner=Depends(authenticated)):
        session_hash = hashlib.sha256(request.headers['authorization'][7:].encode()).hexdigest()
        token = secrets.token_urlsafe(48)
        with store.connect() as db:
            session = db.execute('SELECT expires_at FROM sessions WHERE hash=? AND user_id=? AND expires_at>?',
                (session_hash, owner, stamp())).fetchone()
            if not session: raise HTTPException(status_code=401, detail='invalid_session')
            db.execute('DELETE FROM widget_credentials WHERE session_hash=?', (session_hash,))
            db.execute('INSERT INTO widget_credentials(hash,user_id,session_hash,expires_at) VALUES(?,?,?,?)',
                (hashlib.sha256(token.encode()).hexdigest(), owner, session_hash, session['expires_at']))
        return {'token': token, 'user_id': owner, 'expires_at': session['expires_at']}

    @app.put('/v1/widget/push')
    def register_widget(body: PushDeviceInput, owner=Depends(widget_identity)):
        push.register(owner['user_id'], owner['session_hash'], body, kind='widgets')
        push.deliver(owner['user_id'])
        return {'registered': True, 'push_enabled': push.enabled}

    @app.delete('/v1/widget/push')
    def unregister_widget(body: PushDeviceInput, owner=Depends(widget_identity)):
        with store.connect() as db:
            db.execute('DELETE FROM push_devices WHERE environment=? AND token=? AND user_id=? AND session_hash=? AND kind=?',
                (body.environment, body.token, owner['user_id'], owner['session_hash'], 'widgets'))
        return {'ok': True}

    @app.get('/v1/widget/today')
    def widget_today(owner=Depends(widget_identity)):
        from .widget_day import widget_day
        with store.connect() as db:
            result = widget_day(db, owner['user_id'])
            db.execute('UPDATE widget_credentials SET last_fetch_at=?,last_revision=? WHERE hash=?',
                (stamp(), result['snapshot']['serverRevision'], owner['hash']))
        return result

    @app.put('/v1/push/device')
    def register(body: PushDeviceInput, request: Request, owner=Depends(authenticated)):
        session_hash = hashlib.sha256(request.headers['authorization'][7:].encode()).hexdigest()
        push.register(owner, session_hash, body, kind="app")
        push.deliver(owner)
        return {'registered': True, 'push_enabled': push.enabled}

    @app.delete('/v1/push/device')
    def unregister(body: PushDeviceInput, request: Request, owner=Depends(authenticated)):
        session_hash = hashlib.sha256(request.headers['authorization'][7:].encode()).hexdigest()
        with store.connect() as db:
            db.execute('DELETE FROM push_devices WHERE environment=? AND token=? AND user_id=? AND session_hash=? AND kind=?',
                (body.environment, body.token, owner, session_hash, "app"))
        return {'ok': True}

    return push
