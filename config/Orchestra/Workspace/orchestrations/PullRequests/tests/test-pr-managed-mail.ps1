#Requires -Version 7.5
# Offline contract test for the production mail adapter. No identity provider or real mailbox.
$ErrorActionPreference='Stop'; Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../../Shared/scripts/pr-mail.ps1')
$binding=@{name='mail';url='http://127.0.0.1:1234/watcher-mcp/call';key=('A' * 64)}
$calls=[Collections.Generic.List[string]]::new()
$deny=$false
function Invoke-WebRequest($Uri,$Method,$Headers,[switch]$NoProxy,$MaximumRedirection,$MaximumRetryCount,$TimeoutSec,$ContentType,$Body,$ErrorAction) {
    if ($Uri.AbsoluteUri -cne $binding.url -or $Method -ne 'Post' -or $Headers['X-Orchestra-Watcher-Key'] -cne $binding.key -or
        !$NoProxy -or $MaximumRedirection -ne 0 -or $MaximumRetryCount -ne 0) { throw 'Unexpected transport' }
    $call=ConvertFrom-Json -InputObject $Body -AsHashtable; $calls.Add($call.name)
    if ($deny) { throw 'fixture: access denied' }
    $payload=switch ($call.name) {
        SearchMessagesQueryParameters { if ($call.arguments.queryParameters -cne '?fixture') { throw 'Query not forwarded' }; @{rawResponse=@{value=@()}} }
        GetMessage { if ($call.arguments.id -cne 'fixture-id') { throw 'ID not forwarded' }; @{data=@{body=@{content='fixture message'}}} }
        default { throw 'Unexpected tool' }
    }
    @{Content=(@{content=@(@{type='text';text=($payload | ConvertTo-Json -Depth 8 -Compress)})} | ConvertTo-Json -Depth 8 -Compress)}
}
$page=Invoke-PrMailTool $binding SearchMessagesQueryParameters @{queryParameters='?fixture'}
$msg=Invoke-PrMailTool $binding GetMessage @{id='fixture-id'}
if ($calls.Count -ne 2 -or $page.rawResponse.value.Count -ne 0 -or $msg.data.body.content -cne 'fixture message') {throw 'Expected both managed mail results'}
$policy=@{senders=@('ado@example.test')}; $now=[datetimeoffset]'2026-01-01T10:00:00Z'
foreach ($channel in @($null,$binding)) {
    $deny=$true; $before=$calls.Count
    $cursor=@{live=@{from='2026-01-01T09:00:00Z';to='2026-01-01T10:00:00Z';next='https://graph.microsoft.com/v1.0/me/messages?$skip=50';pending=@('fixture-id')}}
    $saved=$cursor|ConvertTo-Json -Depth 10 -Compress
    $result=Read-PrMentionMail $policy $cursor org project $now $channel
    if ($result.notes.Count -ne 1 -or $result.notes[0] -notmatch 'authentication inbox' -or $result.ids.Count -ne 0 -or
        ($result.cursor|ConvertTo-Json -Depth 10 -Compress) -cne $saved -or $calls.Count -ne ($before+[int]($null -ne $channel))) {
        throw 'Missing or denied access must not retry the tool, lose its cursor, or invoke a different client.'
    }
}
'PASS: both mail tools use the poll binding; missing or denied access preserves the cursor.'
