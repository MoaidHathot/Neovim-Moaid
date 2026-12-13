"""Short-lived scan handoff from a Command step to a library watcher (Orchestra 0.19.8).

No MCP bindings, URLs or credentials are passed through this store. The reader alone
advances the delivery cursor after receiving a complete page. An abandoned scan cannot.
"""
import asyncio
import json
import sqlite3
import time
import uuid
from contextlib import closing

from activity_store import STATE

QUEUE = STATE.with_name('teams-scan-requests.sqlite')
LEASE = 75  # both sides renew while alive; enough for two 30-second watcher intervals
WAIT_FOR_WATCHER = 130


def open_queue(path):
    db = sqlite3.connect(path, timeout=5, isolation_level=None)
    db.execute('PRAGMA secure_delete=ON')
    db.execute('''CREATE TABLE IF NOT EXISTS scans(
        id TEXT PRIMARY KEY, request TEXT, state TEXT NOT NULL, result TEXT,
        client_until REAL NOT NULL, worker_until REAL)''')
    return db


async def request_scan(request, path=QUEUE, poll=1, claim_timeout=WAIT_FOR_WATCHER):
    path.parent.mkdir(parents=True, exist_ok=True)
    job = uuid.uuid4().hex
    with closing(open_queue(path)) as db:
        now = time.time()
        db.execute('DELETE FROM scans WHERE client_until < ?', (now,))
        db.execute('INSERT INTO scans VALUES(?,?,\'queued\',NULL,?,NULL)',
                   (job, json.dumps(request), now + LEASE))
        deadline = time.monotonic() + claim_timeout
        try:
            while True:
                now = time.time()
                row = db.execute('SELECT state,result,worker_until,client_until FROM scans WHERE id=?', (job,)).fetchone()
                if not row or row[3] < now or (row[0] == 'running' and row[2] < now):
                    raise RuntimeError('The managed Teams scan stopped before completing')
                if row[0] == 'failed':
                    raise RuntimeError(row[1])
                if row[0] == 'done':
                    return json.loads(row[1])
                if row[0] == 'queued' and time.monotonic() >= deadline:
                    raise RuntimeError('The teams-activity-source watcher did not pick up this scan; check the Orchestra host')
                if row[3] - now < LEASE - 10:
                    db.execute('UPDATE scans SET client_until=? WHERE id=?', (now + LEASE, job))
                await asyncio.sleep(poll)
        finally:
            db.execute('DELETE FROM scans WHERE id=?', (job,))


class ScanUnavailable(Exception):
    """Only operator-safe messages; provider response bodies must not reach watcher logs."""


async def service_one(collect, path=QUEUE, heartbeat=10):
    if not path.is_file():
        return 'idle'
    with closing(open_queue(path)) as db:
        now = time.time()
        db.execute('BEGIN IMMEDIATE')
        db.execute('DELETE FROM scans WHERE client_until < ?', (now,))
        row = db.execute('SELECT id,request FROM scans WHERE state=\'queued\' ORDER BY rowid LIMIT 1').fetchone()
        if row:
            db.execute('UPDATE scans SET state=\'running\',request=NULL,worker_until=? WHERE id=?', (now + LEASE, row[0]))
        db.commit()
        if not row:
            return 'idle'
        job, raw = row
        task = asyncio.create_task(collect(json.loads(raw)))
        try:
            async with asyncio.timeout(2030):
                while True:
                    done, _ = await asyncio.wait({task}, timeout=heartbeat)
                    now = time.time()
                    if not db.execute('UPDATE scans SET worker_until=? WHERE id=? AND client_until>=?', (now + LEASE, job, now)).rowcount:
                        return 'caller stopped'
                    if done:
                        result = json.dumps(task.result(), separators=(',', ':'))
                        db.execute('UPDATE scans SET state=\'done\',result=? WHERE id=?', (result, job))
                        return 'complete'
        except Exception as exc:
            reason = str(exc) if isinstance(exc, ScanUnavailable) else 'Remote Teams scan did not complete (' + type(exc).__name__ + ')'
            db.execute('UPDATE scans SET state=\'failed\',result=? WHERE id=?', (reason, job))
            return 'incomplete'
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
