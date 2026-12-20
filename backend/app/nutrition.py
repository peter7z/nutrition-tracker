import json
import math
from uuid import UUID
from datetime import date, datetime, timedelta
from collections import defaultdict
from zoneinfo import ZoneInfo
from pydantic import ValidationError
from .store import PostgresConnection
from .models import EntryDraft,Product,Recipe,Profile,Weight,Activity,Historical,Resolution

MICRONUTRIENTS=(
    'vitaminA','thiamin','riboflavin','niacin','pantothenicAcid','vitaminB6','biotin','vitaminB12',
    'vitaminC','vitaminD','vitaminE','vitaminK','folate','calcium','chloride','iron','magnesium',
    'phosphorus','potassium','sodium','zinc','chromium','copper','iodine','manganese','molybdenum','selenium',
)
NUTRIENTS=('energy','protein','carbohydrates','fat','saturatedFat','fiber',*MICRONUTRIENTS)
NUTRIENT_UNITS={
    'energy':'kcal','protein':'g','carbohydrates':'g','fat':'g','saturatedFat':'g','fiber':'g',
    'vitaminA':'mcg','thiamin':'mg','riboflavin':'mg','niacin':'mg','pantothenicAcid':'mg',
    'vitaminB6':'mg','biotin':'mcg','vitaminB12':'mcg','vitaminC':'mg','vitaminD':'mcg',
    'vitaminE':'mg','vitaminK':'mcg','folate':'mcg','calcium':'mg','chloride':'mg','iron':'mg',
    'magnesium':'mg','phosphorus':'mg','potassium':'mg','sodium':'mg','zinc':'mg','chromium':'mcg',
    'copper':'mg','iodine':'mcg','manganese':'mg','molybdenum':'mcg','selenium':'mcg',
}

def safe_payload(payload):
    def walk(v):
        if isinstance(v,float) and not math.isfinite(v): raise ValueError('nonfinite number')
        if isinstance(v,dict):
            for k,n in v.items():
                if k.lower().startswith(('health','applehealth')) or 'deviceidentifier' in k.lower(): raise ValueError('health data forbidden')
                if k.lower()=='source' and str(n).lower() in ('health','healthkit','applehealth'): raise ValueError('health data forbidden')
                walk(n)
        if isinstance(v,list):
            for n in v: walk(n)
    walk(payload)
    if len(json.dumps(payload))>100000: raise ValueError('payload too large')
    if str(payload.get('source','')).lower() in ('health','healthkit','applehealth'): raise ValueError('health data forbidden')

def validate_payload(kind,payload,identifier):
    safe_payload(payload)
    if kind=='entry':
        draft=EntryDraft.model_validate(payload.get('draft',payload))
        if str(UUID(str(payload.get('id',identifier))))!=identifier: raise ValueError('entry identifier mismatch')
        return draft
    if kind in ('historical','resolution'):
        (Historical if kind=='historical' else Resolution).model_validate(payload)
    if kind in ('product','recipe','profile','weight','activity'):
        model={'product':Product,'recipe':Recipe,'profile':Profile,'weight':Weight,'activity':Activity}[kind]
        model.model_validate(payload)
        if kind!='profile' and str(UUID(str(payload['id'])))!=identifier: raise ValueError('identifier mismatch')
    if kind=='weight':
        n=payload.get('kilograms',payload.get('weightKg',payload.get('value')))
        if isinstance(n,bool) or not isinstance(n,(int,float)) or not 0<n<1000: raise ValueError('weight required')
    if kind=='activity':
        for key in ('durationMinutes','activeEnergy','activeCalories'):
            if key in payload and payload[key] is not None:
                n=payload[key]
                if isinstance(n,bool) or not isinstance(n,(int,float)) or not 0<=n<=100000: raise ValueError('invalid activity')
    if kind=='day':
        for summary in payload.get('summaries',[]):
            if not isinstance(summary,dict): raise ValueError('invalid day summary')
            if summary.get('intakeSource')=='health':
                totals=summary.get('totals',{})
                if any(isinstance(totals.get(key),dict) and (totals[key].get('known',0)!=0 or totals[key].get('knownCount',0)!=0) for key in NUTRIENTS): raise ValueError('health data forbidden in closure history')
        if not isinstance(payload.get('date',payload.get('day',payload.get('id'))),str): raise ValueError('day required')
        datetime.fromisoformat(payload.get('date',payload.get('day',payload.get('id')))[:10])
        if 'status' in payload and payload['status'] not in ('open','closed'): raise ValueError('invalid day status')
    if kind=='goal':
        for key in NUTRIENTS:
            n=(payload.get('nutrition',payload.get('targets',payload.get('goals',payload))) or {}).get(key)
            if n is not None and (isinstance(n,bool) or not isinstance(n,(int,float)) or not 0<n<=100000): raise ValueError('invalid goal')
    return None

