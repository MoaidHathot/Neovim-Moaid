"""Orchestra poll fetcher. A per-poll binding makes calls to the native Teams MCP.

The operator controls sign-in in the existing authentication inbox. No OAuth code,
browser, stdio tool process, or provider token belongs in the activity scanner.
"""
import asyncio
import http.client
import json
import re
import sys
from datetime import timedelta
from urllib.parse import urlsplit

from activity_store import HORIZON, utc
from teams_activity import collect, unpack
from teams_scan_requests import ScanUnavailable, service_one

TOOLS = frozenset(('GetUserPresence', 'ListChats', 'SearchTeamMessagesQueryParameters',
                   'ListTeams', 'ListChannels', 'ListChannelMessages', 'ListChannelMessageReplies'))


def managed_call(binding):
    if not isinstance(binding, dict) or binding.get('name') != 'teams' or not re.fullmatch(r'[A-F0-9]{64}', binding.get('key', '')):
        raise ScanUnavailable('A host-managed Teams connection is required')
    # This is a local capability, not a remote endpoint from the scan request. Use
    # http.client so environment proxies and redirect responses cannot forward it.
    url = urlsplit(binding.get('url', ''))
    if not url.port or url.geturl() != f'http://127.0.0.1:{url.port}/watcher-mcp/call':
        raise ScanUnavailable('Invalid managed Teams connection address')

    def send(name, args):
        if name not in TOOLS:
            raise ScanUnavailable('Tool is not part of this Teams scan')
        connection = http.client.HTTPConnection('127.0.0.1', url.port, timeout=150)
        try:
            payload = json.dumps({'name': name, 'arguments': args}, separators=(',', ':')).encode('utf-8')
            connection.request('POST', '/watcher-mcp/call', body=payload,
                               headers={'Content-Type': 'application/json', 'X-Orchestra-Watcher-Key': binding['key']})
            response = connection.getresponse()
            if response.status != 200:
                raise ScanUnavailable(f'Teams connection unavailable (HTTP {response.status}); check the Orchestra authentication inbox')
            data = response.read(32 * 1024 * 1024 + 1)
            if len(data) > 32 * 1024 * 1024:
                raise ScanUnavailable('Remote Teams page exceeded the scan size limit')
            result = json.loads(data)
            if result.get('isError'):
                raise ScanUnavailable(f'The remote Teams service rejected {name}')
            value = result.get('structuredContent')
            if value is None:
                value = next((b['text'] for b in result.get('content', []) if b.get('type') == 'text'), None)
            value = unpack(value)
            if not isinstance(value, dict):
                raise ScanUnavailable(f'No structured Teams response for {name}')
            return value
        finally:
            connection.close()

    async def call(name, **args):
        return await asyncio.to_thread(send, name, args)
    return call


async def scan(call, request):
    me = request['me']; start, end = utc(request['start']), utc(request['end'])
    if not me.get('id') or not me.get('uniqueName') or not timedelta(0) <= end-start <= HORIZON:
        raise ScanUnavailable('Missing Teams account identity or invalid scan window')
    # The activity/checkpoint is scoped to the user's resolved identity. Do not mix in
    # another account selected for the hosted Teams connection.
    if (await call('GetUserPresence')).get('id', '').casefold() != me['id'].casefold():
        raise ScanUnavailable('The Teams connection is signed in to a different account than this scan')
    stats = {}
    rows = await collect(call, me, *request['filters'], start, end, stats)
    return {'rows': rows, 'stats': stats}


async def fetch(request, **options):
    async def run(job):
        return await scan(managed_call(request.get('managedMcp')), job)
    outcome = await service_one(run, **options)
    return {'protocolVersion': '1', 'items': [], 'diagnostics': {'message': 'Teams source: ' + outcome}}


if __name__ == '__main__':
    print(json.dumps(asyncio.run(fetch(json.load(sys.stdin))), separators=(',', ':')))
