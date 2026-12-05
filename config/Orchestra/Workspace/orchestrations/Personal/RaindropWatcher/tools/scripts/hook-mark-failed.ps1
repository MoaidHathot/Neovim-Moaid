#!/usr/bin/env pwsh
# Hook script invoked on orchestration.failure by raindrop-processor.
# It does two things:
#   1. Flips the Zakira.Exchange state record for the raindrop to status="failed".
#   2. Drops a raindrop-error ActionView entry into the inbox so the user sees it.
#
# Stdin: a JSON payload produced by the Orchestra hook system (detail=full,
#        steps=failed, includeRefs=true).
# Args:  $args[0] = raindropId, $args[1] = url, $args[2] = title
#
# IMPORTANT (resilience policy, per RaindropWatcher design note):
# This hook intentionally **throws** when its own internal steps fail (zakira
# edit or ActionView add), so that broken state-persistence doesn't go
# unnoticed. The orchestration.failure that triggered the hook is the
# *primary* signal; a hook failure on top of it surfaces as a secondary signal
# in Orchestra's hook log. The combination tells you both "the orchestration
# died at step X" AND "and we also could not record that fact in the watcher
# state machine, so the next tracker tick may need stuck-detection to recover."
# The stuck-in-flight rule in raindrop-tracker.yaml is the second line of
# defense for this exact case.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'failure-cards.ps1')
$PSNativeCommandArgumentPassing = 'Standard'
# The Zakira CLI emits UTF-8; decode captured output as UTF-8 so a non-ASCII title
# survives into the failed-state record instead of being mojibake'd through the OEM
# code page. Guarded: the setter can throw under redirected stdout.
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$raindropId = $args[0]
$url        = $args[1]
$title      = $args[2]
$raindropCli = $args[3]   # optional: path to raindrop.cs, used to tag the raindrop `failed`

if ([string]::IsNullOrWhiteSpace($raindropId)) {
    throw "hook-mark-failed: raindropId argument missing"
}

# Read the hook payload from stdin (may be empty).
$payloadText = ''
try {
    $payloadText = [Console]::In.ReadToEnd()
} catch {
    # stdin not available is fine; we just don't get rich failure context.
    Write-Warning "hook-mark-failed: could not read stdin: $_"
}

$payload = $null
if ($payloadText) {
    try { $payload = $payloadText | ConvertFrom-Json } catch {
        Write-Warning "hook-mark-failed: stdin was not JSON: $_"
    }
}

$failure = Get-RaindropFailureDetail $payload
$failedStep = $failure.Step
$errorMessage = $failure.Message

$nowIso = (Get-Date).ToUniversalTime().ToString('o')

# --- 1) Update Zakira.Exchange state -----------------------------------------
# We can't invoke the MCP from a script directly, so we shell out to the
# Zakira.Exchange CLI (the same package, different command shape).
#
# The CLI is invoked via `dotnet dnx` rather than the `dnx` shim, with Standard native
# arg passing (set at the top): PowerShell's default Windows arg passing strips the
# double-quotes out of the JSON --data payload when the target is the dnx.cmd shim, which
# stores the record as unparseable `{k:v}` text that raindrop-tracker's load-state can't
# read back (it would then treat the failed item as brand-new). Standard passing + calling
# dotnet.exe directly keeps the JSON intact so the record round-trips as valid JSON.
$zakiraDb = if ($env:XDG_CONFIG_HOME) { Join-Path $env:XDG_CONFIG_HOME 'orchestra/zakira.db' } else { $null }
if (-not $zakiraDb) {
    throw "hook-mark-failed: XDG_CONFIG_HOME is not set; cannot locate zakira.db. The state record for raindropId=$raindropId could not be updated. The next tracker tick's stuck-in-flight rule should recover this."
}

