# Set-Alias moaid nvim
Set-Alias lg lazygit

# A native command receives the literal `--` separator PowerShell consumes for functions.
Set-Alias dnxx (Join-Path $PSScriptRoot 'dnxx.cmd')

function pp
{
	[CmdletBinding()]
	param (
		[Parameter(Position = 0)]
		[string]$Path,

		[Alias('c', 'config-file')]
		[string]$ConfigFile
	)

	# If no path given, use current directory
	if (-not $Path) {
		$Path = Get-Location
	}

	# If path is a directory, look for main.md inside it
	if (Test-Path -Path $Path -PathType Container) {
		$slidePath = Join-Path $Path 'main.md'
	}
	else {
		# Path is a file — use it directly as the slide
		$slidePath = $Path
	}

	# Auto-detect config.yaml next to the slide file if not explicitly provided
	if (-not $ConfigFile) {
		$slideDir = Split-Path $slidePath -Parent
		$autoConfig = Join-Path $slideDir 'config.yaml'
		if (Test-Path $autoConfig -PathType Leaf) {
			$ConfigFile = $autoConfig
		}
	}

	$args_ = @($slidePath)
	if ($ConfigFile) {
		$args_ += '--config-file'
		$args_ += $ConfigFile
	}

	presenterm @args_
}
set-Alias Copy-Path Copy-Location
set-Alias ccp Copy-Location
set-Alias ccd Copy-Location
# Set-Alias .. cd..

function ..
{
	[CmdletBinding()]
	param
	( 
		[int]$times = 1
	)

	for ($i = 0; $i -lt $times; $i++)
	{
		Set-Location ..
	}
}

function Get-LocalAppData
{
	return ([System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData))
}

function Start-Glaze
{
	# `glazewm` on PATH is the console-subsystem CLI shim, so calling it directly
	# blocks the current tab for as long as the WM runs. Start-Process hands it its
	# own (hidden) console and returns immediately.
	$glazeConfigPath = "$env:Moaid_Config_Path/config/glazewm/glazewm_config.yaml"
	Start-Process -FilePath 'glazewm.exe' -WindowStyle Hidden `
		-ArgumentList @('start', "--config=$glazeConfigPath")
}

function Start-Zebar
{
	$zebarConfigPath = "$env:Moaid_Config_Path/config/zebar"
	# zebar.exe is a GUI-subsystem app that calls AttachConsole(ATTACH_PARENT_PROCESS),
	# so launching it directly binds it to the calling terminal: closing that terminal
	# sends CTRL_CLOSE_EVENT and kills Zebar. `Start-Process zebar` is not enough --
	# pwsh would still be the parent it attaches to. The `cmd /c start` wrapper exits
	# immediately, orphaning zebar.exe so there is no parent console left to attach to.
	Start-Process -FilePath 'cmd.exe' -WindowStyle Hidden -ArgumentList @(
		'/c', 'start', '""', 'zebar.exe', 'startup', "--config-dir=$zebarConfigPath"
	)
}

function Stop-Zebar
{
	Get-Process | Where-Object { $_.ProcessName -eq "zebar" } | Foreach-Object { Stop-Process -id $_.id -Force }
}

function Restart-Zebar($overrideConfigs = $true)
{
	Stop-Zebar
	# Wait for the old instance to actually die: `zebar startup` no-ops when it
	# detects a running instance, so starting too early silently does nothing.
	$deadline = (Get-Date).AddSeconds(2)
	while ((Get-Process -Name zebar -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
		Start-Sleep -Milliseconds 50
	}
	Start-Zebar
}

function Update-Path
{
	$env:Path = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path","User") 
}

function Select-HistoryCommand
{
	# Picks a command from PSReadLine's saved history via fzf.
	#
	# Implementation notes:
	# - Uses temp files + `cmd /c` redirection because piping directly into
	#   `fzf` from a PSReadLine key handler was unreliable in our setup.
	# - Skips `--height` on purpose: fzf rejects it when stdin/stdout are
	#   redirected ("--height option is currently not supported on this
	#   platform"), causing a silent exit and a blank picker.
	param (
		[string]$Query
	)

	if (-not (Get-Command fzf -ErrorAction SilentlyContinue)) {
		return $null
	}

	$historyPath = (Get-PSReadLineOption).HistorySavePath
	if (-not (Test-Path -LiteralPath $historyPath)) {
		return $null
	}

	$lines = [System.IO.File]::ReadAllLines($historyPath)
	$history = [System.Collections.Generic.List[string]]::new()
	$seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
	for ($i = $lines.Length - 1; $i -ge 0; $i--) {
		$line = $lines[$i]
		if (-not [string]::IsNullOrWhiteSpace($line) -and $seen.Add($line)) {
			$history.Add($line)
		}
	}

	if ($history.Count -eq 0) {
		return $null
	}

	$tempIn = [System.IO.Path]::GetTempFileName()
	$tempOut = [System.IO.Path]::GetTempFileName()
	try {
		$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
		[System.IO.File]::WriteAllLines($tempIn, $history, $utf8NoBom)

		$queryPart = ''
		if (-not [string]::IsNullOrEmpty($Query)) {
			$escaped = $Query -replace '"', '\"'
			$queryPart = " --query=`"$escaped`""
		}

		$cmdLine = "fzf --layout=reverse --border --no-sort$queryPart < `"$tempIn`" > `"$tempOut`""
		& cmd /c $cmdLine | Out-Null

		if (Test-Path -LiteralPath $tempOut) {
			$selection = [System.IO.File]::ReadAllText($tempOut).TrimEnd("`r", "`n")
			if ($selection) {
				return $selection
			}
		}

		return $null
	}
	finally {
		Remove-Item -LiteralPath $tempIn, $tempOut -ErrorAction SilentlyContinue
	}
}

