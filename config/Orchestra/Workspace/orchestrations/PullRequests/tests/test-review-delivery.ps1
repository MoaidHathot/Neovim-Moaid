$ErrorActionPreference='Stop'; Set-StrictMode -Version Latest
$base=Join-Path $PSScriptRoot '../../Shared/scripts';. (Join-Path $base 'pr-discovery.ps1');. (Join-Path $base 'pr-review-report.ps1')
function Check($Condition,[string]$Message){if(!$Condition){throw $Message}}
$old=$env:ORCHESTRA_PR_REPORT_STORE; $temp=[IO.Directory]::CreateTempSubdirectory('review-delivery-');$env:ORCHESTRA_PR_REPORT_STORE=$temp.FullName
try {
    $now=[datetimeoffset]::UtcNow;$sha='a'*40
    function NewItems { @(1..6|ForEach-Object {@{id=$_;url="https://dev.azure.com/example/project/_git/repo/pullrequest/$_";title="Fixture $_";lastMergeSourceCommitId=$sha;repoPath='fixture';canPrepareClone=$false;eventToken="event$_";changeToken="change$_";reasons=@($(if($_ -ge 4){'all PRs in repository'}else{'optional reviewer'}))}}) }
    function Page { @{items=(NewItems);cursor=@{};diagnostics=@{message='fixture'}} }
    $first=Select-PrReviewBatch (Page) $null 3 $now;Check (($first.items.id -join ',') -eq '6,5,4') 'All-PR repos not prioritized';$second=Select-PrReviewBatch (Page) $first.cursor 3 $now;Check ($second.items.Count -eq 0) 'No capacity left, but duplicate batch launched'
    $retry=Select-PrReviewBatch (Page) $first.cursor 3 $now.AddMinutes(31); Check ($retry.items.Count -eq 3 -and 4 -notin $retry.items.id) 'Expired offers starved the remainder'
    $p=(NewItems)[5]; $dir=Get-PrReviewReportDir $p;[void][IO.Directory]::CreateDirectory($dir);$claims=Join-Path $dir lease.json
    [IO.File]::WriteAllText($claims,(@{run='owner';until=$now.AddHours(2).ToString('O')}|ConvertTo-Json));Close-PrReviewLease $p 'someone-else' failed
    Check ([datetimeoffset](Read-PrReviewJson ([IO.File]::ReadAllText($claims))).until -gt $now.AddHours(1)) 'Released another live owner'
    $withClaim=Select-PrReviewBatch (Page) $null 3 $now;Check ($withClaim.items.Count -eq 2 -and 6 -notin $withClaim.items.id) 'Active review duplicated'
    Close-PrReviewLease $p owner failed; $outputs=@{};foreach($k in (Get-PrExpertNames).Keys){$outputs[$k]=@{summary="Specific finding from $k";status='approved-with-suggestions';commentsLeft=0}|ConvertTo-Json -Compress}
    $outputs['review-security-expert']=@{summary='See affected file';status='needs-work';commentsLeft=0;findings=@(@{file='src/guard.cs';line=12;remediation='Check authorization before access'})}|ConvertTo-Json -Depth 5 -Compress
    $sess=@{iteration=@{source_commit=$sha};draft_operations=@{'c787238c-63ae-48b2-9e1e-3df13c430f58'=@{operation_type='Comment';status='Draft';body='Actual pending comment';file_path='src/d.cs';line_start=4;author_name='Principal Engineer'}}}
    $r=New-PrExpertReport $p $outputs $sess $null 'fixture-run';Check (@(($r.content|Where-Object {$_['title'] -eq 'Findings from all six reviewers'}).content).Count -eq 6) 'Missing expert assessments'
    Check (($r|ConvertTo-Json -Depth 50 -Compress).Contains('src/guard.cs')) 'Structured file/line findings lost during rendering'
    $draft=@(($r.content|Where-Object {$_['title'] -eq 'Review Comments'}).content)[0]; Check ($draft.actions.Count -eq 3 -and $draft.content[1].editable -and $draft.content[1].body -eq 'Actual pending comment') 'Missing actionable draft'
    $sess.workspace='second'
    $sess.draft_operations['c787238c-63ae-48b2-9e1e-3df13c430f58'].status='Pending'
    $named=New-PrExpertReport $p $outputs $sess $null 'fixture-run'
    $pending=@(($named.content|Where-Object {$_['title'] -eq 'Review Comments'}).content)[0]
    Check (!$pending.content[1].editable -and $pending.actions.Count -eq 1 -and $pending.actions[0].label -eq 'Unapprove') 'Pending draft exposed invalid actions'
    foreach ($action in @($named.actions) + @($pending.actions)) {
        if ($action.command.program -ne 'powerreview') { continue }
        Check ($action.command.args[-2] -eq '--workspace' -and $action.command.args[-1] -eq 'second') 'Action could target the wrong workspace'
    }
    $sess.draft_operations['c787238c-63ae-48b2-9e1e-3df13c430f58'].submission_in_progress=$true
    $uncertain=New-PrExpertReport $p $outputs $sess $null 'fixture-run'
    $held=@(($uncertain.content|Where-Object {$_['title'] -eq 'Review Comments'}).content)[0]
    Check (!$held.content[1].editable -and $held.actions.Count -eq 0) 'Uncertain submission exposed mutation controls'
    [IO.File]::WriteAllText((Join-Path $dir 'evidence.json'),(@{pr=$p;outputs=$outputs;full=$true}|ConvertTo-Json -Depth 20)); $whenDone=Select-PrReviewBatch (Page) $null 3 $now.AddMinutes(1); Check (6 -notin $whenDone.items.id) 'Delivered six-expert report was redispatched without an event'
    $outputs.Remove('review-liabadi');$rejected=$false;try{$null=New-PrExpertReport $p $outputs $sess $null 'fixture-run'}catch{$rejected=$true};Check $rejected 'A partial result passed as full review'
    'PASS: six expert evidence, pending draft actions, offer limits, fair retry, lease ownership and exact-revision receipt.'
}finally{$env:ORCHESTRA_PR_REPORT_STORE=$old;Remove-Item $temp.FullName -Force -Recurse}
