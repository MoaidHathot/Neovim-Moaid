#Requires -Version 7.5
param([switch]$WithPowerReview)
# Offline fixture checks. No Azure sign-in, mail access, live queue or production state required.
$ErrorActionPreference='Stop'; Set-StrictMode -Version Latest
$prDir=Split-Path $PSScriptRoot; $shared=Join-Path $prDir '../Shared/scripts'
. (Join-Path $shared 'pr-discovery.ps1')
function Expect($Actual,$Expected,[string]$Why) {
    if ((Get-PrFingerprint $Actual) -cne (Get-PrFingerprint $Expected)) { throw "$Why : expected $(ConvertTo-Json -InputObject $Expected -Compress), got $(ConvertTo-Json -InputObject $Actual -Compress)" }
}
$me='11111111-1111-4111-8111-111111111111'; $other='22222222-2222-4222-8222-222222222222'
$user=@{id=$me;displayName='Same name';uniqueName='me@example.test'}; $another=@{id=$other;displayName='Same name';uniqueName='other@example.test'}
function New-Row([int]$Id,[string]$Repo,$Author=$another,$Reviewers=@()) {
    @{pullRequestId=$Id;title='Update instructions';status='active';createdBy=$Author;reviewers=$Reviewers;isDraft=$true;
      repository=@{id=$Repo;name=$Repo;project=@{id='project-guid';name='Proj'}};creationDate='2026-01-01T00:00:00Z';
      lastMergeSourceCommit=@{commitId='abc'};sourceRefName='refs/heads/test';targetRefName='refs/heads/main';mergeStatus='succeeded'}
}
function New-Thread([string]$Content,[int]$Id=2) { @{id=7;comments=@(@{id=$Id;author=$another;content=$Content;commentType='text';lastUpdatedDate='2026-06-01T00:00:00Z'})} }
$policy=@{organization='Org';project='Proj';repositories=@();byKey=@{};mentionMail=@{profile='fixture';senders=@('ado@example.test')}}
foreach ($s in 'all','personal') { $e=@{organization='org';project='proj';repository=$s;scope=$s;enabled=$true}; $policy.repositories+=@($e); $policy.byKey["org/proj/$s"]=$e }
$rows=@{1=(New-Row 1 all);2=(New-Row 2 all $user @($user));3=(New-Row 3 personal);4=(New-Row 4 outside $another @($user));5=(New-Row 5 outside);6=(New-Row 6 personal $another @($user+@{isRequired=$true}));7=(New-Row 7 outside $user);8=(New-Row 8 outside);9=(New-Row 9 personal)}
$threads=@{3=@((New-Thread '@Same name'));5=@((New-Thread "@<$me>"));8=@((New-Thread "@<$other>"));9=@((New-Thread "@<$me>"))}
$fixture=@{rows=$rows;threads=$threads;meId=$me;threadCalls=0;hints=@(1,5,8);failure=$false}
$mock=@{read={param($path,$q,$identity,$raw)
    if ($identity) { return @{authenticatedUser=($user+@{properties=@{Account=@{'$value'='me@example.test'}}})} }
    if ($path -match '/(\d+)/threads$') { $fixture.threadCalls++; if ($fixture.failure) { throw 'offline' }; return @{value=($fixture.threads[[int]$Matches[1]] ?? @())} }
    if ($path -match '^pullrequests/(\d+)$') { return $fixture.rows[[int]$Matches[1]] }
    $page=@($fixture.rows.Values | Where-Object status -eq active | Sort-Object pullRequestId)
    if ($path -match '^repositories/([^/]+)/pullrequests$') { $name=$Matches[1]; $page=@($page|Where-Object {$_.repository.name -eq $name}) }
    elseif ($q['searchCriteria.creatorId']) { $page=@($page|Where-Object {$_.createdBy.id -eq $fixture.meId}) }
    elseif ($q['searchCriteria.reviewerId']) { $page=@($page|Where-Object {@($_.reviewers|Where-Object id -eq $fixture.meId).Count}) }
    else { $page=@($fixture.rows[8],$fixture.rows[5]) }
    @{value=@($page|Select-Object -Skip $q['$skip'] -First $q['$top'])}
}}
$inv=@{dedicated=@{};working=@{}}
function Discover([string]$Mode,$Cursor=$null,[switch]$Health) {
    Invoke-PrDiscovery -Request @{config=@{mode=$Mode;userUniqueName='me@example.test'};cursor=$Cursor} -Policy $policy -Inventory $inv -Api $mock -Health:$Health -MailReader { @{ids=$fixture.hints;cursor=@{};notes=@()} }
}
$a=Discover assigned; Expect @($a.items|ForEach-Object id) @(1,4,5,6,9) 'Scope union, author precedence and false mentions'
if ($WithPowerReview) {
    . (Join-Path $shared 'pr-powerreview.ps1')
    $sample=ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd()) -Depth 80 -DateKind String -AsHashtable
    $request=@{config=@{mode='assigned'};cursor=$a.cursor}
    $projected=ConvertTo-PrWatcherResult $sample.reviewer $request $policy $inv $null
    $diff=Compare-PrDiscoveryResults $a $projected
    Expect $diff @{missing=@();extra=@();different=@()} 'PowerReview reviewer evidence and identity'
    Expect $projected.items.changeToken $a.items.changeToken 'Existing watcher keys must survive migration'
    $nativeHealth=ConvertTo-PrWatcherResult $sample.health @{config=@{mode='authored'}} $policy $inv $null -Health
    Expect (Compare-PrDiscoveryResults (Discover authored -Health) $nativeHealth -Health) @{missing=@();extra=@();different=@()} 'PowerReview author health'
    'PASS: PowerReview parity for reviewer candidates, reasons, verified mentions, routing, unchanged tokens and health.'
}
Expect $a.items[0].isDraft $true 'Draft included'; Expect $a.items[1].reasons @('optional reviewer') 'Optional reviewer'; Expect $a.items[3].reasons @('required reviewer') 'Required reviewer'
Expect $a.cursor.mentioned @(5) 'Retain verified outside mention'; $fixture.hints=@(); $b=Discover assigned $a.cursor
Expect $b.items.changeToken $a.items.changeToken 'No change on repeat'; $inv.dedicated['org/proj/outside']='test-clone'; $c=Discover assigned $b.cursor
Expect $c.items[2].eventToken $a.items[2].eventToken 'Clone routing does not create a new ADO event'; if ($c.items[2].changeToken -eq $a.items[2].changeToken) { throw 'Missing clone mapping transition' }
$rows[4].reviewers=@(); $d=Discover assigned $c.cursor; $rows[4].reviewers=@($user); $d=Discover assigned $d.cursor
if ($d.items[1].changeToken -eq $c.items[1].changeToken) { throw 'Reviewer removal and re-add was missed' }
$fixture.failure=$true; $failure=Discover assigned $d.cursor; Expect $failure.cursor.mentioned @(5) 'Preserve mention when threads unavailable'; $fixture.failure=$false
$rows[5].status='completed'; $d=Discover assigned $d.cursor; if (5 -in $d.items.id) { throw 'Closed PR still tracked' }; $rows[5].status='active'
$fixture.threadCalls=0; $health=Discover authored -Health; Expect $health.mine.prId @(2,7) 'Project-wide author tracker'; Expect $fixture.threadCalls 0 'Health does not fetch threads'; Expect $health.mine[0].reviewers[0].isContainer $false 'Optional reviewer fields normalized'
$policy.mentionSweepPageSize=1; $s1=Discover assigned; $s2=Discover assigned $s1.cursor; Expect $s2.cursor.mentioned @(5) 'Rotating reconciliation found unlisted mention'; $s3=Discover assigned $s2.cursor; Expect $s3.cursor.sweep $null 'Project sweep restarts'
$threads[5]+=New-Thread "ping @<$me>" 3; $s4=Discover assigned $s3.cursor; if (($s3.items|Where-Object id -eq 5).changeToken -eq ($s4.items|Where-Object id -eq 5).changeToken) { throw 'New same-commit mention did not move token' }