def account_profile(db, owner):
    row = db.execute(
        "SELECT payload FROM records WHERE user_id=? AND kind='profile' AND deleted=0 ORDER BY id LIMIT 1",
        (owner,),
    ).fetchone()
    return json.loads(row['payload']) if row else {}


def profile_zone(profile):
    try:
        return ZoneInfo(profile.get('timeZoneIdentifier', 'America/Montevideo'))
    except (KeyError, TypeError, ValueError):
        return ZoneInfo('America/Montevideo')


def json_for_filter(db):
    if isinstance(db, PostgresConnection):
        # Payloads are stored as text. PostgreSQL JSONB rejects some JSON
        # escapes (e.g. a NUL in notes), so let Python filter those rows.
        return """(CASE WHEN strpos(payload, chr(92)||'u')=0
                         OR pg_input_is_valid(payload,'jsonb')
                    THEN CAST(payload AS JSONB) END)"""
    return 'payload'


def date_candidates(expression, start, end, *, timestamp=False):
    # A stored offset and the account's offset can differ by almost two days.
    # Python applies the exact account-local date after this coarse filter.
    if timestamp:
        start -= timedelta(days=min(2, start.toordinal() - date.min.toordinal()))
        end += timedelta(days=min(2, date.max.toordinal() - end.toordinal()))
    prefix = f"SUBSTR({expression},1,10)"
    predicate = f"({prefix} BETWEEN ? AND ? OR {expression} IS NULL)"
    if timestamp:
        # Legacy entry payloads may contain numeric epoch timestamps.
        predicate = f"({predicate} OR COALESCE({prefix},'') NOT LIKE '____-__-__')"
    return predicate, (start.isoformat(), end.isoformat())


def record_window(db, owner, start, end, *, include_deleted_entries=False):
    payload = json_for_filter(db)
    entry_time = f"COALESCE(({payload}->'draft')->>'consumedAt',{payload}->>'consumedAt')"
    timestamps, timestamp_args = date_candidates(
        f"CASE WHEN kind='entry' THEN {entry_time} ELSE {payload}->>'recordedAt' END",
        start, end, timestamp=True,
    )
    day_key = f"COALESCE({payload}->>'date',{payload}->>'day',{payload}->>'id')"
    days, day_args = date_candidates(
        f"CASE WHEN kind='day' THEN {day_key} ELSE {payload}->>'dayID' END", start, end,
    )
    legacy_day_ids = f"SUBSTR({payload}->>'id',1,10) BETWEEN ? AND ?"
    active = "(deleted=0 OR kind='entry')" if include_deleted_entries else "deleted=0"
    return [
        dict(id=row['id'], kind=row['kind'], version=row['version'],
             deleted=row['deleted'], payload=json.loads(row['payload']))
        for row in db.execute(
            f"""SELECT id,kind,version,deleted,payload FROM records
                WHERE user_id=? AND {active} AND (
                    kind='goal'
                    OR (kind IN ('entry','weight','activity') AND {timestamps})
                    OR (kind IN ('day','historical','resolution') AND {days})
                    OR (kind='day' AND {legacy_day_ids})
                )""",
            (owner, *timestamp_args, *day_args, *day_args),
        )
    ]


def has_other_entry(db, owner, entry_id, day, zone):
    payload = json_for_filter(db)
    entry_time = f"COALESCE(({payload}->'draft')->>'consumedAt',{payload}->>'consumedAt')"
    target = date.fromisoformat(day)
    candidates, args = date_candidates(entry_time, target, target, timestamp=True)
    rows = db.execute(
        f"""SELECT payload FROM records WHERE user_id=? AND kind='entry' AND deleted=0
            AND id<>? AND {candidates}""", (owner, entry_id, *args),
    )
    for row in rows:
        payload = json.loads(row['payload'])
        draft = EntryDraft.model_validate(payload.get('draft', payload))
        if draft.consumedAt.astimezone(zone).date() == target:
            return True
    return False


