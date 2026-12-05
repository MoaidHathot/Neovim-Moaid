#!/usr/bin/env pwsh
# Reports incomplete dead-letter delivery. Routine tick counts belong in the scheduler log.
#
# A validated stable-ID refresh preserves the reviewer's pin and revisions.
#
# This script is best-effort: failures are logged to stderr but the script
# always returns 0 so a flaky ActionView install can't break the tracker tick
# itself. The tick-summary text in tracker-summary covers the same info.
#
# Usage:
#   publish-rolling-status.ps1 -BootstrapJson '...' -ListInboxJson '...' `
#                              -SelectionJson '...' -DispatchJson '...' `
#                              -DeadLetterJson '...'

param(
    [Parameter(Mandatory=$true)] [string]$BootstrapJson,
    [Parameter(Mandatory=$true)] [string]$ListInboxJson,
    [Parameter(Mandatory=$true)] [string]$SelectionJson,
    # dispatch is condition-skipped (when: selectedCount > 0) on ticks with nothing to
    # dispatch and then resolves to an empty string here; Try-ParseJson already copes.
    [Parameter(Mandatory=$true)] [AllowEmptyString()] [string]$DispatchJson,
    [Parameter(Mandatory=$true)] [string]$DeadLetterJson
)

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'failure-cards.ps1')

function Try-ParseJson([string]$s) {
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    try { return ($s | ConvertFrom-Json) } catch { return $null }
}

$bootstrap   = Try-ParseJson $BootstrapJson
$listInbox   = Try-ParseJson $ListInboxJson
$selection   = Try-ParseJson $SelectionJson
$dispatch    = Try-ParseJson $DispatchJson
$deadLetter  = Try-ParseJson $DeadLetterJson

# Also protect callers which loaded the old, unconditional DAG before the YAML changed.
if ($null -eq $deadLetter -or $deadLetter.ok -isnot [bool] -or $deadLetter.ok) {
    @{ ok = $true; published = $false; reason = 'no delivery failure' } | ConvertTo-Json -Compress
    return
}

$inboxCount       = if ($listInbox -and $listInbox.count) { [int]$listInbox.count } else { 0 }
$dispatchedItems  = if ($dispatch -and $dispatch.dispatched) { @($dispatch.dispatched) } else { @() }
$skippedItems     = if ($selection -and $selection.skipped) { @($selection.skipped) } else { @() }
$deferredItems    = if ($selection -and $selection.deferred) { @($selection.deferred) } else { @() }
$stuckItems       = if ($selection -and $selection.stuckReclassified) { @($selection.stuckReclassified) } else { @() }
$deadLetteredOk   = @()
$deadLetteredFail = @()
if ($deadLetter -and $deadLetter.deadLettered) {
    foreach ($d in @($deadLetter.deadLettered)) {
        if ($d.ok) { $deadLetteredOk += $d } else { $deadLetteredFail += $d }
    }
}

$movedCount = @($deadLetter.deadLettered | Where-Object { $_.moved }).Count
$nowIso = (Get-Date).ToUniversalTime().ToString('o')

$severity = 'high' # reaching this point requires an explicit delivery failure

$inboxCollectionId      = if ($bootstrap) { "$($bootstrap.inboxCollectionId)" } else { '' }
$deadLetterCollectionId = if ($bootstrap) { "$($bootstrap.deadLetterCollectionId)" } else { '' }
$processedCollectionId  = if ($bootstrap) { "$($bootstrap.processedCollectionId)" } else { '' }

# --- Build content blocks ----------------------------------------------------
$contentBlocks = @()
$contentBlocks += @{
    type   = 'keyValue'
    label  = 'Counts'
    pairs  = [ordered]@{
        'Inbox'                    = "$inboxCount"
        'Dispatched this tick'     = "$($dispatchedItems.Count)"
        'Skipped'                  = "$($skippedItems.Count)"
        'Deferred to next tick'    = "$($deferredItems.Count)"
        'Dead-lettered this tick'  = "$movedCount"
        'Stuck-reclassified'       = "$($stuckItems.Count)"
        'Last tick at (UTC)'       = $nowIso
    }
}

