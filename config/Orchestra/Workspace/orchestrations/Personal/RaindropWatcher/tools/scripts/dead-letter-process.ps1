#!/usr/bin/env pwsh
# Dead-letter handler invoked once per tracker tick.
# For each item in `selection.deadLetter`:
#   1. Move the raindrop from AI-Inbox into the dead-letter collection and
#      tag it `dead-letter` via the raindrop CLI.
#   2. Flip its Zakira.Exchange record to status="dead-lettered" with
#      deadLetteredAt timestamp.
#   3. Publish a `raindrop-dead-letter` ActionView entry (severity=critical).
#
# Per-item failures are caught and reported; the script keeps going so one
# bad item doesn't block the rest. The tracker checks the result on a separate
# terminal branch so a publication failure is visible without repeating a move.
#
# Usage:
#   dead-letter-process.ps1 -RaindropCli <path-to-raindrop.cs> `
#                           -BootstrapJson '<json>' `
#                           -SelectionJson '<json>' `
#                           -ZakiraDb <path> `
#                           -ZakiraCategory <category>
#
# Stdout: a single JSON object summarizing per-item results.

param(
    [Parameter(Mandatory=$true)] [string]$RaindropCli,
    [Parameter(Mandatory=$true)] [string]$BootstrapJson,
    [Parameter(Mandatory=$true)] [string]$SelectionJson,
    [Parameter(Mandatory=$true)] [string]$ZakiraDb,
    [Parameter(Mandatory=$true)] [string]$ZakiraCategory
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandArgumentPassing = 'Standard'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
. (Join-Path $PSScriptRoot 'failure-cards.ps1')

function Write-FinalJson($obj) {
    $obj | ConvertTo-Json -Depth 8 -Compress
}

try {
    $bootstrap = $BootstrapJson | ConvertFrom-Json
} catch {
    Write-FinalJson @{ ok = $false; error = "bootstrap json parse failed: $($_.Exception.Message)"; deadLettered = @() }
    exit 0
}
try {
    $selection = $SelectionJson | ConvertFrom-Json
} catch {
    Write-FinalJson @{ ok = $false; error = "selection json parse failed: $($_.Exception.Message)"; deadLettered = @() }
    exit 0
}

$deadLetterCollectionId = $bootstrap.deadLetterCollectionId
if (-not $deadLetterCollectionId) {
    Write-FinalJson @{ ok = $false; error = "bootstrap.deadLetterCollectionId missing"; deadLettered = @() }
    exit 0
}

$items = @()
if ($selection.deadLetter) { $items = @($selection.deadLetter) }

if ($items.Count -eq 0) {
    Write-FinalJson @{ ok = $true; deadLettered = @(); skipped = @(); note = 'no dead-letter items this tick' }
    exit 0
}

$results = @()
$nowIso  = (Get-Date).ToUniversalTime().ToString('o')

foreach ($it in $items) {
    $rid = "$($it.raindropId)"
    $url = "$($it.url)"
    $title = "$($it.title)"
    $attempts = if ($it.attempts) { [int]$it.attempts } else { 0 }
    $lastError = "$($it.lastError)"
    if ([string]::IsNullOrWhiteSpace($lastError)) { $lastError = 'unknown failure (see prior raindrop-error entries)' }

    $perItem = [ordered]@{
        raindropId = $rid
        url        = $url
        moved      = $false
        zakiraUpdated = $false
        actionViewPublished = $false
        errors     = @()
    }

    # --- 1) Move the raindrop into the dead-letter collection ----------------
    try {
        $moveOut = & dotnet run $RaindropCli -- move $rid --to-collection $deadLetterCollectionId --add-tag dead-letter 2>&1
        if ($LASTEXITCODE -ne 0) {
            $perItem.errors += "move exit=${LASTEXITCODE}: $(($moveOut | Out-String).Trim())"
        } else {
            $perItem.moved = $true
        }
    } catch {
        $perItem.errors += "move threw: $($_.Exception.Message)"
    }

    if (!$perItem.moved) {
        $perItem.ok = $false
        $results += [pscustomobject]$perItem
        continue
    }

    # --- 2) Update Zakira state record to status="dead-lettered" ------------
    $state = $null
    try {
        $state = Read-RaindropState $ZakiraDb $ZakiraCategory $rid
        $state['raindropId'] = $rid; $state['url'] = $url; $state['title'] = $title
        $state['status'] = 'dead-lettered'; $state['deadLetteredAt'] = $nowIso
        $state['attempts'] = $attempts; $state['lastError'] = $lastError
        $updatedData = $state | ConvertTo-Json -Depth 50 -Compress
        $zOut = & dotnet dnx Zakira.Exchange --yes -- --db $ZakiraDb edit $ZakiraCategory $rid `
            --data $updatedData `
            --reason "dead-lettered by tracker after max attempts" `
            --tags dead-letter 2>&1
        if ($LASTEXITCODE -ne 0) {
            $perItem.errors += "zakira edit exit=${LASTEXITCODE}: $(($zOut | Out-String).Trim())"
        } else {
            $perItem.zakiraUpdated = $true
        }
    } catch {
        $perItem.errors += "zakira edit threw: $($_.Exception.Message)"
    }

    # --- 3) Publish a raindrop-dead-letter ActionView entry -----------------
    try {
        $entry = New-RaindropNoticeCard -Kind Dead-letter -RaindropId $rid -Url $url -Title $title -OccurredAt $nowIso `
            -Message $lastError -Attempts $attempts -CollectionId $deadLetterCollectionId `
            -RunId $state.orchestrationRunId -Child $state.failedChildOrchestration -ChildId $state.failedChildExecutionId
        Publish-RaindropNoticeCard $entry
        $perItem.actionViewPublished = $true
    } catch {
        $perItem.errors += "actionview publish threw: $($_.Exception.Message)"
    }

    $perItem.ok = ($perItem.errors.Count -eq 0)
    $results += [pscustomobject]$perItem
}

$failed = @($results | Where-Object { !$_.ok })
Write-FinalJson @{
    ok            = $failed.Count -eq 0
    deadLettered  = $results
    note          = if ($failed.Count) { "$($failed.Count) dead-letter item(s) need attention" } else { '' }
}