$index=New-Thread '@<3>'; $index.identities=@{'3'=@{id=$me}}; $deleted=New-Thread "@<$me>"; $deleted.comments[0].isDeleted=$true
$system=New-Thread "@<$me>"; $system.comments[0].commentType='system'; $self=New-Thread "@<$me>"; $self.comments[0].author=$user
Expect (Get-PrActivity @($index,(New-Thread "<a data-vss-mention='version:2.0,$me'>name</a>"),$deleted,$system,$self,(New-Thread "@<$other>")) $me).mentions.Count 2 'Identity-bound, non-deleted, non-system, non-self mentions'
$pages=[Collections.Generic.List[int]]::new(); $paged=@{read={param($path,$q) $skip=$q['$skip'];$pages.Add($skip);@{value=@(for($i=$skip;$i -lt [Math]::Min(211,$skip+73);$i++){@{pullRequestId=$i}})}}}
Expect @(Get-PrPages $paged '' @{creatorId=$me}).Count 211 'Pagination beyond 200'; Expect $pages.ToArray() @(0,73,146,211) 'Short page does not mean done'
$bad=$false; try {$null=Get-PrPages @{read={@{value=@(@{pullRequestId=1})}}} '' @{} } catch {$bad=$_.Exception.Message -match 'Repeated'}; Expect $bad $true 'Repeated page guard'

