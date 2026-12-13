#Requires -Version 7.5
# Enrich active reports in place. The card is the source for already published comments
# and edits; the current PowerReview session need not still contain those draft UUIDs.
[CmdletBinding()]param([Parameter(Position=0)][ValidateSet('scheduled')][string]$Mode,[int[]]$PrId,[switch]$Apply,[switch]$VotesOnly)
if ($Mode -eq 'scheduled') {$Apply=$true; $VotesOnly=$true}
$ErrorActionPreference='Stop'
$shared=Join-Path $PSScriptRoot '../Shared/scripts'
. (Join-Path $shared 'pr-discovery.ps1'); . (Join-Path $shared 'pr-review-report.ps1')
$cfg=Join-Path ($env:XDG_CONFIG_HOME ?? '.') 'ActionView/actionview.json'
$origin=[uri]($env:ORCHESTRA_PR_ACTIONVIEW_URL ?? $(if (Test-Path -LiteralPath $cfg) {(Get-Content $cfg -Raw|ConvertFrom-Json).listenUrl} else {'http://localhost:5180'}))
if (!$origin.IsLoopback -or $origin.Scheme -notin 'http','https' -or $origin.UserInfo) {throw 'Expected the local ActionView API'}
$state=$env:ORCHESTRA_PR_CARD_STATE ?? (Join-Path $env:LOCALAPPDATA 'Orchestra/pr-cards')
function Read-View([string]$Path,[string]$Method='GET',$Body) {
    $params=@{Uri=[uri]::new($origin,$Path);Method=$Method;NoProxy=$true;MaximumRedirection=0;TimeoutSec=15;SkipHttpErrorCheck=$true}
    if ($null -ne $Body) {$params.ContentType='application/json; charset=utf-8';$params.Body=ConvertTo-Json -InputObject $Body -Depth 100 -Compress}
    $r=Invoke-WebRequest @params
    if ($r.StatusCode -eq 404 -and $Method -ne 'POST') {return}
    if ($r.StatusCode -notin 200,201) {throw "ActionView returned HTTP $($r.StatusCode) for $Method $Path"}
    ConvertFrom-Json -InputObject $r.Content -AsHashtable -Depth 100 -NoEnumerate -DateKind String
}
function Get-ReviewPart($Entry) {
    if ($Entry.type -eq 'pr-review-summary') {return $Entry}
    $Entry.content|Where-Object {$_['id'] -eq 'orchestra-pr-review'}|Select-Object -First 1
}
function Same-Content($Before,$After) {
    [Text.Json.Nodes.JsonNode]::DeepEquals([Text.Json.Nodes.JsonNode]::Parse($Before),[Text.Json.Nodes.JsonNode]::Parse($After))
}
$results=[Collections.Generic.List[object]]::new(); $apis=@{}
try {
    try {$entries=Read-View '/api/entries?tags=code-review'} catch {
        if ($Mode -eq 'scheduled' -and $_.Exception.GetBaseException() -is [Net.Sockets.SocketException]) { '{"skipped":"ActionView offline"}'; return }; throw
    }
    if ($null -eq $entries) {throw 'Cannot list active reviews'}
    foreach ($entry in $entries) {
        $part=Get-ReviewPart $entry; if (!$part) {continue}
        $link=$part.content|Where-Object {$_['type'] -eq 'link' -and $_['label'] -eq 'View PR'}|Select-Object -First 1
        $loc=if ($link) {Get-PrLocator $link.url}; if (!$loc -or ($PrId -and $loc.id -notin $PrId)) {continue}
        $out=@{pr=$loc.id;card=$entry.id;result='unchanged'}; $results.Add($out)
        try {
            $meta=$part.content|Where-Object {$_['label'] -eq 'Pull Request' -and $_['type'] -eq 'keyValue'}|Select-Object -First 1
            $sha=[string]$meta.pairs['Reviewed commit']; if ($sha -notmatch '^[0-9a-f]{40}$') {throw 'Missing reviewed source commit'}
            $apiKey="$($loc.organization)/$($loc.project)"; if (!$apis[$apiKey]) {$apis[$apiKey]=New-PrAdoClient $loc}
            $base='repositories/'+[uri]::EscapeDataString($loc.repository)+"/pullRequests/$($loc.id)"
            $live=Read-PrApi $apis[$apiKey] $base
            if ($live.pullRequestId -ne $loc.id -or $live.repository.name -ne $loc.repository) {throw 'PR identity changed'}
            $now=[datetimeoffset]::UtcNow.ToString('O'); $pr=@{url=$link.url;lastMergeSourceCommitId=$sha}
            $votesOnlyHere=$VotesOnly -and @($part.content|Where-Object {$_['id'] -eq 'pr-context-files'}).Count -gt 0
            $session=$null
            if (!$votesOnlyHere) {
                $receipt=Join-Path (Get-PrReviewReportDir $pr) 'evidence.json'
                if ([IO.File]::Exists($receipt)) {
                    $saved=(Read-PrReviewJson ([IO.File]::ReadAllText($receipt))).pr; $address=Get-PrLocator ($saved['prUrl'] ?? $saved['url'])
                    if ($address.key -ne $loc.key -or $address.id -ne $loc.id -or $saved.lastMergeSourceCommitId -ne $sha) {throw 'Saved review has a different identity or revision'}
                    $pr=$saved
                }
                if (![IO.Directory]::Exists([string]$pr['reviewSnapshot'])) {
                    # Older receipts name only the developer clone; the pinned objects can
                    # instead live in the same private cache used by open-pr-review.ps1.
                    $cache=Get-PrReviewCacheDir $loc.key; $snapshot=Join-Path $cache "$($loc.id)/$sha"
                    $pr.reviewSnapshot=if ([IO.Directory]::Exists($snapshot)) {$snapshot} else {Join-Path $cache 'repo'}
                }
                $session=Get-PrStoredSession $link.url
                if (!$pr['targetCommit'] -and $session -and $session['iteration']?['source_commit'] -eq $sha) {
                    $pr.targetCommit=$session.iteration.target_commit; $pr.iterationId=$session.iteration.id
                }
                # Historical receipts may predate the stored iteration. Never diff against the latest target by default.
                if (!$pr['targetCommit']) {
                    $its=(Read-PrApi $apis[$apiKey] "$base/iterations").value
                    $it=@($its|Where-Object {$_['sourceRefCommit']?['commitId'] -eq $sha -and (!$pr['iterationId'] -or $_.id -eq $pr.iterationId)})
                    if ($it.Count -eq 1) {$pr.targetCommit=$it[0].targetRefCommit.commitId; $pr.iterationId=$it[0].id}
                }
            }
            $pr.sourceRefName=$live.sourceRefName; $pr.targetRefName=$live.targetRefName
            Set-PrAdoSnapshot $pr $live $now
            $before=ConvertTo-Json -InputObject $entry.content -Depth 100 -Compress
            # Unchanged votes don't create a revision on every poll. The timestamp describes
            # the stored snapshot, not an assertion of live synchronization in the dashboard.
            $oldStamp=$meta.pairs['Votes as of (UTC)']; if ($oldStamp -and $null -ne $pr['adoReviewers']) {$pr.adoReviewersAsOf=$oldStamp+'Z'}
            Update-PrReportContext $part $pr $session -VotesOnly:$votesOnlyHere
            $after=ConvertTo-Json -InputObject $entry.content -Depth 100 -Compress
            if (Same-Content $before $after) {continue}
            if ($null -ne $pr['adoReviewers']) {$meta.pairs['Votes as of (UTC)']=([datetimeoffset]$now).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss')}
            $out.result='would-update'; if (!$Apply) {continue}
            # Use the same PR lock as the publisher. A dismissal, a user edit, a new PR
            # iteration or any other concurrent revision during preparation wins.
            [void][IO.Directory]::CreateDirectory($state); $key=(Get-PrFingerprint @($loc.organization.ToLowerInvariant(),[int]$loc.id)).Substring(0,32)
            try {$lease=[IO.File]::Open((Join-Path $state "$key.lock"),'OpenOrCreate','ReadWrite','None')} catch [IO.IOException] {$out.result='busy';continue}
            try {
                $endpoint='/api/entries/'+[uri]::EscapeDataString($entry.id); $versions=Read-View "$endpoint/revisions"
                if (!$versions -or $versions[0].number -ne $entry.revision) {$out.result='changed-concurrently';continue}
                $head=Read-View "$endpoint/revisions/$($entry.revision)"
                if (!$head -or $head.receivedAt -cne $entry.receivedAt -or !(Same-Content $before (ConvertTo-Json -InputObject $head.content -Depth 100 -Compress))) {$out.result='changed-concurrently';continue}
                $written=Read-View $endpoint PUT @{content=$entry.content}
                if (!$written) {$out.result='no-longer-active';continue}
                if ($written.id -ne $entry.id -or $written.receivedAt -ne $entry.receivedAt) {throw 'Entry instance changed during refresh'}
                $out.result='updated';$out.revision=$written.revision
            } finally {$lease.Dispose()}
        } catch {$out.result='error';$out.message=$_.Exception.Message}
    }
} finally {foreach ($api in $apis.Values) {$api.client.Dispose()}}
ConvertTo-Json -InputObject @{apply=$Apply.IsPresent;reviews=$results.ToArray()} -Depth 6 -Compress
if (@($results|Where-Object {$_['result'] -eq 'error'}).Count) {exit 1}
