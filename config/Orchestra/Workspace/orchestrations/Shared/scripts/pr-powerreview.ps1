# PowerReview owns Azure discovery. Orchestra owns mail, watcher-v1 keys, per-run
# offers/claims, delivery and the choice of checkout used by its existing workers.
function Invoke-PrDiscoveryCli([string[]]$Arguments, $Payload) {
    $exe = $env:ORCHESTRA_POWERREVIEW_EXE
    if ([string]::IsNullOrWhiteSpace($exe)) {
        $exe = (Get-Command powerreview -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)?.Source
        if (!$exe) {
            $exe = Join-Path $HOME $(if ($IsWindows) { '.dotnet/tools/powerreview.exe' } else { '.dotnet/tools/powerreview' })
            if (![IO.File]::Exists($exe)) { throw 'PowerReview 0.21.0 or later is required. Install with dotnet tool install -g PowerReview.' }
        }
    }
    $si = [Diagnostics.ProcessStartInfo]::new($exe)
    $si.UseShellExecute = $false
    $si.RedirectStandardInput = $si.RedirectStandardOutput = $si.RedirectStandardError = $true
    $si.StandardInputEncoding = $si.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($arg in $Arguments) { $si.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::Start($si)
    try {
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        $process.StandardInput.Write((ConvertTo-Json -InputObject $Payload -Depth 40 -Compress))
        $process.StandardInput.Close()
        if (!$process.WaitForExit(210000)) { $process.Kill($true); throw 'PowerReview discovery timed out' }
        $null = $err.GetAwaiter().GetResult()
        if ($process.ExitCode) { throw 'PowerReview discovery failed. Verify the CLI version, profile and expected account.' }
        ConvertFrom-Json -InputObject $out.GetAwaiter().GetResult() -AsHashtable -Depth 100 -DateKind String -ErrorAction Stop
    } finally { $process.Dispose() }
}

function ConvertTo-PrWatcherResult($Result, $Request, $Cfg, $Inventory, $Mail, [switch]$Health) {
    $mode = $Request.config.mode
    $old = $Request['cursor'] ?? @{}
    $prior = $old['present'] ?? @{}
    $present = @{}
    $remember = [Collections.Generic.List[int]]::new()
    $items = [Collections.Generic.List[object]]::new()
    $observed = $Result['last_refresh']
    if (!$observed -or !$Result.Contains('items')) { throw 'No valid PowerReview project snapshot' }
    foreach ($row in ($Result.items | Sort-Object { [int]$_.id })) {
        $id = [int]$row.id
        if ($row.organization -ne $Cfg.organization -or $row.project -ne $Cfg.project) { throw 'Unexpected project in discovery' }
        if ($row['stale']) {
            if ($prior["$id"]) { $present["$id"] = $prior["$id"] }
            continue
        }
        $key = "$($row.organization)/$($row.project)/$($row.repository)".ToLowerInvariant()
        $url = (Get-PrWebPrefix $Cfg.organization $Cfg.project $row.repository) + $id
        $clone = $Inventory.dedicated[$key]
        $item = @{
            title=$row.title; status='active'; isDraft=$row.draft; sourceRefName=$row['source_ref_name']; targetRefName=$row['target_ref_name']
            repositoryId=$row['repository_id']; organization=$row.organization; project=$row.project; repository=$row.repository
            repoPath=$clone; mergeStatus=[string]$row['merge_status']
        }
        if ($Health) {
            $votes = @(foreach ($r in $row.reviewers) {
                @{displayName=$r.display_name; uniqueName=[string]$r['unique_name']; vote=$r.vote; isContainer=$r.is_container; isRequired=$r.is_required; hasDeclined=$r.has_declined}
            })
            $item += @{prId=$id; createdAt=$row.created; sourceCommit=$row['commit']; webUrl=$url; reviewers=$votes; discoveredAt=$observed}
            $items.Add($item)
            continue
        }
        $reasons = @(foreach ($reason in $row.evidence) {
            switch ($reason.kind) {
                'authored' { 'authored' }
                'required_reviewer' { 'required reviewer' }
                'optional_reviewer' { 'optional reviewer' }
                'repository' { 'all PRs in repository' }
            }
        })
        $mentions = @(foreach ($m in $row.mentions) { @{threadId=$m.thread_id; commentId=$m.comment_id; at=$m.at} })
        if ($mentions.Count) {
            $reasons += 'direct @mention'
            if (!$Cfg.byKey.ContainsKey($key)) { $remember.Add($id) }
        }
        if (!$reasons.Count) {
            foreach ($reason in $row.evidence) {
                if ($reason.kind -eq 'path') { $reasons += "path: $($reason.rule)"; break }
                if ($reason.kind -eq 'topic') { $reasons += "topic: $($reason.topic)"; break }
            }
        }
        if (!$reasons.Count) { continue }
        # Preserve existing hashes across migration; a new reader is not a new review request.
        $prev = $prior["$id"] ?? @{}
        $canPrepare = [bool](!$clone -and $Inventory.working[$key])
        $ready = [bool]($clone -or $canPrepare)
        $latest = [string]$row['latest_activity']
        $commit = [string]$row['commit']
        $fp = Get-PrFingerprint @($commit,[bool]$row.draft,$latest,$reasons,$mentions,$row.title)
        $event = if ($prev['fingerprint'] -ceq $fp) { $prev.event } elseif ($old.Contains('present')) { Get-PrFingerprint @($fp,$observed) } else { $fp }
        $route = if ($prev['event'] -ceq $event -and $prev['ready'] -eq $ready) { $prev.route } else { Get-PrFingerprint @($event,$ready,$(if ($prev.Count) {$observed} else {''})) }
        $present["$id"] = @{fingerprint=$fp; event=$event; route=$route; ready=$ready; activity=$latest; mentions=$mentions}
        $item += @{
            id=$id; url=$url; apiUrl=$row['api_url']; createdBy=$row.author; createdByUniqueName=$row['author_unique_name']
            creationDate=$row.created; reviewers=@($row.reviewers | ForEach-Object { $_.display_name }); lastMergeSourceCommitId=$commit
            projectId=$row['project_id']; canPrepareClone=$canPrepare; latestActivity=$latest; changeToken=$route; eventToken=$event
            observedAt=$observed; reasons=$reasons; mentions=$mentions
        }
        $items.Add($item)
    }
    if ($Health) { return @{discoveredAt=$observed;totalActive=$items.Count;mine=$items.ToArray();mineCount=$items.Count} }
    $cursor = @{present=$present;powerReviewCursor=$Result.cursor}
    if ($mode -eq 'assigned') {
        $cursor += @{mail=$Mail;mentioned=$remember.ToArray();sweep=$Result['sweep'];pending=($Result['pending_ids'] ?? @())}
    }
    $msg = "$($items.Count) active $mode PRs via PowerReview; $($Result.pending) deferred; $(@($Result.warnings).Count) warnings"
    return @{protocolVersion='1';items=$items.ToArray();cursor=$cursor;diagnostics=@{message=$msg}}
}

function Compare-PrDiscoveryResults($Expected,$Actual,[switch]$Health) {
    function Index($Result) {
        $index = @{}
        if ($Health) {
            foreach ($p in $Result.mine) { $index["$($p.prId)"] = Get-PrFingerprint @($p.webUrl,$p.sourceCommit,$p.isDraft,$p.mergeStatus,$p.repoPath) }
        } else {
            foreach ($p in $Result.items) {
                $index["$($p.id)"] = Get-PrFingerprint @($p.url,$p.lastMergeSourceCommitId,$p.isDraft,$p.reasons,$p.mentions,$p.latestActivity,$p.repoPath,$p.canPrepareClone)
            }
        }
        return $index
    }
    $a = Index $Expected; $b = Index $Actual
    @{missing=@($a.Keys | Where-Object { !$b.ContainsKey($_) });extra=@($b.Keys | Where-Object { !$a.ContainsKey($_) });
      different=@($a.Keys | Where-Object { $b.ContainsKey($_) -and $a[$_] -cne $b[$_] })}
}

function Invoke-PrDiscoveryReader($Request,[switch]$Health,[switch]$Batch) {
    $engine = $env:ORCHESTRA_PR_DISCOVERY
    if ([string]::IsNullOrWhiteSpace($engine)) { $engine = 'powerreview' }
    if ($engine -eq 'legacy') { return Invoke-PrDiscovery $Request -Health:$Health }
    if ($engine -notin 'compare','powerreview') { throw 'Unknown ORCHESTRA_PR_DISCOVERY mode' }
    $compare = $engine -eq 'compare'
    if ($compare) { $legacy = Invoke-PrDiscovery $Request -Health:$Health }
    try {
        $cfg = Get-PrRepoConfig
        $assigned = $Request.config.mode -eq 'assigned'
        $mode = if ($Health) { 'health' } elseif ($assigned) { 'reviewer' } else { 'authored' }
        $cursor = $Request['cursor'] ?? @{}
        $mail = $cursor['mail']
        $ids = @($cursor['mentioned']) + @($cursor['pending'])
        $notes = @()
        if ($assigned -and $compare) {
            # Only the existing reader touches Mail MCP during shadow comparisons.
            $ids += @($legacy.items | Where-Object { $_.mentions.Count } | ForEach-Object id)
        } elseif ($assigned -and $cfg['mentionMail']) {
            try {
                $result = Read-PrMentionMail $cfg.mentionMail $mail $cfg.organization $cfg.project ([datetimeoffset]::UtcNow) $Request['managedMcp']
                $ids += @($result.ids); $mail = $result.cursor; $notes += $result.notes
            } catch { $notes += 'Mail lookup deferred' }
        }
        $rules = @(foreach ($entry in $cfg.repositories) {
            if ($entry.organization -ne $cfg.organization -or $entry.project -ne $cfg.project) { continue }
            @{organization=$entry.organization;project=$entry.project;repository=$entry.repository;enabled=$entry.enabled;
              scope=$entry.scope.Replace('-','_');paths=($entry['paths'] ?? @());topics=($entry['topics'] ?? @())}
        })
        $payload = @{cursor=$cursor['powerReviewCursor'];hints=@($ids | Where-Object { $_ } | Sort-Object -Unique);
            discovery=@{repositories=$rules;query_strategy='targeted';mention_sweep_page_size=[Math]::Clamp([int]$cfg['mentionSweepPageSize'],0,100)}}
        # Scheduled reads reconcile discussions on a budget. Hints, retries,
        # sweep pages and changed PRs always force verification. Manual previews
        # and parity checks request a full scan. Older CLIs ignore this setting.
        $payload.discovery.adaptive_refresh = !$compare -and !$Batch -and !$Health
        if ($assigned -and $cursor['sweep']) { $payload.sweep = $cursor['sweep'] }
        $argv = @('discover','--cursor-stdin','--channel','orchestra','--mode',$mode,'--org',$cfg.organization,'--project',$cfg.project,'--no-teams')
        if ($Request.config['userUniqueName']) { $argv += @('--expected-user',$Request.config.userUniqueName) }
        if ($compare -or $Batch -or $Health) { $argv += '--preview' }
        $raw = Invoke-PrDiscoveryCli $argv $payload
        if (!$compare -and $raw.warnings.Count -and !@($raw.items | Where-Object { !$_['stale'] }).Count) { throw 'PowerReview discovery incomplete; retrying with prior cursor' }
        $inventory = Get-PrCloneInventory $cfg -Working:(!$Health -and $cfg['autoPrepareLocalClones'])
        $native = ConvertTo-PrWatcherResult $raw $Request $cfg $inventory $mail -Health:$Health
        if (!$compare) {
            if ($notes.Count) { $native.diagnostics.message += '; ' + ($notes -join '; ') }
            return $native
        }
        $diff = Compare-PrDiscoveryResults $legacy $native -Health:$Health
        $msg = "PowerReview parity: missing=$($diff.missing -join ',') extra=$($diff.extra -join ',') different=$($diff.different -join ',')"
    } catch {
        if (!$compare) { throw }
        $msg = 'PowerReview shadow comparison failed; retained legacy discovery'
    }
    if ($Health) { $legacy['comparison'] = $msg } else { $legacy.diagnostics.message += '; ' + $msg }
    return $legacy
}
