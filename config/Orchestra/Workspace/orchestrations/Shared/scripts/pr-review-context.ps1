# Presentation only. All code comes from immutable Git objects in the PR's own repo;
# never interpret a path from a comment as a local filesystem path or run a diff driver.
function Set-PrAdoSnapshot($Pr,$Live,[string]$At) {
    if ($Live['createdBy']?['displayName']) {$Pr.createdBy = [string]$Live['createdBy']['displayName']}
    $Pr.status = $Live['status']; $Pr.isDraft = $Live['isDraft']
    if ($Live.Contains('reviewers') -and $null -ne $Live['reviewers']) {
        $Pr.adoReviewers = @(foreach ($v in $Live['reviewers']) {
            @{name=$v['displayName'];vote=$v['vote'];required=[bool]$v['isRequired'];group=[bool]$v['isContainer'];declined=[bool]$v['hasDeclined']}
        })
        $Pr.adoReviewersAsOf = $At
    } else {
        [void]$Pr.Remove('adoReviewers'); [void]$Pr.Remove('adoReviewersAsOf')
    }
}

function Set-PrPowerReviewSnapshot($Pr, $Session) {
    # Reviewers can also run independently. A snapshot is a compact optional
    # reference and never substitutes for checking a newer live revision.
    [void]$Pr.Remove('powerReviewSnapshot')
    if (!$Session['workspace']) { return }
    $source = $Pr.lastMergeSourceCommitId
    $target = $Pr.targetCommit
    $argsList = @('snapshot','prepare','--pr-url',$Pr.prUrl,'--workspace',$Session.workspace,
        '--expected-source',$source,'--expected-target',$target,'--freshness','cached','--client-id','orchestra')
    try {
        $response = Invoke-PrProcess powerreview $argsList 20
        if ($response.Code) { return }
        $pin = ConvertFrom-Json -InputObject $response.Text -AsHashtable -Depth 20 -DateKind String
        if ($pin.id -notmatch '^[0-9a-f]{64}$' -or $pin.workspace -cne $Session.workspace -or
            $pin.resource -cne $Session.id -or $pin.iteration.source_commit -ne $source -or
            $pin.iteration.target_commit -ne $target) { return }
        $Pr.powerReviewSnapshot = @{id=$pin.id; workspace=$pin.workspace; discussionsAt=$pin['discussions_at']}
    } catch {
        # The verified checkout and existing on-demand reads are still usable.
        return
    }
}

function Get-PrOpenedReviewContext {
    # The author workflows parse CLI output as PSCustomObject. Forward only
    # comparison metadata, never the full session or a pin from model output.
    param([string]$PrUrl, $OpenResult, [switch]$Pin)
    $session = $OpenResult.PSObject.Properties['session']?.Value
    if (!$session) { return }
    $requested = Get-PrLocator $PrUrl
    $actual = Get-PrLocator $session.pull_request.url
    if (!$requested -or !$actual -or $requested.key -ne $actual.key -or $requested.id -ne $actual.id) {
        throw 'PowerReview returned a session for a different PR.'
    }
    $source = $session.iteration.source_commit
    $target = $session.iteration.target_commit
    if ($source -notmatch '^[0-9a-f]{40}$' -or $target -notmatch '^[0-9a-f]{40}$') {
        throw 'Cannot verify the opened PR comparison.'
    }
    $workspace = $session.PSObject.Properties['workspace']?.Value
    $context = @{
        sessionId = $session.id
        workspace = $workspace
        sourceCommit = $source
        targetCommit = $target
        iterationId = $session.iteration.id
        snapshot = $null
    }
    if ($Pin -and $workspace) {
        $metadata = @{prUrl=$PrUrl; lastMergeSourceCommitId=$source; targetCommit=$target}
        Set-PrPowerReviewSnapshot $metadata @{id=$session.id; workspace=$workspace}
        $context.snapshot = $metadata['powerReviewSnapshot']
    }
    return $context
}

function Get-PrVoteText($Value) {
    switch ([string]$Value) {
        '10' {'Approved'} '5' {'Approved with suggestions'} '0' {'No vote yet'}
        '-5' {'Waiting for author'} '-10' {'Rejected'} default {'Vote unavailable'}
    }
}

