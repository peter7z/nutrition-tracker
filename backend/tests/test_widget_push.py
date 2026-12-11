import hashlib
import json
import uuid
from datetime import datetime, timezone
from pathlib import Path
import httpx
import pytest
from app.store import Store
from app.widget_day import widget_day
from tests.test_backend import operation, sync, draft
from tests.test_diary_push import context, register, enable, TOKEN


def credential(client, headers):
    response = client.post('/v1/widget/session', headers=headers)
    assert response.status_code == 200
    return response.json(), {'Authorization': 'Bearer ' + response.json()['token']}


def test_widget_can_read_today_and_register_push_but_cannot_read_or_write_full_diary(context):
    client, app, session, headers = context
    _, widget = credential(client, headers)
    result = client.get('/v1/widget/today', headers=widget)
    assert result.status_code == 200
    data = result.json()
    assert set(data) == {'snapshot', 'requiresLocalHealth'}
    assert data['snapshot']['ownerID'] == session['user_id']
    assert data['snapshot']['energy'] == 0
    assert 'entries' not in json.dumps(data)
    assert client.get('/v1/state', headers=widget).status_code == 401
    assert client.post('/v1/widget/session', headers=widget).status_code == 401
    assert register(client, widget).status_code == 401
    assert client.post('/v1/sync', headers=widget, json={}).status_code in (401, 422)
    assert client.get('/v1/widget/today', headers=headers).status_code == 401
    assert client.put('/v1/widget/push', headers=widget, json={'token': TOKEN, 'environment': 'sandbox'}).status_code == 200
    with app.state.store.connect() as db:
        row = db.execute('SELECT last_fetch_at,last_revision FROM widget_credentials').fetchone()
        assert row['last_fetch_at'] and row['last_revision'] == 0


def test_widget_credential_rotation_logout_and_account_isolation(context):
    client, app, session, headers = context
    _, widget = credential(client, headers)
    other = client.post('/v1/auth/signup', json={'email': 'widget-other@example.com', 'password': 'long synthetic password'}).json()
    _, other_widget = credential(client, {'Authorization': 'Bearer ' + other['token']})
    assert client.get('/v1/widget/today', headers=other_widget).json()['snapshot']['ownerID'] == other['user_id']
    _, replacement = credential(client, headers)
    assert client.get('/v1/widget/today', headers=widget).status_code == 401
    assert client.get('/v1/widget/today', headers=replacement).status_code == 200
    client.put('/v1/widget/push', headers=replacement, json={'token': TOKEN, 'environment': 'sandbox'})
    client.post('/v1/auth/logout', headers=headers)
    assert client.get('/v1/widget/today', headers=replacement).status_code == 401
    assert client.get('/v1/widget/today', headers=other_widget).status_code == 200
    with app.state.store.connect() as db:
        assert db.execute('SELECT COUNT(*) AS n FROM push_devices').fetchone()['n'] == 0


def test_app_and_native_widget_tokens_coexist_and_receive_committed_change(context):
    client, app, session, headers = context
    _, widget = credential(client, headers)
    register(client, headers)
    assert client.put('/v1/widget/push', headers=widget, json={'token': TOKEN, 'environment': 'sandbox'}).status_code == 200
    kinds = []
    enable(app, lambda _, device: kinds.append(device['kind']) or 'sent')
    assert sync(client, headers, [operation()]).status_code == 200
    assert sorted(kinds) == ['app', 'widgets']
    client.request('DELETE', '/v1/widget/push', headers=widget, json={'token': TOKEN, 'environment': 'sandbox'})
    with app.state.store.connect() as db:
        assert db.execute('SELECT kind FROM push_devices').fetchone()['kind'] == 'app'


def test_native_widget_apns_topic_type_and_payload(context):
    _, app, _, _ = context
    push = app.state.diary_push
    push.provider_token = lambda: 'provider-token'
    def handle(request):
        assert request.headers['apns-topic'] == 'com.pedrozunino.bocado.push-type.widgets'
        assert request.headers['apns-push-type'] == 'widgets'
        assert request.headers['apns-priority'] == '10'
        assert json.loads(request.content) == {'aps': {'content-changed': True}}
        return httpx.Response(200)
    with httpx.Client(transport=httpx.MockTransport(handle)) as transport:
        assert push.send(transport, {'environment': 'sandbox', 'token': TOKEN, 'kind': 'widgets'}) == 'sent'


