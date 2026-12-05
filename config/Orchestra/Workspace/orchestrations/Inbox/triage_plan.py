"""Deterministic join, priority and escalation policy for inbox-triage. Zakira reads only."""
import hashlib
import json
import sqlite3
import sys
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path

ACTION = {'needs-action', 'meeting-prep', 'wait-reply'}
CATEGORIES = ACTION | {'fyi', 'noise'}


def key_for(source, identity):
    return f'msg:{source}:' + hashlib.sha1(f'{source}|{identity}'.encode()).hexdigest()[:16]


def teams_batch(page):
    # Orchestra's output.path accessor accepts scalar leaves, not objects/arrays.
    # Return an exact JSON receipt for the ack command and plain text for the summary.
    messages, receipt = page['messages'], page['receipt']
    if not isinstance(messages, list) or len(messages) != page['messageCount']:
        raise ValueError('Teams activity count does not match the delivered messages')
    if receipt is not None and (not isinstance(receipt, dict) or not isinstance(receipt.get('scope'), str)
            or not receipt['scope'] or receipt.get('ids') != [m['activityId'] for m in messages]):
        raise ValueError('Teams receipt does not match the delivered batch')
    return dict(messages=messages, complete=page['complete'], messageCount=len(messages), remaining=page['remaining'],
                receiptJson=json.dumps(receipt, separators=(',', ':')), warningsText='\n'.join(page['warnings']))


def merge(mail, teams):
    result = {}
    for source, page in [('mail', mail), ('teams', teams)]:
        for m in page['messages']:
            key = key_for(source, m['activityId'] if source == 'teams' else m['id'])
            result[key] = {**m, 'source': source, 'zakiraKey': key}
    return dict(messages=list(result.values()), messageCount=len(result))


def instant(value):
    dt = datetime.fromisoformat(value.replace('Z', '+00:00'))
    if dt.tzinfo is None:
        raise ValueError('Missing deadline time zone')
    return dt.astimezone(timezone.utc)


def rank(d, now):
    actionable = d['category'] in ACTION
    native = (d.get('importance') or '').lower()
    hours = float('inf')
    if actionable and d.get('deadlineUtc'):
        hours = (instant(d['deadlineUtc']) - now).total_seconds() / 3600
        if hours <= 2:
            return 0, 'Overdue' if hours <= 0 else 'Due within 2 hours'
    if d['category'] != 'noise':
        if native == 'urgent' or (actionable and d.get('attention') == 'urgent'):
            return 0, 'Marked urgent or immediate action requested'
        if hours <= 24:
            return 1, 'Due within 24 hours'
        if native == 'high' or d.get('attention') == 'important' or (actionable and d.get('isMention')):
            return 1, 'Important or directly mentioned'
    return (2, 'Action or follow-up expected') if actionable else (3, 'Informational')


