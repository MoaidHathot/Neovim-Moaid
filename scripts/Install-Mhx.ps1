#Requires -Version 7.4
<#
.SYNOPSIS
    Bootstrap MHX from configured NuGet feeds, self-update, or install the native release.
.DESCRIPTION
    The proxy determines which stable MHX versions are visible. No release date,
    package version, or public NuGet source is hardcoded. Reruns update the existing
    tool without reinstalling an older seed. Run during machine setup, not shell startup.
.PARAMETER NuGetConfig
    Optional NuGet.Config for the initial SDK installation only.
.PARAMETER ToolDirectory
    Optional SDK --tool-path (defaults to the global tool installation).
.PARAMETER NativeDirectory
    Optional directory for the standalone fallback (separate from the SDK tools).
.PARAMETER NativeOnly
    Use the normal verified GitHub Release installer directly.
.PARAMETER NoRegister
    Skip PATH/profile registration, for example for an isolated --tool-path installation.
#>
[CmdletBinding()]
param(
    [string] $NuGetConfig,
    [string] $ToolDirectory,
    [string] $NativeDirectory,
    [switch] $NativeOnly,
    [switch] $NoRegister
)
$ErrorActionPreference = 'Stop'

function Confirm-MhxUpdate([int] $ExitCode, [string] $Diagnostic) {
    if ($ExitCode -ne 0) { throw "mhx update failed (exit $ExitCode)." }
    $handoff = [regex]::Match($Diagnostic, '(?m)^Updating the \.NET tool after this process exits\.[^\r\n]*final status: ([^\r\n]+)')
    if ($handoff.Success) {
        # Parent exit 0 means "queued". The helper reports the actual SDK result.
        $path = $handoff.Groups[1].Value
        if (-not [IO.Path]::IsPathFullyQualified($path) -or [IO.Path]::GetFileName($path) -cne 'status.json') {
            throw 'Unrecognized MHX update status path.'
        }
        $status = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($status.state -cne 'completed' -or $status.exitCode -ne 0) { throw 'The MHX update helper did not complete successfully.' }
    } elseif ($Diagnostic -notmatch '(?m)^MHX \d+\.\d+\.\d+ is up to date \(latest stable:') {
        throw 'Could not confirm the result of mhx update.'
    }
}

function Invoke-MhxBootstrapCommand([string] $File, [string[]] $Arguments, [switch] $NoRegister) {
    $start = [Diagnostics.ProcessStartInfo]::new($File)
    $start.UseShellExecute = $false
    $start.RedirectStandardError = $true
    $start.RedirectStandardInput = $true
    # Resolve NuGet.Config from the trusted dotfiles checkout, not the caller's project.
    $start.WorkingDirectory = $PSScriptRoot
    if ($NoRegister) { $start.Environment['DOTNET_ADD_GLOBAL_TOOLS_TO_PATH'] = 'false' }
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $diagnostic = $process.StandardError.ReadToEndAsync()
        $process.StandardInput.Close()
        if (-not $process.WaitForExit(330000)) {
            $process.Kill($true)
            $process.WaitForExit()
            throw "$([IO.Path]::GetFileName($File)) $($Arguments[0]) timed out."
        }
        # The post-exit helper inherits stderr. EOF means it has closed its
        # stream; read its status record only then. Bound both waits.
        $message = $diagnostic.WaitAsync([TimeSpan]::FromMinutes(4)).GetAwaiter().GetResult()
        if ($message) { [Console]::Error.Write($message) }
        return [pscustomobject]@{ ExitCode=$process.ExitCode; Diagnostic=$message }
    } finally { $process.Dispose() }
}

function Update-MhxSeed([string] $Shim, [switch] $NoRegister) {
    $result = Invoke-MhxBootstrapCommand $Shim @('update') -NoRegister:$NoRegister
    Confirm-MhxUpdate $result.ExitCode $result.Diagnostic
}

