# Replay recovers incomplete cache entries. Raindrop still requires text before synthesis.
param(
    [Parameter(Mandatory)][string]$Url,
    [Parameter(Mandatory)][string]$RunId,
    [ValidateSet('generic','session','recipe')][string]$Profile = 'generic'
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$profileArgs = switch ($Profile) {
    generic { '--frame-strategy','interval','--frames-per-minute','1','--max-ai-frames','12' }
    session { '--preset','lecture','--ocr','--vision','--max-ai-frames','60' }
    recipe { '--frame-strategy','scene','--ocr','--vision','--max-ai-frames','80' }
}
$log = [IO.Path]::GetTempFileName()
try {
    $argsList = @('dnx','Zakira.Replay@0.17.4','--yes','--','analyze',$Url) + $profileArgs + @(
        '--cache','--stt','--llm-provider','local-whisper','--allow-media-download','--output-format','json','--correlation-id',$RunId)
    $lines = & dotnet @argsList 2>$log
    if ($LASTEXITCODE -ne 0) {
        throw "Zakira.Replay analyze failed (exit ${LASTEXITCODE}): $([IO.File]::ReadAllText($log).Trim())"
    }

    $result = ($lines -join "`n") | ConvertFrom-Json -AsHashtable -Depth 100
    $path = $result['transcriptPath']
    if ($path -and ![IO.Path]::IsPathRooted($path)) { $path = Join-Path $result.artifactDirectory $path }
    # The same run directory can still contain a transcript.md from a different attempt.
    # Only the returned path belongs to this analysis.
    if (!$path -or ![IO.File]::Exists($path) -or [string]::IsNullOrWhiteSpace([IO.File]::ReadAllText($path))) {
        $codes = @($result.warnings | ForEach-Object code) -join ', '
        throw "Replay produced no usable transcript after captions and local STT: $($result.artifactDirectory); warnings: $codes"
    }
    $result.transcriptPath = $path
    ConvertTo-Json -InputObject $result -Depth 100 -Compress
} finally {
    Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
}
