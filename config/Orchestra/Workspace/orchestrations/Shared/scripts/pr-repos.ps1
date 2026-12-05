# Dot-source this library. Paths and repo policies live only in the private OneDrive config.
# See PullRequests/README.md. Nothing is cloned or enumerated at load time.
function Invoke-PrProcess {
    param([string]$Program, [string[]]$Arguments, [int]$Seconds = 10, [hashtable]$Environment = @{})
    $si = [Diagnostics.ProcessStartInfo]::new($Program)
    $si.UseShellExecute = $false; $si.CreateNoWindow = $true
    $si.RedirectStandardOutput = $si.RedirectStandardError = $true
    $si.StandardOutputEncoding = $si.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($a in $Arguments) { $si.ArgumentList.Add($a) }
    foreach ($k in $Environment.Keys) { $si.Environment[$k] = $Environment[$k] }
    $p = [Diagnostics.Process]::Start($si)
    try {
        $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(1000 * $Seconds)) { $p.Kill($true); throw [TimeoutException]::new("$Program timed out") }
        $null = $err.GetAwaiter().GetResult() # credentials and mail bodies must not leak into diagnostics
        @{ Code = $p.ExitCode; Text = $out.GetAwaiter().GetResult() }
    } finally { $p.Dispose() }
}

function Get-PrLocator {
    param([string]$Url, [switch]$RepositoryOnly)
    if ($RepositoryOnly -and $Url -match '^(?:git@ssh\.dev\.azure\.com:v3/|ssh://git@ssh\.dev\.azure\.com/v3/)([^/]+)/([^/]+)/([^/]+)/?$') {
        $Url = "https://dev.azure.com/$($Matches[1])/$($Matches[2])/_git/$($Matches[3])"
    }
    if ($Url -notmatch '^https://([^/?#]+)/([^?#]+)' -or $Matches[2].Contains('\')) { return }
    # Split the original path, before System.Uri can silently normalize '..'.
    $segments = @($Matches[2].TrimEnd('/').Split('/') | ForEach-Object { [Uri]::UnescapeDataString($_) })
    $u = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u) -or $u.Port -ne 443 -or ($u.UserInfo -and (-not $RepositoryOnly -or $u.UserInfo.Contains(':')))) { return }
    $offset = 0
    if ($u.Host -eq 'dev.azure.com') { $org = $segments[0]; $offset = 1 }
    elseif ($u.Host -match '^([a-z0-9-]+)\.visualstudio\.com$') { $org = $Matches[1]; if ($segments[0] -eq 'DefaultCollection') { $offset = 1 } }
    else { return }
    $length = if ($RepositoryOnly) { 3 } else { 5 }
    if ($segments.Count -ne $offset + $length -or $segments[$offset+1] -ne '_git') { return }
    $project = $segments[$offset]; $repo = $segments[$offset+2]
    foreach ($s in $org,$project,$repo) { if (-not $s -or $s -in '.','..' -or $s -match '[/\\\x00-\x1f?#]') { return } }
    $id = 0
    if (-not $RepositoryOnly -and ($segments[$offset+3] -ne 'pullrequest' -or $segments[$offset+4] -notmatch '^[1-9][0-9]*$' -or -not [int]::TryParse($segments[$offset+4], [ref]$id))) { return }
    @{ organization=$org; project=$project; repository=$repo; id=$id; key="$org/$project/$repo".ToLowerInvariant() }
}

function Get-PrWebPrefix([string]$Org, [string]$Project, [string]$Repo) {
    "https://dev.azure.com/$([Uri]::EscapeDataString($Org))/$([Uri]::EscapeDataString($Project))/_git/$([Uri]::EscapeDataString($Repo))/pullrequest/"
}

