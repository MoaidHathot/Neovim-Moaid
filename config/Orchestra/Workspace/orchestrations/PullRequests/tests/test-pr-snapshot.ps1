#Requires -Version 7.5
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../../Shared/scripts/pr-review-context.ps1')
$pr = @{prUrl='https://dev.azure.com/org/p/_git/repo/pullrequest/42';lastMergeSourceCommitId='a'*40;targetCommit='b'*40}
$session = @{id='sample';workspace='independent'}
$pinData = @{id='e'*64;resource='sample';workspace='independent';iteration=@{source_commit='a'*40;target_commit='b'*40}}
function Invoke-PrProcess($Program, $Arguments, $Seconds) {
    if ($Arguments -notcontains 'cached' -or $Arguments -notcontains 'independent') { throw 'Wrong scope' }
    return @{Code=0; Text=(ConvertTo-Json -InputObject $pinData -Depth 5)}
}
Set-PrPowerReviewSnapshot $pr $session
if ($pr['powerReviewSnapshot']?['id'] -cne $pinData.id) { throw 'Valid snapshot not attached' }
$pinData.iteration.target_commit = 'c'*40
Set-PrPowerReviewSnapshot $pr $session
if ($pr.Contains('powerReviewSnapshot')) { throw 'Stale target accepted' }
$pr.powerReviewSnapshot = @{id='stale'}
Set-PrPowerReviewSnapshot $pr @{}
if ($pr.Contains('powerReviewSnapshot')) { throw 'Old client reused a stale snapshot' }
'PASS: optional snapshot reference, exact target, workspace and older-client fallback.'
