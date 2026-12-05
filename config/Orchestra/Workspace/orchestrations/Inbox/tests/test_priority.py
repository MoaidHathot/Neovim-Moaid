import json
import sqlite3
import sys
import unittest
from datetime import timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from triage_plan import instant, key_for, make_plan, merge, rank


class PriorityTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.addCleanup(self.db.close)
        self.db.execute('CREATE TABLE memories(category,key,data,PRIMARY KEY(category,key))')
        self.now = instant('2026-12-01T10:00:00Z')
        self.m = merge({'messages': [dict(id='1', subject='Review', bodyPreview='Please review by December 3 at 10:00 UTC.')]}, {'messages': []})
        self.key = self.m['messages'][0]['zakiraKey']
        self.c = {'items': [dict(zakiraKey=self.key, category='needs-action', attention='normal',
                                 deadlineUtc='2026-12-03T10:00:00Z', deadlineEvidence='December 3 at 10:00 UTC')]}

    def save(self, data):
        self.db.execute('INSERT OR REPLACE INTO memories VALUES(?,?,?)', ('triage',data['zakiraKey'],json.dumps(data)))

    def plan(self, merged, classes, at):
        return make_plan(self.db, 'triage', merged, classes, at, 'test')['upserts']

    def test_deadlines_escalate_on_quiet_ticks_without_repeated_notifications(self):
        row, = self.plan(self.m, self.c, self.now)
        self.assertEqual(('new','P2'), (row['classify'],row['data']['priority']))
        self.save(row['data'])
        for hrs, change, priority in [(24,'escalated','P1'),(25,'carry','P1'),(46,'escalated','P0'),(47,'carry','P0')]:
            row, = self.plan({'messages': []}, {}, self.now+timedelta(hours=hrs))
            self.assertEqual((change,priority), (row['classify'],row['data']['priority']))
            self.save(row['data'])
        self.save(dict(row['data'], status='dismissed'))
        self.assertEqual([], self.plan({'messages': []}, {}, self.now+timedelta(hours=49)))

    def test_priority_evidence_sort_order_and_incomplete_classifier(self):
        urgent_due_tomorrow = dict(category='needs-action',importance='urgent',deadlineUtc='2026-12-02T08:00:00Z')
        self.assertEqual(0, rank(urgent_due_tomorrow,self.now)[0])
        self.c['items'][0]['deadlineEvidence'] = 'not in message'
        self.m['messages'].append(dict(source='teams', id='u', activityId='c/u', zakiraKey='urgent', chatOrChannelId='c', importance='urgent'))
        with self.assertRaises(ValueError):
            self.plan(self.m,self.c,self.now)
        self.c['items'].append(dict(zakiraKey='urgent',category='wait-reply'))
        urgent, ordinary = self.plan(self.m,self.c,self.now)
        self.assertEqual('P0', urgent['data']['priority'])
        self.assertIsNone(ordinary['data']['deadlineUtc'])

    def test_legacy_dm_dismissal_survives_migration_and_same_id_in_other_chat(self):
        oldkey = key_for('teams','123')
        self.save(dict(zakiraKey=oldkey,status='completed',category='needs-action',chatOrChannelId='a'))
        messages = [dict(id='123',activityId=c+'/123',chatOrChannelId=c) for c in ('a','b')]
        m = merge({'messages': []}, {'messages': messages})
        c = dict(items=[dict(zakiraKey=msg['zakiraKey'],category='fyi') for msg in m['messages']])
        rows = self.plan(m,c,self.now)
        self.assertEqual({'manual-closed','new'}, {r['classify'] for r in rows})
        self.assertEqual('completed', next(r['data']['status'] for r in rows if r['zakiraKey']==oldkey))

    def test_quiet_tick_preserves_opt_in_aging_for_an_acknowledged_message(self):
        self.save(dict(zakiraKey=self.key,status='active',category='needs-action',priorityRank=2,firstSeenAt=self.now.isoformat()))
        later = self.now+timedelta(days=2)
        self.assertEqual([], self.plan({'messages':[]},{},later))
        def check():
            return make_plan(self.db,'triage',{'messages':[]},{},later,'test',24)['upserts']
        self.assertEqual('carry',check()[0]['classify'])
        self.db.execute("INSERT INTO memories VALUES('todo-task-map',?,'{}')", (self.key,))
        self.assertEqual([],check())


if __name__=='__main__':
    unittest.main()
