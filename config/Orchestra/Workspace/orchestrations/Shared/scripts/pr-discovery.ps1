# Shared, read-only discovery for watcher protocol v1, the manual batch and the authored health tracker.
. (Join-Path $PSScriptRoot 'pr-repos.ps1')
. (Join-Path $PSScriptRoot 'pr-mail.ps1')

function Get-PrFingerprint($Value) {
    # This is a persisted wire format: sorted keys, compact UTF-8 JSON and lowercase SHA-256.
    function Write-CanonicalValue($v) {
        if ($null -eq $v) { return 'null' }
        if ($v -is [string]) {
            return '"'+[regex]::Replace($v,'["\\\x00-\x1f]',{param($m)
                switch ([int]$m.Value[0]) { 34 {'\"'} 92 {'\\'} 8 {'\b'} 9 {'\t'} 10 {'\n'} 12 {'\f'} 13 {'\r'} default {'\u{0:x4}' -f [int]$m.Value[0]} }
            })+'"'
        }
        if ($v -is [Collections.IDictionary]) {
            $keys=[string[]]@($v.Keys); [Array]::Sort($keys,[StringComparer]::Ordinal)
            return '{'+(@(foreach ($k in $keys) { (Write-CanonicalValue $k)+':'+(Write-CanonicalValue $v[$k]) }) -join ',')+'}'
        }
        if ($v -is [Collections.IEnumerable]) { return '['+(@(foreach ($x in $v) { Write-CanonicalValue $x }) -join ',')+']' }
        return ConvertTo-Json -InputObject $v -Compress
    }
    [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes((Write-CanonicalValue $Value))))
}

function Get-PrReviewCacheDir([string]$RepositoryKey) {
    $root=$env:ORCHESTRA_PR_CHECKOUT_ROOT ?? (Join-Path $env:LOCALAPPDATA 'Orchestra/review-checkouts')
    Join-Path $root (Get-PrFingerprint $RepositoryKey).Substring(0,24)
}

function New-PrAdoClient($Cfg) {
    $si=@('account','get-access-token','--resource','499b84ac-1321-427f-aa17-267ca6975798','-o','json')
    # On Windows the normal az install is a .cmd shim. Only fixed arguments go through cmd.exe.
    $r=if ($IsWindows -and (Get-Command az -CommandType Application -ErrorAction Stop).Source -match '\.cmd$') {
        Invoke-PrProcess $env:ComSpec @('/d','/c',('az '+($si -join ' '))) 20
    } else { Invoke-PrProcess az $si 20 }
    if ($r.Code) { throw 'Azure CLI could not acquire an ADO token' }
    $token=($r.Text | ConvertFrom-Json -AsHashtable).accessToken
    if (-not $token) { throw 'Azure CLI did not return an ADO token' }
    $handler=[Net.Http.HttpClientHandler]::new(); $handler.AllowAutoRedirect=$false; $handler.MaxConnectionsPerServer=6
    $client=[Net.Http.HttpClient]::new($handler); $client.Timeout=[TimeSpan]::FromSeconds(12)
    $client.DefaultRequestHeaders.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$token)
    $org='https://dev.azure.com/'+[uri]::EscapeDataString($Cfg.organization)
    @{client=$client;org=$org;git="$org/$([uri]::EscapeDataString($Cfg.project))/_apis/git/"}
}

function Get-PrApiUri($Api,[string]$Path,$Query,[switch]$Identity) {
    if ($Identity) { return "$($Api.org)/_apis/connectionData?api-version=7.1-preview.1" }
    $pairs=@('api-version=7.1')+@(foreach($k in $Query.Keys) { [uri]::EscapeDataString($k)+'='+[uri]::EscapeDataString([string]$Query[$k]) })
    $Api.git+$Path+'?'+($pairs -join '&')
}

function Read-PrApi($Api,[string]$Path,$Query=@{},[switch]$Identity,[switch]$Raw,$Pending) {
    if ($Api['read']) { return & $Api.read $Path $Query $Identity.IsPresent $Raw.IsPresent }
    $uri=Get-PrApiUri $Api $Path $Query -Identity:$Identity
    for ($attempt=0;;$attempt++) {
        $task=if ($attempt -eq 0 -and $null -ne $Pending) { $Pending } else { $Api.client.GetAsync($uri) }
        $resp=$task.GetAwaiter().GetResult()
        try {
            $code=[int]$resp.StatusCode
            if ($code -eq 200) {
                $text=$resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                if ($Raw) { return $text.TrimStart([char]0xfeff) }
                return ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100 -DateKind String -ErrorAction Stop
            }
            $delay=$resp.Headers.RetryAfter
            if (-not $attempt -and $code -in 429,502,503,504 -and ($null -eq $delay -or ($delay.Delta -and $delay.Delta.TotalSeconds -le 5))) {
                Start-Sleep -Seconds ($delay?.Delta?.TotalSeconds ?? 1); continue
            }
            $ex=[InvalidOperationException]::new("ADO returned HTTP $code"); $ex.Data['statusCode']=$code; throw $ex
        } finally { $resp.Dispose() }
    }
}

