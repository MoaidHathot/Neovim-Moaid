# A database flag saying 'reviewed' is not a deliverable. Only skip if we have six expert
# outputs for the exact live source commit; otherwise run the real reviewer, including drafts.
param([string]$Metadata,[string]$Url,[string]$Mode='auto',[string]$Force='false')
$ErrorActionPreference='Stop';. (Join-Path $PSScriptRoot 'pr-discovery.ps1');. (Join-Path $PSScriptRoot 'pr-review-report.ps1')
$pr=if($Metadata){ConvertFrom-Json -InputObject $Metadata -AsHashtable -Depth 100 -DateKind String}else{@{}}
if(!$Url){$Url=$pr['prUrl'] ?? $pr['url']};$l=Get-PrLocator $Url;if(!$l){throw 'An Azure DevOps PR URL is required'}
function Complete([string]$Why){if ($env:ORCHESTRA_CONTROL_FILE) { @{action='complete';status='success';reason=$Why}|ConvertTo-Json -Compress|Set-Content -LiteralPath $env:ORCHESTRA_CONTROL_FILE -Encoding utf8 }; Write-Output $Why }
if($Mode -eq 'auto' -and $pr.Contains('repoPath') -and !$pr['repoPath'] -and !$pr['canPrepareClone']){Complete "Waiting for a verified checkout for PR $($l.id)";return}
if(!$pr['repoPath'] -and $pr['canPrepareClone']){$pr.repoPath=Initialize-PrReviewClone $Url}
$api=New-PrAdoClient @{organization=$l.organization;project=$l.project}
try {
    $base='repositories/'+[uri]::EscapeDataString($l.repository)+"/pullrequests/$($l.id)"; $live=Read-PrApi $api $base
    Set-PrAdoSnapshot $pr $live ([datetimeoffset]::UtcNow.ToString('O'))
    if ($Mode -eq 'auto' -and $live.status -ne 'active'){Complete 'PR is no longer active';return}
    $pr.id=$l.id;$pr.prUrl=$Url;$pr.url=$Url;$pr.repository=$live.repository.name;$pr.title=$live.title;$pr.createdBy=$live.createdBy.displayName
    $pr.lastMergeSourceCommitId=$live.lastMergeSourceCommit.commitId;$pr.sourceRefName=$live.sourceRefName;$pr.targetRefName=$live.targetRefName;$pr.creationDate=$live.creationDate;$pr.dispatchMode=$Mode;$pr.forceReview=$Force -match '^(true|1|yes)$'
    $dir=Get-PrReviewReportDir $pr; [void][IO.Directory]::CreateDirectory($dir); $evidence=Join-Path $dir 'evidence.json'
    $why=if($Mode -eq 'manual'){'manual'}else{'first-time'};$events=@()
    if ((Test-Path $evidence) -and $Mode -eq 'auto' -and !$pr.forceReview) {
        $saved=Read-PrReviewJson ([IO.File]::ReadAllText($evidence))
        if($saved -and $saved['outputs'] -and @((Get-PrExpertNames).Keys|Where-Object {!$saved.outputs[$_]}).Count -eq 0 -and $saved.pr['lastMergeSourceCommitId'] -eq $pr.lastMergeSourceCommitId) {
            if($pr['eventToken'] -and $saved.pr['eventToken'] -ceq $pr['eventToken']){Complete 'The six-expert report for this commit is already delivered or durably queued';return}
            $cutoff=[datetimeoffset]($saved.pr['observedAt'] ?? [IO.File]::GetLastWriteTimeUtc($evidence).ToString('o'))
            $me=(Read-PrApi $api '' -Identity).authenticatedUser.id
            foreach($t in (Read-PrApi $api "$base/threads").value){
                $comments=@($t.comments|Where-Object {!$_['isDeleted'] -and [string]$_['commentType'] -notin 'system','3'})
                if(!$comments.Count -or $comments[0].content -notmatch '<!--\s*powerreview-agent:\s*([^<>]+?)\s*-->'){continue};$agent=$Matches[1].Trim()
                $last=$comments[-1];if($comments.Count -gt 1 -and $last.author.id -ne $me -and [datetimeoffset]$last.publishedDate -gt $cutoff){$events+=@{type='agent-thread-reply';agentName=$agent;threadId=$t.id;filePath=$t['threadContext']?['filePath'];latestReplyCreatedAt=$last.publishedDate;latestReplyAuthor=$last.author.displayName}}
            }
            if(!$events.Count){$null=Save-PrExpertReview $pr $saved.outputs (Get-PrStoredSession $Url) $saved['summary'] $saved.originRun;Complete 'Updated the existing six-expert review for this commit';return}
            $why='agent-thread-reply'
        }
    }
    if(!$pr['observedAt']){$pr.observedAt=[datetimeoffset]::UtcNow.ToString('O')}; $pr.reviewReason=$why;$pr.reviewEvents=$events
    # Persist the claim before launching. The watcher reconciles undispatched/failed PRs
    # in bounded batches; it must not flood the agent pool on every 15-minute tick.
    $leasePath=Join-Path $dir 'lease.json';$now=[datetimeoffset]::UtcNow
    $lease=[IO.File]::Open($leasePath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $reader=[IO.StreamReader]::new($lease,[Text.UTF8Encoding]::new($false),$true,1024,$true);try{$existing=Read-PrReviewJson $reader.ReadToEnd()}finally{$reader.Dispose()}
        if($existing -and $Mode -eq 'auto' -and $existing.run -ne $env:ORCHESTRA_RUN_ID -and [datetimeoffset]$existing.until -gt $now){Complete 'A live review claim already owns this PR revision';return}
        $pr.reviewClaim=$env:ORCHESTRA_RUN_ID
        $bytes=[Text.Encoding]::UTF8.GetBytes((@{run=$env:ORCHESTRA_RUN_ID;event=$pr['eventToken'];until=$now.AddHours(5).ToString('O')}|ConvertTo-Json -Compress));$lease.Position=0;$lease.SetLength(0);$lease.Write($bytes);$lease.Flush($true)
    } finally {$lease.Dispose()}
    ConvertTo-Json -InputObject $pr -Depth 100 -Compress
} finally {$api.client.Dispose()}