function Get-PrRelativeFile([string]$File) {
    $file = $File.Replace('\','/')
    if ($file.StartsWith('//')) { return }
    $file = $file.TrimStart('/')  # Azure Repos paths are sometimes prefixed with one slash.
    if (!$file -or $file -match '[\x00-\x1f:]' -or @($file.Split('/') | Where-Object { $_ -in '', '.', '..', '.git' }).Count) { return }
    $file
}

function New-PrCodeContext($Pr,$Session,$Locator) {
    $sha = [string]$Pr['lastMergeSourceCommitId']; $target = [string]$Pr['targetCommit']
    $same = $null -ne $Session -and $Session['iteration']?['source_commit'] -eq $sha -and (!$target -or $Session['iteration']?['target_commit'] -eq $target)
    $iteration = $Pr['iterationId']; if ($same) { $target=$Session['iteration']['target_commit']; $iteration=$Session['iteration']['id'] }
    $repoUrl = (Get-PrWebPrefix $Locator.organization $Locator.project $Locator.repository) -replace '/pullrequest/$',''
    $prUrl = "$repoUrl/pullrequest/$($Locator.id)"; $filesUrl = "$prUrl`?_a=files"
    if ([string]$iteration -match '^[1-9][0-9]*$') { $filesUrl += "&base=0&iteration=$iteration" }
    $ctx = @{sha=$sha;target=$target;root=$null;base=$null;repoUrl=$repoUrl;prUrl=$prUrl;filesUrl=$filesUrl;listed=$false;
        files=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal);
        patches=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal);threads=@{}}
    if ($same) {
        foreach ($t in $Session['threads']?['items']) { if (!$t['is_deleted']) { $ctx.threads[[string]$t.id]=$t } }
        if ($null -ne $Session['files']) {
            foreach ($f in $Session.files) { $name=Get-PrRelativeFile $f.path; if ($name) { $ctx.files[$name]=@{kind=[string]$f.change_type;old=(Get-PrRelativeFile $f['original_path'])} } }
            $ctx.listed=$true
        }
    }
    if ($sha -notmatch '^[0-9a-f]{40}$' -or $target -notmatch '^[0-9a-f]{40}$') { return $ctx }
    foreach ($root in @($Pr['reviewSnapshot'], $(if ($same) {$Session['git']?['repo_path']}), $Pr['repoPath']) | Where-Object {$_} | Select-Object -Unique) {
        if (![IO.Directory]::Exists($root) -or !(Test-Path -LiteralPath (Join-Path $root '.git'))) { continue }
        $origin=Invoke-PrProcess git @('-C',$root,'remote','get-url','origin'); if ($origin.Code -or (Get-PrLocator $origin.Text.Trim() -RepositoryOnly)?.key -ne $Locator.key) { continue }
        $mb=Invoke-PrProcess git @('-C',$root,'merge-base',$target,$sha); if ($mb.Code -or $mb.Text.Trim() -notmatch '^[0-9a-f]{40}$') { continue }
        $ctx.root=$root; $ctx.base=$mb.Text.Trim(); break
    }
    if ($ctx.root) {
        $r=Invoke-PrProcess git @('-C',$ctx.root,'diff','--no-ext-diff','--no-textconv','--name-status','-z','--find-renames',$ctx.base,$sha,'--') 20
        if (!$r.Code) {
            $ctx.files.Clear(); $ctx.listed=$true; $fields=$r.Text.TrimEnd([char]0).Split([char]0)
            for ($i=0; $i+1 -lt $fields.Count;) {
                $code=$fields[$i++]; $path=$fields[$i++]; $old=$null
                if ($code -match '^[RC]') { $old=$path; $path=$fields[$i++] }
                $kind=switch ($code[0]) { A {'Added'} D {'Deleted'} R {'Renamed'} C {'Copied'} M {'Modified'} default {'Changed'} }
                $ctx.files[$path]=@{kind=$kind;old=$old}
            }
        }
    }
    return $ctx
}

function Get-PrFilePatch($Context,[string]$File) {
    if ($Context.patches.ContainsKey($File)) { return $Context.patches[$File] }
    $entry=$Context.files[$File]; $old=$entry.old ?? $File
    $patch=@{lines=@();available=$false;old=$old}; $Context.patches[$File]=$patch
    foreach ($blob in @("$($Context.base):$old","$($Context.sha):$File")) {
        $size=Invoke-PrProcess git @('-C',$Context.root,'cat-file','-s',$blob)
        if (!$size.Code -and [long]$size.Text.Trim() -gt 512KB) { return $patch }
    }
    $argsList=@('--literal-pathspecs','-C',$Context.root,'diff','--no-color','--no-ext-diff','--no-textconv','--find-renames','--unified=4',$Context.base,$Context.sha,'--',$File)
    if ($old -cne $File) { $argsList+=$old }
    $r=Invoke-PrProcess git $argsList 15
    if (!$r.Code -and $r.Text -notmatch '(?m)^Binary files ' -and $r.Text.Length -le 1MB) {
        $patch.available=$true; $patch.lines=$r.Text.Replace("`r`n","`n").TrimEnd("`n").Split("`n")
    }
    $patch
}

