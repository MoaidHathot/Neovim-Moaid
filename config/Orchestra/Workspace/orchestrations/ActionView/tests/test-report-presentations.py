"""Exercise the actual display builders without running a tracker, button, LLM or network operation.
Usage: python -B test-report-presentations.py --cli <ActionView.Cli.dll> --templates <template directory>
"""
import argparse
import json
import shutil
import subprocess
import tempfile
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]


def check(cli, templates, temp):
    dest = temp / 'data/templates'
    dest.mkdir(parents=True)
    for template in templates.glob('*.json'):
        if not template.name.startswith('.'):
            shutil.copyfile(template, dest / template.name)
    cfg = temp / 'actionview.json'
    cfg.write_text('{"dataDirectory":"data"}', encoding='utf-8')

    def run(argv, stdin=None):
        cp = subprocess.run(argv, cwd=temp, input=stdin, encoding='utf-8', capture_output=True, timeout=30)
        assert cp.returncode == 0, cp.stderr or cp.stdout
        return cp.stdout

    def render(file, step, args, stdin=None):
        doc = yaml.safe_load((ROOT/file).read_text(encoding='utf-8-sig'))
        script = next(s['script'] for s in doc['steps'] if s['name'] == step)
        path = temp / 'render.ps1'
        path.write_text('[Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)\n' + script, encoding='utf-8')
        output = run(['pwsh', '-NoLogo', '-NoProfile', '-File', str(path), *[json.dumps(a) if isinstance(a,dict) else a for a in args]], json.dumps(stdin) if stdin else None)
        return json.loads(output)

    def blocks(content):
        for b in content:
            yield b
            yield from blocks(b.get('content', []))

    def validate(entry):
        path = temp / 'fixture.json'
        path.write_text(json.dumps(entry), encoding='utf-8')
        report = json.loads(run(['dotnet',str(cli),'validate','--strict','--config',str(cfg),'-f',str(path)]))
        assert report['ok'], report
        assert all(b['type'] not in ('question','reviewList') for b in blocks(entry['content']))
        return list(blocks(entry['content']))

    shared = str(ROOT/'Shared/scripts'); db = str(temp/'unused.db')
    original_id = 'A'*80
    message = {'status':'active','priority':'P0','priorityRank':0,'priorityReason':'deadline','category':'needs-action',
               'isMention':True,'folderName':original_id,'source':'mail','subject':'Fixture','zakiraKey':'msg:mail:fixture','webLink':'https://example.test/mail'}
    inbox = render('Inbox/inbox-triage.yaml','build-actionview-entry',[shared,db,'triage-state','fixture','group','false','true','run'],
                   {'upserts':[{'classify':'new','data':message}]})
    content = validate(inbox)
    owners = [b for b in content if b.get('actions')]
    assert len(owners)>=2 and len({b['id'] for b in owners})==len(owners)
    for b in owners:
        folder=b['content'][0]['pairs']['Folder']; assert folder['type']=='copy' and folder['value']==original_id and len(folder['display'])<len(original_id)
        assert [a['label'] for a in b['actions']]==['Mark handled','Dismiss']
        assert all('msg:mail:fixture' in a['command']['args'] and a['onSuccess']=='keep' and a['effect'] for a in b['actions'])

    ask={'priority':'urgent','status':'open','askText':'Please review','recipient':'x@example.test','sentDateTime':'2026-11-13T10:00:00Z','zakiraKey':'wo:abc'}
    waits=validate(render('WaitingOn/waiting-on-tracker.yaml','build-actionview-entry',[{'upserts':[{'data':ask}],'rollup':{}},shared,db,'ledger','ignore','fixture','group','false','true','run']))
    owner=next(b for b in waits if b.get('actions')); assert owner['id']=='ask-wo-abc' and [a['label'] for a in owner['actions']]==['Resolved','Dismiss','Not an ask']
    assert owner['actions'][2]['confirmMessage'] and 'future' in owner['actions'][2]['effect']

    item={'itemId':'abc','action':'Prepare report','priority':'HIGH','status':'open','deadline':'2026-11-13','meetingTitle':'Sync'}
    meeting=validate(render('Meetings/meeting-action-items-followup.yaml','build-actionview-entry',[{'upserts':[{'classify':'overdue','data':item}],'rollup':{}},{},'48',shared,db,'ledger','false','true','group','run']))
    assert '[HIGH]' in next(b['body'] for b in meeting if b['type']=='alert')
    assert [a['label'] for a in next(b for b in meeting if b.get('id')=='item-abc')['actions']]==['Mark done','Dismiss']

    trackers={'my-prs-state:daily-summary':{'found':True,'data':{'rolledAt':'2026-11-13T09:00:00Z','hotCount':2}},
              'action-items-ledger:daily-summary':{'found':True,'data':None},'triage-state:daily-summary':{'found':False},
              'waiting-on-ledger:daily-summary':{'found':True,'data':{'openCount':2},'lastModified':'unknown'}}
    digest=validate(render('Daily/daily-morning-digest.yaml','compose-digest',[{'digestDate':'2026-12-05','weekday':'Saturday','meetingLookaheadHours':14},{'count':0},{'meetings':[]},{'trackers':trackers},'true','true','group','run']))
    pr=next(b for b in digest if b.get('id')=='my-prs-tracker'); assert pr['evidence']['observedAt'].startswith('2026-11-13') and not pr['evidence'].get('requireFresh')
    assert next(b for b in digest if b.get('id')=='meeting-action-items-followup')['defaultCollapsed']
    assert 'evidence' not in next(b for b in digest if b.get('id')=='waiting-on-tracker')
    assert any(b.get('body')=='<<FULL_MARKDOWN:focus>>' for b in digest)

    # Author health is now one section per PR, merged into the existing card rather than a run table.
    prs=[{'prId':i,'title':f'PR {i}','state':'blocked-on-reviewers','reason':'Required vote outstanding',
          'webUrl':f'https://dev.azure.com/example/project/_git/repo/pullrequest/{i}'} for i in range(1,7)]
    ids=set()
    cards=json.loads(run(['pwsh','-NoProfile','-File',str(ROOT/'Shared/scripts/publish-pr-card.ps1'),'preview'],json.dumps({'kind':'health','prs':prs})))
    for pr,card in zip(prs,cards,strict=True):
        ids.add(card['id'])
        bs=validate(card); assert any(b.get('id')=='orchestra-pr-health' for b in bs)
        assert any(b.get('type')=='link' and b.get('url')==pr['webUrl'] for b in bs)
    assert len(ids)==len(prs)

    pipeline=render('Pipelines/zts-official-pipeline-investigator.yaml','shape-investigation-record',[{'pipelineUrl':'https://example.test/run/1'},
        {'pipeline':{'runId':'1','runNumber':'2','definitionName':'Build'},'failure':{'likelyCause':'Example reason'},'nextSteps':['Inspect']},
        {'hasRolloutLink':True,'rolloutLink':'https://example.test/rollout'},'existing-group'])
    p=json.loads(pipeline['actionViewEntryJson']); validate(p)
    assert p['groupId']=='existing-group' and 'Build' in p['groupLabel'] and p['content'][0]['pairs']['RolloutLink']['url']=='https://example.test/rollout'
    print('PASS: six real report builders, strict template validation, scoped actions, stable links, and source freshness')

    # Cached old tracker definitions could still invoke the status script; a healthy,
    # skipped-only tick (the reported screenshot) must not even invoke a publisher.
    scripts = ROOT/'Personal/RaindropWatcher/tools/scripts'
    wrapper = temp/'probe.ps1'
    wrapper.write_text("function dnx { throw 'Unexpected publish on a routine tick' }\n"
                       "& $args[0] -BootstrapJson '{}' -ListInboxJson '{\"count\":1}' "
                       "-SelectionJson '{\"skipped\":[{}]}' -DispatchJson '' -DeadLetterJson '{\"ok\":true,\"deadLettered\":[]}'", encoding='utf-8')
    skipped=json.loads(run(['pwsh','-NoProfile','-File',str(wrapper),str(scripts/'publish-rolling-status.ps1')]))
    assert skipped['ok'] and skipped['published'] is False

    # Use the actual CLI with a private config; reject any attempted delete-before-add.
    wrapper.write_text("param($cli,$cfg,$publisher,$entry)\n"
                       "function dnx { $first = [Array]::IndexOf($args, 'add'); "
                       "if ($first -lt 0 -or $args -contains 'delete') {throw 'Expected only add'}; "
                       "$forward = $args[$first..($args.Count-1)]; & dotnet $cli @forward --config $cfg; $global:LASTEXITCODE=$LASTEXITCODE }\n"
                       "& $publisher -EntryFile $entry; exit $LASTEXITCODE", encoding='utf-8')
    frame=temp/'frame.jpg';frame.write_bytes(b'fixture image')
    video={'id':'same-video','type':'raindrop-video-generic','source':'fixture','title':'First',
           'content':[{'type':'keyValue','label':'Source','pairs':{'URL':'https://example.test','Added at':'fixture'}},
                      {'type':'gallery','images':[{'url':frame.as_uri(),'caption':'First frame'}]}]}
    source=temp/'source.json'
    for title in ('First','Refresh'):
        video['title']=title;original=json.dumps(video);source.write_text(original,encoding='utf-8')
        run(['pwsh','-NoProfile','-File',str(wrapper),str(cli),str(cfg),str(scripts/'submit-actionview-upsert.ps1'),str(source)])
        assert source.read_text(encoding='utf-8')==original
    queued=[json.loads(f.read_bytes()) for f in (temp/'data/inbox').glob('*.json')]
    assert {e['title'] for e in queued}=={'First','Refresh'} and all(e['id']=='same-video' for e in queued)
    assert all(e['content'][1]['images'][0]['url'].startswith('data:image/jpeg;base64,') for e in queued)
    print('PASS: skipped-only tracker tick publishes nothing; Raindrop refresh preserves IDs and inlined gallery media without a delete')


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cli',type=Path,required=True);parser.add_argument('--templates',type=Path,required=True)
    args=parser.parse_args(); assert args.cli.is_file() and args.templates.is_dir()
    scratch=Path(tempfile.gettempdir())/'opencode';scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='actionview-reports-',dir=scratch) as root:
        check(args.cli.resolve(),args.templates.resolve(),Path(root))