def test_widget_day_matches_known_totals_captured_goals_and_local_day(context):
    client, app, session, headers = context
    goal_id = str(uuid.uuid4())
    goal = {'id': goal_id, 'effectiveDay': '2026-10-08', 'effectiveDate': '2026-10-08T00:00:00Z',
        'createdAt': '2026-10-08T00:00:00Z', 'goals': {'energy': 2000, 'protein': 150, 'carbohydrates': 215, 'fat': 60}}
    partial = draft(); partial['nutrition']['protein'] = None
    ops = [operation(), operation(payload={'draft': partial}), operation(kind='goal', id=goal_id, payload=goal)]
    assert sync(client, headers, ops).status_code == 200
    newer_id = str(uuid.uuid4())
    newer = goal | {'id': newer_id, 'createdAt': '2026-10-08T01:00:00Z', 'goals': goal['goals'] | {'energy': 3000}}
    assert sync(client, headers, [operation(kind='goal', id=newer_id, payload=newer)], revision=1).status_code == 200
    with app.state.store.connect() as db:
        result = widget_day(db, session['user_id'], now=datetime(2026, 10, 8, 18, tzinfo=timezone.utc))
    data = result['snapshot']
    assert data['energy'] == 267
    assert data['protein'] == pytest.approx(1.65)
    assert data['energyGoal'] == 2000
    assert data['dayStart'] == '2026-10-08T03:00:00Z'
    assert data['dayEnd'] == '2026-10-09T03:00:00Z'
    assert data['serverRevision'] == 2


def test_widget_health_selection_never_fabricates_server_health_totals(context):
    client, app, session, headers = context
    selection = operation(kind='resolution', payload={'dayID': '2026-10-08', 'selection': 'health'})
    assert sync(client, headers, [operation(), selection]).status_code == 200
    with app.state.store.connect() as db:
        result = widget_day(db, session['user_id'], now=datetime(2026, 10, 8, 18, tzinfo=timezone.utc))
    assert result['requiresLocalHealth']
    assert result['snapshot']['energy'] is None
    assert result['snapshot']['source'] == 'health'


def test_widget_day_uses_profile_midnight_across_dst(context):
    client, app, session, headers = context
    assert sync(client, headers, [operation(kind='profile', payload={'timeZoneIdentifier': 'America/New_York'})]).status_code == 200
    with app.state.store.connect() as db:
        result = widget_day(db, session['user_id'], now=datetime(2026, 11, 1, 12, tzinfo=timezone.utc))['snapshot']
    start = datetime.fromisoformat(result['dayStart'].replace('Z', '+00:00'))
    end = datetime.fromisoformat(result['dayEnd'].replace('Z', '+00:00'))
    assert (end - start).total_seconds() == 25 * 3600


def test_migration_preserves_already_registered_app_devices(context):
    _, app, session, _ = context
    store = app.state.store
    with store.connect() as db:
        db.execute('DROP TABLE widget_credentials')
        db.execute('DROP TABLE push_devices')
        script = (Path(__file__).parent.parent / 'migrations' / ('postgres' if store.postgres else '') / '006_diary_push.sql').read_text()
        if store.postgres: db.connection.execute(script)
        else: db.executescript(script)
        db.execute('INSERT INTO push_devices VALUES(?,?,?,?,?,?)', ('sandbox', TOKEN, session['user_id'],
            hashlib.sha256(session['token'].encode()).hexdigest(), 42, '2026-12-11T00:00:00Z'))
        db.execute('DELETE FROM migrations WHERE version=7')
    upgraded = Store(store.path)
    with upgraded.connect() as db:
        row = db.execute('SELECT kind,last_revision,token FROM push_devices').fetchone()
    assert row['kind'] == 'app' and row['last_revision'] == 42 and row['token'] == TOKEN