function Get-PrPages($Api,[string]$Prefix,$Criteria) {
    $q=@{'searchCriteria.status'='active';'$top'=100;'$skip'=0}; $seen=[Collections.Generic.HashSet[int]]::new()
    foreach ($k in $Criteria.Keys) { $q["searchCriteria.$k"]=$Criteria[$k] }
    while ($true) {
        $page=(Read-PrApi $Api ($Prefix+'pullrequests') $q)['value']; if (-not $page.Count) { break }
        $old=$seen.Count; foreach ($p in $page) { if ($seen.Add($p.pullRequestId)) { $p } }
        if ($old -eq $seen.Count) { throw 'Repeated ADO PR page' }; $q['$skip']+=$page.Count
    }
}

function Get-PrActivity($Threads,[string]$Me) {
    $latest=''; $mentions=[Collections.Generic.List[object]]::new()
    foreach ($t in $Threads) {
        if ($t['isDeleted']) { continue }
        foreach ($c in $t['comments']) {
            if ($c['isDeleted'] -or [string]$c['commentType'] -in 'system','3' -or $c['author']?['id'] -eq $Me) { continue }
            $stamp=[string]($c['lastContentUpdatedDate'] ?? $c['lastUpdatedDate'] ?? $c['publishedDate'])
            if ([string]::CompareOrdinal($stamp,$latest) -gt 0) { $latest=$stamp }
            $text=[Net.WebUtility]::HtmlDecode([string]$c['content'])
            foreach ($m in [regex]::Matches($text,'(?i)@<([^<>\s]+)>|data-vss-mention\s*=\s*["''](?:version:[\d.]+,)?([^"'']+)["'']')) {
                $id=if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
                if ($id -eq $Me -or $t['identities']?[$id]?['id'] -eq $Me) { $mentions.Add(@{threadId=$t.id;commentId=$c.id;at=$stamp}); break }
            }
        }
    }
    @{latest=$latest;mentions=@($mentions | Sort-Object {$_['at']},{[int]$_['threadId']},{[int]$_['commentId']})}
}

function Get-PrTopic([string]$Text,$Topics) {
    $split=[regex]::Replace($Text,'(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])',' ')
    foreach ($topic in $Topics) {
        $words=@([regex]::Matches($topic,'\w+') | ForEach-Object { [regex]::Escape($_.Value) })
        if ($words.Count -and $split -match ('(?<![a-z0-9])'+($words -join '[\W_]*')+'(?![a-z0-9])')) { return "topic: $topic" }
    }; return ''
}

function Get-PrChangedTopic($Before,$After,$Topics) {
    # git's line diff handles repeated/moved lines without loading a quadratic LCS table in PowerShell.
    if ($Before -ceq $After) { return '' }
    $dir=[IO.Directory]::CreateTempSubdirectory('pr-docs-'); try {
        $a=Join-Path $dir.FullName a; $b=Join-Path $dir.FullName b
        # Diff logical lines: adding a second line to a file with no final newline must not
        # make the previously unchanged first line (and its topic words) count as changed.
        function Write-LogicalLines($Path,[string]$Text) {
            $text=$Text.Replace("`r`n","`n").Replace("`r","`n")
            if ($text.Length -and -not $text.EndsWith("`n")) { $text+="`n" }
            [IO.File]::WriteAllText($Path,$text)
        }
        Write-LogicalLines $a $Before; Write-LogicalLines $b $After
        $r=Invoke-PrProcess git @('diff','--no-index','--no-color','--no-ext-diff','--text','--unified=0','--',$a,$b) 20
        if ($r.Code -notin 0,1) { throw 'Unable to compare documentation blobs' }; $inHunk=$false
        foreach ($line in ($r.Text -split '\r?\n')) {
            if ($line.StartsWith('@@')) { $inHunk=$true; continue }
            if ($inHunk -and $line -match '^[-+]') { $why=Get-PrTopic $line.Substring(1) $Topics; if ($why) { return $why } }
        }; return ''
    } finally { $dir.Delete($true) }
}