def make_plan(db, category, merged, classified, now, run_id, todo_age=None):
    now_iso = now.isoformat()
    classes = {c['zakiraKey']: c for c in classified.get('items', [])}
    plan = {}

    def lookup(key):
        row = db.execute('SELECT data FROM memories WHERE category=? AND key=?', (category, key)).fetchone()
        return json.loads(row[0]) if row else None

    for m in merged['messages']:
        key = m['zakiraKey']
        c = classes.get(key)
        if not c or c.get('category') not in CATEGORIES:
            raise ValueError(f'Missing or invalid classification for {key}; do not acknowledge this batch')
        old = lookup(key)
        # Preserve handled/dismissed state and existing To Do identities from the pre-extraction DM reader.
        if old is None and m['source'] == 'teams':
            legacy = key_for('teams', m['id'])
            previous = lookup(legacy)
            if previous and previous.get('chatOrChannelId') == m['chatOrChannelId']:
                key, old = legacy, previous
        old = old or {}
        if old.get('status', 'active') != 'active':
            plan[key] = ('manual-closed', {**old, 'lastSeenAt': now_iso})
            continue
        data = {**old, **{k: m.get(k) for k in ('subject', 'source', 'sender', 'author', 'createdDateTime',
                'conversationId', 'threadRootId', 'chatOrChannelId', 'chatOrChannelName', 'webLink', 'importance',
                'isMention', 'inToRecipients', 'hasAttachments', 'folderName', 'bodyPreview')},
                **{k: c.get(k) for k in ('category', 'confidence', 'rationale', 'tags', 'attention')},
                'zakiraKey': key, 'messageId': m['id'], 'receivedAt': m.get('receivedDateTime'), 'status': 'active',
                'firstSeenAt': old.get('firstSeenAt', now_iso), 'firstClassifiedAt': old.get('firstClassifiedAt', now_iso),
                'lastSeenAt': now_iso, 'runIdLastTouched': run_id}
        data.setdefault('deadlineUtc', None)
        data.setdefault('deadlineEvidence', None)
        # Require both a zoned timestamp and a quote from the message; don't invent due dates for ASAP.
        quote = (c.get('deadlineEvidence') or '').strip()
        text = f"{m.get('subject') or ''} {m.get('bodyPreview') or ''}"
        if quote and quote.casefold() in text.casefold() and c.get('deadlineUtc'):
            try:
                data['deadlineUtc'] = instant(c['deadlineUtc']).isoformat()
                data['deadlineEvidence'] = quote
            except ValueError:
                pass
        priority, reason = rank(data, now)
        data.update(priorityRank=priority, priority=f'P{priority}', priorityReason=reason)
        if not old:
            change = 'new'
        elif (priority <= 1 and priority < old.get('priorityRank', 3)) or (old.get('category') not in ACTION and data['category'] in ACTION):
            change = 'escalated'
        else:
            change = 'reclassified' if old.get('category') != data['category'] else 'unchanged'
        if old and old.get('category') != data['category']:
            data['priorCategory'] = old.get('category')
        plan[key] = (change, data)

    # Even on a quiet tick a previously classified item can cross the 24h / 2h boundary.
    # Read live status here, not a stale copy of the message, so closed items stay closed.
    cutoff = (now - timedelta(hours=todo_age)).isoformat() if todo_age is not None else None
    for key, raw in db.execute("""SELECT key,data FROM memories m WHERE category=? AND json_valid(data)
            AND json_extract(data,'$.status')='active' AND (json_extract(data,'$.deadlineUtc') IS NOT NULL
            OR json_extract(data,'$.priorityRank') <= 1 OR (json_extract(data,'$.category')='needs-action'
            AND julianday(json_extract(data,'$.firstSeenAt')) <= julianday(?) AND NOT EXISTS
            (SELECT 1 FROM memories task WHERE task.category='todo-task-map' AND task.key=m.key)))""", (category,cutoff)):
        if key in plan:
            continue
        d = json.loads(raw)
        priority, reason = rank(d, now)
        aged = cutoff and d['category'] == 'needs-action' and d.get('firstSeenAt') and instant(d['firstSeenAt']) <= instant(cutoff)
        if priority <= 1 or aged:
            change = 'escalated' if priority <= 1 and priority < d.get('priorityRank', 3) else 'carry'
            d.update(priorityRank=priority, priority=f'P{priority}', priorityReason=reason)
            plan[key] = (change, d)

    rows = [dict(op='create' if change == 'new' else 'edit', zakiraKey=k, classify=change, data=d)
            for k, (change, d) in plan.items()]
    if todo_age is not None:
        for r in rows:
            r['todoMapped'] = db.execute("SELECT 1 FROM memories WHERE category='todo-task-map' AND key=?",
                                         (r['zakiraKey'],)).fetchone() is not None
    # The card, daily summary and optional To Do receive the same stable priority order.
    rows.sort(key=lambda r: (r['data'].get('priorityRank', 3), r['data'].get('deadlineUtc') or '~', r['zakiraKey']))
    counts = Counter(r['classify'] for r in rows)
    by_cat = Counter(r['data']['category'] for r in rows if r['data'].get('status') == 'active')
    return dict(diffedAt=now_iso, runId=run_id, upserts=rows, upsertCount=len(rows),
                rollup={k: counts[v] for k, v in [('new','new'), ('escalated','escalated'), ('reclassified','reclassified'),
                       ('unchanged','unchanged'), ('manualClosed','manual-closed'), ('carry','carry')]},
                countsByCategory={k: by_cat[k] for k in sorted(CATEGORIES)})


if __name__ == '__main__':
    sys.stdin.reconfigure(encoding='utf-8-sig')
    if sys.argv[1] == 'teams-batch':
        result = teams_batch(json.load(sys.stdin))
    elif sys.argv[1] == 'merge':
        result = merge(*json.load(sys.stdin))
    else:
        raw = sys.stdin.read().strip()
        merged, offset = json.JSONDecoder().raw_decode(raw)
        classified = json.loads(raw[offset:].strip() or '{}')
        uri = Path(sys.argv[2]).resolve().as_uri() + '?mode=ro'
        with sqlite3.connect(uri, uri=True, timeout=30) as db:
            todo_age = int(sys.argv[6]) if sys.argv[5].lower() == 'true' else None
            result = make_plan(db, sys.argv[3], merged, classified, datetime.now(timezone.utc), sys.argv[4], todo_age)
    print(json.dumps(result, separators=(',', ':')))