if ($deadLetter.error) { $contentBlocks += @{ type='alert'; level='error'; label='Delivery error'; body=[string]$deadLetter.error } }

if ($dispatchedItems.Count -gt 0) {
    $md = "Dispatched this tick:`n`n"
    foreach ($d in $dispatchedItems) {
        $md += ('- `{0}` -> executionId `{1}`' -f $d.raindropId, $d.executionId) + "`n"
    }
    $contentBlocks += @{
        type = 'section'; title = 'Dispatched'
        content = @(@{ type = 'markdown'; body = $md })
    }
}

if ($deadLetteredOk.Count -gt 0 -or $deadLetteredFail.Count -gt 0) {
    $md = "Dead-lettered this tick:`n`n"
    foreach ($d in $deadLetteredOk) {
        $md += ('- OK `{0}` -- {1}' -f $d.raindropId, $d.url) + "`n"
    }
    foreach ($d in $deadLetteredFail) {
        $errs = ($d.errors -join '; ')
        $what = if ($d.moved) { 'MOVED, delivery incomplete' } else { 'NOT MOVED' }
        $md += ('- {0} `{1}` -- {2} (errors: {3})' -f $what, $d.raindropId, $d.url, $errs) + "`n"
    }
    $contentBlocks += @{
        type = 'section'; title = 'Dead-lettered (this tick)'
        content = @(@{ type = 'markdown'; body = $md })
    }
}

if ($stuckItems.Count -gt 0) {
    $md = "Stuck items re-classified as failed this tick:`n`n"
    foreach ($s in $stuckItems) {
        $md += ('- `{0}` (priorStatus={1}, ageMinutes={2})' -f $s.raindropId, $s.priorStatus, $s.ageMinutes) + "`n"
    }
    $contentBlocks += @{
        type = 'section'; title = 'Stuck-reclassified'
        content = @(@{ type = 'markdown'; body = $md })
    }
}

$actions = @()
if ($inboxCollectionId) {
    $actions += @{ label = 'Open AI-Inbox'; style = 'default'; command = @{
        type = 'cli'; program = 'cmd'; args = @('/c','start','',"https://app.raindrop.io/my/$inboxCollectionId")
    }; onSuccess = 'keep' }
}
if ($deadLetterCollectionId) {
    $actions += @{ label = 'Open AI-DeadLetter'; style = 'default'; command = @{
        type = 'cli'; program = 'cmd'; args = @('/c','start','',"https://app.raindrop.io/my/$deadLetterCollectionId")
    }; onSuccess = 'keep' }
}

$entry = @{
    schemaVersion = '1'
    id            = 'raindrop-delivery-failure'
    type          = 'raindrop-delivery-failure'
    source        = 'raindrop-tracker'
    title         = 'Raindrop dead-letter delivery incomplete'
    subtitle      = "Inspect the failed delivery in the tracker run; $movedCount item(s) already moved."
    severity      = $severity
    icon          = 'activity'
    tags          = @('raindrop','watcher','delivery-error')
    content       = $contentBlocks
    actions       = $actions
}

$published = $false
try { Publish-RaindropNoticeCard $entry; $published = $true }
catch { [Console]::Error.WriteLine("publish-rolling-status: $($_.Exception.Message)") }

@{
    ok                   = $published
    inboxCount           = $inboxCount
    dispatched           = $dispatchedItems.Count
    skipped              = $skippedItems.Count
    deferred             = $deferredItems.Count
    deadLetteredThisTick = $movedCount
    deadLetterFailures   = $deadLetteredFail.Count
    stuckReclassified    = $stuckItems.Count
    severity             = $severity
} | ConvertTo-Json -Compress
