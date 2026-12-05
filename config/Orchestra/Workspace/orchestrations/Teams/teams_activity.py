"""Read the workspace's existing Teams MCP over one stdio session per scan."""
import asyncio
import html
import json
import os
import re
import sys
from contextlib import asynccontextmanager, closing
from datetime import datetime, timedelta, timezone
from fnmatch import fnmatchcase
from pathlib import Path
from urllib.parse import parse_qs, quote, unquote, urlsplit

from activity_store import acknowledge, connect, pending, record, scope_for, stamp, utc, window


def unpack(value):
    # The proxy returns either JSON, a text preamble + JSON, or a Graph rawResponse wrapper.
    while True:
        if isinstance(value, str):
            pos = re.search(r'[\[{]', value)
            if not pos:
                raise ValueError('Teams MCP returned no JSON')
            value = json.loads(value[pos.start():])
        elif isinstance(value, dict) and 'rawResponse' in value:
            value = value['rawResponse']
        elif isinstance(value, dict) and list(value) == ['result']:
            value = value['result']
        else:
            return value


@asynccontextmanager
async def teams_session():
    config = Path(__file__).resolve().parents[3] / 'orchestra.mcp.json'
    server = next(s for s in json.loads(config.read_text(encoding='utf-8-sig'))['mcps'] if s['name'] == 'teams')
    if not server.get('enabled', True) or server['type'] != 'local':
        raise ValueError('Expected an enabled local teams MCP in orchestra.mcp.json')

    def expand(s):
        return re.sub(r'\$\{(\w+)\}', lambda m: os.environ[m[1]], s)

    cmd, args = server['command'], list(map(expand, server['arguments']))
    if cmd == 'dnx':  # Avoid the Windows cmd wrapper and use the same registered package/auth settings.
        cmd, args = 'dotnet', ['dnx', *args]
    proc = await asyncio.create_subprocess_exec(cmd, *args, cwd=config.parent,
        env={**os.environ, **{k: expand(v) for k, v in server.get('environment', {}).items()}},
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL, limit=32 * 1024 * 1024)
    seq = 0

    async def send(frame):
        proc.stdin.write((json.dumps({'jsonrpc': '2.0', **frame}) + '\n').encode())
        await proc.stdin.drain()

    async def request(method, params):
        nonlocal seq
        seq += 1
        await send(dict(id=seq, method=method, params=params))
        async with asyncio.timeout(150):
            while line := await proc.stdout.readline():
                if not line.lstrip().startswith(b'{'):  # dotnet startup banner
                    continue
                msg = json.loads(line)
                if 'method' in msg:  # notifications or server-initiated ping
                    if 'id' in msg:
                        reply = {'result': {}} if msg['method'] == 'ping' else {'error': {'code': -32601, 'message': 'Unsupported method'}}
                        await send({'id': msg['id'], **reply})
                    continue
                if msg.get('id') == seq:
                    if 'error' in msg:
                        raise RuntimeError(f"Teams MCP {params.get('name', method)}: JSON-RPC error {msg['error'].get('code')}")
                    return msg['result']
        raise RuntimeError('Teams MCP closed the connection')

    try:
        await request('initialize', dict(protocolVersion='2025-06-18', capabilities={}, clientInfo=dict(name='orchestra-teams-activity', version='1')))
        await send(dict(method='notifications/initialized'))

        async def call(name, **kwargs):
            result = await request('tools/call', dict(name=name, arguments=kwargs))
            if result.get('isError'):
                text = ' '.join(x.get('text', '') for x in result.get('content', []))
                reason = re.search(r'too large|exceed\w*|throttl\w*|unauthori[sz]ed|forbidden|timed? out|\b[45]\d\d\b', text, re.I)
                raise RuntimeError(f"Teams MCP {name} failed" + (f' ({reason[0]})' if reason else ''))
            return unpack(result.get('structuredContent') or result['content'][0]['text'])

        yield call
    finally:
        proc.stdin.close()
        try:
            await asyncio.wait_for(proc.wait(), 5)
        except TimeoutError:
            proc.kill()
            await proc.wait()


def patterns(text):
    return [re.sub(r'\s*/\s*', '/', part.strip()).casefold() for part in text.split(',') if part.strip()]


def matches(rules, *values):
    return any(fnmatchcase((v or '').casefold(), rule) for rule in rules for v in values)


def plain(text):
    return ' '.join(html.unescape(re.sub(r'<[^>]+>', ' ', text or '')).split())