function Get-PrRepoConfig {
    param([switch]$Force)
    $path = Join-Path $env:ONEDRIVE 'Orchestra/Orchestrations/PullRequests/repos.json'
    $cfg = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -DateKind String
    $map = @{}
    foreach ($e in $cfg.repositories) {
        $e.organization = $e['organization'] ?? $cfg.organization; $e.project = $e['project'] ?? $cfg.project
        $e.scope = $e['scope'] ?? 'personal'; $e.enabled = $e['enabled'] ?? $true
        $e.prUrlPrefix = Get-PrWebPrefix $e.organization $e.project $e.repository
        $loc = Get-PrLocator ($e.prUrlPrefix+'1')
        if (-not $loc -or $map.ContainsKey($loc.key) -or -not $e['repoPath'] -or $e.scope -notin 'all','personal','paths-or-topics' -or ($e.scope -eq 'paths-or-topics' -and -not ($e['paths'] -or $e['topics']))) { throw "Invalid or duplicate repository policy in $path" }
        $e.orgUrl = "https://dev.azure.com/$($e.organization)"; $map[$loc.key] = $e
    }
    if (-not $map.Count) { throw "No repositories in $path" }
    $cfg.byKey = $map; $cfg.path = $path; return $cfg
}

function Get-PrOrigin([string]$Path) {
    if (![IO.Directory]::Exists((Join-Path $Path '.git'))) { return }
    $r = Invoke-PrProcess git @('-C',$Path,'remote','get-url','origin')
    if ($r.Code -eq 0) { Get-PrLocator $r.Text.Trim() -RepositoryOnly }
}

function Get-PrCloneInventory($Config, [switch]$Working) {
    $dedicated = @{}; $workingPaths = @{}; $extra = @{}
    foreach ($key in $Config.byKey.Keys) {
        $e = $Config.byKey[$key]
        if ($e.enabled -and (Get-PrOrigin $e.repoPath)?.key -eq $key) { $dedicated[$key] = $e.repoPath }
    }
    $dirs = [Collections.Generic.Stack[string]]::new()
    if ($Config['searchRoot'] -and [IO.Directory]::Exists($Config.searchRoot)) { $dirs.Push($Config.searchRoot) }
    while ($dirs.Count) {
        $dir = $dirs.Pop(); $d = [IO.DirectoryInfo]::new($dir)
        if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        $git = Join-Path $dir '.git'
        if ([IO.File]::Exists($git)) { continue } # linked worktree rather than a clone
        if ([IO.Directory]::Exists($git)) {
            $isDedicated = $d.Name.EndsWith('-worktrees',[StringComparison]::OrdinalIgnoreCase)
            if (-not $Working -and -not $isDedicated) { continue }
            $loc = Get-PrOrigin $dir
            if (-not $loc -or $Config.byKey.ContainsKey($loc.key)) { continue }
            $target = if ($isDedicated) { $dedicated } else { $workingPaths }
            if ($target.ContainsKey($loc.key) -and $target[$loc.key] -ne $dir) { $target[$loc.key] = $null }
            else { $target[$loc.key] = $dir }
            if ($isDedicated) { $extra[$loc.key] = $loc }
            continue
        }
        try { $children = $d.GetDirectories() } catch [UnauthorizedAccessException] { continue }
        foreach ($child in $children) {
            if (-not $child.Name.StartsWith('.') -and $child.Name -notin 'runs','node_modules','bin','obj') { $dirs.Push($child.FullName) }
        }
    }
    return @{ dedicated=$dedicated; working=$workingPaths; extra=$extra }
}

