# Failure hook. Only expire this dispatcher's own claim, never a concurrent owner's claim.
param([string]$PrData)
$ErrorActionPreference='Stop';. (Join-Path $PSScriptRoot 'pr-repos.ps1');. (Join-Path $PSScriptRoot 'pr-review-report.ps1')
$pr=Read-PrReviewJson $PrData;if($pr){Close-PrReviewLease $pr $pr['reviewClaim'] failed}