# Select by actual old/new line counters, not by searching for the line number in diff text.
# Crop large additions/replacements to the comment; rewrite the header with the exact slice counts.
function Get-PrHunkExcerpt([string[]]$Lines,[int]$Start,[int]$End,[bool]$Left) {
    for ($i=0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -notmatch '^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@') { continue }
        $o=[int]$Matches[1]; $oc=if ($Matches.ContainsKey(2)) {[int]$Matches[2]} else {1}
        $n=[int]$Matches[3]; $nc=if ($Matches.ContainsKey(4)) {[int]$Matches[4]} else {1}
        $from=if ($Left) {$o} else {$n}; $count=if ($Left) {$oc} else {$nc}
        if ($Start -and (!$count -or $Start -lt $from -or $Start -ge $from+$count)) { continue }
        if (!$oc) {$o++}; if (!$nc) {$n++}
        $rows=[Collections.Generic.List[object]]::new(); $anchor=-1; $last=-1
        for ($j=$i+1; $j -lt $Lines.Count; $j++) {
            $text=$Lines[$j]; if ($text.StartsWith('\')) {continue}; if (!$text -or $text[0] -notin '+','-',' ') {break}
            $oldStep=[int]($text[0] -ne '+'); $newStep=[int]($text[0] -ne '-')
            $sideLine=if ($Left -and $oldStep) {$o} elseif (!$Left -and $newStep) {$n} else {-1}
            if ($sideLine -eq $Start) {$anchor=$rows.Count}; if ($sideLine -ge $Start -and $sideLine -le $End) {$last=$rows.Count}
            $rows.Add(@{o=$o;n=$n;os=$oldStep;ns=$newStep;text=$text}); $o+=$oldStep; $n+=$newStep
            if ($anchor -ge 0 -and $rows.Count -gt $anchor+20) { break }
            if (!$Start -and $rows.Count -ge 14) { break }
        }
        if (!$rows.Count -or ($Start -and $anchor -lt 0)) {continue}
        $lo=if ($Start) {[Math]::Max(0,$anchor-5)} else {0}
        $hi=if ($Start) {[Math]::Min($rows.Count-1,[Math]::Min($anchor+14,[Math]::Max($last,$anchor)+5))} else {$rows.Count-1}
        $a=0; $b=0; $body=for ($j=$lo; $j -le $hi; $j++) {$a+=$rows[$j].os; $b+=$rows[$j].ns; $rows[$j].text}
        $oldStart=$rows[$lo].o-[int]($a -eq 0); $newStart=$rows[$lo].n-[int]($b -eq 0)
        $result="@@ -$oldStart,$a +$newStart,$b @@`n"+($body -join "`n")
        if ($result.Length -le 12000) {return $result}; return
    }
}

function Get-PrCommentContext($Context,$Pairs) {
    $file=Get-PrRelativeFile $Pairs['File']; $line=[int]$Pairs['Line start']; $end=[int]$Pairs['Line end']; $left=$Pairs['Side'] -eq 'base'
    if (!$file -and [string]$Pairs['Location'] -match '^(.+?):(\d*)$') { $rawPath=$Matches[1]; $line=[int]$Matches[2]; $file=Get-PrRelativeFile $rawPath }
    $thread=[string]$Pairs['Thread ID']; if (!$thread -and [string]$Pairs['Location'] -match '^Thread (\d+)$') { $thread=$Matches[1] }
    if ($thread -match '^\d+$') {
        @{type='link';id='pr-context-thread';label="Open discussion #$thread";url="$($Context.prUrl)?discussionId=$thread"}
        if (!$file -and ($t=$Context.threads[$thread])) {
            $file=Get-PrRelativeFile $t['file_path']; $left=!$t['line_start'] -and [bool]$t['left_line_start']
            $line=[int]($t['line_start'] ?? $t['left_line_start']); $end=[int]($t['line_end'] ?? $t['left_line_end'])
        }
    }
    if (!$file) { @{type='markdown';id='pr-context-note';body='PR-level comment; no file location was recorded.'}; return }
    $end=[Math]::Max($end,$line); $pathParam=[Uri]::EscapeDataString('/'+$file)
    @{type='link';id='pr-context-file';label="Open file in PR changes: $file";url="$($Context.filesUrl)&path=$pathParam"}
    if (!$Context.root -or !$Context.files.ContainsKey($file)) { @{type='markdown';id='pr-context-note';body='Inline changes unavailable for this file at the reviewed revision.'}; return }
    $fileInfo=$Context.files[$file]; if ($fileInfo.kind -in 'Deleted','Delete') {$left=$true}
    $patch=Get-PrFilePatch $Context $file; $ref=if ($left) {$Context.base} else {$Context.sha}; $blobPath=if ($left) {$patch.old} else {$file}
    $url="$($Context.repoUrl)?path=$([Uri]::EscapeDataString('/'+$blobPath))&version=GC$ref&_a=contents"
    if ($line -gt 0) { $url+="&line=$line&lineEnd=$([long]$end+1)&lineStartColumn=1&lineEndColumn=1&lineStyle=plain" }
    @{type='link';id='pr-context-blob';label="Open reviewed lines at $($ref.Substring(0,10))";url=$url}
    if ($patch.available) {
        $excerpt=Get-PrHunkExcerpt $patch.lines $line $end $left
        if ($excerpt) {
            $label=if ($line) {"Comment at line $line"} else {'File-level comment: first change'}
            @{type='diff';id='pr-context-excerpt';label=$label;mode='unified';oldFilename=$patch.old;newFilename=$file;body=$excerpt}; return
        }
        # A comment may anchor on unchanged context outside any hunk. Show the actual
        # source at that line, with absolute numbers; don't present it as an addition.
        if ($line -gt 0) {
            $r=Invoke-PrProcess git @('-C',$Context.root,'cat-file','blob',"${ref}:$blobPath")
            if (!$r.Code -and !$r.Text.Contains([char]0)) {
                $lines=$r.Text.Replace("`r`n","`n").TrimEnd("`n").Split("`n")
                if ($line -le $lines.Count) {
                    $body=(@(for ($i=[Math]::Max(1,$line-4); $i -le [Math]::Min($lines.Count,[Math]::Min($line+14,$end+4)); $i++) { '{0,5}  {1}' -f $i,$lines[$i-1] }) -join "`n")
                    if ($body.Length -le 12000) { @{type='code';id='pr-context-excerpt';label='Reviewed source at comment';filename=$file;body=$body;showLineNumbers=$false}; return }
                }
            }
        }
    }
    @{type='markdown';id='pr-context-note';body='No inline text excerpt available for this location. Open the reviewed file above.'}
}

# Used both when publishing a new report and when enriching the existing active card.
# For the latter the existing draft bodies, UUIDs, edits and actions are authoritative.
function Update-PrReportContext($Report,$Pr,$Session,[switch]$VotesOnly) {
    $locator=Get-PrLocator ($Pr['prUrl'] ?? $Pr['url']); if (!$locator) {throw 'Expected an Azure Repos PR'}
    $metadata=$Report.content | Where-Object {$_['type'] -eq 'keyValue' -and $_['label'] -eq 'Pull Request'} | Select-Object -First 1
    if (!$metadata -or $metadata.pairs['Reviewed commit'] -ne $Pr['lastMergeSourceCommitId']) {throw 'Card and review revision differ'}
    $p=$metadata.pairs; $same=$Session -and $Session['iteration']?['source_commit'] -eq $Pr['lastMergeSourceCommitId'] -and (!$Pr['targetCommit'] -or $Pr.targetCommit -eq $Session['iteration']?['target_commit'])
    $remote=if ($same -and $Session['pull_request']) {$Session['pull_request']} else {@{}}
    $p['Author']=$Pr['createdBy'] ?? $remote['author']?['name'] ?? $Pr['author'] ?? 'Unavailable'
    $status=$Pr['status'] ?? $remote['status']; $draft=$Pr['isDraft'] ?? $remote['is_draft']
    if ($status) { $p['PR status']=if ($draft -and $status -eq 'active') {'Active · Draft'} else {[string]$status} }
    $source=$Pr['sourceRefName'] ?? $remote['source_branch']; $target=$Pr['targetRefName'] ?? $remote['target_branch']
    if ($source -and $target) { $p['Branches']=($source -replace '^refs/heads/','')+' → '+($target -replace '^refs/heads/','') }

    $votes=$Pr['adoReviewers']; $voteStamp=$Pr['adoReviewersAsOf']
    if ($null -eq $votes -and $null -ne $remote['reviewers']) { $votes=$remote['reviewers']; $voteStamp=$null }
    $rows=[Collections.Generic.List[object]]::new(); $short=[Collections.Generic.List[string]]::new()
    foreach ($v in @($votes | Where-Object {$_} | Sort-Object {$_['name']})) {
        $name=[string]$v['name']; $role=if ($v['required'] -or $v['is_required']) {'Required'} else {'Optional'}
        if ($v['group']) {$role+=' group'}; $vote=if ($v['declined']) {'Declined to review'} else {Get-PrVoteText $v['vote']}
        $rows.Add(@($name,$role,$vote)); $short.Add("${name}: $vote")
    }
    $p['Azure DevOps reviewers']=if ($null -eq $votes) {'Vote data unavailable'} elseif (!$rows.Count) {'None assigned'} elseif ($rows.Count -le 4) {$short -join '; '} else {"$($rows.Count) assigned · see vote table"}
    if ($voteStamp) { $p['Votes as of (UTC)']=([datetimeoffset]$voteStamp).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss') } else { [void]$p.Remove('Votes as of (UTC)') }

    $voteBlock=if ($rows.Count) {@{type='table';id='pr-context-votes';label='Azure DevOps reviewer votes';columns=@('Assigned reviewer','Role','Vote');rows=$rows.ToArray();sortable=$true}}
    $ctx=if (!$VotesOnly) {New-PrCodeContext $Pr $Session $locator}
    $withFiles=if ($ctx) {
        $list=[Collections.Generic.List[object]]::new()
        if ($ctx.listed) {
            $p['Files changed']=[string]$ctx.files.Count
            $fileRows=[Collections.Generic.List[object]]::new()
            foreach ($path in @($ctx.files.Keys|Sort-Object -CaseSensitive|Select-Object -First 100)) {
                $change=$ctx.files[$path]; $display=if ($change.old) {"$($change.old) → $path"} else {$path}
                $fileRows.Add(@($change.kind,@{type='link';label=$display;url="$($ctx.filesUrl)&path=$([uri]::EscapeDataString('/'+$path))"}))
            }
            if ($fileRows.Count) {$list.Add(@{type='table';label='Changed files';columns=@('Change','Path');rows=$fileRows.ToArray();filterable=$true})}
            if ($ctx.files.Count -gt $fileRows.Count) {$list.Add(@{type='markdown';body="Showing the first $($fileRows.Count) of $($ctx.files.Count) files."})}
        }
        $list.Add(@{type='link';label='Open all PR changes in Azure DevOps';url=$ctx.filesUrl})
        @{type='section';id='pr-context-files';title='Changed files';defaultCollapsed=$true;content=$list.ToArray()}
    }
    $result=[Collections.Generic.List[object]]::new()
    foreach ($block in $Report.content) {
        if ($block['id'] -eq 'pr-context-votes' -or (!$VotesOnly -and $block['id'] -eq 'pr-context-files')) {continue}
        if ($block['type'] -eq 'table' -and $block['label'] -eq 'Review Summary' -and $block.columns.Count) {$block.columns[0]='Automated reviewer'}
        if ($ctx -and $block['type'] -eq 'section' -and $block['title'] -eq 'Review Comments') {
            foreach ($card in $block.content) {
                if ($card.type -ne 'section') {continue}; $detail=$card.content|Where-Object {$_['type'] -eq 'keyValue' -and $_['label'] -eq 'Details'}|Select-Object -First 1
                if (!$detail) {continue}; $kv=$detail.pairs; $id=[string]$kv['Draft ID']; if ($id -notmatch '^[\da-fA-F-]{36}$') {continue}
                $op=if ($same) {$Session['draft_operations']?[$id]}
                if ($op) {
                    if ($op['file_path']) {$kv['File']=Get-PrRelativeFile $op['file_path']}; if ($op['line_start']) {$kv['Line start']=[string]$op.line_start}; if ($op['line_end']) {$kv['Line end']=[string]$op.line_end}
                    if ($op['thread_id']) {$kv['Thread ID']=[string]$op.thread_id}
                }
                $original=@($card.content | Where-Object { !([string]$_['id']).StartsWith('pr-context-',[StringComparison]::Ordinal) })
                $contextBlocks=@(Get-PrCommentContext $ctx $kv)
                foreach ($child in $contextBlocks) {$child.id+='-'+$id}
                $card.content=$original+$contextBlocks
            }
        }
        $result.Add($block)
        if ([object]::ReferenceEquals($block,$metadata)) { if ($voteBlock) {$result.Add($voteBlock)}; if ($withFiles) {$result.Add($withFiles)} }
    }
    $Report.content=$result.ToArray()
}
