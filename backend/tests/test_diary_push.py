import os
import psycopg
import json
import uuid
from dataclasses import replace
import httpx
import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives import serialization
from fastapi.testclient import TestClient
from app.main import create_app
from app.config import Settings
from tests.test_backend import operation, sync
from tests.test_plugin import connect, tool, food

TOKEN = 'ab' * 32


@pytest.fixture(params=['sqlite'] + (['postgres'] if os.getenv('TEST_POSTGRES_URL') else []))
def context(tmp_path, request):
    database = str(tmp_path / 'push.sqlite')
    if request.param == 'postgres':
        database = os.environ['TEST_POSTGRES_URL']
        with psycopg.connect(database, autocommit=True) as db:
            db.execute('DROP SCHEMA public CASCADE')
            db.execute('CREATE SCHEMA public')
    app = create_app(Settings(database=database, environment='test', auth_per_minute=100))
    with TestClient(app, base_url='http://localhost:8000') as client:
        session = client.post('/v1/auth/signup', json={'email': 'push@example.com', 'password': 'long synthetic password'}).json()
        headers = {'Authorization': 'Bearer ' + session['token']}
        yield client, app, session, headers


def register(client, headers, token=TOKEN):
    return client.put('/v1/push/device', headers=headers, json={'token': token, 'environment': 'sandbox'})


def enable(app, sender):
    push = app.state.diary_push
    push.settings = replace(push.settings, apns_team_id='TESTTEAMID', apns_key_id='TESTKEY123', apns_private_key='test')
    push.send = sender
    return push


def test_committed_change_pushes_once_and_replay_does_not(context):
    client, app, session, headers = context
    assert register(client, headers).json() == {'registered': True, 'push_enabled': False}
    sent = []
    def sender(_, device):
        with app.state.store.connect() as db:
            # Opening a separate connection proves the write committed before delivery.
            assert db.execute('SELECT revision FROM users WHERE id=?', (session['user_id'],)).fetchone()['revision'] == 1
            assert db.execute("SELECT COUNT(*) AS n FROM records WHERE kind='entry'").fetchone()['n'] == 1
        sent.append(device['token'])
        return 'sent'
    enable(app, sender)
    request_id = str(uuid.uuid4()); op = operation()
    assert sync(client, headers, [op], request_id=request_id).status_code == 200
    assert sent == [TOKEN]
    assert sync(client, headers, [op], request_id=request_id).status_code == 200
    assert sent == [TOKEN]
    with app.state.store.connect() as db:
        assert db.execute('SELECT COUNT(*) AS n FROM push_outbox').fetchone()['n'] == 0


def test_failed_transaction_has_no_push_or_pending_revision(context):
    client, app, _, headers = context
    register(client, headers)
    sent = []
    enable(app, lambda _, device: sent.append(device) or 'sent')
    assert sync(client, headers, [operation()], revision=100).status_code == 409
    # The first valid operation is also rolled back if a later operation fails.
    assert sync(client, headers, [operation(), operation(version=99)]).status_code == 409
    assert sent == []
    with app.state.store.connect() as db:
        assert db.execute('SELECT COUNT(*) AS n FROM push_outbox').fetchone()['n'] == 0


def test_apns_failure_preserves_receipt_and_retries_latest_revision(context):
    client, app, _, headers = context
    register(client, headers)
    push = enable(app, lambda *_: 'retry')
    assert sync(client, headers, [operation()]).status_code == 200
    assert sync(client, headers, [operation()], revision=1).status_code == 200
    with app.state.store.connect() as db:
        assert db.execute('SELECT revision FROM push_outbox').fetchone()['revision'] == 2
    sent = []
    push.send = lambda _, device: sent.append(device['token']) or 'sent'
    assert client.get('/v1/state', headers=headers).status_code == 200
    assert sent == [TOKEN]
    with app.state.store.connect() as db:
        assert db.execute('SELECT COUNT(*) AS n FROM push_outbox').fetchone()['n'] == 0


