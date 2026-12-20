# Render the six actual reviewer outputs. Never infer a review from a tracking/"reviewed" flag.
. (Join-Path $PSScriptRoot 'pr-review-context.ps1')
function Get-PrExpertNames {
    [ordered]@{'review-dotnet-expert'='.NET Expert';'review-principal-engineer'='Principal Engineer';'review-security-expert'='Security Expert';'review-durable-tasks-expert'='DTFx Expert';'review-liabadi'='liabadi';'review-ohads'='ohads'}
}
function Read-PrReviewJson([string]$Text) {
    if (!$Text) { return }; $t=$Text.Trim() -replace '^```(?:json)?\s*','' -replace '\s*```$',''
    try { $v=ConvertFrom-Json -InputObject $t -AsHashtable -DateKind String -Depth 100 -ErrorAction Stop; if ($v -is [Collections.IDictionary]) { return $v } } catch { }
}
function Get-PrReviewReportDir($Pr) {
    $l=Get-PrLocator ($Pr['prUrl'] ?? $Pr['url']); if (!$l) { throw 'Invalid review PR URL' }
    $sha=[string]($Pr['lastMergeSourceCommitId'] ?? $Pr['sourceCommit']); if ($sha -notmatch '^[0-9a-f]{40}$') {throw 'A full source commit is required for review delivery'}
    $root=$env:ORCHESTRA_PR_REPORT_STORE ?? (Join-Path $env:LOCALAPPDATA 'Orchestra/pr-review-reports')
    Join-Path $root "$($l.organization.ToLowerInvariant())/$($l.id)/$sha"
}
function Close-PrReviewLease($Pr,[string]$Owner,[string]$Outcome) {
    if (!$Owner -or !$Pr['lastMergeSourceCommitId']) {return}
    $path=Join-Path (Get-PrReviewReportDir $Pr) 'lease.json'; if (![IO.File]::Exists($path)) {return}
    $stream=[IO.File]::Open($path,'Open','ReadWrite','None')
    try {
        $reader=[IO.StreamReader]::new($stream,[Text.Encoding]::UTF8,$true,1024,$true)
        try {$claim=Read-PrReviewJson $reader.ReadToEnd()} finally {$reader.Dispose()}
        if ($claim -and $claim['run'] -ceq $Owner) {
            $claim.until=[datetimeoffset]::UtcNow.ToString('O');$claim.outcome=$Outcome
            $bytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $claim -Compress));$stream.Position=0;$stream.SetLength(0);$stream.Write($bytes);$stream.Flush($true)
        }
    } finally {$stream.Dispose()}
}
function Get-PrStoredSession([string]$Url, [string]$Workspace) {
    $loc=Get-PrLocator $Url; if (!$loc) { throw 'Invalid PR URL' }
    $query=@('session','--pr-url',$Url,'--path-only')
    if ($Workspace) { $query+=@('--workspace',$Workspace) }
    $result=Invoke-PrProcess powerreview $query 15
    if ($result.Code) { return }; $path=(Read-PrReviewJson $result.Text)?['path']; if (!$path -or ![IO.File]::Exists($path)) { return }
    $session=Read-PrReviewJson ([IO.File]::ReadAllText($path)); $actual=Get-PrLocator $session['pull_request']['url']
    if ($Workspace -and $Workspace -cne ($session['workspace'] ?? 'default')) { throw 'Mismatched PowerReview workspace' }
    if (!$actual -or $actual.key -ne $loc.key -or $actual.id -ne $loc.id) {throw 'Mismatched PowerReview session identity'}; return $session
}
function New-PrReviewAction($Label,$ArgsList,$Style='default',$Confirm=$null) {
    $a=@{label=$Label;style=$Style;onSuccess='keep';command=@{type='cli';program='powerreview';args=$ArgsList}}
    if($Confirm){$a.confirmMessage=$Confirm}; return $a
}
function New-PrExpertReport($Pr,$Outputs,$Session,$Summary=$null,[string]$OriginRun='') {
    $url=[string]($Pr['prUrl'] ?? $Pr['url']);$l=Get-PrLocator $url; if(!$l){throw 'Expected ADO PR URL'}
    $sha=[string]$Pr['lastMergeSourceCommitId']; if ($sha -notmatch '^[a-f0-9]{40}$') { throw 'Review must identify its source commit' }
    $names=Get-PrExpertNames; $rows=[Collections.Generic.List[object]]::new();$details=[Collections.Generic.List[object]]::new();$states=@()
    foreach ($k in $names.Keys) {
        $text=([string]$Outputs[$k]).Trim(); $j=Read-PrReviewJson $text; $name=$names[$k]
        if (!$text -or $text -in '{}','[]','null' -or ($text.Length -lt 16)) {throw "Missing reviewer assessment: $name"}
        $body=if($j -and $j['summary']){[string]$j.summary}else{$text};$status=if($j -and $j['status']){[string]$j.status}else{'See assessment'}
        # Some reviewers return file/line findings separately from a short executive summary.
        # Keep those findings on the card even if no new PowerReview draft was warranted.
        if($j -and $j['summary']) {
            foreach($field in 'findings','issues','vulnerabilities','recommendations','limitations') {
                if ($j[$field]) { $body+="`n`n**${field}**`n`n" + '```json' + "`n" + (ConvertTo-Json -InputObject $j[$field] -Depth 25) + "`n" + '```' }
            }
        }
        $states+=$status; $comments=if($j -and $j.Contains('commentsLeft')){[string]$j.commentsLeft}else{'—'}
        $rows.Add(@($name,$status,$comments));$details.Add(@{type='markdown';label=$name;body=$body})
    }
    $verdict=if($Summary -and $Summary['overallStatus']){[string]$Summary.overallStatus}elseif('needs-work' -in $states){'needs-work'}elseif(@($states | Where-Object {$_ -notin 'approved','approved-with-suggestions'}).Count){'see reviewer assessments'}elseif('approved-with-suggestions' -in $states){'approved-with-suggestions'}else{'approved'}
    $blocks=[Collections.Generic.List[object]]::new();$blocks.Add(@{type='keyValue';label='Pull Request';pairs=@{Repository=$l.repository;'Reviewed commit'=$sha;'Review run'=$OriginRun}})
    if($Summary -and $Summary['executiveSummary']){$blocks.Add(@{type='markdown';label='Overall review';body=[string]$Summary.executiveSummary})}
    if($Summary -and $Summary['topPriorityIssues']){ $blocks.Add(@{type='markdown';label='Top issues';body=(@($Summary.topPriorityIssues|ForEach-Object {'- '+[string]$_}) -join "`n")}) }
    $blocks.Add(@{type='table';label='Review Summary';columns=@('Reviewer','Assessment','New drafts reported');rows=$rows.ToArray();sortable=$true})
    $blocks.Add(@{type='section';title='Findings from all six reviewers';content=$details.ToArray()})
    if ($Pr['reasons']) {$blocks.Add(@{type='keyValue';label='Why this PR was reviewed';pairs=@{Reason=($Pr.reasons -join ', ')}})}
    foreach ($m in @($Pr['mentions']) | Where-Object {$_}) {$blocks.Add(@{type='link';label="Mention in thread $($m.threadId)";url="$url`?discussionId=$([int]$m.threadId)&commentId=$([int]$m.commentId)"})}
    $workspace = if ($Session) { $Session['workspace'] }
    if ($Pr['powerReviewWorkspace'] -and $Pr.powerReviewWorkspace -cne ($workspace ?? 'default')) { throw 'Wrong workspace for review delivery' }
    $drafts=[Collections.Generic.List[object]]::new();$ops=if($Session -and $Session['iteration']?['source_commit'] -eq $sha){$Session['draft_operations']}
    if($ops){foreach($key in $ops.Keys){ $d=$ops[$key]; $guid=[guid]::Empty
        if(![guid]::TryParse($key,[ref]$guid) -or $d['operation_type'] -notin 'Comment','Reply' -or $d['status'] -notin 'Draft','Pending' -or !$d['body']){continue}
        $file=Get-PrRelativeFile $d['file_path']; $location=if ($file -and $d['line_start']) {"${file}:$($d.line_start)"} elseif ($file) {$file} elseif ($d['thread_id']) {"Thread $($d.thread_id)"} else {'Pull request'}
        $pairs=@{Reviewer=[string]$d['author_name'];Location=$location;State=[string]$d.status;'Draft ID'=$key}
        if ($file) {$pairs.File=$file}; if ($d['thread_id']) {$pairs['Thread ID']=[string]$d.thread_id}
        $editable = $d.status -eq 'Draft' -and !$d['outdated'] -and !$d['submission_in_progress']
        $buttons = @()
        if ($d['submission_in_progress']) { $pairs.State='Verify submission' }
        elseif ($d['outdated']) { $pairs.State='Outdated: inspect anchor' }
        elseif ($editable) {
            $buttons = @(
                (New-PrReviewAction 'Save Edit' @('comment','edit','--pr-url',$url,'--draft-id',$key,'--body',('{{content.'+$key+'}}')) primary),
                (New-PrReviewAction 'Approve' @('comment','approve','--pr-url',$url,'--draft-id',$key) success),
                (New-PrReviewAction 'Delete' @('comment','delete','--pr-url',$url,'--draft-id',$key) danger 'Delete this local draft?'))
        } else {
            $buttons = @((New-PrReviewAction 'Unapprove' @('comment','unapprove','--pr-url',$url,'--draft-id',$key)))
        }
        $drafts.Add(@{type='section';title=$location;content=@(@{type='keyValue';label='Details';pairs=$pairs},@{type='markdown';label='Comment';id=$key;editable=$editable;body=[string]$d.body});actions=$buttons})
    }}
    if(!$drafts.Count){$drafts.Add(@{type='markdown';body='No current local comment drafts are available for this commit. See the six assessments above for findings and existing issues.'})}
    $blocks.Add(@{type='section';title='Review Comments';content=$drafts.ToArray()});$blocks.Add(@{type='link';label='View PR';url=$url})
    $actions=@(@{label='Open PR';style='primary';onSuccess='keep';command=@{type='cli';program='rundll32.exe';args=@('url.dll,FileProtocolHandler',$url)}},
        (New-PrReviewAction 'Approve All' @('comment','approve-all','--pr-url',$url) success 'Stage all eligible draft operations in this PR workspace?'),
        (New-PrReviewAction 'Submit Review' @('submit','--pr-url',$url) success 'Post all pending operations in this PR workspace to Azure DevOps?'),
        (New-PrReviewAction 'Approve PR' @('vote','--pr-url',$url,'--value','approve') success 'Vote to approve this pull request?'),
        (New-PrReviewAction 'Wait for Author' @('vote','--pr-url',$url,'--value','wait-for-author') default 'Set the wait-for-author vote?'),
        (New-PrReviewAction 'Delete All' @('comment','delete-all','--pr-url',$url,'--author','ai') danger 'Remove all AI drafts?'))
    $report=@{type='pr-review-summary';source='pr-code-reviewer';title="Review: $($Pr.title)";subtitle="${verdict} | six automated reviewers | $($sha.Substring(0,10))";severity=$(if($verdict -eq 'needs-work'){'high'}elseif($verdict -eq 'approved'){'low'}else{'medium'});tags=@('code-review','pr-review',$l.repository);content=$blocks.ToArray();actions=$actions}
    if ($workspace) {
        $report.content[0].pairs.Workspace = $workspace
        foreach ($button in $actions) {
            if ($button.command.program -eq 'powerreview') { $button.command.args += @('--workspace',$workspace) }
        }
        foreach ($draft in $drafts) {
            foreach ($button in $draft['actions']) { $button.command.args += @('--workspace',$workspace) }
        }
    }
    Update-PrReportContext $report $Pr $Session
    return $report
}
function Save-PrExpertReview($Pr,$Outputs,$Session,$Summary,[string]$OriginRun,[switch]$PresentationOnly) {
    $dir=Get-PrReviewReportDir $Pr;[void][IO.Directory]::CreateDirectory($dir)
    $key=[guid]::NewGuid().ToString('N');$file=Join-Path $dir "$key.json";$path=Join-Path $dir 'evidence.json'
    $saved=@{pr=$Pr;outputs=$Outputs;summary=$Summary;originRun=$OriginRun;full=$true}
    $previous=if ([IO.File]::Exists($path)){Read-PrReviewJson ([IO.File]::ReadAllText($path))}
    if ($Pr['reviewReason'] -eq 'agent-thread-reply') {
        if (!$previous -or !$previous.outputs) {throw 'A reply-only review cannot replace a missing full review'}
        $saved=$previous;$saved.pr=$Pr;$saved.followUp=@{outputs=$Outputs;originRun=$OriginRun}
    } elseif ($previous -and $previous['followUp'] -and $previous['originRun'] -eq $OriginRun) {
        $saved.followUp=$previous.followUp
    }
    $report=New-PrExpertReport $Pr $saved.outputs $Session $saved.summary $saved.originRun
    if ($saved['followUp']) {
        $updates=@(foreach($name in (Get-PrExpertNames).Keys){$text=[string]$saved.followUp.outputs[$name];$parsed=Read-PrReviewJson $text;if($parsed -and $parsed['summary']){$text=$parsed.summary};@{type='markdown';label=$name;body=$text}})
        $report.content+=@{type='section';title='Latest thread follow-up';content=$updates}
    }
    try {
        [IO.File]::WriteAllText($file,(ConvertTo-Json -InputObject $report -Depth 100 -Compress))
        $json=& (Join-Path $PSScriptRoot 'publish-pr-card.ps1') review (ConvertTo-Json -InputObject $Pr -Depth 100 -Compress) $file
        if ($PresentationOnly) { return $json } # Re-render, without rewriting evidence or releasing a reviewer's claim.
        # A successful outbox stage is durable even when the dashboard is offline. Store raw
        # assessed evidence (not stale draft commands) for rebuilding on a later relevant event.
        $tmp=Join-Path $dir "$key.tmp";[IO.File]::WriteAllText($tmp,(ConvertTo-Json -InputObject $saved -Depth 100 -Compress));[IO.File]::Move($tmp,$path,$true)
        Close-PrReviewLease $Pr $Pr['reviewClaim'] delivered
        return $json
    } finally {Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue}
}

