"""Exercise the whole native watcher handoff without sign-in or a real Teams/queue write."""
import asyncio
import json
import sqlite3
import sys
import tempfile
import threading
import unittest
from contextlib import closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from teams_scan_requests import open_queue, request_scan
from teams_source import fetch, managed_call, ScanUnavailable

REQUEST = dict(me={'uniqueName': 'user@example.test', 'id': 'user-id'}, filters=[[], [], []],
               start='2026-12-01T10:00:00Z', end='2026-12-01T10:15:00Z')


class RemoteTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = Path(self.tmp.name) / 'requests.sqlite'
        self.calls = []
        self.key = 'B' * 64
        self.status = 200
        self.identity = 'user-id'
        test = self

        class FakeHost(BaseHTTPRequestHandler):
            def do_POST(self):
                payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                test.calls.append(payload['name'])
                test.assertEqual('/watcher-mcp/call', self.path)
                test.assertEqual(test.key, self.headers['X-Orchestra-Watcher-Key'])
                if test.status != 200:
                    self.send_response(test.status); self.end_headers(); self.wfile.write(b'sensitive provider details'); return
                if payload['name'] == 'GetUserPresence':
                    result = {'structuredContent': {'id': test.identity}}
                elif payload['name'] == 'ListChats':
                    result = {'content': [{'type': 'text', 'text': '{"chats":[{"id":"dm"}],"hasMoreResults":false}'}]}
                elif payload['name'] == 'SearchTeamMessagesQueryParameters':
                    hit = {'resource': {'id': 'm1', 'chatId': 'dm', 'createdDateTime': '2026-12-01T10:04:00Z',
                                        'body': {'content': 'sample'}, 'from': {'user': {'id': 'other', 'displayName': 'Sender'}}}}
                    data = {'value': [{'hitsContainers': [{'hits': [hit], 'moreResultsAvailable': False}]}]}
                    result = {'structuredContent': {'rawResponse': data}}
                else:
                    test.fail(payload['name'])
                self.send_response(200); self.end_headers(); self.wfile.write(json.dumps(result).encode())

            def log_message(self, *_): pass

        self.http = ThreadingHTTPServer(('127.0.0.1', 0), FakeHost)
        self.thread = threading.Thread(target=lambda: self.http.serve_forever(poll_interval=.01), daemon=True)
        self.thread.start()
        self.binding = dict(name='teams', key=self.key, url=f'http://127.0.0.1:{self.http.server_port}/watcher-mcp/call')

    async def asyncTearDown(self):
        await asyncio.to_thread(self.http.shutdown)
        self.http.server_close(); self.thread.join(); self.tmp.cleanup()

    async def requested(self):
        caller = asyncio.create_task(request_scan(REQUEST, self.path, poll=.005, claim_timeout=2))
        await asyncio.sleep(0)  # Submit before the watcher's single tick.
        result = await fetch({'managedMcp': self.binding}, path=self.path, heartbeat=.01)
        self.assertEqual([], result['items'])
        self.assertNotIn(self.key, json.dumps(result))
        return await caller

    async def test_native_reads_are_bound_to_this_account_and_poll(self):
        idle = await fetch({}, path=self.path)
        self.assertEqual('Teams source: idle', idle['diagnostics']['message']); self.assertFalse(self.path.exists())
        result = await self.requested()
        self.assertEqual(['GetUserPresence', 'ListChats', 'SearchTeamMessagesQueryParameters'], self.calls)
        self.assertEqual(['m1'], [m['id'] for m in result['rows']]); self.assertEqual(1, result['stats']['chatsInScope'])
        with closing(sqlite3.connect(self.path)) as db: self.assertEqual(0, db.execute('select count(*) from scans').fetchone()[0])
        self.assertNotIn(self.key.encode(), self.path.read_bytes())

    async def test_denial_and_wrong_account_do_not_fetch_chat_contents(self):
        self.status = 403
        with self.assertRaisesRegex(RuntimeError, r'^Teams connection unavailable \(HTTP 403\); check the Orchestra authentication inbox$'):
            await self.requested()
        self.status = 200; self.identity = 'different-user'
        with self.assertRaisesRegex(RuntimeError, 'different account'): await self.requested()
        self.assertEqual(['GetUserPresence', 'GetUserPresence'], self.calls)

    async def test_abandoned_and_unclaimed_requests_do_not_run_later(self):
        with self.assertRaisesRegex(RuntimeError, 'did not pick up'):
            await request_scan(REQUEST, self.path, poll=.005, claim_timeout=.02)
        with closing(open_queue(self.path)) as db:
            db.execute("INSERT INTO scans VALUES('orphan','{}','queued',NULL,0,NULL)")
        await fetch({'managedMcp': self.binding}, path=self.path)
        self.assertEqual([], self.calls)
        with closing(sqlite3.connect(self.path)) as db: self.assertEqual(0, db.execute('select count(*) from scans').fetchone()[0])

    async def test_rejects_non_host_destinations_and_write_tools(self):
        for bad in ('https://app.example/watch', self.binding['url'] + '?extra', self.binding['url'].replace('127.0.0.1', 'localhost')):
            with self.assertRaises(ScanUnavailable): managed_call({**self.binding, 'url': bad})
        with self.assertRaises(ScanUnavailable): await managed_call(self.binding)('SendMessageToUser')
        self.assertFalse(self.calls)
