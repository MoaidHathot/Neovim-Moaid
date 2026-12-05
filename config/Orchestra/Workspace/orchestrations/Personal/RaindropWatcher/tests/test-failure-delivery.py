"""Exercise the two failure publishers in a private ActionView inbox and Zakira DB. No real bookmarks."""

import argparse
import json
import os
import sqlite3
import subprocess
import tempfile
from contextlib import closing
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread

import yaml

SUITE = Path(__file__).resolve().parents[1]
SCRIPTS = SUITE / 'tools' / 'scripts'
CATEGORY = 'raindrop-watcher-state'
GOOD, FAILED_MOVE, REJECTED, HEALTHY = ('970000001', '970000002', '970000003', '970000004')
PARENT, CHILD, NAME = '0123456789ab', 'fedcba987654', 'fixture-processor'
TITLE = 'Café "quoted" & space'
URL = 'https://example.test/article?a=1&b=2'
CAUSE = 'Denied: "quoted", café & tea.\nNo article body.'
STAMP = '2026-01-03T19:11:23.1234567Z'


def write(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False), encoding='utf-8')


def check(cli, root):
    av, db = root / 'cards', root / 'orchestra' / 'zakira.db'
    db.parent.mkdir()
    config = root / 'actionview.json'
    write(config, {'dataDirectory': str(av)})
    env = {**os.environ, 'ACTIONVIEW_CONFIG': str(config), 'XDG_CONFIG_HOME': str(root)}

    def run(argv, *, stdin=None, expect=0, settings=env):
        result = subprocess.run(argv, cwd=root, env=settings, input=stdin, encoding='utf-8', errors='replace',
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
        assert result.returncode == expect, (result.returncode, result.stdout[-3000:])
        return result.stdout

    def state(rid):
        with closing(sqlite3.connect(db.as_uri() + '?mode=ro', uri=True)) as conn:
            return json.loads(conn.execute('select data from memories where category=? and key=?', (CATEGORY, rid)).fetchone()[0])

    def cards(id):
        docs = [json.loads(p.read_bytes().decode('utf-8-sig')) for p in (av / 'inbox').glob('*.json')]
        return [d for d in docs if d['id'] == id]

    def notice(kind, rid, msg):
        card, = cards(f'raindrop-{kind}-{rid}')
        alert, = [b for b in card['content'] if b['type'] == 'alert']
        assert alert['body'] == msg and alert['label'] == ('Error' if kind == 'error' else 'Last error')
        assert card['actions'][0]['command']['args'] == ['/c', 'start', '', f'https://app.raindrop.io/my/0/item/{rid}/edit']
        if kind == 'dead-letter':
            assert card['actions'][1]['command']['args'] == ['/c', 'start', '', 'https://app.raindrop.io/my/42']
        args = card['actions'][-1]['command']['args']
        assert Path(args[2]).samefile(SCRIPTS / 'reprocess-raindrop.ps1') and args[-1] == rid
        assert next(b['url'] for b in card['content'] if b['type'] == 'link') == URL
        return next(b['pairs'] for b in card['content'] if b['type'] == 'keyValue')

    for rid in (GOOD, FAILED_MOVE, REJECTED):
        seed = dict(raindropId=rid, status='processing', attempts=3, queuedAt=STAMP, noteHash='abc123', title=TITLE, url=URL)
        run(['dotnet', 'dnx', 'Zakira.Exchange', '--yes', '--', '--db', str(db), 'create', CATEGORY, rid, '--data', json.dumps(seed)])

    class History(BaseHTTPRequestHandler):
        def do_GET(self):
            child = self.path.rsplit('/', 1)[-1]
            assert self.path == f'/api/history/{NAME}/{child}'
            if child not in (CHILD, 'bad000000000'):
                self.send_error(404)
                return
            data = dict(runId=child, orchestrationName=NAME, parentExecutionId=PARENT if child == CHILD else 'wrong-parent',
                        parentStepName='dispatch-processor', steps=[dict(name='fetch-readable', status='Failed', errorMessage=CAUSE)])
            self.send_response(200)
            self.send_header('Content-Type', 'application/json; charset=utf-8')
            self.end_headers()
            self.wfile.write(json.dumps(data).encode())

        def log_message(self, *args):
            pass

    with HTTPServer(('127.0.0.1', 0), History) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for rid, cid in [(GOOD, CHILD), (FAILED_MOVE, 'bad000000000'), (REJECTED, '404000000000')]:
                payload = dict(orchestration={'runId': PARENT}, refs={'api': {'run': f'http://127.0.0.1:{server.server_port}/api/history/parent/{PARENT}'}},
                               steps=[dict(name='dispatch-processor', status='Failed', errorMessage='Parent fallback', childExecutionId=cid, childOrchestrationName=NAME)])
                run(['pwsh', '-NoProfile', '-File', str(SCRIPTS / 'hook-mark-failed.ps1'), rid, URL, TITLE], stdin=json.dumps(payload))
                expected = 'fetch-readable: ' + CAUSE if cid == CHILD else 'Parent fallback'
                record, facts = state(rid), notice('error', rid, expected)
                assert record['status'] == 'failed' and record['lastError'] == expected and record['queuedAt'] == STAMP
                assert facts['Processor run'] == PARENT
                if rid == FAILED_MOVE:
                    assert 'Child run' not in facts  # contradicting record must not be attributed to this parent
                else:
                    assert cid in facts['Child run']  # a missing history API does not erase the native pointer
        finally:
            server.shutdown()
            thread.join()
    print('PASS failure hook: verified child, unrelated child, unavailable child; exact alert body and actions')

    # This file-based dotnet app is the only Raindrop CLI the private tracker can call.
    fake = root / 'fake-move.cs'
    fake.write_text('''#:property PublishAot=false
if (args.Length != 6 || args[0] != "move" || args[2] != "--to-collection" || args[3] != "42" || args[4] != "--add-tag" || args[5] != "dead-letter") return 9;
File.AppendAllText(Environment.GetEnvironmentVariable("FIXTURE_MOVES")!, args[1] + "\\n");
return args[1] == "970000002" ? 8 : 0;
''', encoding='utf-8')
    track = yaml.safe_load((SUITE / 'raindrop-tracker.yaml').read_bytes())
    steps = {s['name']: s for s in track['steps']}
    scan = root / 'empty-scan'
    scan.mkdir()

    def tick(name, ids, broken=False):
        def stub(step, template):
            edges = {k: v for k, v in steps[step].items() if k in ('name', 'dependsOn', 'when')}
            return {**edges, 'type': 'Transform', 'template': template}

        bookmarks = [{'_id': id, 'title': TITLE, 'link': URL} for id in [*ids, HEALTHY]]
        # Preserve the shipped DAG, selectors, move, delivery assertion and rolling publisher.
        # Replace network input, tag changes and the actual async dispatch with inert probes.
        runsteps = [stub('bootstrap-config', '{"inboxCollectionId":41,"deadLetterCollectionId":42}'),
                    stub('list-inbox', json.dumps({'ok': True, 'count': len(bookmarks), 'items': bookmarks})),
                    stub('gate-empty', json.dumps(bookmarks)), steps['load-state'], steps['select-dispatchable'],
                    stub('mark-queued', '{}'), stub('strip-workflow-tags', '{}')]
        for n in ('dead-letter-move', 'check-dead-letter-delivery', 'dispatch', 'publish-rolling-status'):
            s = dict(steps[n]) if n != 'dispatch' else stub(n, '{"dispatched":[{"raindropId":"' + HEALTHY + '","executionId":"probe"}]}')
            if 'scriptFile' in s:
                s['scriptFile'] = str(SUITE / s['scriptFile'])
            runsteps.append(s)
        variables = {k: track['variables'][k] for k in ('maxAttempts', 'maxDispatchPerTick', 'stuckThresholdMinutes', 'zakiraCategory')}
        workflow = {k: v for k, v in track.items() if k in ('onStepFailure', 'defaultRetryPolicy')}
        definition, report, moves = [root / (name + suffix) for suffix in ('-workflow.json', '-report.json', '-moves.txt')]
        # These are different definitions. Keep each registry private so a previous
        # namesake cannot supply the prior scenario's Transform inputs.
        write(definition, {**workflow, 'name': 'fixture-tracker-' + name, 'description': 'Isolated failure delivery test',
                           'variables': {**variables, 'raindropCli': str(fake)}, 'steps': runsteps})
        settings = {**env, 'FIXTURE_MOVES': str(moves)}
        if broken:
            # A real ActionView failure after the collection move. It must not cause another move.
            blocked = root / 'blocked-config.json'
            write(blocked, {'dataDirectory': str(fake)})  # a file cannot be an inbox directory
            settings['ACTIONVIEW_CONFIG'] = str(blocked)
        code = 1 if FAILED_MOVE in ids or broken else 0
        run(['dotnet', str(cli), 'exec', '--no-config', '--no-interactive', '--quiet', '--run-timeout', '100',
             '--orchestrations-path', str(scan), '--data-path', str(root / ('host-' + name)), '--run-file', str(definition),
             '--report', 'json', '--report-output', str(report)], settings=settings, expect=code)
        data = json.loads(report.read_bytes())
        records = {s['name']: s for s in data['steps']}
        assert records['dispatch']['status'] == 'Succeeded' and json.loads(records['select-dispatchable']['content'])['selectedCount'] == 1, [(s['name'], s['status'], s.get('content', '')[:1100]) for s in records.values()]
        assert (moves.read_text().splitlines() if moves.exists() else []) == ids, 'missing or repeated collection move'
        result = json.loads(records['dead-letter-move']['content'])
        gate = records['check-dead-letter-delivery']
        assert (data['status'], gate['status'], result['ok']) == (('Failed', 'Failed', False) if code else ('Succeeded', 'Skipped', True)), gate
        if code:
            assert (REJECTED if broken else FAILED_MOVE) in gate['errorMessage']
        return {r['raindropId']: (r['moved'], r['zakiraUpdated'], r['actionViewPublished']) for r in result['deadLettered']}

    before = state(FAILED_MOVE)
    assert tick('mixed', [GOOD, FAILED_MOVE]) == {GOOD: (True, True, True), FAILED_MOVE: (False, False, False)}
    completed = state(GOOD)
    assert completed['status'] == 'dead-lettered' and completed['attempts'] == 3 and completed['noteHash'] == 'abc123'
    assert completed['queuedAt'] == STAMP and completed['title'] == TITLE and completed['lastError'] == 'fetch-readable: ' + CAUSE
    assert CHILD in notice('dead-letter', GOOD, completed['lastError'])['Child run']
    assert before == state(FAILED_MOVE) and not cards('raindrop-dead-letter-' + FAILED_MOVE)
    assert not cards('raindrop-watcher-status'), 'routine watcher cards must never be published'
    rolling, = cards('raindrop-delivery-failure')
    assert rolling['content'][0]['pairs']['Dead-lettered this tick'] == '1'
    section = next(b for b in rolling['content'] if b.get('title') == 'Dead-lettered (this tick)')
    assert FAILED_MOVE in section['content'][0]['body'] and rolling['actions'][1]['command']['args'] == ['/c', 'start', '', 'https://app.raindrop.io/my/42']
    print('PASS mixed tick: one real state transition, failed move untouched, healthy dispatch, visible rolling details')
    assert tick('rejected', [REJECTED], broken=True) == {REJECTED: (True, True, False)}
    assert state(REJECTED)['status'] == 'dead-lettered' and not cards('raindrop-dead-letter-' + REJECTED)
    print('PASS rejected notice: failed tick, move recorded exactly once, healthy dispatch still runs')
    assert tick('empty', []) == {}
    assert not cards('raindrop-watcher-status') and len(cards('raindrop-delivery-failure')) == 1, 'healthy ticks must not enqueue another card'
    print('PASS no dead letters: delivery check skipped and healthy dispatch succeeds')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cli-dll', required=True, type=Path)
    scratch_root = Path(tempfile.gettempdir()) / 'opencode'
    scratch_root.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='raindrop-delivery-', dir=scratch_root) as scratch:
        check(parser.parse_args().cli_dll.resolve(strict=True), Path(scratch))