$doc=@{desc='';orig=$null;before='Unchanged hosting guidance';after="Unchanged hosting guidance`nUnrelated update";calls=0}
$da=@{read={param($path,$q) $doc.calls++
    if($path.EndsWith('/iterations')){return @{value=@(@{id=3},@{id=2})}}; if($path.EndsWith('/changes')){Expect $q['$compareTo'] 0 'Cumulative changes'; if(!$q['$skip']){return @{changeEntries=@();nextSkip=5}};return @{changeEntries=@(@{originalPath=$doc.orig;item=@{path='/Group/Area51/guide.md';originalObjectId='old';objectId='new'}})}}
    if($path.EndsWith('/blobs/old')){return $doc.before}; if($path.EndsWith('/blobs/new')){return $doc.after}; return @{description=$doc.desc;title='Maintenance'}
}}
$rule=@{paths=@('/Group/Area');topics=@('hosting','incident publisher')}; $dp=New-Row 31 docs
Expect (Get-PrDocsMatch $da $dp $rule $null).reason '' 'Unchanged text and near-prefix ignored'; $doc.after+="`nIncidentPublisher operations"; $match=Get-PrDocsMatch $da $dp $rule $null
Expect $match.reason 'topic: incident publisher' 'Added doc line'; $doc.calls=0; $null=Get-PrDocsMatch $da $dp $rule $match; Expect $doc.calls 1 'Only full metadata on a cache hit'
$doc.orig='/group/area/old.md'; Expect (Get-PrDocsMatch $da $dp $rule $null).reason 'path: /Group/Area' 'Renamed doc path'; $doc.desc=('x'*500)+' hosting'; Expect (Get-PrDocsMatch $da $dp $rule $match).reason 'topic: hosting' 'Full edited description'; Expect (Get-PrTopic 'ghosting' @('hosting')) '' 'Topic word boundary'

$u='https://org.visualstudio.com/DefaultCollection/Proj/_git/Repo/pullrequest/123/?discussionId=3'; Expect (Get-PrLocator $u).key 'org/proj/repo' 'Legacy URL canonicalized'; Expect (Get-PrLocator $u.Replace('org.visualstudio.com','example.test')) $null 'Wrong host rejected'
$wrapped='https://na.safelinks.protection.outlook.com/?url='+[uri]::EscapeDataString($u)+'&amp;x=1 '+$u.Replace('/Proj/','/Other/'); Expect @(Get-PrMailLinks $wrapped org proj) @(123) 'Only same project links from mail'
$mailFailed=$true; $pageLink='https://graph.microsoft.com/v1.0/me/messages?$skip=50'
function Message($sub,$sender='ado@example.test',$at='2026-06-01T12:30:00Z') { @{id='msg';subject=$sub;from=@{emailAddress=@{address=$sender}};receivedDateTime=$at} }
function Invoke-PrMailTool($profile,$tool,$q) {
    if ($mailFailed){throw 'offline'}; if($tool -eq 'GetMessage'){return @{data=@{body=@{content="<a href='$u'>open</a>"}}}}
    $messages=if($q.Contains('nextLink')){(Message 'PR 410'),(Message 'PR 700' 'spoof@example.test'),(Message 'PR 900' 'ado@example.test' '2026-06-01T09:00:00Z')}else{(Message 'PR - documentation - change 210 (new comment)'),(Message 'You were mentioned in a pull request')}
    @{rawResponse=(ConvertTo-Json -Compress -Depth 10 -InputObject @{value=$messages});hasMoreResults=$true;nextLink=$pageLink}
}
$end=[datetimeoffset]'2026-06-01T13:00:00Z'; $mc=Read-PrMentionMail $policy.mentionMail @{live=@{from='2026-06-01T12:00:00Z'}} org proj $end
Expect $mc.notes.Count 1 'Mail failed independently'; $mailFailed=$false; $mc=Read-PrMentionMail $policy.mentionMail $mc.cursor org proj $end
Expect @($mc.ids|Sort-Object) @(123,210) 'Verified sender and subject/body pointers'; Expect $mc.cursor.live.next $pageLink 'Mail continuation saved'; $mc=Read-PrMentionMail $policy.mentionMail $mc.cursor org proj $end
Expect $mc.ids @(410) 'Older/spoofed mail ignored'; Expect $mc.cursor.live @{from='2026-06-01T13:00:00Z'} 'Mail watermark advanced only after success'