function Get-PrDocsMatch($Api,$Pr,$Policy,$Previous) {
    $rid=[uri]::EscapeDataString($Pr.repository.id); $base="repositories/$rid/pullrequests/$($Pr.pullRequestId)"
    $full=Read-PrApi $Api $base; $commit=$Pr['lastMergeSourceCommit']?['commitId']; $desc=[string]$full['description']
    $stamp=Get-PrFingerprint @($commit,$full['lastMergeTargetCommit']?['commitId'],$full.title,$desc,$Policy['paths'],$Policy['topics'])
    if ($commit -and $Previous -and $Previous['key'] -ceq $stamp) { return $Previous }
    $reason=Get-PrTopic ($full.title+"`n"+$desc) $Policy['topics']
    if (-not $reason) {
        $it=(Read-PrApi $Api "$base/iterations").value | Sort-Object {[int]$_.id} -Descending | Select-Object -First 1
        if (-not $it) { throw 'Missing PR iteration' }; $skip=0; $docs=[Collections.Generic.List[object]]::new()
        do {
            $pg=Read-PrApi $Api "$base/iterations/$($it.id)/changes" @{'$compareTo'=0;'$top'=500;'$skip'=$skip}
            foreach ($c in $pg.changeEntries) {
                foreach ($path in ($c.item['path'],$c['originalPath'])) {
                    if (-not $path) { continue }
                    foreach ($prefix in $Policy['paths']) {
                        $pre=$prefix.TrimEnd('/'); if ($path -eq $pre -or $path.StartsWith($pre+'/',[StringComparison]::OrdinalIgnoreCase)) { $reason="path: $prefix"; break }
                    }
                    if (-not $reason) { $reason=Get-PrTopic $path $Policy['topics'] }; if ($reason) { break }
                }; if ($reason) { break }
                if ($c.item.path -match '\.(mdx?|txt|rst|adoc|ya?ml)$') { $docs.Add($c.item) }
            }; $next=[int]$pg['nextSkip']; if ($next -and $next -le $skip) { throw 'Repeated ADO changes page' }; $skip=$next
        } while (-not $reason -and $skip)
        foreach ($item in $docs) {
            if ($reason) { break }; $blobs=@(foreach ($k in 'originalObjectId','objectId') {
                $oid=[string]$item[$k]; if ($oid.Trim('0')) { Read-PrApi $Api "repositories/$rid/blobs/$([uri]::EscapeDataString($oid))" @{'$format'='octetstream'} -Raw } else { '' }
            }); $reason=Get-PrChangedTopic $blobs[0] $blobs[1] $Policy['topics']
        }
    }; @{key=$stamp;reason=$reason}
}

