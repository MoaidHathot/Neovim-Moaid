"""Private, per-consumer Teams delivery queue. Only unacknowledged rows keep previews."""
import hashlib
import json
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path

STATE = Path(__file__).resolve().parents[2] / '.runtime' / 'teams-activity.sqlite'
OVERLAP = timedelta(minutes=30)
HORIZON = timedelta(days=7)


def utc(value):
    dt = datetime.fromisoformat(value.replace('Z', '+00:00'))
    if dt.tzinfo is None:
        raise ValueError('Timestamp must include Z or a UTC offset')
    return dt.astimezone(timezone.utc)


def stamp(dt):
    return dt.astimezone(timezone.utc).isoformat(timespec='microseconds').replace('+00:00', 'Z')


def scope_for(user, consumer, *filters):
    spec = [user.lower(), consumer, *[sorted(set(f)) for f in filters]]
    return hashlib.sha256(json.dumps(spec).encode()).hexdigest()


def connect(path=STATE, preview=False):
    if preview and path.exists():
        return sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=30)
    if not preview:
        path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(':memory:' if preview else path, timeout=30)
    db.executescript('''
        CREATE TABLE IF NOT EXISTS cursors(scope TEXT PRIMARY KEY, through TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS deliveries(scope TEXT, id TEXT, sent TEXT, payload TEXT,
            PRIMARY KEY(scope,id));
        CREATE INDEX IF NOT EXISTS pending ON deliveries(scope,sent) WHERE payload IS NOT NULL;
    ''')
    return db


def window(db, scope, end, since):
    row = db.execute('SELECT through FROM cursors WHERE scope=?', (scope,)).fetchone()
    floor = end - HORIZON
    start = utc(since) if since else utc(row[0]) - OVERLAP if row else floor
    if start > end:
        raise ValueError('sinceUtc or the saved checkpoint is in the future')
    return max(start, floor), start < floor


def record(db, scope, end, messages):
    # No checkpoint without ALL pages and durable rows, even on a kill between statements.
    with db:
        db.executemany('INSERT OR IGNORE INTO deliveries VALUES(?,?,?,?)', (
            (scope, m['activityId'], m['createdDateTime'], json.dumps(m)) for m in messages))
        db.execute('INSERT INTO cursors VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET '
                   'through=max(through,excluded.through)', (scope, stamp(end)))
        db.execute('DELETE FROM deliveries WHERE scope=? AND payload IS NULL AND sent<?',
                   (scope, stamp(end - HORIZON)))


def pending(db, scope, limit=0, deferred=False):
    # Triage drains high-importance items first, then oldest undelivered. A busy chat
    # shouldn't strand yesterday's messages behind every new page. Display newest first.
    order = ("(lower(json_extract(payload,'$.importance')) IN ('high','urgent')) DESC,sent,id"
             if deferred else 'sent DESC,id')
    rows = db.execute('SELECT payload FROM deliveries WHERE scope=? AND payload IS NOT NULL '
                      f'ORDER BY {order} LIMIT ?', (scope, limit or -1))
    return sorted((json.loads(p) for p, in rows), key=lambda r: (r['createdDateTime'], r['activityId']), reverse=True)


def acknowledge(db, receipt):
    if not receipt:
        return
    with db:
        db.executemany('UPDATE deliveries SET payload=NULL WHERE scope=? AND id=?',
                       ((receipt['scope'], i) for i in receipt['ids']))


if __name__ == '__main__':
    import sys
    receipt = json.loads(sys.stdin.read().strip() or 'null')
    if receipt:
        with connect() as db:
            acknowledge(db, receipt)
    print('{"acknowledged":%d}' % len((receipt or {}).get('ids', [])))
