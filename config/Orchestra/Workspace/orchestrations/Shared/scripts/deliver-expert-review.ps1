$ErrorActionPreference='Stop';. (Join-Path $PSScriptRoot 'pr-repos.ps1');. (Join-Path $PSScriptRoot 'pr-review-report.ps1')
$pr=ConvertFrom-Json -InputObject $args[0] -AsHashtable -Depth 100 -DateKind String
$session=Get-PrStoredSession ($pr['prUrl'] ?? $pr['url']) $pr['powerReviewWorkspace']
if (!$session -or !$session['iteration']?['source_commit']) { throw 'Missing identified PowerReview iteration' }
if ($pr['lastMergeSourceCommitId'] -and $pr.lastMergeSourceCommitId -ne $session.iteration.source_commit) {throw 'Source changed during expert review; a new review is needed'}
if ($pr['targetCommit'] -and $pr.targetCommit -ne $session.iteration['target_commit']) {throw 'Target changed during expert review; a new review is needed'}
if ($pr['powerReviewSessionId'] -and $pr.powerReviewSessionId -cne $session['id']) {throw 'PowerReview session changed during expert review'}
$pr.lastMergeSourceCommitId=$session.iteration.source_commit; $pr.iterationId=$session.iteration.id
$outputs=@{};$i=1;foreach($k in (Get-PrExpertNames).Keys){$outputs[$k]=[string]$args[$i];$i++}
Save-PrExpertReview $pr $outputs $session $null $env:ORCHESTRA_RUN_ID
