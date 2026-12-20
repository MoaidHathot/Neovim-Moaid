#Requires -Version 7.5
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../../Shared/scripts/pr-repos.ps1')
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
$opened = [pscustomobject]@{session=[pscustomobject]@{
    id='sample';workspace='independent';pull_request=@{url=$pr.prUrl}
    iteration=@{source_commit=$pr.lastMergeSourceCommitId;target_commit=$pr.targetCommit;id=3}
}}
$dispatch = Get-PrOpenedReviewContext $pr.prUrl $opened
if ($dispatch.sourceCommit -ne $pr.lastMergeSourceCommitId -or $dispatch.snapshot) { throw 'Dispatcher should pass only verified comparison metadata' }
$response = Get-PrOpenedReviewContext $pr.prUrl $opened -Pin
if ($response.snapshot.id -ne $pinData.id -or $response.workspace -ne 'independent') { throw 'Missing responder pin' }
$mismatch = $false
try { Get-PrOpenedReviewContext ($pr.prUrl -replace '/42$','/43') $opened -Pin } catch { $mismatch = $_.Exception.Message -like '*different PR*' }
if (!$mismatch) { throw 'Accepted a different PR from the one requested' }
if (Get-PrOpenedReviewContext $pr.prUrl ([pscustomobject]@{url=$pr.prUrl}) -Pin) { throw 'Fabricated context for legacy input' }
$pinData.iteration.target_commit = 'c'*40
if ((Get-PrOpenedReviewContext $pr.prUrl $opened -Pin).snapshot) { throw 'Responder received mismatched snapshot' }
Set-PrPowerReviewSnapshot $pr $session
if ($pr.Contains('powerReviewSnapshot')) { throw 'Stale target accepted' }
$pr.powerReviewSnapshot = @{id='stale'}
Set-PrPowerReviewSnapshot $pr @{}
if ($pr.Contains('powerReviewSnapshot')) { throw 'Old client reused a stale snapshot' }
'PASS: optional snapshot reference, exact target, workspace and older-client fallback.'
