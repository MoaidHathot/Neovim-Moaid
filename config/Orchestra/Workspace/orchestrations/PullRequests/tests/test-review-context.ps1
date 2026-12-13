#Requires -Version 7.5
# Real Git history; all PR content, identities and votes are offline fixtures.
$ErrorActionPreference='Stop'; Set-StrictMode -Version Latest
$shared=Join-Path $PSScriptRoot '../../Shared/scripts'; . (Join-Path $shared 'pr-discovery.ps1'); . (Join-Path $shared 'pr-review-report.ps1')
function Check($Test,[string]$Why) {if (!$Test) {throw $Why}}
$tmp=[IO.Directory]::CreateTempSubdirectory('review-context-')
try {
    $repo=$tmp.FullName; $url='https://dev.azure.com/example/project/_git/repo/pullrequest/42'
    function Git([string[]]$Vector) {$r=Invoke-PrProcess git (@('-C',$repo)+$Vector); if ($r.Code) {throw "git failed: $($Vector[0])"}; $r.Text.Trim()}
    $null=Git @('init','-q');$null=Git @('config','user.email','test@example.invalid');$null=Git @('config','user.name','Fixture');$null=Git @('remote','add','origin',($url -replace '/pullrequest/42$',''))
    $name='example & tools.cs';$path=Join-Path $repo $name;$text=[string[]]@(1..120|ForEach-Object {"original row $_"});[IO.File]::WriteAllLines($path,$text);[IO.File]::WriteAllText((Join-Path $repo 'removed.txt'),'deleted example');$null=Git @('add','--','.');$null=Git @('commit','-qm','base');$base=Git @('rev-parse','HEAD')
    $text[79]='replacement at line 80';[IO.File]::WriteAllLines($path,$text);[IO.File]::Delete((Join-Path $repo 'removed.txt'));[IO.File]::WriteAllLines((Join-Path $repo 'new.cs'),[string[]]@(1..250|ForEach-Object {"added row $_"}));$null=Git @('add','-A');$null=Git @('commit','-qm','reviewed');$sha=Git @('rev-parse','HEAD')
    [IO.File]::WriteAllText($path,'UNCOMMITTED PRIVATE CONTENT')
    $pr=@{prUrl=$url;id=42;title='Fixture';lastMergeSourceCommitId=$sha;targetCommit=$base;reviewSnapshot=$repo;iterationId=2}
    $ry=@(@{displayName='Ada';vote=10;isRequired=$true},@{displayName='Team';vote=0;isContainer=$true},@{displayName='Mina';vote=-5},@{displayName='Rob';hasDeclined=$true;vote=0})
    Set-PrAdoSnapshot $pr @{createdBy=@{displayName='Pat'};reviewers=$ry;status='active';isDraft=$true} '2026-12-01T10:00:00Z'
    $id='17171280-0000-4000-8000-000000000001';$replyId='17171280-0000-4000-8000-000000000002'
    $session=@{iteration=@{source_commit=$sha;target_commit=$base;id=2};threads=@{items=@(@{id=22;file_path='removed.txt';left_line_start=1;left_line_end=1})};draft_operations=@{
        $id=@{operation_type='Comment';status='Draft';body='Original comment';author_name='Reviewer';file_path=$name;line_start=80;line_end=81}
        $replyId=@{operation_type='Reply';status='Pending';body='Reply';author_name='Reviewer';thread_id=22}
    }}
    $outputs=@{};foreach ($k in (Get-PrExpertNames).Keys) {$outputs[$k]='{"summary":"Reviewed the fixture.","status":"approved","commentsLeft":0}'}
    $report=New-PrExpertReport $pr $outputs $session $null 'run';$meta=($report.content|Where-Object {$_['label'] -eq 'Pull Request'}).pairs
    Check ($meta.Author -ceq 'Pat' -and $meta.'PR status' -match 'Draft' -and $meta.'Files changed' -eq '3') 'Author, draft status or file count omitted'
    $votes=($report.content|Where-Object {$_['id'] -eq 'pr-context-votes'}).rows
    Check ($votes.Count -eq 4 -and ($votes|ConvertTo-Json -Depth 4) -match 'Declined to review' -and $votes[0][1] -eq 'Required' -and $votes[0][2] -eq 'Approved') 'Remote votes/roles lost'
    Check ((Get-PrVoteText -10) -eq 'Rejected' -and (Get-PrVoteText 5) -eq 'Approved with suggestions' -and (Get-PrVoteText 0) -eq 'No vote yet' -and (Get-PrVoteText $null) -eq 'Vote unavailable') 'Missing vote is not an abstention'
    $cards=($report.content|Where-Object {$_['title'] -eq 'Review Comments'}).content
    $card=$cards|Where-Object {$_.title -like '*:80'};$diff=$card.content|Where-Object type -eq diff
    Check ($diff.body.Contains('-original row 80') -and $diff.body.Contains('+replacement at line 80')) 'Comment is missing its actual +/- lines'
    Check ((($card.content|Where-Object {$_['id'] -eq "pr-context-blob-$id"}).url -match "version=GC$sha" ) -and ($card.content|Where-Object {$_['id'] -eq "pr-context-file-$id"}).url.Contains('%26')) 'File URL not pinned or encoded'
    $reply=$cards|Where-Object title -eq 'Thread 22'; Check ((($reply.content|Where-Object type -eq diff).body.Contains('-deleted example')) -and ($reply.content|Where-Object {$_['id'] -eq "pr-context-thread-$replyId"}).url.EndsWith('discussionId=22')) 'Parent-thread deleted-side anchor lost'
    $ctx=New-PrCodeContext $pr $session (Get-PrLocator $url)
    $clip=Get-PrCommentContext $ctx @{Location='new.cs:200'}|Where-Object type -eq diff
    Check ($clip.body.Contains('+added row 200') -and $clip.body.StartsWith('@@ -0,0 +195,11 @@') -and !$clip.body.Contains('added row 100')) 'Whole-file addition was not cropped at the comment'
    $outside=@(Get-PrCommentContext $ctx @{Location="${name}:10"}); Check (($outside|Where-Object type -eq code).body.Contains('original row 10') -and !(($outside|ConvertTo-Json -Depth 10) -match 'UNCOMMITTED')) 'Unchanged anchor must show the reviewed blob'
    Check (!(Get-PrRelativeFile '/src/../else.cs') -and !(Get-PrRelativeFile 'C:\local.cs') -and !(Get-PrRelativeFile '//server/file')) 'Unsafe path accepted'
    $saved=$card.content|Where-Object {$_['id'] -eq $id};$saved.body='Human-edited comment';$saved.edited=$true;$actions=ConvertTo-Json -InputObject $card.actions -Depth 12 -Compress
    $session.draft_operations=@{}; Update-PrReportContext $report $pr $session
    Check ($saved.body -ceq 'Human-edited comment' -and $saved.edited -and ($card.content|Where-Object type -eq diff).body -ceq $diff.body -and $actions -ceq (ConvertTo-Json -InputObject $card.actions -Depth 12 -Compress)) 'Presentation refresh changed an existing draft or action'
    Check (@($report.content|Where-Object {$_['id'] -eq 'pr-context-votes'}).Count -eq 1 -and @($card.content|Where-Object type -eq diff).Count -eq 1) 'Duplicate presentation blocks on refresh'
    Set-PrAdoSnapshot $pr @{createdBy=@{displayName='Pat'};reviewers=@();status='active';isDraft=$false} '2026-12-02T11:00:00Z';Update-PrReportContext $report $pr $null -VotesOnly
    Check ($meta.'Azure DevOps reviewers' -eq 'None assigned' -and @($report.content|Where-Object {$_['id'] -eq 'pr-context-votes'}).Count -eq 0 -and $card.content.Count -ge 4) 'Vote-only refresh lost code or conflated empty/missing ADO data'
    $pr.Remove('adoReviewers'); Update-PrReportContext $report $pr $null -VotesOnly; Check ($meta.'Azure DevOps reviewers' -eq 'Vote data unavailable') 'Missing reviewer snapshot emitted a false no-reviewer claim'
    'PASS: real pinned Git hunks and links, deleted/thread anchors, changed-file list, Azure reviewer votes, empty/missing states, and preserving existing edited comments.'
} finally {Remove-Item -LiteralPath $tmp.FullName -Force -Recurse}