def test_ownership_switch_logout_token_rotation_and_invalid_tokens(context):
    client, app, first, headers = context
    register(client, headers)
    assert register(client, headers, 'cd' * 32).status_code == 200
    with app.state.store.connect() as db:
        assert db.execute('SELECT COUNT(*) AS n FROM push_devices').fetchone()['n'] == 1
    second = client.post('/v1/auth/signup', json={'email': 'other@example.com', 'password': 'another long password'}).json()
    other = {'Authorization': 'Bearer ' + second['token']}
    register(client, other, 'cd' * 32)
    client.request('DELETE', '/v1/push/device', headers=headers, json={'token': 'cd' * 32, 'environment': 'sandbox'})
    client.post('/v1/auth/logout', headers=headers)
    sent = []
    enable(app, lambda _, device: sent.append(device['user_id']) or 'invalid')
    assert sync(client, other, [operation()]).status_code == 200
    assert sent == [second['user_id']]
    with app.state.store.connect() as db:
        assert db.execute('SELECT COUNT(*) AS n FROM push_devices').fetchone()['n'] == 0
    assert register(client, other).status_code == 200
    client.post('/v1/auth/logout', headers=other)
    with app.state.store.connect() as db:
        assert db.execute('SELECT COUNT(*) AS n FROM push_devices').fetchone()['n'] == 0


def test_registration_rejects_untrusted_tokens_and_requires_session(context):
    client, _, _, headers = context
    assert register(client, {}).status_code == 401
    for token in ('../other', 'a' * 33, 'b' * 514):
        assert register(client, headers, token).status_code == 422
    assert client.put('/v1/push/device', headers=headers,
        json={'token': TOKEN, 'environment': 'https://attacker.example'}).status_code == 422


def test_apns_protocol_and_signed_provider_token_contain_no_diary(context):
    _, app, _, _ = context
    key = ec.generate_private_key(ec.SECP256R1())
    pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()).decode()
    push = app.state.diary_push
    push.settings = replace(push.settings, apns_team_id='TESTTEAMID', apns_key_id='TESTKEY123', apns_private_key=pem)
    def handle(request):
        assert request.url.host == 'api.sandbox.push.apple.com'
        assert request.headers['apns-push-type'] == 'background'
        assert request.headers['apns-priority'] == '5'
        assert request.headers['apns-topic'] == 'com.pedrozunino.bocado'
        assert request.headers['apns-collapse-id'] == 'diary-changed'
        assert json.loads(request.content) == {'aps': {'content-available': 1}, 'bocado': {'event': 'diary-changed'}}
        encoded = request.headers['authorization'].split(' ')[1]
        assert jwt.get_unverified_header(encoded)['kid'] == 'TESTKEY123'
        assert jwt.decode(encoded, key.public_key(), algorithms=['ES256'])['iss'] == 'TESTTEAMID'
        return httpx.Response(200)
    with httpx.Client(transport=httpx.MockTransport(handle)) as client:
        assert push.send(client, {'environment': 'sandbox', 'token': TOKEN}) == 'sent'


def test_mcp_food_write_uses_same_committed_push_path(context):
    client, app, _, _ = context
    token, _, _ = connect(client)
    session = client.post('/v1/auth/login', json={'email': 'plugin@example.com', 'password': 'synthetic plugin password'}).json()
    headers = {'Authorization': 'Bearer ' + session['token']}
    register(client, headers)
    sent = []
    enable(app, lambda _, device: sent.append(device['user_id']) or 'sent')
    args = {'operation_id': str(uuid.uuid4()), 'base_revision': 0, 'consumption_text': 'Comí una banana', 'food': food()}
    assert tool(client, token['access_token'], 'record_food', args)['structuredContent']['saved'] is True
    assert sent == [session['user_id']]
    assert tool(client, token['access_token'], 'record_food', args)['structuredContent']['saved'] is True
    assert sent == [session['user_id']]


def test_postgres_push_tables_are_private_to_backend(context):
    _, app, _, _ = context
    if not app.state.store.postgres:
        pytest.skip('PostgreSQL RLS only')
    with app.state.store.connect() as db:
        rows = list(db.execute("SELECT c.relname,c.relrowsecurity FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
            "WHERE n.nspname='public' AND c.relname IN ('push_devices','push_outbox')"))
        assert len(rows) == 2 and all(row['relrowsecurity'] for row in rows)
        assert db.execute("SELECT COUNT(*) AS n FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) a "
            "WHERE c.relname IN ('push_devices','push_outbox') AND a.grantee=0").fetchone()['n'] == 0