function Invoke-PrDiscovery {
    param($Request,[switch]$Health,$Policy,$Inventory,$Api,[scriptblock]$MailReader)
    $ErrorActionPreference='Stop'; $cfg=if ($Policy) { $Policy } else { Get-PrRepoConfig }
    $opts=$Request.config; $mode=$opts.mode; if ($mode -notin 'authored','assigned') { throw 'Unknown PR discovery mode' }
    $now=[datetimeoffset]::UtcNow; $observed=$now.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ss.ffffffZ')
    $org=$cfg.organization; $project=$cfg.project; $old=$Request['cursor'] ?? @{}; $prior=$old['present'] ?? @{}
    $inv=if ($Inventory) { $Inventory } else { Get-PrCloneInventory $cfg -Working:(!$Health -and $cfg['autoPrepareLocalClones']) }
    $ownsClient=-not $Api; if ($ownsClient) { $Api=New-PrAdoClient $cfg }; $mailJob=$null
    try {
        $me=(Read-PrApi $Api '' -Identity).authenticatedUser; $upn=$me.properties.Account['$value']
        if (-not $me.id -or ($opts['userUniqueName'] -and $opts.userUniqueName -ne $upn)) { throw 'Signed-in ADO account does not match the PR watcher' }
        $prs=@{}; $notes=[Collections.Generic.List[string]]::new(); $pending=[Collections.Generic.HashSet[int]]::new(); $hintIds=[Collections.Generic.HashSet[int]]::new()
        $present=@{}; $docs=@{}; $remember=[Collections.Generic.List[int]]::new(); $mail=$old['mail']; $sweep=$old['sweep'] ?? @{before=$observed;skip=0}
        $mailNeeded=$mode -eq 'assigned' -and $cfg['mentionMail']; if ($mailNeeded -and -not $MailReader) {
            $mailJob=Start-ThreadJob -ArgumentList $PSScriptRoot,$cfg.mentionMail,$mail,$org,$project,$now,$Request['managedMcp'] -ScriptBlock {
                param($dir,$setting,$cursor,$org,$project,$now,$connection); $ErrorActionPreference='Stop'
                . (Join-Path $dir 'pr-repos.ps1'); . (Join-Path $dir 'pr-mail.ps1'); Read-PrMentionMail $setting $cursor $org $project $now $connection
            }
        }
        $filter=if ($mode -eq 'authored') { @{creatorId=$me.id} } else { @{reviewerId=$me.id} }
        foreach ($p in (Get-PrPages $Api '' $filter)) { $prs[[int]$p.pullRequestId]=$p }
        if ($mode -eq 'assigned') {
            foreach ($e in $cfg.repositories) {
                if (-not $e.enabled -or $e.organization -ne $org -or $e.project -ne $project) { continue }
                foreach ($p in (Get-PrPages $Api ('repositories/'+[uri]::EscapeDataString($e.repository)+'/') @{})) { $prs[[int]$p.pullRequestId]=$p }
            }
            foreach ($n in (@($old['mentioned'])+@($old['pending']))) { if ($n) { [void]$hintIds.Add($n) } }
            $size=[Math]::Clamp([int]$cfg['mentionSweepPageSize'],0,100)
            if ($size) { try {
                $page=(Read-PrApi $Api 'pullrequests' @{'searchCriteria.status'='active';'searchCriteria.maxTime'=$sweep.before;'searchCriteria.queryTimeRangeType'='created';'$top'=$size;'$skip'=$sweep.skip}).value
                foreach ($p in $page) { $prs[[int]$p.pullRequestId]=$p; [void]$hintIds.Add($p.pullRequestId) }
                $sweep=if ($page.Count) { @{before=$sweep.before;skip=($sweep.skip+$page.Count)} }
            } catch { $notes.Add('Mention reconciliation page unavailable; retrying the same offset') } }
            if ($mailNeeded) { try {
                $result=if ($MailReader) { & $MailReader $cfg.mentionMail $mail $org $project $now } else { Receive-Job -Job $mailJob -Wait -ErrorAction Stop }
                if (-not $result -or -not $result.Contains('cursor')) { throw 'Mail cursor unavailable' }; $mail=$result.cursor
                foreach ($n in $result.ids) { [void]$hintIds.Add($n) }; foreach ($s in $result.notes) { $notes.Add($s) }
            } catch { $notes.Add('Mail lookup unavailable; retaining the previous cursor') } }
            foreach ($n in $hintIds) {
                if ($prs.ContainsKey($n)) { continue }; try {
                    $p=Read-PrApi $Api "pullrequests/$n"; if ($p.status -eq 'active' -and $p.repository.project.name -eq $project) { $prs[$n]=$p }
                } catch { if ($_.Exception.Data['statusCode'] -notin 403,404) { [void]$pending.Add($n) }; if ($prior["$n"]) { $present["$n"]=$prior["$n"] }; $notes.Add("Notification PR $n unavailable") }
            }
        }
        $items=[Collections.Generic.List[object]]::new(); $keys=@($prs.Keys | Sort-Object)
        # At most six requests (and their response bodies) in flight. Reuse one authenticated HTTP client.
        for ($i=0;$i -lt $keys.Count;$i+=6) {
            $batch=@(); foreach ($n in $keys[$i..([Math]::Min($i+5,$keys.Count-1))]) {
                $p=$prs[$n]; $key="$org/$project/$($p.repository.name)".ToLowerInvariant(); $policyEntry=$cfg.byKey[$key] ?? @{}
                $own=$p.createdBy.id -eq $me.id; if ($p.status -ne 'active' -or $own -ne ($mode -eq 'authored') -or $policyEntry['enabled'] -eq $false) { continue }
                $path='repositories/'+[uri]::EscapeDataString($p.repository.id)+"/pullrequests/$n/threads"; $task=$null
                if (-not $Health -and !$Api['read']) { $task=$Api.client.GetAsync((Get-PrApiUri $Api $path @{})) }
                $batch+=@{p=$p;n=$n;key=$key;entry=$policyEntry;path=$path;task=$task;own=$own}
            }
            foreach ($job in $batch) {
                $p=$job.p; $n=$job.n; $key=$job.key; $entry=$job.entry; $prev=$prior["$n"] ?? @{}
                $why=[Collections.Generic.List[string]]::new(); if ($job.own) { $why.Add('authored') } else {
                    foreach ($r in $p['reviewers']) { if ($r.id -eq $me.id) { $why.Add($(if ($r['isRequired']) {'required reviewer'} else {'optional reviewer'})); break } }
                    if ($entry['scope'] -eq 'all') { $why.Add('all PRs in repository') }
                }
                $act=@{latest='';mentions=@()}
                if (-not $Health) { try { $act=Get-PrActivity (Read-PrApi $Api $job.path -Pending $job.task).value $me.id } catch {
                    $notes.Add("PR ${n}: threads unavailable; will retry"); $act=@{latest=($prev['activity'] ?? '');mentions=($prev['mentions'] ?? @())}
                    if (!$why.Count -and !$act.mentions.Count -and $entry['scope'] -ne 'paths-or-topics') {
                        if ($hintIds.Contains($n) -and $_.Exception.Data['statusCode'] -notin 403,404) { [void]$pending.Add($n) }; if ($prev.Count) { $present["$n"]=$prev }; continue
                    }
                }; if ($act.mentions.Count) { $why.Add('direct @mention') } }
                if (!$why.Count -and $entry['scope'] -eq 'paths-or-topics') { try {
                    $doc=Get-PrDocsMatch $Api $p $entry $old['docs']?["$n"]; $docs["$n"]=$doc; if ($doc.reason) { $why.Add($doc.reason) }
                } catch { $notes.Add("PR ${n}: document changes unavailable; will retry"); if ($prev.Count) { $present["$n"]=$prev }; continue } }
                if (!$why.Count) { continue }
                $repo=$p.repository; $url=(Get-PrWebPrefix $org $project $repo.name)+$n
                $commit=[string]$p['lastMergeSourceCommit']?['commitId']; $draft=[bool]$p['isDraft']; $clone=$inv.dedicated[$key]
                $voters=@($p.reviewers | Where-Object {$_} | ForEach-Object { @{displayName=$_.displayName;uniqueName=[string]$_['uniqueName'];vote=[int]$_['vote'];hasDeclined=[bool]$_['hasDeclined'];isContainer=[bool]$_['isContainer'];isRequired=[bool]$_['isRequired']} })
                $item=@{title=$p.title;status=$p.status;isDraft=$draft;sourceRefName=$p.sourceRefName;targetRefName=$p.targetRefName;repositoryId=$repo.id;organization=$org;project=$project;repository=$repo.name;repoPath=$clone;mergeStatus=[string]$p['mergeStatus']}
                if ($Health) { $item+=@{prId=$n;createdAt=$p.creationDate;sourceCommit=$commit;webUrl=$url;reviewers=$voters;discoveredAt=$observed}; $items.Add($item); continue }
                $canPrepare=[bool](-not $clone -and $inv.working[$key]); $ready=[bool]($clone -or $canPrepare); $reasons=$why.ToArray()
                $fp=Get-PrFingerprint @($commit,$draft,$act.latest,$reasons,$act.mentions,$p.title)
                $event=if ($prev['fingerprint'] -ceq $fp) {$prev.event} elseif ($old.Contains('present')) {Get-PrFingerprint @($fp,$observed)} else {$fp}
                $route=if ($prev['event'] -ceq $event -and $prev['ready'] -eq $ready) {$prev.route} else {Get-PrFingerprint @($event,$ready,$(if ($prev.Count) {$observed} else {''}))}
                $present["$n"]=@{fingerprint=$fp;event=$event;route=$route;ready=$ready;activity=$act.latest;mentions=$act.mentions}
                $item+=@{id=$n;url=$url;apiUrl=$p['url'];createdBy=$p.createdBy.displayName;createdByUniqueName=($p.createdBy['uniqueName'] ?? $(if ($job.own) {$upn} else {''}));creationDate=$p.creationDate;reviewers=@($voters | ForEach-Object {$_.displayName});lastMergeSourceCommitId=$commit;projectId=$repo.project.id;canPrepareClone=$canPrepare;latestActivity=$act.latest;changeToken=$route;eventToken=$event;observedAt=$observed;reasons=$reasons;mentions=$act.mentions}
                if ($act.mentions.Count -and !$cfg.byKey.ContainsKey($key)) { $remember.Add($n) }; $items.Add($item)
            }
        }
        if ($Health) { return @{discoveredAt=$observed;totalActive=$items.Count;mine=$items.ToArray();mineCount=$items.Count} }
        $cursor=@{present=$present}; if ($mode -eq 'assigned') { $cursor+=@{mail=$mail;docs=$docs;sweep=$sweep;pending=@($pending|Sort-Object);mentioned=$remember.ToArray()} }
        $msg="$($items.Count) active $mode PRs"; if ($notes.Count) { $msg+='; '+($notes -join '; ') }
        return @{protocolVersion='1';items=$items.ToArray();cursor=$cursor;diagnostics=@{message=$msg}}
    } finally { if ($mailJob) { Remove-Job $mailJob -Force }; if ($ownsClient) { $Api.client.Dispose() } }
}
