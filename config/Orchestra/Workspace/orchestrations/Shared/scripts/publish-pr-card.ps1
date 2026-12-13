# Positional arguments: component, trusted PR metadata JSON, optional report file, dispatch mode.
# Keep large generated reports off the command line; preserve literal editable/action references.
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
function Invoke-PrCards($Request) {
    # Parallel reviews must not race dotnet's file-app build cache. Build once per source/SDK,
    # under a cross-process lock, then execute the DLL directly. Keep build logs off protocol stdout.
    $source = Join-Path $PSScriptRoot 'PrCards.cs'
    $sdk = & dotnet --version; if ($LASTEXITCODE) { throw 'A .NET 10 or later SDK is required' }
    $version = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
    $cache = Join-Path ([IO.Path]::GetTempPath()) "Orchestra/pr-card-app/$sdk-$version"
    [void][IO.Directory]::CreateDirectory($cache)
    $ready = Join-Path $cache 'complete'; $dll = Join-Path $cache 'PrCards.dll'
    if (-not (Test-Path -LiteralPath $ready)) {
        $deadline=[datetime]::UtcNow.AddMinutes(3)
        do {
            try { $lease=[IO.File]::Open((Join-Path $cache 'build.lock'),'OpenOrCreate','ReadWrite','None'); break }
            catch [IO.IOException] { if ([datetime]::UtcNow -ge $deadline) { throw }; Start-Sleep -Milliseconds 100 }
        } while ($true)
        try {
            if (-not (Test-Path -LiteralPath $ready)) {
                $log = & dotnet build $source --nologo --verbosity quiet --configuration Release --output $cache 2>&1 | Out-String
                if ($LASTEXITCODE -or -not (Test-Path -LiteralPath $dll)) { throw "PrCards file-based build failed: $log" }
                [IO.File]::WriteAllText($ready, $version)
            }
        } finally { $lease.Dispose() }
    }
    $OutputEncoding = [Text.UTF8Encoding]::new($false); [Console]::OutputEncoding = $OutputEncoding
    ConvertTo-Json -InputObject $Request -Depth 100 -Compress | & dotnet $dll
    if ($LASTEXITCODE) { throw "PrCards exited with code $LASTEXITCODE" }
}
$component = $args[0]
if ($component -eq 'preview') {
    $preview=ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd()) -Depth 100 -AsHashtable -DateKind String
    $preview.preview=$true; Invoke-PrCards $preview; return
}
$metadata = if ($args.Count -gt 1) { [string]$args[1] } else { '' }
$reportFile = if ($args.Count -gt 2) { [string]$args[2] } else { '' }
if ($component -eq 'discovery' -and ([string]::IsNullOrWhiteSpace($metadata) -or ($args.Count -gt 3 -and $args[3] -eq 'manual'))) { return }
$request = @{kind=$component}
if ($component -ne 'flush') {
    $pr = ConvertFrom-Json -InputObject $metadata -Depth 100 -AsHashtable -DateKind String
    if ($component -eq 'health') { $request.prs = @($pr.prs) }
    else { $request.pr = $pr }
    # Manual callers can pass older minimal prData without watcher evidence.
    if ($component -eq 'discovery' -and -not $pr.Contains('eventToken')) { return }
    if ($component -eq 'discovery' -and -not $pr['repoPath'] -and $pr['canPrepareClone']) {
        try {
            . (Join-Path $PSScriptRoot 'pr-repos.ps1')
            $pr.repoPath = Initialize-PrReviewClone $pr.url
        } catch { $prepareError = $_ }
    }
}
if ($reportFile) {
    # Validate exactly what we deliver, including when offline. Old report generators emitted
    # a UI-owned status ('published'), which isn't an ActionView EntryStatus. Never send it.
    $incoming=Get-Content -LiteralPath $reportFile -Raw -Encoding utf8 | ConvertFrom-Json -Depth 100 -AsHashtable -DateKind String
    $report=@{};foreach($field in 'type','source','title','subtitle','severity','content','actions','tags'){if($incoming.Contains($field)){$report[$field]=$incoming[$field]}}
    $tmp=[IO.Path]::GetTempFileName();try {
        [IO.File]::WriteAllText($tmp,(ConvertTo-Json -InputObject $report -Depth 100 -Compress))
        $validation = & dotnet dnx ActionView.Cli --yes -- validate --file $tmp --strict | Out-String
        if ($LASTEXITCODE -ne 0) { throw "Invalid PR report: $validation" }
    } finally {[IO.File]::Delete($tmp)}
    $request.report=$report
}
Invoke-PrCards $request
if (Get-Variable prepareError -Scope Local -ErrorAction SilentlyContinue) { throw $prepareError }
if ($component -eq 'discovery' -and -not $pr['repoPath']) {
    # Before PowerReview: track the PR without guessing a clone. Mapping a clone changes
    # the watcher's routing token and automatically retries the review/comment dispatcher.
    if ($env:ORCHESTRA_CONTROL_FILE) {
        @{action='complete';status='success';reason='PR tracked; waiting for a verified dedicated clone.'} | ConvertTo-Json -Compress | Set-Content -LiteralPath $env:ORCHESTRA_CONTROL_FILE -Encoding utf8
    }
}
