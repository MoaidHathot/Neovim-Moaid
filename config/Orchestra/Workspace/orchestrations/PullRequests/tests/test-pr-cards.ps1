#Requires -Version 7.5
# Real HTTP/SQLite integration test. All entries, queued work and API data are in a new temporary directory.
param([string]$ActionViewDll=$env:PR_TEST_ACTIONVIEW_DLL, [string]$LegacyQueue)
$ErrorActionPreference='Stop'; Set-StrictMode -Version Latest
$OutputEncoding=[Console]::InputEncoding=[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
$shared=Join-Path (Split-Path $PSScriptRoot) '../Shared/scripts'; $cs=(Resolve-Path (Join-Path $shared 'PrCards.cs')).Path
if (!$ActionViewDll) {
    $versions=Get-ChildItem (Join-Path $HOME '.nuget/packages/actionview.api') -Directory | Sort-Object {[version]$_.Name} -Descending
    $ActionViewDll=$versions|ForEach-Object {Get-ChildItem $_.FullName -Recurse -Filter ActionView.Api.dll}|Select-Object -First 1 -ExpandProperty FullName
}
if (!$ActionViewDll -or !(Test-Path -LiteralPath $ActionViewDll)) {throw 'Set PR_TEST_ACTIONVIEW_DLL to the installed ActionView.Api.dll'}
$dir=[IO.Directory]::CreateTempSubdirectory('pr-card-tests-');$server=$null
$oldRoot=$env:ORCHESTRA_PR_CARD_STATE;$oldUrl=$env:ORCHESTRA_PR_ACTIONVIEW_URL;$oldControl=$env:ORCHESTRA_CONTROL_FILE
function Check([bool]$Value,[string]$Why) { if (!$Value) { throw $Why } }
function Call-App($Request) {
    $raw=(ConvertTo-Json -InputObject $Request -Depth 100 -Compress) | & dotnet $dll
    if ($LASTEXITCODE) {throw "PrCards failed: $LASTEXITCODE"}; ConvertFrom-Json -InputObject ($raw -join "`n") -Depth 100 -DateKind String -NoEnumerate -AsHashtable
}
function Api([string]$Path,[string]$Method='GET',$Body=$null) {
    $params=@{Uri=$url+$Path;Method=$Method;TimeoutSec=8;NoProxy=$true};if ($null -ne $Body){$params.ContentType='application/json; charset=utf-8';$params.Body=ConvertTo-Json -InputObject $Body -Depth 100 -Compress}
    $r=Invoke-WebRequest @params; if ($r.Content) {return ConvertFrom-Json -InputObject $r.Content -AsHashtable -Depth 100 -DateKind String -NoEnumerate}
}
function New-Pr([int]$Number=17,[string]$Token='first') { @{id=$Number;url="https://dev.azure.com/org/project/_git/repo/pullrequest/$Number";repository='repo';title='íí — مرحبا 🙂';repoPath='dedicated';reasons=@('authored','direct @mention');eventToken=$Token;observedAt=[datetimeoffset]::UtcNow.ToString('O');lastMergeSourceCommitId='sha1'} }
function Report([string]$Text) { @{type='pr-review-summary';source='tests';title='Review';severity='high';content=@(@{type='markdown';id='draft-uuid';body=$Text;editable=$true});actions=@()} }
try {
    $out=Join-Path $dir.FullName 'compiled'; $log=& dotnet build $cs --configuration Release --output $out --verbosity quiet --nologo | Out-String
    if ($LASTEXITCODE){throw "File build failed: $log"};$dll=Join-Path $out 'PrCards.dll'
    $env:ORCHESTRA_PR_CARD_STATE=Join-Path $dir.FullName 'outbox';$env:ORCHESTRA_PR_ACTIONVIEW_URL='http://127.0.0.1:1'
    if ($LegacyQueue) { [void][IO.Directory]::CreateDirectory($env:ORCHESTRA_PR_CARD_STATE); Copy-Item -LiteralPath (Join-Path $LegacyQueue 'delivery.sqlite3') -Destination $env:ORCHESTRA_PR_CARD_STATE }
    $p=New-Pr; $p.observedAt=[datetimeoffset]::UtcNow.AddMinutes(-1).ToString('O');$req=@{kind='discovery';pr=$p}; $card=(Call-App ($req+@{preview=$true}))[0]
    Check ($card.id -ceq 'ado-pr-25efae16c16d6fa314587c60b9e85181') 'Canonical ID changed on migration'
    Check ($card.title -ceq "PR #17 · $($p.title)") 'Unicode title lost'
    Check (Call-App $req).queued 'Offline delivery must persist'
    Check (Test-Path (Join-Path $env:ORCHESTRA_PR_CARD_STATE delivery.sqlite3)) 'Offline SQLite file not found'

    $sock=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0);$sock.Start();$port=$sock.LocalEndpoint.Port;$sock.Stop();$url="http://127.0.0.1:$port";$env:ORCHESTRA_PR_ACTIONVIEW_URL=$url
    $cfg=Join-Path $dir.FullName 'actionview.json';@{dataDirectory=(Join-Path $dir.FullName data);listenUrl=$url;notifications=@{enabled=$false}} | ConvertTo-Json | Set-Content $cfg
    $si=[Diagnostics.ProcessStartInfo]::new('dotnet');$si.WorkingDirectory=$dir.FullName;$si.UseShellExecute=$false;$si.RedirectStandardOutput=$si.RedirectStandardError=$true
    foreach($a in $ActionViewDll,"--config=$cfg","--urls=$url"){ $si.ArgumentList.Add($a) }; $server=[Diagnostics.Process]::Start($si);$stdout=$server.StandardOutput.ReadToEndAsync();$stderr=$server.StandardError.ReadToEndAsync()
    $ready=$false;for ($i=0;$i -lt 80;$i++) { try {$entries=Api '/api/entries'; $ready=$true;break} catch {if($server.HasExited){throw 'Temporary API exited'};Start-Sleep -Milliseconds 100} }
    Check ($ready -and !$entries.Count) 'Isolated ActionView startup failed or queue not empty'
    # Reclassifying the old empty cards must never create or resurrect one, and the real
    # result must promote that exact ID back to the code-review view.
    $migration=New-Pr 88; $legacy=(Call-App @{kind='discovery';pr=$migration;preview=$true})[0]; $migration.reasons=@('optional reviewer','all PRs in repository')
    $null=Call-App @{kind='pending';pr=$migration}; Check ((Api '/api/entries').Count -eq 0) 'Migration created an empty card'
    $null=Call-App @{kind='discovery';pr=$migration}; Check ((Api '/api/entries').Count -eq 0) 'Legacy dispatcher created a reviewer-side discovery card'
    $legacy.tags+=@('code-review'); $legacy.content[0].content[0].pairs['Included because']=$migration.reasons -join ', '; $null=Api '/api/entries' POST $legacy; $placeholder=$legacy.id
    $null=Call-App @{kind='pending';pr=$migration}; $before=(Api '/api/entries')[0]
    Check ('review-pending' -in $before.tags -and 'code-review' -notin $before.tags) 'Old placeholder still labeled as a review'
    $firstReport=Report 'six-expert fixture';$firstReport.tags=@('code-review'); $null=Call-App @{kind='review';pr=$migration;report=$firstReport}; $after=(Api '/api/entries')[0]
    Check ($after.id -eq $placeholder -and 'review-pending' -notin $after.tags -and 'code-review' -in $after.tags -and $after.content[0].id -eq 'orchestra-pr-review') 'Real review did not promote existing card'
    $null=Call-App @{kind='pending';pr=$migration}; Check ('code-review' -in (Api '/api/entries')[0].tags) 'Late migration downgraded a real review'
    $null=Api "/api/entries/$placeholder/dismiss" POST
    # Legacy adoption: two old cards for the same PR. Keep edits/controls and archive the extra only after delivery.
    $entry=Report 'original';$entry.id='legacy-a';$entry.content+=@{type='link';label='View PR';url=$p.url};$null=Api '/api/entries' POST $entry
    $null=Api '/api/entries/legacy-a/blocks/0' PATCH @{value='human edit'}
    $entry.id='legacy-b';$null=Api '/api/entries' POST $entry
    $r=Call-App @{kind='flush'}; Check (!$r.remaining) 'Queued work failed to flush'; if($LegacyQueue){Check ($r.delivered -ge 2) 'Existing SQLite delivery did not survive migration'}
    $entries=Api '/api/entries';Check ($entries.Count -eq 1) 'Legacy duplicate survived merge';$id=$entries[0].id
    Check ($id -in 'legacy-a','legacy-b') 'Did not adopt legacy entry';$extra=if($id -ceq 'legacy-a'){'legacy-b'}else{'legacy-a'};Check ((Api "/api/history/$extra").id -ceq $extra) 'Extra card not in history'
    $null=Call-App @{kind='review';pr=$p;report=(Report 'updated source')};$entries=Api '/api/entries';$active=$entries[0];$asJson=ConvertTo-Json $active -Depth 100 -Compress
    Check ($active.id -ceq $id -and $asJson.Contains('human edit') -and $asJson.Contains('Tracking and mentions')) 'Refresh lost card ID, edit or discovery section'
    Check ($active.revision -gt 1 -and $active.status -ne 'viewed') 'Refresh lost revisions or marked the entry viewed'
    $null=Api "/api/entries/$id/dismiss" POST; $null=Call-App $req; $null=Call-App @{kind='review';pr=$p;report=(Report 'late wording')}
    $null=Call-App @{kind='health';prs=@(@{url=$p.url;sourceCommit='sha1';state='healthy-in-progress';reason='In flight';title=$p.title;isDraft=$false})}
    Check ((Api '/api/entries').Count -eq 0) 'A stale observation or first health baseline reopened a dismissed card'
    $fresh=New-Pr 17 newMention; $fresh.url='https://org.visualstudio.com/project/_git/repo/pullrequest/17?discussionId=4'; $fresh.mentions=@(@{threadId=4;commentId=8}); $null=Call-App @{kind='discovery';pr=$fresh}
    $entries=Api '/api/entries'; Check ($entries.Count -eq 1 -and $entries[0].id -ne $id) 'New mention did not open one fresh generation';$generation=$entries[0].id
    $null=Call-App @{kind='review';pr=$p;report=(Report 'obsolete result')};Check (!(ConvertTo-Json (Api '/api/entries') -Depth 100).Contains('obsolete result')) 'Late old result replaced the new generation'
    $env:ORCHESTRA_PR_CARD_STATE=Join-Path $dir.FullName 'new-device';$null=Call-App @{kind='discovery';pr=$fresh}
    $entries=Api '/api/entries'; Check ($entries.Count -eq 1 -and $entries[0].id -ceq $generation) 'Fresh local state created a duplicate card'
    # Independent processes, same underlying SQLite/HTTP service. Every component must survive.
    $con=New-Pr 99; $requests=@(@{kind='discovery';pr=$con},@{kind='review';pr=$con;report=(Report 'draft')},@{kind='health';prs=@(@{url=$con.url;state='draft-stale';reason='stale';title=$con.title})})
    $requests+$requests | ForEach-Object -Parallel {
        $json=ConvertTo-Json -InputObject $_ -Depth 100 -Compress; $OutputEncoding=[Text.UTF8Encoding]::new($false); $null=$json | & dotnet $using:dll
        if($LASTEXITCODE){ throw 'Concurrent publisher failed' }
    } -ThrottleLimit 6 -ErrorVariable workerErrors; Check (!$workerErrors.Count) 'A worker failed'
    $r=Call-App @{kind='flush'};Check (!$r.remaining) 'Concurrent updates left pending';$entries=Api '/api/entries';$conCards=@($entries|Where-Object {$_.title -like 'PR #99 *'});Check ($conCards.Count -eq 1) 'Concurrent writers created duplicate cards'
    foreach($section in 'discovery','health'){Check ("orchestra-pr-$section" -in $conCards[0].content.id) "Missing component $section after concurrent refresh"}
    Check (($conCards[0]|ConvertTo-Json -Depth 100 -Compress).Contains('draft-uuid')) 'Review body must survive, whether created as native review or merged into an older card'
    # Orchestration adapter must surface an unmapped candidate then stop before PowerReview.
    $env:ORCHESTRA_CONTROL_FILE=Join-Path $dir.FullName 'control.json';$unmapped=New-Pr 98;$unmapped.repoPath=$null
    $null=& (Join-Path $shared 'publish-pr-card.ps1') discovery (ConvertTo-Json $unmapped -Depth 10 -Compress) '' auto
    Check ((Get-Content $env:ORCHESTRA_CONTROL_FILE -Raw|ConvertFrom-Json).action -eq 'complete') 'Missing-clone dispatcher did not stop'
    'PASS: file-based app, offline SQLite delivery, legacy merge, edits, stale completion, dismissal, new generation, concurrency and unmapped PR.'
} finally {
    if ($server) { if (!$server.HasExited) {$server.Kill($true);$server.WaitForExit()};$server.Dispose() }
    $env:ORCHESTRA_PR_CARD_STATE=$oldRoot;$env:ORCHESTRA_PR_ACTIONVIEW_URL=$oldUrl;$env:ORCHESTRA_CONTROL_FILE=$oldControl
    Remove-Item -LiteralPath $dir.FullName -Recurse -Force
}