class DayContexts:
    def __init__(self, db, owner, start, end=None, *, profile=None, include_deleted_entries=False, include_weights=True):
        from .health_weights import weight_records

        end = start if end is None else end
        self.profile = account_profile(db, owner) if profile is None else profile
        self.zone = profile_zone(self.profile)
        self.records = record_window(db, owner, start, end, include_deleted_entries=include_deleted_entries)
        self.entries = defaultdict(list)
        for record in self.records:
            if record['kind'] == 'entry' and not record['deleted']:
                payload = record['payload']
                draft = EntryDraft.model_validate(payload.get('draft', payload))
                self.entries[draft.consumedAt.astimezone(self.zone).date().isoformat()].append((record, draft))
        self.health_weights = weight_records(db, owner, start, end) if include_weights else []

    def for_day(self, day):
        return day_context(self.records, self.entries.get(day, ()), self.health_weights, self.profile, self.zone, day)


def context_for(db, owner, day):
    contexts = DayContexts(db, owner, date.fromisoformat(day))
    return contexts.for_day(day), contexts.records


def day_context(records, drafts, health_weights, profile, zone, day):
    drafts = sorted(drafts, key=lambda item: (item[1].consumedAt.timestamp(), item[0]['id']))
    entries = [
        dict(id=r['id'], version=r['payload'].get('version', r['version']),
             draft=draft.model_dump(mode='json', exclude={'productID','productVersion','recipeID','recipeVersion'}))
        for r, draft in drafts
    ]
    totals={key:None for key in NUTRIENTS}
    known_totals={key:None for key in NUTRIENTS}
    nutrient_coverage={key:{'knownCount':0,'missingCount':0} for key in NUTRIENTS}
    if entries:
        for key in NUTRIENTS:
            known_values=[]
            missing_count=0
            for _, d in drafts:
                n=getattr(d.nutrition,key)
                if n is None:
                    missing_count+=1
                else:
                    known_values.append(n*d.multiplier())
            known_count=len(known_values)
            nutrient_coverage[key]={'knownCount':known_count,'missingCount':missing_count}
            if known_count:
                known_totals[key]=sum(known_values)
                if missing_count==0:
                    totals[key]=known_totals[key]
    goals=[r['payload'] for r in records if r['kind']=='goal' and str(r['payload'].get('effectiveDay',r['payload'].get('effectiveFrom',r['payload'].get('effectiveDate','0000'))))[:10]<=day]
    goals.sort(key=lambda p:(str(p.get('effectiveDay',p.get('effectiveFrom',p.get('effectiveDate','0000')))),
        str(p.get('createdAt','')),str(p.get('id',''))))
    historical=[r['payload'] for r in records if r['kind']=='historical' and r['payload'].get('dayID')==day]
    resolutions=[r['payload']['selection'] for r in records if r['kind']=='resolution' and r['payload'].get('dayID')==day]
    selection=resolutions[-1] if resolutions else None
    needs_reconciliation=bool(entries and historical and selection is None) or len(historical)>1
    if selection=='health' or needs_reconciliation:
        totals={key:None for key in NUTRIENTS}
        known_totals={key:None for key in NUTRIENTS}
        nutrient_coverage={key:{'knownCount':0,'missingCount':0} for key in NUTRIENTS}
    elif selection=='historical' or (not entries and len(historical)==1):
        totals={key:historical[0]['nutrients'].get(key) if historical else None for key in NUTRIENTS}
        known_totals=totals.copy()
        nutrient_coverage={key:{'knownCount':int(totals[key] is not None),'missingCount':int(totals[key] is None)} for key in NUTRIENTS}
    # Day summaries are history only. Current totals always come from the selected
    # source records, so a late correction can never be hidden by an old snapshot.
    def same_day(payload):
        return datetime.fromisoformat(payload['recordedAt'].replace('Z','+00:00')).astimezone(zone).date().isoformat()==day
    weights=[{'id':r['id'],'recorded_at':r['payload']['recordedAt'],'kilograms':r['payload']['kilograms']} for r in records if r['kind']=='weight' and same_day(r['payload'])]
    weights.extend({'id':r['id'],'recorded_at':r['payload']['recordedAt'],'kilograms':r['payload']['kilograms'],'source':'appleHealth'} for r in health_weights if same_day(r['payload']))
    activities=[{'id':r['id'],'recorded_at':r['payload']['recordedAt'],'kind':r['payload']['kind'],'duration_minutes':r['payload'].get('durationMinutes'),'active_kcal':r['payload'].get('activeEnergy')} for r in records if r['kind']=='activity' and same_day(r['payload'])]
    return dict(weights=weights[-10:],activities=activities[-10:],intake_selection=selection or ('historical' if historical and not entries else 'manual'),needs_reconciliation=needs_reconciliation,historical_summary=historical[0] if len(historical)==1 else None,day=day,time_zone=zone.key,entries=entries[-50:],totals=totals,known_totals=known_totals,nutrient_coverage=nutrient_coverage,goals=goals[-1] if goals else None,preferences=profile.get('preferences',{}))