function Get-PrRepoTargets {
    param([switch]$IncludeDisabled, [switch]$SkipPathValidation, [switch]$IncludeDiscovered)
    $cfg = Get-PrRepoConfig
    $inventory = if ($IncludeDiscovered) { Get-PrCloneInventory $cfg }
    foreach ($e in $cfg.repositories) {
        if (-not $IncludeDisabled -and -not $e.enabled) { continue }
        if (-not $SkipPathValidation -and (Get-PrOrigin $e.repoPath)?.key -ne (Get-PrLocator ($e.prUrlPrefix+'1')).key) { throw "Wrong or missing origin for $($e.repository)" }
        [pscustomobject]$e
    }
    if ($IncludeDiscovered) {
        foreach ($key in $inventory.extra.Keys) {
            $l = $inventory.extra[$key]; $p = $inventory.dedicated[$key]
            if ($p -and $l.organization -eq $cfg.organization -and $l.project -eq $cfg.project) {
                [pscustomobject]@{ organization=$l.organization; project=$l.project; repository=$l.repository; repoPath=$p; enabled=$true; orgUrl="https://dev.azure.com/$($l.organization)" }
            }
        }
    }
}

function Resolve-PrRepoPath {
    param([Parameter(Mandatory)][string]$PrUrl,[switch]$SkipPathValidation)
    $loc = Get-PrLocator $PrUrl; if (-not $loc) { throw 'Expected an Azure Repos PR URL' }
    $cfg = Get-PrRepoConfig; $e = $cfg.byKey[$loc.key]
    if ($e -and $e.enabled -and ($SkipPathValidation -or (Get-PrOrigin $e.repoPath)?.key -eq $loc.key)) { return $e.repoPath }
    $path = (Get-PrCloneInventory $cfg).dedicated[$loc.key]
    if (-not $path) { throw "No verified dedicated PowerReview clone for '$PrUrl'." }; return $path
}

function Initialize-PrReviewClone([string]$PrUrl) {
    $loc = Get-PrLocator $PrUrl; if (-not $loc) { throw 'Invalid PR URL' }
    $cfg = Get-PrRepoConfig; $inv = Get-PrCloneInventory $cfg -Working
    $key = $loc.key; $src = $inv.working[$key]
    if ($inv.dedicated[$key] -or -not $cfg['autoPrepareLocalClones'] -or $cfg.byKey.ContainsKey($key) -or -not $src) { return $inv.dedicated[$key] }
    $dest = "$src-worktrees"; $lockPath = Join-Path (Split-Path $dest) ('.'+(Split-Path $dest -Leaf)+'.prepare-lock')
    $deadline = [DateTime]::UtcNow.AddSeconds(180)
    do {
        try { $lock = [IO.File]::Open($lockPath,'OpenOrCreate','ReadWrite','None'); break }
        catch [IO.IOException] { if ([DateTime]::UtcNow -ge $deadline) { throw }; Start-Sleep -Milliseconds 200 }
    } while ($true)
    try {
        if (Test-Path -LiteralPath $dest) { if ((Get-PrOrigin $dest)?.key -eq $key) { return $dest }; return }
        $remote = (Invoke-PrProcess git @('-C',$src,'remote','get-url','origin')).Text.Trim()
        if ((Get-PrLocator $remote -RepositoryOnly)?.key -ne $key) { throw 'Working origin changed before clone setup' }
        $stage = Join-Path (Split-Path $dest) ('.pr-prepare-'+[Guid]::NewGuid().ToString('N'))
        try {
            $r = Invoke-PrProcess git @('-c','core.longpaths=true','-c','gc.auto=0','-c','maintenance.auto=false','clone','--quiet','--reference-if-able',$src,'--dissociate','--',$remote,$stage) 180 @{GIT_TERMINAL_PROMPT='0';GCM_INTERACTIVE='never'}
            if ($r.Code -or (Get-PrOrigin $stage)?.key -ne $key) { throw 'Unable to create a verified dedicated clone' }
            for ($i=0;;$i++) {
                try { [IO.Directory]::Move($stage,$dest); break }
                catch { if ($i -ge 8 -or [IO.Directory]::Exists($dest)) { throw }; Start-Sleep -Milliseconds ([Math]::Min(2000,100*[Math]::Pow(2,$i))) }
            }
        } finally { if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Force -Recurse } }
        return $dest
    } finally { $lock.Dispose() }
}