# The watcher runtime only bounds concurrent LAUNCH calls, not the duration of six-agent reviews,
# and considers a failed launch 'seen'. Reconcile against real review receipts with bounded retries.
function Select-PrReviewBatch($Discovery,$OldCursor,[int]$Limit=3,[datetimeoffset]$Now=[datetimeoffset]::UtcNow) {
    $previous=if ($OldCursor) {$OldCursor['reviewOffers']} ; if (!$previous) {$previous=@{}}
    $offers=@{};$due=[Collections.Generic.List[object]]::new();$inFlight=0
    foreach($p in $Discovery.items){
        $k=[string]$p.id;if($previous.Contains($k)){$offers[$k]=$previous[$k]}
        if (!$p.lastMergeSourceCommitId -or (!$p.repoPath -and !$p.canPrepareClone)) {continue}
        $dir=Get-PrReviewReportDir $p;$evidence=Join-Path $dir 'evidence.json'
        if ([IO.File]::Exists($evidence)) {
            $s=Read-PrReviewJson ([IO.File]::ReadAllText($evidence));if ($s -and $s.pr['eventToken'] -ceq $p.eventToken -and $s.pr['lastMergeSourceCommitId'] -eq $p.lastMergeSourceCommitId -and @((Get-PrExpertNames).Keys | Where-Object {!$s.outputs[$_]}).Count -eq 0){continue}
        }
        $lockPath=Join-Path $dir 'lease.json';if ([IO.File]::Exists($lockPath)) {try{$claim=Read-PrReviewJson ([IO.File]::ReadAllText($lockPath));if($claim -and [datetimeoffset]$claim.until -gt $Now){$inFlight++;continue}}catch [IO.IOException]{$inFlight++;continue}}
        $off=$offers[$k];$same=$off -and $off.route -ceq $p.changeToken
        if($same -and ([datetimeoffset]$off.at).AddMinutes(30) -gt $Now){$inFlight++;continue}
        $due.Add(@{item=$p;last=$(if($off){[string]$off.at}else{''});priority=if('all PRs in repository' -in $p.reasons){0}else{1}})
    }
    $take=[Math]::Max(0,$Limit-$inFlight); $launch=@(foreach($w in @($due|Sort-Object {$_['last']},{$_['priority']},@{Expression={[int]$_.item.id};Descending=$true}|Select-Object -First $take)){
        $p=$w.item;$k=[string]$p.id;$route=$p.changeToken;$n=1+[int]$offers[$k]?['count'];$offers[$k]=@{route=$route;count=$n;at=$Now.ToString('O')};$p.changeToken=Get-PrFingerprint @('review-delivery-v2',$route,$n);$p
    })
    $Discovery.cursor.reviewOffers=$offers;$Discovery.items=$launch;$Discovery.diagnostics.message+="; $($launch.Count) review dispatch(es), $inFlight claimed/offered, $($due.Count-$launch.Count) awaiting capacity"
    return $Discovery
}
