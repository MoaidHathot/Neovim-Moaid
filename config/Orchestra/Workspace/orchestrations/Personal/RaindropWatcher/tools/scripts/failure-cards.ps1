# Dot-sourced by both Raindrop failure publishers. The builders have no side effects.
function Get-RaindropFailureDetail($Payload) {
    $step = @($Payload.steps | Where-Object { $_ -and ($_.status -eq 'Failed' -or -not $_.status) } | Sort-Object startedAt, name)[0]
    $detail = [ordered]@{
        Step = $(if ($step.name) { $step.name } else { 'unknown' })
        Message = $(if ($step.errorMessage) { $step.errorMessage } elseif ($Payload.errorMessage) { $Payload.errorMessage } else { 'No error message was recorded.' })
        RunId = [string]$Payload.orchestration.runId
        ChildId = [string]$step.childExecutionId
        Child = [string]$step.childOrchestrationName
    }
    if (!$detail.RunId -or !$detail.ChildId -or !$detail.Child -or !$Payload.refs.api.run) { return $detail }
    try {
        # Follow the host-provided pointer. Never parse child output or guess a run from its title.
        $relative = '../' + [uri]::EscapeDataString($detail.Child) + '/' + [uri]::EscapeDataString($detail.ChildId)
        $uri = [uri]::new([uri]$Payload.refs.api.run, $relative)
        $child = Invoke-RestMethod -Method Get -Uri $uri -TimeoutSec 10 -MaximumRedirection 0 -ErrorAction Stop
        if ($child.runId -cne $detail.ChildId -or $child.orchestrationName -cne $detail.Child -or
            $child.parentExecutionId -cne $detail.RunId -or $child.parentStepName -cne $detail.Step) {
            $detail.ChildId = ''; $detail.Child = ''
            throw 'Child run identity does not match the failed invocation.'
        }
        $errors = @($child.steps | Where-Object { $_.status -eq 'Failed' -and $_.errorMessage } |
            Sort-Object startedAt, name | Select-Object -First 3 | ForEach-Object { "$($_.name): $($_.errorMessage)" })
        if ($errors.Count -gt 0) { $detail.Message = $errors -join "`n`n" }
        elseif ($child.cancellation.reason) { $detail.Message = $child.cancellation.reason }
    } catch { Write-Warning "Could not verify diagnostics for child $($step.childExecutionId); retaining the parent error." }
    return $detail
}

# Both notice producers merge their state changes onto the existing record. A terminal
# dead-letter transition still needs the original attempt timestamps, note hash and run IDs.
function Read-RaindropState([string]$Database, [string]$Category, [string]$RaindropId) {
    $dotnet = (Get-Command dotnet -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $lines = @(& $dotnet dnx Zakira.Exchange --yes -- --db $Database get $Category $RaindropId 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "Could not read Zakira record $Category/$RaindropId (exit $LASTEXITCODE)." }
    $record = [regex]::Match(($lines -join "`n"), '(?ms)^\s*Data:\s*(.*?)\s*(?=^\s*(?:Author|Reason|Tags|Custom|Created|Last Modified):|\z)')
    if (!$record.Success) { throw "No Data field on record $Category/$RaindropId." }
    $data = ConvertFrom-Json -InputObject $record.Groups[1].Value -AsHashtable -DateKind String -ErrorAction Stop
    if ($data -isnot [System.Collections.IDictionary]) { throw "Not a state object: $Category/$RaindropId." }
    return $data
}

function New-RaindropNoticeCard {
    param([ValidateSet('Failure','Dead-letter')] [string]$Kind,
        [ValidatePattern('^\d+$')] [string]$RaindropId, [string]$Url, [string]$Title, [string]$OccurredAt,
        [string]$Message, [string]$FailedStep, [string]$RunId, [string]$Child, [string]$ChildId,
        [int]$Attempts, [ValidatePattern('^\d+$')] [string]$CollectionId)
    $dead = $Kind -eq 'Dead-letter'
    if ($dead -and !$CollectionId) { throw 'A dead-letter card requires the destination collection ID.' }
    $type = if ($dead) { 'raindrop-dead-letter' } else { 'raindrop-error' }
    $pairs = [ordered]@{ 'Raindrop ID' = $RaindropId; URL = $Url }
    if ($dead) { $pairs['Attempts'] = [string]$Attempts; $pairs['Dead-lettered at'] = $OccurredAt }
    else { $pairs['Failed step'] = $FailedStep; $pairs['Failed at'] = $OccurredAt }
    if ($RunId) { $pairs['Processor run'] = $RunId }
    if ($ChildId) { $pairs['Child run'] = "$Child ($ChildId)" }
    if ([string]::IsNullOrWhiteSpace($Message)) { $Message = 'No error message was recorded.' }

    $actions = @(@{ label = 'Open in raindrop.io'; style = 'default'; command = @{
        type = 'cli'; program = 'cmd'; args = @('/c','start','',"https://app.raindrop.io/my/0/item/$RaindropId/edit")
    }; onSuccess = 'keep' })
    if ($dead) { $actions += @{ label = 'Open dead-letter collection'; style = 'default'; command = @{
        type = 'cli'; program = 'cmd'; args = @('/c','start','',"https://app.raindrop.io/my/$CollectionId")
    }; onSuccess = 'keep' } }
    $actions += @{ label = 'Reprocess (move back to AI-Inbox)'; style = $(if ($dead) { 'primary' } else { 'default' });
        confirmMessage = 'Move this item back to AI-Inbox and clear its tracker state? The next tick will run the analysis again.';
        command = @{ type = 'cli'; program = 'pwsh'; args = @('-NoProfile','-File',(Join-Path $PSScriptRoot 'reprocess-raindrop.ps1'),'-RaindropId',$RaindropId) }; onSuccess = 'archive' }
    return [ordered]@{
        schemaVersion = '1'; id = "$type-$RaindropId"; type = $type
        source = $(if ($dead) { 'raindrop-tracker' } else { 'raindrop-processor' })
        title = $(if ($dead) { "Raindrop dead-lettered: $Title" } else { "Raindrop processing failed: $Title" })
        subtitle = $(if ($dead) { "After $Attempts attempts -- $Url" } else { "Step '$FailedStep' failed -- $Url" })
        severity = $(if ($dead) { 'critical' } else { 'high' }); icon = $(if ($dead) { 'skull' } else { 'alert-triangle' })
        tags = $(if ($dead) { @('raindrop','dead-letter') } else { @('raindrop','error',$FailedStep) })
        content = @(
            @{ type = 'keyValue'; label = $Kind; pairs = $pairs }
            @{ type = 'alert'; level = 'error'; label = $(if ($dead) { 'Last error' } else { 'Error' }); body = $Message }
            @{ type = 'link'; label = 'Open original'; url = $Url }
        )
        actions = $actions
    }
}

function Publish-RaindropNoticeCard($Entry) {
    $file = Join-Path ([IO.Path]::GetTempPath()) ("raindrop-notice-" + [guid]::NewGuid().ToString('N') + '.json')
    try {
        [IO.File]::WriteAllText($file, ($Entry | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
        # Stable-ID ingestion replaces the content in place. Never delete an existing card before validating its replacement.
        $output = & dnx ActionView.Cli --yes -- add --file $file --wait --strict 2>&1
        if ($LASTEXITCODE -ne 0) { throw "ActionView add failed for $($Entry.id) (exit $LASTEXITCODE): $($output -join ' ')" }
    } finally { Remove-Item -LiteralPath $file -Force -ErrorAction Ignore }
}
