$ErrorActionPreference = 'Stop'
$releasePath = (Resolve-Path -LiteralPath 'test assets').Path
$release = ([uri]$releasePath).AbsoluteUri
$installer = (Resolve-Path -LiteralPath packaging/install.ps1).Path
$python = (Get-Command python.exe).Source
$shell = (Get-Process -Id $PID).Path
$oldUserPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$oldProcessPath = $env:Path
$testRoot = Join-Path $env:RUNNER_TEMP ("Omnix installer " + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
$installRoot = Join-Path $testRoot 'Install with spaces'
$bin = Join-Path $installRoot 'bin'
$launcher = Join-Path $bin 'omnix.cmd'
$version = & $python -c "import tomllib; from pathlib import Path; print(tomllib.loads(Path('cli/engine/pyproject.toml').read_text())['project']['version'])"
Write-Host "PowerShell $($PSVersionTable.PSVersion), Omnix $version"

function Assert-FreshLauncher {
    $env:Path = ([Environment]::GetEnvironmentVariable('Path', 'Machine') +
        ';' + [Environment]::GetEnvironmentVariable('Path', 'User'))
    $probe = Join-Path $testRoot 'fresh.ps1'
    $env:OMNIX_TEST_LAUNCHER = $launcher
    $env:OMNIX_TEST_VERSION = $version
    $env:OMNIX_TEST_WORKSPACE = $testRoot
    @'
$ErrorActionPreference = 'Stop'
if ((Get-Command omnix).Source -ne $env:OMNIX_TEST_LAUNCHER) { throw 'Wrong launcher on PATH' }
if ((& omnix --version) -ne $env:OMNIX_TEST_VERSION) { throw 'Version mismatch' }
if ($LASTEXITCODE -ne 0) { throw 'Version check failed' }
$workspace = Join-Path $env:OMNIX_TEST_WORKSPACE 'Disposable workspace'
if (-not (Test-Path -LiteralPath $workspace)) {
    & omnix init --workspace $workspace --project-name 'Windows archive test'
    if ($LASTEXITCODE -ne 0) { throw 'Workspace initialization failed' }
}
if (-not (Test-Path -LiteralPath (Join-Path $workspace '.project/project.memory.json'))) {
    throw 'Workspace memory missing'
}
'@ | Set-Content -LiteralPath $probe -Encoding Ascii
    try {
        & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $probe
        if ($LASTEXITCODE -ne 0) { throw "Fresh shell exited $LASTEXITCODE" }
    } finally {
        $env:Path = $oldProcessPath
    }
}

try {
    & $installer -ReleaseBaseUrl $release -InstallRoot $installRoot -Python $python
    Assert-FreshLauncher
    & $installer -ReleaseBaseUrl $release -InstallRoot $installRoot -Python $python
    Assert-FreshLauncher
    $entries = @(([Environment]::GetEnvironmentVariable('Path', 'User') -split ';') |
        Where-Object { $_ -ieq $bin })
    if ($entries.Count -ne 1) { throw "Managed PATH count $($entries.Count)" }
    Write-Host 'Verified fresh launcher and one PATH entry after retry.'

    $badRelease = Join-Path $testRoot 'Bad assets'
    Copy-Item -LiteralPath $releasePath -Destination $badRelease -Recurse
    Add-Content -LiteralPath (Join-Path $badRelease 'omnix-windows-x86_64.zip') -Value 'changed'
    $previousLauncher = (Get-FileHash -LiteralPath $launcher).Hash
    $runtimeCount = @(Get-ChildItem -LiteralPath (Join-Path $installRoot 'runtimes')).Count
    try {
        & $installer -ReleaseBaseUrl ([uri]$badRelease).AbsoluteUri -InstallRoot $installRoot -Python $python
        throw 'Modified archive was accepted'
    } catch {
        if ($_ -notmatch 'SHA-256 checksum mismatch') { throw }
    }
    if ((Get-FileHash -LiteralPath $launcher).Hash -ne $previousLauncher -or
        @(Get-ChildItem -LiteralPath (Join-Path $installRoot 'runtimes')).Count -ne $runtimeCount) {
        throw 'Installer touched the runtime or launcher after rejecting the archive'
    }
    Assert-FreshLauncher
    try {
        & $installer -ReleaseBaseUrl $release -InstallRoot $installRoot -Python (Join-Path $testRoot 'missing.exe')
        throw 'Missing Python was accepted'
    } catch {
        if ($_ -notmatch 'Python 3.12 or newer is required') { throw }
    }
    Write-Host 'Verified checksum rejection and missing Python diagnostic.'
} finally {
    [Environment]::SetEnvironmentVariable('Path', $oldUserPath, 'User')
    $env:Path = $oldProcessPath
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}