function Set-HistoryCommandLine
{
	# PSReadLine key-handler entry point: opens the history picker and
	# replaces the current input line with the selected command.
	$currentLine = $null
	$cursor = $null
	[Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$currentLine, [ref]$cursor)

	$command = Select-HistoryCommand -Query $currentLine

	[Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt()

	if ($command) {
		[Microsoft.PowerShell.PSConsoleReadLine]::RevertLine()
		[Microsoft.PowerShell.PSConsoleReadLine]::Insert($command)
	}
}

# Path to the cached carapace completion init script. Kept in LOCALAPPDATA
# (not TEMP) so Windows Storage Sense / Disk Cleanup never wipes it -- a wiped
# cache forces a ~750ms regeneration on the next new shell (the intermittent
# "Loading personal and system profiles took ..." slow tab).
function Get-CarapaceCachePath
{
	return Join-Path $env:LOCALAPPDATA 'carapace\init.ps1'
}

function Update-CarapaceCache
{
	# Regenerates the cached carapace init script. Call this after carapace is
	# upgraded (the winget DSC config does it automatically on `winget configure`),
	# or any time completions look stale. The profile also self-heals: if the
	# cache file is missing on startup it is generated once.
	[CmdletBinding()]
	param()

	if (-not (Get-Command carapace -ErrorAction SilentlyContinue)) {
		Write-Host "carapace not found on PATH; cannot build completion cache." -ForegroundColor Red
		return
	}

	$cachePath = Get-CarapaceCachePath
	$cacheDir = Split-Path $cachePath -Parent
	if (-not (Test-Path $cacheDir)) {
		New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
	}

	carapace _carapace | Out-String | Set-Content -LiteralPath $cachePath
	Write-Host "carapace cache written to: $cachePath" -ForegroundColor Green
}

if ($host.Name -eq 'ConsoleHost')
{
	Set-PSReadLineOption -EditMode Windows
	Set-PSReadLineOption -PredictionViewStyle ListView
	Set-PSReadLineOption -PredictionSource HistoryAndPlugin

	Set-PSReadLineOption -Colors @{ "Selection" = "`e[7m" }
	Set-PSReadlineKeyHandler -Key Tab -Function MenuComplete
	Set-PSReadLineKeyHandler -Key Ctrl+r -ScriptBlock { Set-HistoryCommandLine }

	# Fast path: if the cache exists, just load it -- no per-startup staleness
	# check (the old Get-Command + two Get-Item calls cost ~100ms every shell).
	# Freshness is handled out-of-band by Update-CarapaceCache (manual or via the
	# winget DSC config). If the cache is missing, generate it once here.
	# NOTE: this dot-source is intentionally synchronous. Deferring it via an
	# OnIdle engine event was tried and rejected: event actions run in a child
	# job scope, so carapace's Register-ArgumentCompleter calls never reach the
	# session, breaking Tab completion.
	$carapaceCache = Get-CarapaceCachePath
	if (-not (Test-Path -LiteralPath $carapaceCache)) {
		Update-CarapaceCache
	}
	if (Test-Path -LiteralPath $carapaceCache) {
		. $carapaceCache
	}
}

function Show-Jwt($jwt)
{
	$jwt | jq -R 'split(".") | .[0],.[1] | @base64d | fromjson'
}

function fzfc
{
	[CmdletBinding()]
	param (
		[Parameter(ValueFromPipeline)]
		$text
	)

	if ($text)
	{
		$text | fzf --preview 'bat --style=numbers --color=always {}' --preview-window '~3'
		return
	}

	fzf --preview 'bat --style=numbers --color=always {}' --preview-window '~3'
}

function Open-FileSearch
{
	$selectedFile = fzfc
	moaid $selectedFile
} 

function New-Notification($title, $descritpion)
{
	New-BurntToastNotification -Text $title, $descritpion
}

function Copy-Location
{
	Get-Location | Set-Clipboard
}

function Copy-FileContent
{
	[CmdletBinding()]
	param (
		[Parameter(ValueFromPipeline)]
		$path
	)

	if ($path -and (Test-Path -Path $path -PathType Leaf))
	{
		Get-Content -Path $path | Set-Clipboard
		return
	}

	Write-Host "Please provide a valid file path." -ForegroundColor Red
}

function Copy-FilePath
{
	[CmdletBinding()]
	param (
		[Parameter(Position = 0, ValueFromPipeline)]
		[string]$Path,

		# Picker scope: by default only files in the current directory are listed.
		# Use -Recurse (or the cfpr wrapper) to list every file under it.
		[switch]$Recurse
	)

	# No argument -> fuzzy-pick a file, like fzfc / Open-FileSearch.
	if (-not $Path) {
		if (-not (Get-Command fzf -ErrorAction SilentlyContinue)) {
			Write-Host "Please provide a file path (fzf not found for picker)." -ForegroundColor Red
			return
		}

		# Build the file source as paths relative to the current directory so files
		# in THIS folder read as bare names instead of being buried in subdir paths.
		# Prefer fd (relative output, honours .gitignore, very fast); fall back to
		# Get-ChildItem -Name (also relative, and far faster than Resolve-Path).
		if (Get-Command fd -ErrorAction SilentlyContinue) {
			$fdArgs = [System.Collections.Generic.List[string]]@('--type', 'f', '--hidden', '--exclude', '.git', '--color', 'never')
			if (-not $Recurse) { $fdArgs.Add('--max-depth'); $fdArgs.Add('1') }
			$source = { fd @fdArgs }
		} else {
			$gciArgs = @{ File = $true; Name = $true }
			if ($Recurse) { $gciArgs['Recurse'] = $true }
			$source = { Get-ChildItem @gciArgs }
		}

		# Stream straight into fzf so the picker opens instantly and fills live
		# (this is why bare fzf/fzfc feel fast: no collect-then-launch, no sort).
		# For the small default (current-dir) list we can afford to group current-dir
		# files first; for -Recurse we skip the sort to keep it streaming and fast.
		if ($Recurse) {
			$Path = & $source |
				fzf --no-sort --preview 'bat --style=numbers --color=always {}' --preview-window '~3'
		} else {
			$Path = & $source |
				Sort-Object { ($_ -split '[\\/]').Count }, { $_ } |
				fzf --no-sort --preview 'bat --style=numbers --color=always {}' --preview-window '~3'
		}
		if (-not $Path) { return }   # user cancelled
	}

	$resolved = Resolve-Path -LiteralPath $Path -ErrorAction SilentlyContinue
	if (-not $resolved) {
		Write-Host "Path not found: $Path" -ForegroundColor Red
		return
	}

	$resolved.Path | Set-Clipboard
	Write-Host "Copied: $($resolved.Path)" -ForegroundColor Green
}
set-Alias cfp Copy-FilePath

function Copy-FilePathRecurse
{
	# Recursive variant: lists every file under the current directory.
	[CmdletBinding()]
	param (
		[Parameter(Position = 0, ValueFromPipeline)]
		[string]$Path
	)

	Copy-FilePath -Path $Path -Recurse
}
set-Alias cfpr Copy-FilePathRecurse

function Show-IL
{
	[CmdletBinding()]
	param (
		[Parameter(ValueFromPipeline)]
		$path
	)

	if ($path)
	{
		IlSpycmd $path | Bat --language C#
		return
	}
}

function Get-ProjectDll {

	$path = Get-Location

	$projectName = Split-Path -Leaf $Path
	$binPath = Join-Path -Path $Path -ChildPath "bin"

	if (-not (Test-Path -Path $binPath -PathType Container)) {
		return
	}

	$debugPath = Join-Path -Path $binPath -ChildPath "Debug"
	$releasePath = Join-Path -Path $binPath -ChildPath "Release"

	if (Test-Path -Path $debugPath -PathType Container) {
		return Get-ChildItem -Path $debugPath -Recurse -Include "$projectName.dll"
	}

	if (Test-Path -Path $releasePath -PathType Container) {
		return Get-ChildItem -Path $releasePath -Recurse -Include "$projectName.dll"
	}
}

set-alias ilspyprev "$env:USERPROFILE\Downloads\ILSpy_binaries_9.0.0.7833-preview3-x64\ILSpy.exe"

function Decompile {
    param (
        [Parameter(ValueFromPipeline = $true)]
        [string]$Path,
		[string]$langVer = $null
    )

	if (-not $path -or -not (Test-Path -Path $Path)) {
		$path = Get-ProjectDll
		Write-Host "Extracted path: $path" -ForegroundColor Green
	}

	Write-Host "Language version: $langVer" -ForegroundColor Green

	if ((Test-Path -Path $path) -and (Test-Path -Path $Path -PathType Leaf) -and ($Path -match '\.(dll|exe)$')) {
		if($null -eq $langVer -or $langVer -lt 1) {
			IlSpycmd $Path | Bat --language C#
			return
		}

		Write-Host "Decompiling $Path with language version $langVer" -ForegroundColor Green
		(IlSpycmd $Path -lv $langVer) | Bat --language C#
		return
	}
}

function Show-ILSpy {
    param (
        [Parameter(ValueFromPipeline = $true)]
        [string]$Path
    )

	if (-not (Test-Path -Path $Path)) {
		$path = Get-ProjectDll
	}

	# ILSpy (Get-ProjectDll)
	& ILSpyPrev (Get-ProjectDll)
}

function Remove-Shada
{
	$localData  = Get-LocalAppData
	$shadaPath = "$localData/nvim-data/shada/"
	Remove-Item $shadaPath -Recurse
}

function Remove-NvimLspLog
{
	$localData  = Get-LocalAppData
	$nvimDataPath = "$localData/nvim-data/lsp.log"
	Remove-Item $nvimDataPath
}


function Remove-NvimData
{
	$localData  = Get-LocalAppData
	$nvimDataPath = "$localData/nvim-data/"
	Remove-Item $nvimDataPath -Recurse
}

function moaid2 {
    $env:XDG_CONFIG_HOME = "P:\Github\Neovim-Moaid\configurations/../config2/"
    nvim @args
    $env:XDG_CONFIG_HOME = "P:\Github\Neovim-Moaid\configurations/../config/"
}

function Set-TerminalTitle
{
	param (
		[string]$Title
	)
	$Host.UI.RawUI.WindowTitle = $Title
}

function Set-TerminalTitleFast
{
	param (
		[string]$Title
	)
	# Set title asynchronously using ANSI escape sequence (non-blocking write)
	[Console]::Write("`e]0;$Title`a")
}

function moaid
{
	$dirName = Split-Path -Leaf (Get-Location)
	
	# Set title asynchronously using ANSI escape sequence (non-blocking write)
	# Set-TerminalTitle "nvim: $dirName"
	[Console]::Write("`e]0;nvim: $dirName`a")
	
	nvim @args

	# Fix Windows Terminal not clearing Neovim content on exit.
	# ConPTY doesn't reliably restore the main screen buffer when leaving
	# the alternate buffer. This runs *after* nvim exits (even on crash),
	# ensuring the terminal is restored. (neovim#30175, terminal#17874)
	[Console]::Write("`e[?1049l`e[?25h`e[0m")
}

function Invoke-FromDirectory
{
	[CmdletBinding()]
	param (
		[string]$Directory,
		
		[Parameter(Mandatory = $true, ValueFromRemainingArguments = $true)]
		[string[]]$Command
	)

	if (-not $Directory) {
		$Directory = Split-Path -Parent $MyInvocation.PSCommandPath
	}

	Push-Location $Directory
	try {
		Invoke-Expression ($Command -join ' ')
	}
	finally {
		Pop-Location
	}
}

function Save-TerminalSettings {
    <#
    .SYNOPSIS
    Saves current Windows Terminal settings to the dotfiles repository.
    .DESCRIPTION
    Copies the current Windows Terminal Preview settings.json to your dotfiles repo,
    allowing you to commit and push the changes.
    #>
    $sourcePath = "$env:LOCALAPPDATA\Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json"
    $targetPath = "$env:Moaid_Config_Path\config\windows-terminal\settings.json"

    if (!(Test-Path $sourcePath)) {
        Write-Error "Windows Terminal settings not found at: $sourcePath"
        return
    }

    Copy-Item $sourcePath $targetPath -Force
    Write-Host "Windows Terminal settings saved to: $targetPath" -ForegroundColor Green
    Write-Host "Don't forget to commit and push your changes!" -ForegroundColor Yellow
}

function Apply-TerminalSettings {
    $sourcePath = "$env:Moaid_Config_Path\config\windows-terminal\settings.json"
    $targetPath = "$env:LOCALAPPDATA\Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json"

    if (!(Test-Path $sourcePath)) {
        Write-Error "Dotfiles settings not found at: $sourcePath"
        return
    }

    Copy-Item $sourcePath $targetPath -Force
    Write-Host "Windows Terminal settings applied from: $sourcePath" -ForegroundColor Green
}

function Set-TabState
{
	[CmdletBinding()]
	param (
		[string]$Title,
		[ValidateRange(0, 4)]
		[int]$State = 0,
		[ValidateRange(0, 100)]
		[int]$Percent = 0
	)

	$e = [char]27
	$out = ""
	if ($PSBoundParameters.ContainsKey('Title')) {
		$out += "$e]0;$Title$e\"
	}
	$out += "$e]9;4;$State;$Percent$e\"
	[Console]::Write($out)
}

function mkcd
{
	param (
		[Parameter(Mandatory = $true)]
		[string]$Path
	)

	mkdir $Path
	Set-Location $Path
}

function LocalLaya {
	$env:LAYA_MODEL = 'multilingual'
	$env:LAYA_SIDECAR = '1'
    & node 'W:\Github\LocalLaya\ask.mjs' @args
}

# Invoke-Expression (&starship init powershell)

# Invoke-Expression (& { (zoxide init powershell | Out-String) })
