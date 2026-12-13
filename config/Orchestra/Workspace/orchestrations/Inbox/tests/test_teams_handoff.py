"""Exercise the shipped Teams/triage handoff with a native child and a private delivery queue. No network services."""
import argparse
import json
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import closing
from pathlib import Path

import yaml

INBOX = Path(__file__).resolve().parents[1]
TEAMS = INBOX.parent / 'Teams'


def check(cli, root):
    inbox = yaml.safe_load((INBOX/'inbox-triage.yaml').read_bytes())
    steps = {s['name']: s for s in inbox['steps']}
    child = yaml.safe_load((TEAMS/'teams-activity.yaml').read_bytes())
    scan = root/'workspace'/'orchestrations'
    scan.mkdir(parents=True)
    scripts = scan/'Inbox'
    scripts.mkdir()
    (scan/'Teams').mkdir()
    shutil.copyfile(INBOX/'triage_plan.py', scripts/'triage_plan.py')
    shutil.copyfile(TEAMS/'activity_store.py', scan/'Teams'/'activity_store.py')
    # Keep the child's real name, inputs and leaf step. Only the Teams service is a fixture.
    child.pop('trigger', None)  # No host-managed source subscription in this offline fixture.
    child['steps'] = [{'name': 'activity', 'type': 'Command', 'command': sys.executable,
                       'arguments': ['-c', 'import sys;print(sys.stdin.read())'], 'stdin': '{{param.page}}', 'maxOutputBytes': 0}]
    child['inputs']['page'] = {'type': 'string', 'required': True}
    (scan/'child.json').write_text(json.dumps(child), encoding='utf-8')
    dispatch = {**steps['teams-activity'], 'parameters': {**steps['teams-activity']['parameters'], 'page': '{{param.page}}'}}
    part = steps['generate-summary']['template'].split('## Teams activity\n', 1)[1].split('\n## ', 1)[0]
    source = {'name': 'fixture-inbox', 'description': 'Private handoff', 'inputs': {**inbox['inputs'], 'page': child['inputs']['page'],
              'durable': {'type':'string','default':'yes'}}, 'steps': [dispatch, steps['teams-batch'],
              {'name':'reduce-mail','type':'Transform','template':'{"messages":[{"id":"mail"}]}'}, steps['merge-and-dedupe'],
              {'name':'update-zakira','type':'Script','shell':'pwsh','dependsOn':['merge-and-dedupe'], 'arguments':['{{param.durable}}'],
               'script':"if ($args[0] -ne 'yes') { throw 'Fixture write failed' }; 'saved'"}, steps['ack-teams'],
              {'name':'summary','type':'Transform','dependsOn':['teams-batch'],'template':part}]}
    definition=scripts/'parent.json'
    definition.write_text(json.dumps(source),encoding='utf-8')
    # activity_store.py resolves this path relative to itself. It cannot touch the live queue.
    db=root/'workspace'/'.runtime'/'teams-activity.sqlite'
    db.parent.mkdir()
    message = {'id':'same', 'activityId':'thread/same', 'bodyPreview':'quoted "café" {json}'}
    page={'messages':[message], 'messageCount':1, 'remaining':2, 'complete':False, 'warnings':['fixture warning'],
          'receipt':{'scope':'this-batch','ids':['thread/same']}}
    for case in ('success','dry','failed-write','wrong-receipt'):
        with closing(sqlite3.connect(db)) as c:
            c.execute('CREATE TABLE IF NOT EXISTS deliveries(scope TEXT,id TEXT,sent TEXT,payload TEXT,PRIMARY KEY(scope,id))')
            for scope in ('this-batch','other-batch'):
                c.execute('INSERT OR REPLACE INTO deliveries VALUES(?,?,?,?)',(scope,'thread/same','2026-12-01','kept'))
            c.commit()
        report=root/(case+'.json')
        batch={**page, 'receipt': None if case=='dry' else {'scope':'this-batch','ids':['wrong']} if case=='wrong-receipt' else page['receipt']}
        run=subprocess.run(['dotnet',str(cli),'exec','--no-config','--quiet','--no-interactive','--data-path',str(root/'host'),
            '--orchestrations-path',str(scan.parent),'--run-file',str(definition),'--report','json','--report-output',str(report),
            '--param','page='+json.dumps(batch),'--param','dryRun='+('true' if case=='dry' else 'false'),
            '--param','durable='+('no' if case=='failed-write' else 'yes')],capture_output=True,timeout=60)
        assert report.is_file(), run.stderr[-1000:]
        records={s['name']:s for s in json.loads(report.read_bytes())['steps']}
        assert (run.returncode==0)==(case in ('success','dry')), [(k,v.get('errorMessage')) for k,v in records.items() if v['status']=='Failed']
        assert records['teams-activity']['content'].startswith('[activity]')  # specifically exercise the incident
        if case=='wrong-receipt':
            assert records['teams-batch']['status']=='Failed' and records['merge-and-dedupe']['status']=='Skipped'
        else:
            parsed=json.loads(records['teams-batch']['content']); assert json.loads(parsed['receiptJson'])==batch['receipt'] and parsed['messages']==batch['messages']
            merged=json.loads(records['merge-and-dedupe']['content']); assert sorted(m['source'] for m in merged['messages'])==['mail','teams']
            summary=records['summary']['content']; assert 'delivered: 1' in summary.lower() and 'still queued: 2' in summary.lower() and 'fixture warning' in summary
        assert records['ack-teams']['status']==('Succeeded' if case=='success' else 'Skipped')
        with closing(sqlite3.connect(db)) as c:
            assert dict(c.execute('select scope,payload from deliveries'))=={'this-batch':None if case=='success' else 'kept','other-batch':'kept'}
        print('PASS Teams handoff:',case)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cli-dll',type=Path,required=True)
    with tempfile.TemporaryDirectory(prefix='teams-handoff-') as d:
        check(parser.parse_args().cli_dll.resolve(strict=True),Path(d))
