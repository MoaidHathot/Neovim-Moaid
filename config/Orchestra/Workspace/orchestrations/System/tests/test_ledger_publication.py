"""Run the shipped merge/publish step against a throwaway Zakira DB and ActionView inbox, with no model calls."""
import json
import os
import sqlite3
import subprocess
import tempfile
from contextlib import closing
from pathlib import Path

import yaml

SYSTEM=Path(__file__).resolve().parents[1]
SCRIPTS=SYSTEM.parent/'Shared/scripts'


def check(root, incoming, seed=None):
    def write(path, obj):
        path.write_text(json.dumps(obj, ensure_ascii=False), encoding='utf-8', newline='\n')

    db, av = root/'test.db', root/'cards'
    name, signature = incoming['orchestrationName'], incoming['signature']
    lib = yaml.safe_load((SYSTEM/'diagnose-orchestration-failures.yaml').read_bytes())
    step = next(s for s in lib['steps'] if s['name']=='merge-and-publish')
    ps, wrapper, payload = [root/p for p in ('merge.ps1','driver.ps1','rollup.json')]
    ps.write_text(step['script'],encoding='utf-8',newline='\n')
    # Only the test driver injects the child output from disk; exercise the unmodified merge script.
    wrapper.write_text("$ErrorActionPreference='Stop'\n& $args[0] ([IO.File]::ReadAllText($args[1])) $args[2] $args[3] $args[4] 'http://localhost' $args[4] 'fixture'\n",encoding='utf-8',newline='\n')
    if seed is not None:
        seed_path=root/'old ledger.json'; write(seed_path,seed)
        subprocess.run(['dotnet','dnx','Zakira.Exchange@0.3.2','--yes','--','--db',str(db),'create','orchestration-diagnoses',name,'--data-file',str(seed_path)],check=True,capture_output=True,timeout=60)
    config,broken=root/'actionview.json',root/'bad-config.json'
    write(config,{'dataDirectory':str(av)}); write(broken,{'dataDirectory':str(ps)})

    def publish(item, configpath, expect=0):
        write(payload,{'results':[{'finalContent':'[final]\n'+json.dumps(item)}]})
        result=subprocess.run(['pwsh','-NoProfile','-File',str(wrapper),str(ps),str(payload),name,str(db),str(SCRIPTS)],
            env={**os.environ,'ACTIONVIEW_CONFIG':str(configpath),'XDG_CONFIG_HOME':str(root)},cwd=root,capture_output=True,timeout=90)
        assert result.returncode==expect,(result.returncode,result.stderr[-800:])
        if expect: return None
        return json.loads(result.stdout.decode('utf-8-sig').strip().splitlines()[-1])

    def read():
        with closing(sqlite3.connect(db.as_uri()+'?mode=ro',uri=True)) as c:
            return json.loads(c.execute('select data from memories where category=? and key=?',('orchestration-diagnoses',name)).fetchone()[0])

    publish(incoming,broken,1)
    pending=read(); assert pending['lastPublishedHash']==(seed['lastPublishedHash'] if seed else '')
    assert any(signature==f['signature'] and incoming['runId'] in f['runIds'] for f in pending['failures'])
    assert not list((av/'inbox').glob('*.json'))
    sent=publish(incoming,config); assert sent['action']=='published' and sent['parseErrors']==0
    same=publish(incoming,config); assert same['action']=='unchanged'
    final=read(); assert final['lastPublishedHash'] and final['lastPublishedHash']!=pending['lastPublishedHash']
    new,=[f for f in final['failures'] if f['signature']==signature]
    assert new['runIds']==[incoming['runId']] and new['occurrences']==1
    assert new['explanation']==incoming['explanation'] and new['failingSteps']==incoming['failingSteps']
    if seed: assert [f for f in final['failures'] if f['signature']!=signature]==seed['failures']
    card,=[json.loads(p.read_bytes().decode('utf-8-sig')) for p in (av/'inbox').glob('*.json')]
    assert card['id']==sent['entryId'] and any(c.get('id')=='failure-'+signature for c in card['content'])
    print(f"PASS: saved {len(final['failures'])} diagnoses including full text; failed submission, successful retry and deduplicated replay")


if __name__=='__main__':
    fixture=dict(orchestrationName='fixture-ledger',orchestrationFound=False,signature='1234567890abcdef',runId='1234567890ab',
        executionId='1234567890ab',rootCause='Fixture cause',explanation=('A \"quoted\" é & 🤖\\line\n' * 2800),fixTarget='unknown',
        failingSteps=[{'name':'fixture-step','error':'Denied','status':'Failed','errorCategory':'Unknown'}],confidence='high')
    with tempfile.TemporaryDirectory(prefix='ledger-publish-') as tmp:
        check(Path(tmp),fixture)