$dir=[IO.Directory]::CreateTempSubdirectory('pr-native-test-');$saved=$env:ONEDRIVE
try {
    $env:ONEDRIVE=$dir.FullName; $dst=Join-Path $dir.FullName 'Orchestra/Orchestrations/PullRequests'; [void][IO.Directory]::CreateDirectory($dst)
    $work=Join-Path $dir.FullName 'repo'; $review="$work-worktrees"; $wrong=Join-Path $dir.FullName 'other-worktrees'
    foreach ($path in $work,$review,$wrong) { git init -q $path; git -C $path remote add origin "https://dev.azure.com/org/proj/_git/$(if($path -eq $wrong){'other'}else{'repo'})" }
    @{organization='org';project='proj';searchRoot=$dir.FullName;repositories=@(@{repository='mapped';repoPath=$wrong})} | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dst repos.json)
    Expect (Resolve-PrRepoPath $u) $review 'Dedicated origin is used rather than working clone'; $failed=$false
    try { $null=Resolve-PrRepoPath $u.Replace('/Repo/','/mapped/') } catch {$failed=$true}; Expect $failed $true 'Wrong mapped origin is refused'
    $yaml=Get-Content -LiteralPath (Join-Path $prDir 'my-prs-tracker.yaml') -Raw | ConvertFrom-Yaml
    $discoverStep=$yaml.steps|Where-Object name -eq 'discover-my-prs'; Expect $discoverStep.arguments[0] 'health' 'Health uses the same reader'
    function Steps([string]$name) {
        $steps=@{}; foreach ($s in (Get-Content (Join-Path $prDir "$name.yaml") -Raw | ConvertFrom-Yaml).steps) { $steps[$s.name]=$s }; return $steps
    }
    $steps=Steps 'pr-review-dispatcher';Expect $steps.Contains('surface-discovery') $false 'Reviewer discovery must not publish empty cards'
    Expect $steps['review-pr'].dependsOn @('select-review') 'Dispatch based on actual evidence'
    $steps=Steps 'pr-comment-dispatcher';Expect ('surface-discovery' -in $steps['normalize-comment-request'].dependsOn) $true 'Author workflow retains discovery and tracking'
    $steps=Steps 'pr-code-reviewer';$expertInputs=@($steps['submit-action-view-entry'].dependsOn|Where-Object {$_ -like 'review-*'})
    Expect $expertInputs.Count 6 'Publish the actual six assessments';Expect ('workiq-context' -in $steps['submit-action-view-entry'].dependsOn) $false 'WorkIQ auth is not a publication gate'
    $parents=@($steps.Values | ForEach-Object { $_['dependsOn'] } | Where-Object { $_ })
    Expect @($steps.Keys | Where-Object { $_ -notin $parents }) @('submit-action-view-entry') 'Reviewer success is the report and its durable delivery evidence'
    $steps=Steps 'pr-comment-responder'; Expect ('submit-action-view-entry' -in $steps['update-tracking-state'].dependsOn) $true 'Author response saved after publication'
    $step=$yaml.steps|Where-Object name -eq 'classify-state'; $file=Join-Path $dir.FullName 'classify.ps1';[IO.File]::WriteAllText($file,$step.script)
    $v=@{displayName='r';vote=0;isRequired=$true;isContainer=$false}; $opt=$v.Clone();$opt.isRequired=$false;$opt.vote=10;$group=$v.Clone();$group.isContainer=$true;$group.vote=10;$reject=$v.Clone();$reject.vote=-10
    $sample=@{createdAt='2026-01-01T00:00:00Z';isDraft=$false;mergeStatus='succeeded'}
    $prs=@(($sample+@{prId=1;reviewers=@($v,$opt)}),($sample+@{prId=2;reviewers=@($group)}),($sample+@{prId=3;reviewers=@($reject)}))
    $result=& $file (ConvertTo-Json -InputObject @{mine=$prs} -Depth 10 -Compress) '24' '168' | ConvertFrom-Json
    Expect $result.prs.state @('blocked-on-reviewers','ready-to-complete','needs-my-response') 'Health accounts for required approvals'
} finally { $env:ONEDRIVE=$saved; Remove-Item -LiteralPath $dir.FullName -Recurse -Force }
'PASS: PR discovery, identity, pagination, docs, mail and ADO cursors, clone verification and tracker classification.'
