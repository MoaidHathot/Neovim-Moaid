# Auto-review needs an exact revision, not a brand-new full checkout on a nearly full work drive.
# Work only in a private review cache. An old PowerReview session can retain an older worktree on refresh;
# every reviewer also gets the authoritative snapshot/commit pair for read-only Git access.
param([Parameter(Mandatory,Position=0)][string]$RequestJson)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'pr-discovery.ps1')
. (Join-Path $PSScriptRoot 'pr-review-context.ps1')
$pr=ConvertFrom-Json -InputObject $RequestJson -AsHashtable -Depth 100 -DateKind String
$url=$pr['prUrl'] ?? $pr['url'];$l=Get-PrLocator $url; if(!$l){throw 'Invalid review PR URL'}
$dedicated=Resolve-PrRepoPath -PrUrl $url
$api=New-PrAdoClient @{organization=$l.organization;project=$l.project}
try {
    $live=Read-PrApi $api ('repositories/'+[uri]::EscapeDataString($l.repository)+"/pullrequests/$($l.id)")
    Set-PrAdoSnapshot $pr $live ([datetimeoffset]::UtcNow.ToString('O'))
    $sha=[string]$live.lastMergeSourceCommit.commitId; $target=[string]$live.lastMergeTargetCommit.commitId
    if ($sha -notmatch '^[0-9a-f]{40}$' -or $target -notmatch '^[0-9a-f]{40}$') {throw 'ADO has not resolved the PR source/target commits yet'}
    if ($pr['lastMergeSourceCommitId'] -and $pr.lastMergeSourceCommitId -ne $sha) {throw 'Source changed since dispatch; wait for the current revision to be selected'}
    if ($live.status -ne 'active' -and $pr['dispatchMode'] -ne 'manual') {throw 'PR is no longer active'}
} finally {$api.client.Dispose()}
$dir=Get-PrReviewCacheDir $l.key; [void][IO.Directory]::CreateDirectory($dir)
$cache=Join-Path $dir 'repo';$work=Join-Path $dir "$($l.id)/$sha";$profile=Join-Path $dir 'config';$end=[datetime]::UtcNow.AddMinutes(4)
do {try{$lease=[IO.File]::Open((Join-Path $dir 'prepare.lock'),'OpenOrCreate','ReadWrite','None');break}catch [IO.IOException]{if([datetime]::UtcNow -ge $end){throw};Start-Sleep -Milliseconds 250}}while($true)
function Git([string[]]$Vector,[int]$Timeout=120){$r=Invoke-PrProcess git $Vector $Timeout @{GIT_TERMINAL_PROMPT='0';GCM_INTERACTIVE='never'};if($r.Code){throw "Review Git operation '$($Vector -join ' ')' failed (exit $($r.Code)); checkout root: $dir"};return $r.Text.Trim()}
try {
    if (![IO.File]::Exists((Join-Path $work '.git'))) {
        $drive=[IO.DriveInfo]::new([IO.Path]::GetPathRoot($dir)); if ($drive.AvailableFreeSpace -lt 2GB){throw "Review cache volume $($drive.Name) has less than 2 GiB free"}
        if (!(Test-Path -LiteralPath $cache)) {
            $remote=Git @('-C',$dedicated,'remote','get-url','origin'); if ((Get-PrLocator $remote -RepositoryOnly)?.key -ne $l.key) {throw 'Clone origin mismatch'}
            $tmp=Join-Path $dir ([guid]::NewGuid().ToString('N'));try {
                $null=Git @('-c','core.longpaths=true','clone','--no-checkout','--reference-if-able',$dedicated,'--dissociate','--',$remote,$tmp) 240
                [IO.Directory]::Move($tmp,$cache)
            } finally {if(Test-Path $tmp){Remove-Item -LiteralPath $tmp -Recurse -Force}}
        }
        if ((Get-PrOrigin $cache)?.key -ne $l.key) {throw 'Review cache has a different origin'}
        foreach ($commit in $sha,$target) {
            if ((Invoke-PrProcess git @('-C',$cache,'cat-file','-e',"${commit}^{commit}")).Code) { $null=Git @('-C',$cache,'fetch','--no-tags','origin',$commit) }
        }
        $null=Git @('-C',$cache,'worktree','add','--detach',$work,$sha) 120
    }
    if ((Git @('-C',$work,'rev-parse','HEAD')) -ne $sha -or (Get-PrLocator (Git @('-C',$work,'remote','get-url','origin')) -RepositoryOnly)?.key -ne $l.key) {throw 'Review snapshot identity mismatch'}
    if (Git @('--no-optional-locks','-C',$work,'status','--porcelain','--untracked-files=normal')) {throw 'Review snapshot has local changes; refusing to overwrite or use it'}
    $null=Git @('-C',$work,'merge-base',$target,$sha)
    # Scope this override to the open process; preserve the real auth settings AND session data directory.
    $confDir=Join-Path $profile 'PowerReview';[void][IO.Directory]::CreateDirectory($confDir)
    $confPath=(Invoke-PrProcess powerreview @('config','--path-only')).Text|ConvertFrom-Json -AsHashtable
    $config=Get-Content -LiteralPath $confPath.path -Raw|ConvertFrom-Json -AsHashtable -Depth 100
    $config.git.strategy='Cwd'; $config.git.auto_clone=$false; $config.git.repo_base_path=$work
    $confFile=Join-Path $confDir 'powerreview.json';[IO.File]::WriteAllText($confFile,(ConvertTo-Json -InputObject $config -Depth 100 -Compress))
    try {
        $r=Invoke-PrProcess powerreview @('open','--pr-url',$url,'--repo-path',$work) 120 @{XDG_CONFIG_HOME=$profile}
        if ($r.Code){throw "PowerReview open failed (exit $($r.Code)) for PR $($l.id) on the verified snapshot"}
        $opened=$r.Text|ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String
    } finally {Remove-Item -LiteralPath $confFile -ErrorAction SilentlyContinue}
    $session=$opened['session'] ?? $opened
    if (!$session['iteration']) { $raw=Invoke-PrProcess powerreview @('session','--pr-url',$url) 20; $s=$raw.Text|ConvertFrom-Json -AsHashtable -Depth 100 -DateKind String; $session=$s['session'] ?? $s }
    if ($session.iteration.source_commit -ne $sha -or $session.iteration.target_commit -ne $target) {throw 'PR iteration changed while preparing the snapshot; retry discovery'}
    $pr.prUrl=$url;$pr.url=$url;$pr.id=$l.id;$pr.prId=$l.id;$pr.prTitle=$live.title;$pr.title=$live.title;$pr.createdBy=$live.createdBy.displayName;$pr.author=$pr.createdBy
    $pr.iterationId=$session.iteration.id;$pr.lastMergeSourceCommitId=$sha;$pr.targetCommit=$target;$pr.reviewSnapshot=$work;$pr.powerReviewOpenPrUrl=$url;$pr.powerReviewOpenStatus=$opened['action'] ?? 'opened-or-refreshed'
    $pr.powerReviewWorkspace = $session['workspace']
    $pr.powerReviewSessionId = $session.id
    Set-PrPowerReviewSnapshot $pr $session
    ConvertTo-Json -InputObject $pr -Depth 100 -Compress
} finally {$lease.Dispose()}
