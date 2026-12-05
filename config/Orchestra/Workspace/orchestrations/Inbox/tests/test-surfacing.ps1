#requires -Version 7
# Run the actual gate, card and opt-in To Do builders with a synthetic diff. Never publishes.
$ErrorActionPreference = 'Stop'
Import-Module powershell-yaml
$flow = ConvertFrom-Yaml (Get-Content (Join-Path $PSScriptRoot '../inbox-triage.yaml') -Raw)
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('triage-fixture-' + [guid]::NewGuid().ToString('N') + '.ps1')
function Invoke-Step([string]$name, [string[]]$arguments) {
    $script = ($flow.steps | Where-Object name -eq $name).script
    [IO.File]::WriteAllText($tmp, $script)
    $out = $diff | pwsh -NoLogo -NoProfile -File $tmp @arguments
    if ($LASTEXITCODE) { throw "$name failed" }
    return ($out | ConvertFrom-Json)
}
try {
    $hot = @{ source='teams'; subject='Approval'; priority='P0'; priorityRank=0; priorityReason='Due within 2 hours';
              deadlineUtc='2026-12-03T10:00:00+00:00'; status='active'; category='wait-reply'; zakiraKey='msg:test';
              firstSeenAt=[datetimeoffset]::UtcNow.ToString('o'); webLink='https://teams.microsoft.com/' }
    $row = @{classify='new';data=$hot}
    $diff = @{upserts=@($row)} | ConvertTo-Json -Depth 10 -Compress
    if (-not (Invoke-Step 'gate-noteworthy-activity' @('false','false')).noteworthy) { throw 'New priority wait-reply did not notify' }
    if ((Invoke-Step 'gate-noteworthy-activity' @('false','true')).noteworthy) { throw 'Dry-run notified' }
    $card = Invoke-Step 'build-actionview-entry' @($PSScriptRoot,'fixture.db','fixture','entry','group','false','false','run')
    if (-not $card.pinned -or $card.severity -ne 'high' -or $card.content[0].title -notlike 'Priority first*') { throw 'Priority item not first/pinned' }
    $row.classify='carry'; $hot.category='needs-action'
    $diff = @{upserts=@($row)} | ConvertTo-Json -Depth 10 -Compress
    if ((Invoke-Step 'gate-noteworthy-activity' @('false','false')).noteworthy) { throw 'Unchanged priority item notified again' }
    $todo = Invoke-Step 'build-todo-payloads' @('Inbox','true','false','24')
    if ($todo.count -ne 1 -or $todo.items[0].importance -ne 'high' -or $todo.items[0].dueDate -ne $hot.deadlineUtc) { throw 'Urgent To Do lost its priority or deadline' }
    'PASS: notification gate, dry-run, priority-first card, deadline task'
} finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}