function Install-DotfilesMhx {
    [CmdletBinding()]
    param([string] $NuGetConfig, [string] $ToolDirectory, [string] $NativeDirectory, [switch] $NativeOnly, [switch] $NoRegister)
    # The bootstrap (including the vendored helper) explicitly checks native exit codes.
    $PSNativeCommandUseErrorActionPreference = $false
    $globalTool = -not $ToolDirectory
    $homeDir = [Environment]::GetFolderPath('UserProfile')
    if ($globalTool) {
        $cliHome = if ($env:DOTNET_CLI_HOME) { $env:DOTNET_CLI_HOME } else { $homeDir }
        $ToolDirectory = Join-Path $cliHome '.dotnet/tools'
    }
    if (-not $NativeDirectory) {
        $NativeDirectory = if ($IsWindows) { Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'MHX/bin' }
                           else { Join-Path $homeDir '.local/share/mhx/bin' }
    }
    $cwd = (Get-Location).ProviderPath
    $toolBin = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($ToolDirectory, $cwd))
    $nativeBin = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($NativeDirectory, $cwd))
    if ($toolBin -eq $nativeBin) { throw 'ToolDirectory and NativeDirectory must be separate; never overwrite an SDK shim with a standalone binary.' }
    if ($NuGetConfig) { $NuGetConfig = [IO.Path]::GetFullPath($NuGetConfig, $cwd) }
    $exe = if ($IsWindows) { 'mhx.exe' } else { 'mhx' }
    $shim = Join-Path $toolBin $exe
    $bin = $null
    if (-not $NativeOnly) {
        try {
            if (-not (Test-Path -LiteralPath $shim -PathType Leaf)) {
                $dotnet = (Get-Command dotnet -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
                $install = @('tool', 'install', 'MHX')
                if ($globalTool) { $install += '--global' } else { $install += @('--tool-path', $toolBin) }
                if ($NuGetConfig) { $install += @('--configfile', $NuGetConfig) }
                $result = Invoke-MhxBootstrapCommand $dotnet $install -NoRegister:$NoRegister
                if ($result.ExitCode -ne 0) { throw "NuGet tool installation failed (exit $($result.ExitCode))." }
            }
            if (-not (Test-Path -LiteralPath (Join-Path $toolBin '.store/mhx') -PathType Container)) {
                throw 'The existing command is not an SDK-managed MHX installation.'
            }
            Update-MhxSeed $shim -NoRegister:$NoRegister  # Use the seed shim even if a native copy is first on PATH.
            $installed = & $shim --mhx-version
            if ($LASTEXITCODE -ne 0 -or $installed -notmatch '^\d+\.\d+\.\d+$') { throw 'Updated .NET tool failed its version check.' }
            $bin = $toolBin
        } catch {
            Write-Warning "NuGet bootstrap: $($_.Exception.Message) Trying the verified Native AOT release."
        }
    }
    if (-not $bin) {
        if (Test-Path -LiteralPath (Join-Path $nativeBin '.store') -PathType Container) {
            throw 'Refusing to install the native binary in an SDK-managed tool directory.'
        }
        & (Join-Path $PSScriptRoot 'vendor/mhx/Install-Mhx.ps1') -Method native -InstallDirectory $nativeBin -NoRegister
        $bin = $nativeBin
        $installed = & (Join-Path $bin $exe) --mhx-version
        if ($LASTEXITCODE -ne 0 -or $installed -notmatch '^\d+\.\d+\.\d+$') { throw 'Native MHX installation failed its version check.' }
    }
    if (-not $NoRegister) {
        if ($IsWindows) {
            & (Join-Path $PSScriptRoot 'vendor/mhx/Register-Mhx.ps1') -BinDirectory $bin
        } else {
            $env:PATH = (@($bin) + @($env:PATH -split ':' | Where-Object { $_ -and $_ -cne $bin })) -join ':'
            Write-Host "Include $bin in the PATH of new terminals and MCP hosts."
        }
    }
    Write-Host "MHX $installed ready: $(Join-Path $bin $exe)"
}

if ($MyInvocation.InvocationName -ne '.') { Install-DotfilesMhx @PSBoundParameters }
