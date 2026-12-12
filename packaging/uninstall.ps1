#requires -Version 5.1
[CmdletBinding()]
param([string]$InstallRoot)

$ErrorActionPreference = 'Stop'

function Remove-ManagedPath {
    param([string]$PathValue, [string]$Directory)

    $managed = $Directory.TrimEnd([char[]]'\/')
    return ($PathValue -split ';' | Where-Object {
        $entry = [Environment]::ExpandEnvironmentVariables($_.Trim().Trim('"')).TrimEnd([char[]]'\/')
        $entry -ine $managed
    }) -join ';'
}

if ($env:OS -ne 'Windows_NT') {
    throw 'The Omnix PowerShell uninstaller requires Windows.'
}
if (-not $InstallRoot) {
    $InstallRoot = Join-Path $env:LOCALAPPDATA 'Omnix CLI'
}
$InstallRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InstallRoot)
$bin = Join-Path $InstallRoot 'bin'
$launcher = Join-Path $bin 'omnix.cmd'
$runtimes = Join-Path $InstallRoot 'runtimes'

foreach ($directory in @($InstallRoot, $bin, $runtimes)) {
    if (Test-Path -LiteralPath $directory) {
        $item = Get-Item -LiteralPath $directory -Force
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Expected a regular Omnix install directory at '$directory'."
        }
    }
}

$activeId = $null
if (Test-Path -LiteralPath $launcher) {
    $item = Get-Item -LiteralPath $launcher -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected a regular Omnix launcher at '$launcher'."
    }
    $signature = [regex]::Match(
        (Get-Content -LiteralPath $launcher -Raw),
        '(?im)^"%~dp0\.\.\\runtimes\\([0-9a-f]{32})\\omnix\.exe" %\*\r?$'
    )
    if (-not $signature.Success) {
        throw "The launcher at '$launcher' is not managed by the Omnix installer."
    }
    $activeId = $signature.Groups[1].Value
}

$owned = @()
if (Test-Path -LiteralPath $runtimes) {
    $owned = @(Get-ChildItem -LiteralPath $runtimes -Directory | Where-Object {
        $_.Name -match '^[0-9a-f]{32}$' -and
        -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        ($_.Name -eq $activeId -or (
            (Test-Path -LiteralPath (Join-Path $_.FullName 'omnix.exe') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $_.FullName 'venv\pyvenv.cfg') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $_.FullName 'SHA256SUMS') -PathType Leaf)
        ))
    })
}
if (-not $activeId -and $owned.Count -eq 0) {
    Write-Output 'Omnix is already uninstalled.'
    return
}

$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$remainingPath = Remove-ManagedPath $userPath $bin
if ($userPath -cne $remainingPath) {
    [Environment]::SetEnvironmentVariable('Path', $remainingPath, 'User')
}
$env:Path = Remove-ManagedPath $env:Path $bin

foreach ($runtime in $owned) {
    [IO.Directory]::Delete($runtime.FullName, $true)
}
if ($activeId) {
    Remove-Item -LiteralPath $launcher
}
foreach ($directory in @($bin, $runtimes)) {
    if ((Test-Path -LiteralPath $directory) -and
        -not (Get-ChildItem -LiteralPath $directory -Force)) {
        [IO.Directory]::Delete($directory)
    }
}
Write-Output 'Removed the Omnix CLI runtime and launcher.'