async def search_window(call, start, end):
    """Drain a half-open interval. Subdivide busy ranges rather than walking past Graph's deep-page limit."""
    offset = 0
    pages = set()
    while True:
        query = f'sent>={stamp(start)} AND sent<{stamp(end)}'
        data = await call('SearchTeamMessagesQueryParameters', queryString=query, **{'from': offset, 'size': 25})
        container = data['value'][0]['hitsContainers'][0]
        hits = container.get('hits', [])
        for hit in hits:
            yield hit['resource'], hit.get('summary', '')
        if not container['moreResultsAvailable']:
            return
        signature = tuple(h.get('hitId') or h['resource']['id'] for h in hits)
        offset += len(hits)
        if not hits or signature in pages or offset >= 1000:
            if end - start <= timedelta(seconds=1):
                raise RuntimeError('Cannot exhaust Teams search page; checkpoint retained')
            middle = start + (end - start) / 2
            for left, right in ((start, middle), (middle, end)):
                async for item in search_window(call, left, right):
                    yield item
            return
        pages.add(signature)


async def stream(call, tool, field, **args):
    seen = set()
    while True:
        data = await call(tool, **args)
        for item in data[field]:
            yield item
        link = data.get('nextLink')
        if not link and not data.get('hasMoreResults'):
            return
        if not link or link in seen:
            raise RuntimeError(f'Incomplete {tool} pagination')
        seen.add(link)
        args['nextLink'] = link


async def collect(call, me, team_rules, channel_rules, exclusions, start, end, stats=None):
    if stats is None:
        stats = {}
    chats = await call('ListChats', fetchAllPages=True)
    if chats.get('hasMoreResults'):
        raise RuntimeError('Incomplete Teams chat membership list')
    chat_names = {c['id']: c.get('topic') for c in chats['chats'] if not matches(exclusions, c['id'], c.get('topic'))}
    channels = {}
    if team_rules or channel_rules:
        for t in (await call('ListTeams'))['teams']:
            if team_rules and not matches(team_rules, t['id'], t['displayName']):
                continue
            for c in (await call('ListChannels', teamId=t['id'], select='id,displayName'))['channels']:
                name = t['displayName'] + '/' + c['displayName']
                if not channel_rules or matches(channel_rules, c['id'], c['displayName'], name):
                    channels[c['id']] = (t['id'], name)

    stats.update(chatsInScope=len(chat_names), channelsInScope=len(channels), threadsChecked=0)

    messages = {}
    own_ids = {v.casefold() for v in (me.get('id'), me.get('mail'), me['uniqueName']) if v}

    def add(m, cid, name, channel=False, parent=None, summary=''):
        created = utc(m['createdDateTime'])
        if not start <= created < end or m.get('messageType', 'message') != 'message' or m.get('deletedDateTime'):
            return
        sender = m.get('from') or {}
        sender = sender.get('emailAddress') or sender.get('user') or sender.get('application') or sender
        author = sender.get('displayName') or sender.get('name')
        address = sender.get('address') or sender.get('userPrincipalName')
        body = (m.get('body') or {}).get('content') or summary
        if not sender or '<systemEventMessage' in body or any(v and v.casefold() in own_ids for v in (address, sender.get('id'))):
            return
        mid = m['id']
        url = m.get('webLink') or m.get('webUrl')
        if not url:
            url = f'https://teams.microsoft.com/l/message/{quote(cid, safe="")}/{quote(mid, safe="")}'
        parent = parent or m.get('replyToId') or parse_qs(urlsplit(url).query).get('parentMessageId', [None])[0]
        if parent == mid:
            parent = None
        if channel and parent and 'parentMessageId=' not in url:
            url += ('&' if '?' in url else '?') + 'parentMessageId=' + quote(parent, safe='')
        key = json.dumps([cid, mid], separators=(',', ':'))
        mentions = [((a.get('mentioned') or {}).get('user') or {}).get('id') for a in m.get('mentions', [])]
        messages[key] = dict(activityId=key, id=mid, source='channel' if channel else 'dm',
                             conversationKind='channel' if channel else 'meeting' if 'meeting_' in cid else 'chat',
                             chatOrChannelId=cid, chatOrChannelName=name or author or cid,
                             subject=m.get('subject') or '', threadRootId=parent, webLink=url,
                             author=dict(name=author, address=address), createdDateTime=stamp(created),
                             bodyPreview=plain(body)[:600], importance=m.get('importance') or 'normal',
                             isMention=bool(me.get('id') and me['id'] in mentions),
                             hasAttachments=bool(m.get('attachments')))

    left = start
    while left < end:
        right = min(end, left + timedelta(hours=6))
        async for m, summary in search_window(call, left, right):
            identity = m.get('channelIdentity') or {}
            cid = identity.get('channelId') or m.get('chatId')
            if not cid:
                match = re.search(r'/l/message/([^/]+)', m.get('webLink') or '')
                cid = unquote(match[1]) if match else None
            if cid in chat_names:
                add(m, cid, chat_names[cid], summary=summary)
            elif cid in channels:
                add(m, cid, channels[cid][1], channel=True, summary=summary)
        left = right

    # Graph orders channel roots by the last modification of the entire chain. Inspect
    # replies BEFORE deciding to stop: an old root can have a reply from this morning.
    for cid, (team, name) in channels.items():
        ids = dict(teamId=team, channelId=cid)
        # Small pages also fit the proxy's byte limit for HTML-heavy conversations.
        async for root in stream(call, 'ListChannelMessages', 'messages', top=10, **ids):
            stats['threadsChecked'] += 1
            add(root, cid, name, channel=True)
            latest = utc(root.get('lastModifiedDateTime') or root['createdDateTime'])
            async for reply in stream(call, 'ListChannelMessageReplies', 'replies', messageId=root['id'], maxReplies=15, **ids):
                latest = max(latest, utc(reply.get('lastModifiedDateTime') or reply['createdDateTime']))
                add(reply, cid, name, channel=True, parent=root['id'])
            if latest < start:
                break
    return sorted(messages.values(), key=lambda m: (m['createdDateTime'], m['activityId']), reverse=True)


