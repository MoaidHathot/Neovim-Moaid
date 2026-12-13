# Mail supplies PR pointers, never proof of a personal mention. Dot-source pr-repos.ps1 first.
function Invoke-PrMailTool($Connection, [string]$Tool, [hashtable]$Parameters) {
    # This binding arrives on the scheduled fetcher's stdin. Manual/offline runs have none.
    [uri]$url=$null
    if (!$Connection -or $Connection['name'] -cne 'mail' -or $Connection['key'] -cnotmatch '^[A-F0-9]{64}$' -or
        ![uri]::TryCreate($Connection['url'],[UriKind]::Absolute,[ref]$url) -or $url.Scheme -ne 'http' -or
        $url.Host -ne '127.0.0.1' -or $url.AbsolutePath -cne '/watcher-mcp/call' -or $url.UserInfo -or $url.Query -or $url.Fragment) {
        throw [OperationCanceledException]::new('This poll has no managed mail connection.')
    }
    $json=ConvertTo-Json -InputObject @{name=$Tool;arguments=$Parameters} -Compress -Depth 8
    try {
        $r=Invoke-WebRequest -Method Post -Uri $url -Headers @{'X-Orchestra-Watcher-Key'=$Connection.key} -NoProxy `
            -MaximumRedirection 0 -MaximumRetryCount 0 -TimeoutSec 90 -ContentType 'application/json; charset=utf-8' -Body $json -ErrorAction Stop
    } catch { throw [OperationCanceledException]::new('Managed mail is unavailable; check the Orchestra authentication inbox.') }
    $result=ConvertFrom-Json -InputObject $r.Content -AsHashtable -DateKind String -Depth 100 -ErrorAction Stop
    if ($result['isError']) {
        if ($Tool -eq 'GetMessage' -and [string]$result.content[0].text -match 'ErrorItemNotFound|item could not be found|ErrorInvalidIdMalformed') { return @{data=@{}} }
        throw 'Mail tool rejected the query'
    }
    return (ConvertFrom-Json -InputObject $result.content[0].text -AsHashtable -DateKind String -Depth 100)
}

function Get-PrMailLinks([string]$Text, [string]$Org, [string]$Project) {
    foreach ($match in [regex]::Matches([Net.WebUtility]::HtmlDecode($Text),'(?i)https://[^\s<>"'']+')) {
        $url=$match.Value.TrimEnd(').,;'.ToCharArray()); $uri=$null
        if (-not [uri]::TryCreate($url,'Absolute',[ref]$uri)) { continue }
        if ($uri.Host.EndsWith('.safelinks.protection.outlook.com',[StringComparison]::OrdinalIgnoreCase)) {
            $url = [Web.HttpUtility]::ParseQueryString($uri.Query)['url']
        }
        $l = Get-PrLocator $url
        if ($l -and $l.organization -eq $Org -and $l.project -eq $Project) { $l.id }
    }
}

function Read-PrMentionMail($Policy, $Cursor, [string]$Org, [string]$Project, [datetimeoffset]$Now, $Connection) {
    $fmt='yyyy-MM-ddTHH:mm:ssZ'; $end=$Now.UtcDateTime.ToString($fmt); $start=$Now.UtcDateTime.AddHours(-1).ToString($fmt)
    $state = if ($Cursor) { $Cursor } else { @{live=@{from=$start}; backfill=@{from=$Now.UtcDateTime.AddDays(-30).ToString($fmt);to=$start}} }
    $ids=[Collections.Generic.HashSet[int]]::new(); $notes=[Collections.Generic.List[string]]::new()
    foreach ($lane in 'live','backfill') {
        if (-not $state.Contains($lane)) { continue }
        $w=$state[$lane]; if (-not $w['to']) { $w.to=$end }
        try {
            if (-not $w.Contains('pending')) {
                $q=@{queryParameters='?$orderby=receivedDateTime desc&$top=50&$select=id,from,receivedDateTime,subject'}
                if ($w['next']) {
                    $next=[uri]$w.next
                    if ($next.Scheme -ne 'https' -or $next.Host -ne 'graph.microsoft.com' -or $next.UserInfo) { throw 'Invalid mail continuation' }
                    $q=@{nextLink=$w.next}
                }
                $page=Invoke-PrMailTool $Connection SearchMessagesQueryParameters $q
                $raw=$page.rawResponse; if ($raw -is [string]) { $raw=ConvertFrom-Json $raw -AsHashtable -DateKind String -Depth 100 }
                if (-not $raw.Contains('value')) { throw 'Mail page missing messages' }
                $todo=[Collections.Generic.List[string]]::new(); $floor=$false
                foreach ($m in $raw.value) {
                    if (-not $m -or -not $m['receivedDateTime']) { continue }; $at=[datetimeoffset]$m.receivedDateTime
                    if ($at -lt [datetimeoffset]$w.from) { $floor=$true; continue }
                    if ($at -ge [datetimeoffset]$w.to -or $m['from']?['emailAddress']?['address'] -notin $Policy.senders) { continue }
                    $sub=[string]$m['subject']; if ($sub -notmatch '\b(?:PR|pull request|mentioned|tagged)\b') { continue }
                    $preview=[string]$m['bodyPreview']; $hints=@(Get-PrMailLinks $preview $Org $Project)
                    foreach ($pattern in '\b(?:PR|pull request)\s*[!#]?\s*(\d+)\b','\s[-–]\s[^()\n]*?\b(\d+)\s*\([^()]*\)\s*$') {
                        foreach ($hit in [regex]::Matches(($sub+' '+$preview).TrimEnd(),$pattern,'IgnoreCase')) {
                            $n=0; if ([int]::TryParse($hit.Groups[1].Value,[ref]$n) -and $n -gt 0) { $hints += $n }
                        }
                    }
                    if ($hints.Count) { foreach ($n in $hints) { [void]$ids.Add($n) } } else { $todo.Add($m.id) }
                }
                $next = if (-not $floor) { $page['nextLink'] ?? $raw['@odata.nextLink'] }
                if (-not $floor -and $page['hasMoreResults'] -and -not $next) { throw 'Missing mail continuation' }
                $w.pending=$todo.ToArray(); $w.next=$next; $w.Remove('continuationFailures')
            }
            if ($w.pending.Count) {
                $mid=$w.pending[0]; try { $msg=Invoke-PrMailTool $Connection GetMessage @{id=$mid;preferHtml=$true} }
                catch [OperationCanceledException] { throw }
                catch { $msg=Invoke-PrMailTool $Connection GetMessage @{id=$mid;preferHtml=$false} }
                if (-not $msg.Contains('data')) { throw 'Missing message data' }
                $b=$msg.data; if ($b -is [Collections.IDictionary] -and $b.Contains('body')) { $b=$b.body }
                if ($b -is [Collections.IDictionary] -and $b.Contains('content')) { $b=$b.content }
                if ($b -isnot [string]) { $b=ConvertTo-Json -InputObject $b -Depth 100 -Compress }
                foreach ($n in (Get-PrMailLinks $b $Org $Project)) { [void]$ids.Add($n) }
                $w.pending=@($w.pending | Select-Object -Skip 1); if ($w.pending.Count) { continue }
            }
            $w.Remove('pending'); if (-not $w['next']) {
                if ($lane -eq 'backfill') { $state.Remove($lane) } else { $state.live=@{from=$w.to} }
            }
        } catch [OperationCanceledException] {
            $notes.Add('Managed mail unavailable; retaining the mail cursor. Check the Orchestra authentication inbox.'); break
        } catch {
            # Never log a provider exception body, subject, credential or continuation URL.
            $notes.Add("mail $lane incomplete; retrying from the same position")
            if ($w['next'] -and -not $w.Contains('pending')) {
                $w.continuationFailures=1+[int]$w['continuationFailures']; if ($w.continuationFailures -ge 3) { $w.Remove('next'); $w.Remove('continuationFailures') }
            }; break
        }
    }
    return @{ids=@($ids);cursor=$state;notes=$notes.ToArray()}
}
