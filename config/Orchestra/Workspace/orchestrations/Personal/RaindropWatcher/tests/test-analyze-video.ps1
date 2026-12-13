$ErrorActionPreference = 'Stop'
$analyzer = Join-Path $PSScriptRoot '../tools/scripts/analyze-video.ps1'
$dir = [IO.Directory]::CreateTempSubdirectory('replay-transcript-test-')
$calls = [Collections.Generic.List[object]]::new()
$fixture = @{ path = 'speech.md'; reused = $false; exitCode = 0 }
function dotnet {
    $calls.Add($args.Clone())
    $global:LASTEXITCODE = $fixture.exitCode
    if ($fixture.exitCode) { Write-Error 'YouTube served a bot check. Update Replay''s portable yt-dlp.' -ErrorAction Continue; return }
    @{ runId='fixture'; artifactDirectory=$dir.FullName; reused=$fixture.reused; transcriptPath=$fixture.path; warnings=@(@{code='STT_EMPTY_TRANSCRIPT'}) } | ConvertTo-Json -Compress
}
try {
    $url = 'https://www.youtube.com/watch?v=example&t=12s'
    $actual = Join-Path $dir.FullName 'speech.md'
    [IO.File]::WriteAllText($actual, '[00:00] Actual speech.')
    foreach ($profile in 'generic','session','recipe') {
        $calls.Clear()
        $fixture.reused = $profile -ne 'generic'
        $payload = & $analyzer $url fixture $profile | ConvertFrom-Json
        if ($calls.Count -ne 1 -or $calls[0] -contains '--force' -or $payload.transcriptPath -ne $actual) { throw 'Valid transcript was lost or retried' }
        $argv = $calls[0] -join '|'
        if ($argv -notlike 'dnx|Zakira.Replay@0.17.4|--yes|--|analyze|*' -or $calls[0] -notcontains $url -or $argv -notlike '*|--cache|--stt|--llm-provider|local-whisper|--allow-media-download|*') { throw "Unexpected invocation: $argv" }
        if ($profile -ne 'generic' -and ($calls[0] -notcontains '--ocr' -or $calls[0] -notcontains '--vision')) { throw "Missing $profile analysis flags" }
    }

    # Replay can complete best effort without a transcript, even with an old file on disk.
    [IO.File]::WriteAllText((Join-Path $dir.FullName 'transcript.md'), 'Stale transcript from another attempt.')
    [IO.File]::WriteAllText($actual, " `r`n`t")
    foreach ($path in @('speech.md','missing.md',$null)) {
        $calls.Clear()
        $fixture.path = $path
        $errorText = ''
        try { $null = & $analyzer $url fixture generic } catch { $errorText = $_.Exception.Message }
        if ($calls.Count -ne 1 -or $errorText -notlike '*no usable transcript*STT_EMPTY_TRANSCRIPT*') { throw "Unusable transcript reached synthesis or was retried: '$path'" }
    }

    $fixture.exitCode = 1
    $errorText = ''
    try { $null = & $analyzer $url fixture generic } catch { $errorText = $_.Exception.Message }
    if ($errorText -notlike '*exit 1*bot check*') { throw 'Lost Replay failure diagnosis' }
    'PASS: captions/local Whisper flags, one cached call per profile, declared transcript required, Replay diagnostics preserved.'
} finally {
    Remove-Item -LiteralPath $dir.FullName -Recurse -Force
}
