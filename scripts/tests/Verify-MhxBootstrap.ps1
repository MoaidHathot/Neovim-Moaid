#Requires -Version 7.4
<#
.SYNOPSIS
    Online integration check: supply an older, trusted MHX .nupkg as the only
    proxy seed. Uses temporary tool paths/caches and never registers either bin.
#>
[CmdletBinding()]
param([Parameter(Mandatory)] [string] $SeedPackage)
$ErrorActionPreference = 'Stop'
$seed = Get-Item -LiteralPath $SeedPackage
if ($seed.Name -notmatch '^mhx\.(\d+\.\d+\.\d+)\.nupkg$') { throw 'Expected an MHX.<version>.nupkg seed.' }
$seedVersion = [version]$Matches[1]
$installer = Join-Path $PSScriptRoot '../Install-Mhx.ps1'
$temp = [IO.Directory]::CreateTempSubdirectory('mhx-dotfiles-test-').FullName
$exe = if ($IsWindows) { 'mhx.exe' } else { 'mhx' }
$tools = Join-Path $temp 'sdk tools'
$native = Join-Path $temp 'native bin'
$argsForInstall = @{ ToolDirectory=$tools; NativeDirectory=$native; NoRegister=$true }
$environment = @{
    DOTNET_CLI_HOME = (Join-Path $temp 'sdk'); NUGET_PACKAGES = (Join-Path $temp 'packages')
    NUGET_HTTP_CACHE_PATH = (Join-Path $temp 'http'); DOTNET_ADD_GLOBAL_TOOLS_TO_PATH = '0'
    DOTNET_GENERATE_ASPNET_CERTIFICATE = 'false'; DOTNET_CLI_TELEMETRY_OPTOUT = '1'; DOTNET_NOLOGO = '1'
}
$saved = @{}
try {
    foreach ($name in $environment.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $environment[$name])
    }
    $feed = [IO.Directory]::CreateDirectory((Join-Path $temp 'proxy snapshot')).FullName
    $config = Join-Path $temp 'NuGet.Config'
    [IO.File]::WriteAllText($config, "<configuration><packageSources><clear/><add key=`"proxy`" value=`"$([Security.SecurityElement]::Escape($feed))`"/></packageSources></configuration>")
    Copy-Item -LiteralPath $seed.FullName -Destination $feed

    & $installer @argsForInstall -NuGetConfig $config
    $tool = Join-Path $tools $exe
    $current = [version](& $tool --mhx-version)
    if ($current -le $seedVersion -or (Test-Path -LiteralPath $native)) { throw 'Expected the isolated seed tool to self-update without a native download.' }
    Write-Host "PASS seed-only feed $seedVersion -> self-updated .NET tool $current"

    Remove-Item -LiteralPath (Join-Path $feed $seed.Name)
    & $installer @argsForInstall -NuGetConfig $config
    if (([version](& $tool --mhx-version)) -ne $current -or (Test-Path -LiteralPath $native)) { throw 'A rerun with an existing tool must not depend on the seed feed.' }
    Write-Host 'PASS rerun with a now-empty seed feed'

    $empty = Join-Path $temp 'empty tool directory'
    & $installer -ToolDirectory $empty -NativeDirectory $native -NoRegister -NuGetConfig $config
    if (([version](& (Join-Path $native $exe) --mhx-version)) -ne $current) { throw 'Native fallback after a failed NuGet install did not succeed.' }
    Write-Host 'PASS failed seed install -> verified native release'

    # Exercise the other failure branch: the global shim exits 0, but its
    # post-exit helper reports a failed SDK update. The existing tool must survive.
    . $installer
    $failedStatus = Join-Path $temp 'status.json'
    [IO.File]::WriteAllText($failedStatus, '{"state":"failed","exitCode":1}')
    function Update-MhxSeed([string] $Shim, [switch] $NoRegister) {
        Confirm-MhxUpdate 0 "Updating the .NET tool after this process exits. Progress follows; final status: $failedStatus"
    }
    $fallback = Join-Path $temp 'handoff fallback'
    Install-DotfilesMhx -ToolDirectory $tools -NativeDirectory $fallback -NoRegister -NuGetConfig $config
    if (([version](& (Join-Path $fallback $exe) --mhx-version)) -ne $current -or ([version](& $tool --mhx-version)) -ne $current) { throw 'A failed helper was treated as a successful update or the seed was overwritten.' }
    Write-Host 'PASS failed update handoff -> native fallback without overwriting SDK shim'

    $refused = $false
    try { Install-DotfilesMhx -NativeOnly -ToolDirectory $empty -NativeDirectory $tools -NoRegister }
    catch { if ($_.Exception.Message -notlike '*SDK-managed tool directory*') { throw }; $refused = $true }
    if (-not $refused) { throw 'Native installation was allowed in an SDK-owned directory.' }
    Write-Host 'PASS native installer refuses an SDK-owned destination'
} finally {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Remove-Item -LiteralPath $temp -Force -Recurse
}
