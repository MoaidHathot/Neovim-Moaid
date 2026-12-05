"""Exercise the actual native dispatcher with a registered, local child and inert move/state probes."""

import argparse
import json
import subprocess
import tempfile
from pathlib import Path

import yaml
from replay import SUITE, definitions, write_json


def check(cli, root):
    definitions(root, 'Max', ('candidate',))
    workflow = json.loads((root / 'candidate.json').read_bytes())
    shipped = yaml.safe_load((SUITE / 'raindrop-processor.yaml').read_bytes())
    steps = {s['name']: s for s in shipped['steps']}

    def probe(name, template):
        # Preserve the actual dependency edges and run conditions; replace only the external operation.
        routing = {k: v for k, v in steps[name].items() if k in ('name', 'dependsOn', 'when', 'enabled')}
        return {**routing, 'type': 'Transform', 'template': template}

    workflow['inputs'] = shipped['inputs']
    workflow['steps'] += [
        steps['dispatch-processor'], steps['child-receipt'], probe('move-to-processed', 'moved'), probe('mark-completed', 'completed'),
    ]
    path = root / 'boundary.json'
    write_json(path, workflow)
    scan = root / 'scan' / 'orchestrations'
    scan.mkdir(parents=True)
    child_name = 'raindrop-article-generic-processor'
    write_json(scan / 'child.json', {'name': child_name, 'description': 'Isolated child fixture',
        'inputs': {k: shipped['inputs'][k] for k in ('title','note')}, 'steps': [{
        'name': 'work', 'type': 'Script', 'shell': 'pwsh', 'arguments': ['{{param.title}}', '{{param.note}}'],
        'script': "if ($args[1] -cne 'quoted \"fixture\" & space') { throw 'Child parameters changed' }; "
                  "if ($args[0] -eq 'Failed') { throw 'Fixture child root cause' }; 'x' * 90000", 'maxOutputBytes': 0}]})
    for name, tags, outcome, expected in (
        ('ok', '["talk"]', 'Succeeded', ('Succeeded', 'Succeeded', 'Succeeded', 'Succeeded', 'Succeeded')),
        ('child-failed', '["talk"]', 'Failed', ('Succeeded', 'Failed', 'Skipped', 'Skipped', 'Skipped')),
        ('conflicting-tags', '["talk","recipe"]', 'Succeeded', ('Failed', 'Skipped', 'Skipped', 'Skipped', 'Skipped')),
    ):
        report = root / (name + '.json')
        cmd = ['dotnet', str(cli), 'exec', '--no-config', '--quiet', '--no-interactive', '--run-timeout', '45',
               '--data-path', str(root / 'host'), '--orchestrations-path', str(scan.parent),
               '--run-file', str(path), '--report', 'json', '--report-output', str(report),
               '--param', 'url=https://example.org/article', '--param', 'title=' + outcome,
               '--param', 'tags=' + tags, '--param', 'note=quoted "fixture" & space', '--param', 'raindropId=123',
               '--param', 'processedCollectionId=42', '--param', 'recipesDirectory=' + str(root)]
        run = subprocess.run(cmd, cwd=root, capture_output=True, timeout=60)
        if not report.exists():
            raise RuntimeError(f'{name}: no run report (CLI exit {run.returncode}): {run.stderr.decode(errors="replace")}')
        result = json.loads(report.read_bytes())
        records = {s['name']: s for s in result['steps']}
        observed = tuple(records[s]['status'] for s in ('route-rules', 'dispatch-processor', 'child-receipt', 'move-to-processed', 'mark-completed'))
        assert observed == expected, (name, observed, expected, records['dispatch-processor'].get('errorMessage'))
        assert (run.returncode == 0) == (name == 'ok'), (name, run.returncode)
        children = [json.loads(p.read_bytes()) for p in (root / 'host' / 'executions' / child_name).glob('*/run.json')]
        children = [r for r in children if r.get('parentExecutionId') == result['runId']]
        assert len(children) == (0 if name == 'conflicting-tags' else 1), 'each dispatch must launch at most one child'
        if name == 'ok':
            assert len(children[0]['finalContent']) >= 90000
            assert json.loads(records['child-receipt']['content']) == {'processor': child_name, 'executionId': children[0]['runId'], 'status': 'succeeded'}
        elif name == 'child-failed':
            assert 'Fixture child root cause' in children[0]['stepRecords']['work']['errorMessage']
        print(f'PASS {name}: {observed}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cli-dll', required=True, type=Path)
    opts = parser.parse_args()
    scratch = Path(tempfile.gettempdir()) / 'opencode'
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='raindrop-guard-', dir=scratch) as out:
        check(opts.cli_dll.resolve(strict=True), Path(out))
