#Requires -Version 7.5
# No arguments: watcher protocol v1 on stdin. Manual batch and authored health use the
# same reader, projecting their existing array/snapshot contracts without advancing cursors.
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$shared = Join-Path $PSScriptRoot '../scripts'
. (Join-Path $shared 'pr-discovery.ps1')
. (Join-Path $shared 'pr-powerreview.ps1')
if (!$args.Count) {
    $request=ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd()) -AsHashtable -DateKind String -Depth 100
    $output=Invoke-PrDiscoveryReader $request
    if ($request.config.mode -eq 'assigned' -and [int]$request.config['reviewBatchSize'] -gt 0) {
        . (Join-Path $shared 'pr-review-report.ps1')
        $output=Select-PrReviewBatch $output $request['cursor'] ([Math]::Clamp([int]$request.config.reviewBatchSize,1,8))
    }
} elseif ($args[0] -eq 'health') {
    $identity=ConvertFrom-Json -InputObject $args[1] -AsHashtable
    $output=Invoke-PrDiscoveryReader @{config=@{mode='authored';userUniqueName=$identity.uniqueName}} -Health
} elseif ($args[0] -eq 'batch') {
    $mode=$args[1]; $watcher=switch ($mode) { 'assigned' {'ado-assigned-prs'} 'authored' {'ado-my-active-prs'} default {throw 'Unknown batch mode'} }
    $cursor=$null; $statePath=Join-Path $env:XDG_CONFIG_HOME "Orchestra/.orchestra/watchers/$watcher.state.json"
    if (Test-Path -LiteralPath $statePath) {
        $state=Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String; $cursor=$state['cursor']
    }
    $output=(Invoke-PrDiscoveryReader @{config=@{mode=$mode;userUniqueName=$args[2]};cursor=$cursor} -Batch).items
} else { throw 'Expected watcher stdin, batch mode, or health mode' }
Write-Output (ConvertTo-Json -InputObject $output -Depth 100 -Compress)
