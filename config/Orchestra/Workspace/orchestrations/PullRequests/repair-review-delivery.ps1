# Repair only ACTIVE, currently eligible PRs. Reports must contain six successful expert
# results for this exact identity + commit. Never infer a review from an iteration number alone.
[CmdletBinding()]param([switch]$Apply,[switch]$RefreshPresentation,[int[]]$PrId,[string]$HistoryRoot=(Join-Path $env:LOCALAPPDATA 'OrchestraHost/executions/pr-code-reviewer'))
$ErrorActionPreference='Stop'; $shared=Join-Path $PSScriptRoot '../Shared/scripts';. (Join-Path $shared 'pr-discovery.ps1');. (Join-Path $shared 'pr-review-report.ps1')
$stateFile=Join-Path $env:XDG_CONFIG_HOME 'Orchestra/.orchestra/watchers/ado-assigned-prs.state.json';$cursor=if(Test-Path $stateFile){(Get-Content $stateFile -Raw|ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String)['cursor']}
. (Join-Path $shared 'pr-powerreview.ps1')
$live=(Invoke-PrDiscoveryReader @{config=@{mode='assigned'};cursor=$cursor} -Batch).items
$wanted=@{};foreach($pr in $live){if(!$PrId -or [int]$pr.id -in $PrId){$wanted["$($pr.id)"]=$pr}}
$found=@{}; $errors=[Collections.Generic.List[string]]::new();$names=Get-PrExpertNames
foreach($dir in Get-ChildItem -LiteralPath $HistoryRoot -Directory){
    $metaFile=Join-Path $dir.FullName 'prepare-pr-data-outputs.json';if(![IO.File]::Exists($metaFile)){continue}
    try {
        $meta=Read-PrReviewJson (Read-PrReviewJson ([IO.File]::ReadAllText($metaFile))).content; if(!$meta){continue}; $pr=$wanted[[string]$meta['id']];if(!$pr){continue}
        $historical=Get-PrLocator ($meta['prUrl'] ?? $meta['url']); $current=Get-PrLocator $pr.url
        if (!$historical -or $current.key -ne $historical.key -or $current.id -ne $historical.id){continue}
        $sha=$meta['lastMergeSourceCommitId'] ?? $meta['existingPowerReviewSession']?['sourceCommit'];if(!$sha -or $sha -ne $pr.lastMergeSourceCommitId){continue}
        if ($meta['reviewReason'] -eq 'agent-thread-reply') {continue} # this is not a full six-person code review
        $outputs=@{};$completed=[datetimeoffset]::MinValue
        foreach($k in $names.Keys){ $rf=Join-Path $dir.FullName "$k-result.json"; $of=Join-Path $dir.FullName "$k-outputs.json";if(![IO.File]::Exists($rf) -or ![IO.File]::Exists($of)){break}
            $result=Read-PrReviewJson ([IO.File]::ReadAllText($rf)); if($result['status'] -ne 'Succeeded'){break};$last=[datetimeoffset]$result.completedAt;if($last -gt $completed){$completed=$last}
            $out=Read-PrReviewJson ([IO.File]::ReadAllText($of));$content=[string]$out['content'];if($content.Trim().Length -lt 16){break};$outputs[$k]=$content
        }; if($outputs.Count -ne $names.Count){continue}
        $id=[string]$pr.id; if($found[$id] -and $completed -le $found[$id].completed){continue}
        $summary=$null;$sf=Join-Path $dir.FullName 'consolidate-reviews-outputs.json';if([IO.File]::Exists($sf)){
            $info=Read-PrReviewJson ([IO.File]::ReadAllText($sf)); if($info){$summary=Read-PrReviewJson ([string]$info['content']);if(!$summary){foreach($path in $info['savedFiles']){if(![IO.File]::Exists($path)){continue};$summary=Read-PrReviewJson ([IO.File]::ReadAllText($path));if($summary){break}}}}
            if($summary -and ([string]$summary['prId'] -ne $id -or !$summary['executiveSummary'])){$summary=$null}
        }
        $found[$id]=@{outputs=$outputs;summary=$summary;completed=$completed;originRun=($dir.Name -split '_')[-1]}
    } catch { $errors.Add("Skipped unreadable run $($dir.Name): $($_.Exception.Message)") }
}
$refreshed=[Collections.Generic.List[int]]::new();$restored=[Collections.Generic.List[int]]::new();if($Apply){foreach($id in $found.Keys){try{
    $pr=$wanted[$id];$source=$found[$id];$dir=Get-PrReviewReportDir $pr
    $savedPath=Join-Path $dir 'evidence.json'
    if([IO.File]::Exists($savedPath)){
        if($RefreshPresentation){
            $saved=Read-PrReviewJson ([IO.File]::ReadAllText($savedPath)); $meta=$saved.pr
            if($meta.id -ne $pr.id -or $meta.lastMergeSourceCommitId -ne $pr.lastMergeSourceCommitId){throw 'Saved evidence does not match the live revision'}
            $meta.restoreOnlyIfActive=$true
            # Keep the actual observation time and event token: refreshes cannot revive a dismissal or outrank a newer report.
            $session=Get-PrStoredSession $pr.url
            $null=Save-PrExpertReview $meta $saved.outputs $session $saved['summary'] $saved.originRun -PresentationOnly
            $refreshed.Add($pr.id)
        }
        continue
    }
    $session=Get-PrStoredSession $pr.url
    $pr.restoreOnlyIfActive=$true
    $null=Save-PrExpertReview $pr $source.outputs $session $source.summary $source.originRun
    $restored.Add($pr.id)
}catch{$errors.Add("PR ${id}: $($_.Exception.Message)")}}
    # Keep historical placeholder IDs, but remove the code-review label until actual findings are delivered.
    foreach($id in $wanted.Keys){if($found.ContainsKey($id)){continue};try{
        $pr=$wanted[$id];$dir=Get-PrReviewReportDir $pr;if(Test-Path -LiteralPath (Join-Path $dir 'evidence.json')){continue}
        $null=& (Join-Path $shared 'publish-pr-card.ps1') pending (ConvertTo-Json -InputObject $pr -Depth 100 -Compress)
    }catch{$errors.Add("Pending label for ${id}: $($_.Exception.Message)")}}
}
[ordered]@{active=$wanted.Count;recoverable=$found.Count;recoverableIds=@($found.Keys|ForEach-Object {[int]$_}|Sort-Object);restored=@($restored|Sort-Object);refreshed=@($refreshed|Sort-Object);needFreshReview=@($wanted.Keys|Where-Object {!$found.ContainsKey($_)}|ForEach-Object{[int]$_}|Sort-Object);errors=$errors.ToArray()}|ConvertTo-Json -Depth 10 -Compress