$dotnet = (Get-Command dotnet -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source

# Read the current record and MERGE the failure fields onto it (get -> merge -> upsert),
# rather than overwriting. A plain overwrite drops `attempts`, and the tracker's dead-letter
# rule (R3: status=failed AND attempts >= maxAttempts) would then never fire -> the item
# would retry forever instead of dead-lettering. Merging preserves attempts, queuedAt,
# startedAt, firstSeenAt and the noteHash change-detection key. edit-first / create-fallback
# keeps the write idempotent and heals a legacy corrupted (unparseable) record by replacing
# it with clean JSON.
try { $data = Read-RaindropState $zakiraDb 'raindrop-watcher-state' $raindropId; $existed = $true }
catch { $data = [ordered]@{}; $existed = $false }

if (-not $data.Contains('raindropId'))            { $data['raindropId'] = $raindropId }
if (-not $data.Contains('url')   -and $url)       { $data['url']        = $url }
if (-not $data.Contains('title') -and $title)     { $data['title']      = $title }
$data['status']     = 'failed'
$data['failedAt']   = $nowIso
$data['failedStep'] = $failedStep
$data['lastError']  = $errorMessage
if ($failure.RunId) { $data['orchestrationRunId'] = $failure.RunId }
$data['failedChildExecutionId'] = $failure.ChildId
$data['failedChildOrchestration'] = $failure.Child

$updatedData = $data | ConvertTo-Json -Depth 50 -Compress
$reason = "marked failed by raindrop-processor failure hook"
$primary   = if ($existed) { 'edit' }   else { 'create' }
$secondary = if ($existed) { 'create' } else { 'edit' }

$out1 = & $dotnet dnx Zakira.Exchange --yes -- --db $zakiraDb $primary raindrop-watcher-state $raindropId --data $updatedData --reason $reason --tags failed 2>&1
$out1 | ForEach-Object { Write-Information $_ -InformationAction Continue }
if ($LASTEXITCODE -ne 0) {
    $out2 = & $dotnet dnx Zakira.Exchange --yes -- --db $zakiraDb $secondary raindrop-watcher-state $raindropId --data $updatedData --reason $reason --tags failed 2>&1
    $out2 | ForEach-Object { Write-Information $_ -InformationAction Continue }
    if ($LASTEXITCODE -ne 0) {
        throw "hook-mark-failed: zakira upsert failed for raindropId=$raindropId (${primary}=[$($out1 -join ' ')] ${secondary}=[$($out2 -join ' ')]). The watcher state record is now inconsistent; the next tracker tick will need stuck-in-flight detection to recover."
    }
}

# --- 1b) Tag the raindrop `failed` in raindrop.io (visibility beyond the db) --
# Best-effort: makes failed items visible in AI-Inbox without opening the local
# state db. A tagging failure must NOT fail the hook -- the state record above is
# the source of truth; the tag is a convenience mirror. strip-workflow-tags clears
# it on the next re-dispatch, and move-to-processed/dead-letter re-tag on success.
if (-not [string]::IsNullOrWhiteSpace($raindropCli) -and (Test-Path -LiteralPath $raindropCli)) {
    try {
        & dotnet run $raindropCli -- add-tag $raindropId failed 2>&1 | ForEach-Object { Write-Information $_ -InformationAction Continue }
        if ($LASTEXITCODE -ne 0) { Write-Warning "hook-mark-failed: add-tag failed exited $LASTEXITCODE for raindropId=$raindropId (non-fatal)." }
    } catch {
        Write-Warning "hook-mark-failed: add-tag failed threw for raindropId=$raindropId (non-fatal): $($_.Exception.Message)"
    }
} else {
    Write-Information "hook-mark-failed: no raindrop CLI path provided; skipping the raindrop.io 'failed' tag." -InformationAction Continue
}

# --- 2) Publish a raindrop-error ActionView entry ----------------------------
$entry = New-RaindropNoticeCard -Kind Failure -RaindropId $raindropId -Url $url -Title $title -OccurredAt $nowIso `
    -Message $errorMessage -FailedStep $failedStep -RunId $failure.RunId -Child $failure.Child -ChildId $failure.ChildId
Publish-RaindropNoticeCard $entry

Write-Output "{`"ok`":true,`"raindropId`":`"$raindropId`",`"failedStep`":`"$failedStep`"}"
