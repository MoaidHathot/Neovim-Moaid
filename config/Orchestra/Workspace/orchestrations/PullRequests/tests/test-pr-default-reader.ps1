#Requires -Version 7.5
# Exercise the actual entrypoint logic without mail access, Azure or the scheduler.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$shared = Join-Path $PSScriptRoot '../../Shared/scripts'
. (Join-Path $shared 'pr-discovery.ps1')
. (Join-Path $shared 'pr-powerreview.ps1')

function Check($Ok, [string]$Why) { if (!$Ok) { throw $Why } }
function Get-PrRepoConfig {
    @{organization='org'; project='proj'; repositories=@(); byKey=@{}; mentionSweepPageSize=40;
      mentionMail=@{senders=@('notifications@example.test')}}
}
function Get-PrCloneInventory($Config, [switch]$Working) { @{dedicated=@{};working=@{}} }
function Invoke-PrDiscovery { throw 'Default selection dispatched to legacy discovery' }
function Invoke-PrMailTool($Connection,$Tool,$Parameters) {
    Check ($Connection.name -eq 'mail') 'Missing mail binding'
    Check ($Tool -eq 'SearchMessagesQueryParameters') 'Unexpected tool'
    if ($script:denyMail) { throw [OperationCanceledException]::new('Offline') }
    @{rawResponse=@{value=@(@{id='sample';subject='PR 12';receivedDateTime=[datetimeoffset]::UtcNow.AddMinutes(-5).ToString('O');
        from=@{emailAddress=@{address='notifications@example.test'}}})};hasMoreResults=$false}
}
function Invoke-PrDiscoveryCli([string[]]$Arguments,$Payload) {
    $script:lastArguments = $Arguments
    $script:lastPayload = $Payload
    Check ($Arguments[0] -eq 'discover' -and $Arguments -contains '--cursor-stdin') 'Unexpected PowerReview command'
    Check (!$Payload.Contains('managedMcp') -and !$Payload.Contains('mail')) 'Mail binding/state forwarded to CLI'
    $script:poll++
    @{items=@();cursor=$script:poll;pending=1;pending_ids=@(17);warnings=@();last_refresh='2026-01-01T00:01:00Z';
      sweep=@{before='2026-01-01T00:00:00Z';skip=([int]$Payload['sweep']?['skip']+40)}}
}

$savedEngine = $env:ORCHESTRA_PR_DISCOVERY
$savedExe = $env:ORCHESTRA_POWERREVIEW_EXE
try {
    $env:ORCHESTRA_PR_DISCOVERY = $null
    $env:ORCHESTRA_POWERREVIEW_EXE = $null
    $script:poll=0
    $script:denyMail=$false
    $request=@{config=@{mode='assigned'};managedMcp=@{name='mail'};cursor=@{
        sweep=@{before='2026-01-01T00:00:00Z';skip=80};pending=@(9);mentioned=@(11);
        mail=@{live=@{from=[datetimeoffset]::UtcNow.AddHours(-1).ToString('O')}}}}
    $initialWatermark=[datetimeoffset]$request.cursor.mail.live.from
    $first=Invoke-PrDiscoveryReader $request
    Check ($lastArguments -contains 'reviewer' -and $lastArguments -notcontains '--preview') 'Scheduled reviewer mode missing'
    Check ($lastPayload.discovery.adaptive_refresh -eq $true) 'Scheduled reads should use adaptive discussion refresh'
    Check (($lastPayload.hints -join ',') -eq '9,11,12') 'Pending, confirmed and mail IDs must be combined'
    Check ($lastPayload.sweep.skip -eq 80 -and $first.cursor.sweep.skip -eq 120) 'Legacy sweep position lost'
    Check ($first.cursor.powerReviewCursor -eq 1 -and $first.cursor.pending[0] -eq 17) 'New cursor not projected'
    Check ([datetimeoffset]$first.cursor.mail.live.from -gt $initialWatermark) 'Successful mail cursor did not advance'
    $request.cursor=$first.cursor
    $script:denyMail=$true
    $previous=$first.cursor.mail.live.from
    $second=Invoke-PrDiscoveryReader $request
    Check ($lastPayload.cursor -eq 1 -and $lastPayload.hints[0] -eq 17 -and $second.cursor.sweep.skip -eq 160) 'Second tick lost progress'
    Check ($second.cursor.mail.live.from -eq $previous -and $second.diagnostics.message -match 'mail unavailable') 'Mail failure advanced its watermark'
    $null=Invoke-PrDiscoveryReader @{config=@{mode='authored'}} -Batch
    Check ($lastArguments -contains 'authored' -and $lastArguments -contains '--preview') 'Manual authored batch must be read-only'
    Check ($lastPayload.discovery.adaptive_refresh -eq $false) 'Manual batches require full discussion verification'
    $null=Invoke-PrDiscoveryReader @{config=@{mode='authored'}} -Health
    Check ($lastArguments -contains 'health' -and $lastArguments -contains '--preview') 'Authored health must be read-only'
    'PASS: default PowerReview, scheduled sweep, mail IDs, second tick, retry state and manual previews.'
} finally {
    $env:ORCHESTRA_PR_DISCOVERY = $savedEngine
    $env:ORCHESTRA_POWERREVIEW_EXE = $savedExe
}
