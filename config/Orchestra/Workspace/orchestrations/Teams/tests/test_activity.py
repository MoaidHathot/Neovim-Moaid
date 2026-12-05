import io
import json
import sqlite3
import sys
import tempfile
import unittest
from contextlib import asynccontextmanager, closing, redirect_stdout
from datetime import timedelta
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from activity_store import HORIZON, OVERLAP, acknowledge, connect, pending, record, scope_for, stamp, utc, window
import teams_activity
from teams_activity import collect, patterns

NOW = utc('2026-12-03T10:00:00Z')


def message(mid, minutes=-10, sender='other'):
    return dict(id=mid, createdDateTime=stamp(NOW + timedelta(minutes=minutes)),
                body={'content': '<p>Review this</p>'}, **{'from': {'id': sender, 'displayName': sender}})


class FetchTests(unittest.IsolatedAsyncioTestCase):
    async def test_paged_chats_and_old_root_with_fresh_reply(self):
        calls = []

        async def call(tool, **args):
            calls.append((tool, args))
            if tool == 'ListChats':
                self.assertTrue(args['fetchAllPages'])
                return {'chats': [{'id': 'group'}, {'id': 'dm'}, {'id': 'meeting_1'}, {'id': 'skip', 'topic': 'Loud meeting'}]}
            if tool == 'ListTeams':
                return {'teams': [{'id': 't', 'displayName': 'Platform'}, {'id': 't2', 'displayName': 'Other'}]}
            if tool == 'ListChannels':
                self.assertEqual('t', args['teamId'])
                return {'channels': [{'id': 'c', 'displayName': 'General'}, {'id': 'c2', 'displayName': 'Other'}]}
            if tool == 'SearchTeamMessagesQueryParameters':
                page = ([('same', 'group'), ('same', 'dm'), ('ignored', 'skip')] if args['from'] == 0
                        else [('meeting', 'meeting_1'), ('reply', 'c'), ('mine', 'dm'), ('other-channel', 'c2')])
                hits = []
                for mid, cid in page:
                    msg = message(mid, sender='my-id' if mid == 'mine' else 'other')
                    if cid.startswith('c'):
                        msg['channelIdentity'] = dict(channelId=cid, teamId='t')
                    else:
                        msg['chatId'] = cid
                    hits.append(dict(resource=msg))
                return {'value': [{'hitsContainers': [{'hits': hits, 'moreResultsAvailable': args['from'] == 0}]}]}
            if tool == 'ListChannelMessages':
                if 'nextLink' not in args:
                    return {'messages': [message('old-root', -300)], 'hasMoreResults': True, 'nextLink': 'next-root'}
                return {'messages': []}
            if tool == 'ListChannelMessageReplies':
                if 'nextLink' not in args:
                    return {'replies': [message('ancient', -200)], 'nextLink': 'next-reply', 'hasMoreResults': True}
                return {'replies': [message('reply'), message('exact-end', 0)]}
            self.fail(tool)

        rows = await collect(call, {'id': 'my-id', 'uniqueName': 'me@example.test'}, patterns('Plat*'),
                             patterns('Platform / Gen*'), patterns('loud*'), NOW-timedelta(hours=1), NOW)
        self.assertCountEqual([r['id'] for r in rows], ['same', 'same', 'meeting', 'reply'])
        reply = next(r for r in rows if r['id'] == 'reply')
        self.assertEqual(reply['threadRootId'], 'old-root')
        self.assertIn('parentMessageId=old-root', reply['webLink'])
        self.assertEqual('Platform/General', reply['chatOrChannelName'])
        self.assertEqual(len(rows), len({r['activityId'] for r in rows}))
        self.assertEqual([0, 3], [a['from'] for t, a in calls if t.startswith('Search')])

    async def test_source_failure_leaves_checkpoint_and_parent_delivery_recoverable(self):
        @asynccontextmanager
        async def offline():
            raise ConnectionError('fixture offline')
            yield

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'queue.sqlite'
            scope = scope_for('me@example.test', 'inbox', [], [], [])
            with closing(connect(path)) as db:
                record(db, scope, NOW, [dict(activityId='x',createdDateTime=stamp(NOW))])
            out = io.StringIO()
            with patch.dict('os.environ', {'TEAMS_CONSUMER': 'inbox', 'TEAMS_DEFER':'true'}, clear=True), \
                 patch.object(teams_activity, 'connect', lambda preview: connect(path, preview)), \
                 patch.object(teams_activity, 'teams_session', offline), \
                 patch.object(teams_activity, 'datetime') as clock, \
                 patch('sys.stdin', io.StringIO('{"uniqueName":"me@example.test"}')), redirect_stdout(out):
                clock.now.return_value = NOW + timedelta(hours=1)
                await teams_activity.main()
            result = json.loads(out.getvalue())
            self.assertFalse(result['complete'])
            self.assertEqual(['x'], result['receipt']['ids'])
            with closing(connect(path, preview=True)) as db:
                self.assertEqual(stamp(NOW), db.execute('SELECT through FROM cursors').fetchone()[0])
                self.assertEqual(1,len(pending(db,scope)))


class DeliveryTests(unittest.TestCase):
    def test_scoped_replays_retry_ack_and_atomic_cursor(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'state.sqlite'
            manual = scope_for('me', 'manual', ['a'])
            triage = scope_for('me', 'inbox', ['a'])
            with closing(connect(path, preview=True)) as db:
                self.assertEqual((NOW-HORIZON, False), window(db, manual, NOW, ''))
                self.assertFalse(path.exists())
            rows = [dict(activityId='a', createdDateTime=stamp(NOW-timedelta(seconds=2))),
                    dict(activityId='b', createdDateTime=stamp(NOW-timedelta(seconds=1)))]
            with closing(connect(path)) as db:
                record(db, triage, NOW, rows)
                self.assertEqual(window(db, triage, NOW, '')[0], NOW-OVERLAP)
                self.assertEqual(window(db, manual, NOW, '')[0], NOW-HORIZON)
                self.assertEqual(window(db, triage, NOW, stamp(NOW-timedelta(days=20))), (NOW-HORIZON, True))
                with self.assertRaises(ValueError):
                    window(db, triage, NOW, '2026-12-01T10:00:00')
                with self.assertRaises(ValueError):
                    window(db, triage, NOW, stamp(NOW+timedelta(days=1)))
                with self.assertRaises(KeyError):
                    record(db, triage, NOW+timedelta(minutes=1), [dict(rows[0], activityId='partial'), {}])
                self.assertEqual(window(db, triage, NOW, '')[0], NOW-OVERLAP)
                self.assertEqual(len(pending(db, triage)), 2)
            with closing(connect(path)) as db:
                self.assertEqual(pending(db, triage, 1, deferred=True), rows[:1])
                acknowledge(db, {'scope': triage, 'ids': ['a']})
                record(db, triage, NOW, rows)  # overlap must not redeliver acknowledged IDs
                self.assertEqual(pending(db, triage), rows[1:])
            with closing(connect(path, preview=True)) as db:
                with self.assertRaises(sqlite3.OperationalError):
                    record(db, triage, NOW, rows)


if __name__ == '__main__':
    unittest.main()
