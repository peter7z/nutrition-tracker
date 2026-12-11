"""Minimal, current-day, read-only response for the independently refreshing widget."""
import json
from datetime import datetime, timezone, timedelta
from zoneinfo import ZoneInfo
from .nutrition import context_for


def widget_day(db, owner, now=None):
    now = now or datetime.now(timezone.utc)
    profile = db.execute("SELECT payload FROM records WHERE user_id=? AND kind='profile' AND deleted=0", (owner,)).fetchone()
    profile = json.loads(profile['payload']) if profile else {}
    try: zone = ZoneInfo(profile.get('timeZoneIdentifier', 'America/Montevideo'))
    except (ValueError, KeyError): zone = ZoneInfo('America/Montevideo')
    start = now.astimezone(zone).replace(hour=0, minute=0, second=0, microsecond=0)
    end = start + timedelta(days=1)
    day = start.date().isoformat()
    context, records = context_for(db, owner, day)
    summaries = next((r['payload'].get('summaries', []) for r in records
        if r['kind'] == 'day' and r['payload'].get('id') == day), [])
    goals = context['goals']
    if summaries:
        goal_id = summaries[-1].get('goalVersionID')
        goals = next((r['payload'] for r in records if r['kind'] == 'goal'
            and str(r['id']).lower() == str(goal_id).lower()), None) if goal_id else None
    targets = (goals.get('goals', goals.get('targets', goals.get('nutrition', goals))) or {}) if goals else {}
    local_health = context['intake_selection'] == 'health' or bool(summaries and summaries[-1].get('intakeSource') == 'health')
    empty = not context['entries'] and context['historical_summary'] is None and not context['needs_reconciliation'] and not local_health
    values = context['known_totals']
    if local_health: values = {}
    def iso(date): return date.astimezone(timezone.utc).isoformat().replace('+00:00', 'Z')
    snapshot = dict(dayStart=iso(start), dayEnd=iso(end), updatedAt=iso(now),
        hasConflict=context['needs_reconciliation'] and not local_health,
        ownerID=owner.lower(), serverRevision=db.execute('SELECT revision FROM users WHERE id=?', (owner,)).fetchone()['revision'],
        source='health' if local_health else context['intake_selection'])
    for key in ('energy', 'protein', 'carbohydrates', 'fat'):
        snapshot[key] = 0 if empty else values.get(key)
        snapshot[key+'Goal'] = targets.get(key)
    return {'snapshot': snapshot, 'requiresLocalHealth': local_health}
