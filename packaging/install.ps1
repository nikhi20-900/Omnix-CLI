#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$ReleaseBaseUrl,
    [string]$InstallRoot,
    [string]$Python
)

$ErrorActionPreference = 'Stop'

function Find-CompatiblePython {
    param([string]$Name, [string[]]$Prefix = @())

    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $command -or $command.Source -match '\\WindowsApps\\python[0-9.]*\.exe$') {
        return
    }
    try {
        $locator = 'import sys; print(sys.executable); sys.exit(sys.version_info < (3, 12))'
        $resolved = & $command.Source @Prefix -c $locator 2>$null
        if ($LASTEXITCODE -eq 0 -and $resolved -and (Test-Path -LiteralPath $resolved -PathType Leaf)) {
            return $resolved
        }
    } catch {
        return
    }
}

function Get-ReleaseAsset {
    param([uri]$Base, [string]$Name, [string]$Destination)

    $asset = [uri]::new($Base, $Name)
    if ($asset.IsFile) {
        Copy-Item -LiteralPath $asset.LocalPath -Destination $Destination
    } else {
        Invoke-WebRequest -UseBasicParsing -Uri $asset -OutFile $Destination
    }
}

function Invoke-Checked {
    param([string]$Executable, [string[]]$Arguments)

    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "'$Executable' exited with status $LASTEXITCODE."
    }
}

function Add-ManagedPath {
    param([string]$PathValue, [string]$Directory)

    $managed = $Directory.TrimEnd([char[]]'\/')
    $entries = @($PathValue -split ';' | Where-Object {
        $entry = [Environment]::ExpandEnvironmentVariables($_.Trim().Trim('"')).TrimEnd([char[]]'\/')
        $entry -and $entry -ine $managed
    })
    return (@($Directory) + $entries) -join ';'
}

if ($env:OS -ne 'Windows_NT' -or
    [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
    throw 'The Omnix PowerShell installer requires Windows x64.'
}

if ($Python) {
    $interpreter = Find-CompatiblePython $Python
} else {
    $interpreter = Find-CompatiblePython 'py.exe' @('-3')
    if (-not $interpreter) {
        $interpreter = Find-CompatiblePython 'python.exe'
    }
}
if (-not $interpreter) {
    throw 'Python 3.12 or newer is required. Install it and retry, or pass its path with -Python.'
}

if (-not $ReleaseBaseUrl) {
    $release = Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/repos/Omnix-hq/Omnix-CLI/releases/latest'
    if (-not $release.tag_name) {
        throw 'Could not resolve the latest Omnix release tag.'
    }
    $tag = [uri]::EscapeDataString($release.tag_name)
    $ReleaseBaseUrl = "https://github.com/Omnix-hq/Omnix-CLI/releases/download/$tag"
}
$releaseBase = [uri]($ReleaseBaseUrl.TrimEnd('/') + '/')
if (-not $releaseBase.IsAbsoluteUri -or $releaseBase.Scheme -notin @('https', 'http', 'file')) {
    throw '-ReleaseBaseUrl must be an absolute HTTP, HTTPS, or file URL.'
}
if (-not $InstallRoot) {
    $InstallRoot = Join-Path $env:LOCALAPPDATA 'Omnix CLI'
}
$InstallRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InstallRoot)

$id = [guid]::NewGuid().ToString('N')
$download = Join-Path $InstallRoot "install-$id"
$runtime = Join-Path $InstallRoot "runtimes\$id"
$bin = Join-Path $InstallRoot 'bin'
$launcher = Join-Path $bin 'omnix.cmd'
$archiveName = 'omnix-windows-x86_64.zip'
$archive = Join-Path $download $archiveName
$sums = Join-Path $download 'SHA256SUMS'
$activated = $false

try {
    [void][IO.Directory]::CreateDirectory($download)
    Get-ReleaseAsset $releaseBase $archiveName $archive
    Get-ReleaseAsset $releaseBase 'SHA256SUMS' $sums
    $pattern = '^([0-9a-fA-F]{64})[ \t]+\*?' + [regex]::Escape($archiveName) + '[ \t]*$'
    $entries = @(Select-String -LiteralPath $sums -Pattern $pattern)
    if ($entries.Count -ne 1) {
        throw "SHA256SUMS must contain exactly one entry for $archiveName."
    }
    $expected = $entries[0].Matches[0].Groups[1].Value
    if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ine $expected) {
        throw "SHA-256 checksum mismatch for $archiveName."
    }

    [void][IO.Directory]::CreateDirectory($runtime)
    Expand-Archive -LiteralPath $archive -DestinationPath $runtime
    $binary = Join-Path $runtime 'omnix.exe'
    $requirements = Join-Path $runtime 'requirements.txt'
    $wheels = @(Get-ChildItem -LiteralPath $runtime -Filter 'omnix_cli-*.whl' -File)
    if ($wheels.Count -ne 1 -or
        -not (Test-Path -LiteralPath $binary -PathType Leaf) -or
        -not (Test-Path -LiteralPath $requirements -PathType Leaf)) {
        throw 'The Windows package must contain omnix.exe, one engine wheel, and requirements.txt.'
    }
    $venv = Join-Path $runtime 'venv'
    Invoke-Checked $interpreter @('-m', 'venv', $venv)
    $enginePython = Join-Path $venv 'Scripts\python.exe'
    Invoke-Checked $enginePython @('-m', 'pip', 'install', '--require-hashes', '-r', $requirements)
    Invoke-Checked $enginePython @('-m', 'pip', 'install', '--no-deps', $wheels[0].FullName)
    $previousPython = $env:OMNIX_PYTHON
    try {
        $env:OMNIX_PYTHON = $enginePython
        Invoke-Checked $binary @('--version')
    } finally {
        $env:OMNIX_PYTHON = $previousPython
    }

    [void][IO.Directory]::CreateDirectory($bin)
    $stagedLauncher = Join-Path $download 'omnix.cmd'
    @(
        '@echo off'
        'setlocal'
        ('set "OMNIX_PYTHON=%~dp0..\runtimes\{0}\venv\Scripts\python.exe"' -f $id)
        ('"%~dp0..\runtimes\{0}\omnix.exe" %*' -f $id)
        'exit /b %errorlevel%'
    ) | Set-Content -LiteralPath $stagedLauncher -Encoding Ascii
    if (Test-Path -LiteralPath $launcher) {
        [IO.File]::Replace($stagedLauncher, $launcher, (Join-Path $download 'previous.cmd'))
    } else {
        [IO.File]::Move($stagedLauncher, $launcher)
    }
    $activated = $true

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $newUserPath = Add-ManagedPath $userPath $bin
    if ($userPath -cne $newUserPath) {
        [Environment]::SetEnvironmentVariable('Path', $newUserPath, 'User')
    }
    $env:Path = Add-ManagedPath $env:Path $bin
    Write-Output "Omnix installed. Run omnix --version in a new terminal."
} finally {
    if (Test-Path -LiteralPath $download) {
        Remove-Item -LiteralPath $download -Recurse -Force
    }
    if (-not $activated -and (Test-Path -LiteralPath $runtime)) {
        Remove-Item -LiteralPath $runtime -Recurse -Force
    }
}