async def main():
    env = os.environ
    me = json.load(sys.stdin)
    filters = [patterns(env.get('TEAMS_' + k, '')) for k in ('TEAMS', 'CHANNELS', 'EXCLUDE')]
    scope = scope_for(me['uniqueName'], env.get('TEAMS_CONSUMER', 'manual'), *filters)
    since = env.get('TEAMS_SINCE', '').strip()
    preview = bool(since) or env.get('TEAMS_PREVIEW', '').lower() == 'true'
    defer = env.get('TEAMS_DEFER', '').lower() == 'true'
    limit = int(env.get('TEAMS_BATCH', '0'))
    if limit < 0:
        raise ValueError('batchSize must be non-negative')
    end = datetime.now(timezone.utc).replace(microsecond=0)
    with closing(connect(preview=preview)) as db:
        start, clamped = window(db, scope, end, since)
        warnings = ['Lookback clamped to seven days.'] if clamped else []
        complete = False
        rows = []
        stats = {}
        try:
            # Return a recoverable incomplete scan before Orchestra's hard step timeout.
            async with asyncio.timeout(2100), teams_session() as call:
                rows = await collect(call, me, *filters, start, end, stats)
            complete = True
            if (filters[0] or filters[1]) and not stats['channelsInScope']:
                warnings.append('No joined channels matched the team/channel filters.')
        except Exception as exc:
            # Keep mail triage usable when Teams is unavailable. Never mistake this for an empty scan.
            while isinstance(exc, BaseExceptionGroup):
                exc = exc.exceptions[0]
            warnings.append(f'Teams scan incomplete; checkpoint unchanged: {type(exc).__name__}: {str(exc)[:240]}')
        if complete and not preview:
            record(db, scope, end, rows)
        if not preview:
            rows = pending(db, scope, limit, deferred=defer)
            count, = db.execute('SELECT count(*) FROM deliveries WHERE scope=? AND payload IS NOT NULL', (scope,)).fetchone()
        else:
            if not since:
                delivered = {k for k, in db.execute('SELECT id FROM deliveries WHERE scope=? AND payload IS NULL', (scope,))}
                rows = [r for r in rows if r['activityId'] not in delivered]
                known = {r['activityId']: r for r in pending(db, scope)}
                known.update((r['activityId'], r) for r in rows)
                rows = sorted(known.values(), key=lambda r: (r['createdDateTime'], r['activityId']), reverse=True)
            count = len(rows)
            if limit:
                rows = rows[:limit]
        receipt = {'scope': scope, 'ids': [r['activityId'] for r in rows]} if not preview else None
        print(json.dumps(dict(windowStartUtc=stamp(start), windowEndUtc=stamp(end), complete=complete,
                              warnings=warnings, coverage=stats, messageCount=len(rows), remaining=count-len(rows),
                              messages=rows, receipt=receipt if defer else None)), flush=True)
        if not defer:
            acknowledge(db, receipt)


if __name__ == '__main__':
    asyncio.run(main())
