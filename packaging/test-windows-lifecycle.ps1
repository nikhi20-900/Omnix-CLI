$ErrorActionPreference = 'Stop'
$installer = (Resolve-Path packaging/install.ps1).Path
$uninstaller = (Resolve-Path packaging/uninstall.ps1).Path
$python = (Get-Command python.exe).Source
$credentialPython = (Resolve-Path cli/engine/.venv/Scripts/python.exe).Path
$shell = (Get-Process -Id $PID).Path
$version = & $python -c "import tomllib; from pathlib import Path; print(tomllib.loads(Path('cli/engine/pyproject.toml').read_text())['project']['version'])"
$baseline = ([uri](Resolve-Path fixtures/baseline).Path).AbsoluteUri
$candidate = ([uri](Resolve-Path fixtures/candidate).Path).AbsoluteUri
$broken = ([uri](Resolve-Path fixtures/broken).Path).AbsoluteUri
$priorUserPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$priorProcessPath = $env:Path
$id = [guid]::NewGuid().ToString('N')
$test = Join-Path $env:RUNNER_TEMP "Omnix lifecycle $id"
$install = Join-Path $test 'Custom install'
$workspace = Join-Path $install 'Existing workspace'
$bin = Join-Path $install 'bin'
$unrelated = Join-Path $install 'bin-other'
$credential = "Omnix lifecycle fixture $id"
[void][IO.Directory]::CreateDirectory($unrelated)
Write-Host "PowerShell $($PSVersionTable.PSVersion)"

$credentialProbe = Join-Path $test 'credential.py'
@'
import keyring, sys
op, service = sys.argv[1:]
if op == "create":
    keyring.set_password(service, "synthetic-user", "synthetic-password")
elif op == "verify":
    assert keyring.get_password(service, "synthetic-user") == "synthetic-password"
else:
    keyring.delete_password(service, "synthetic-user")
'@ | Set-Content -LiteralPath $credentialProbe -Encoding Ascii

function Check-Credential([string]$Operation) {
    & $credentialPython $credentialProbe $Operation $credential
    if ($LASTEXITCODE -ne 0) { throw "Credential $Operation failed" }
}

function Workspace-Snapshot {
    return (@(Get-ChildItem -LiteralPath $workspace -Recurse -Force -File |
        ForEach-Object { "$($_.FullName) $((Get-FileHash -LiteralPath $_.FullName).Hash)" } |
        Sort-Object) -join [Environment]::NewLine)
}

function Assert-FreshLauncher([string]$Expected, [bool]$Initialize = $false) {
    $env:Path = ([Environment]::GetEnvironmentVariable('Path', 'Machine') +
        ';' + [Environment]::GetEnvironmentVariable('Path', 'User'))
    $probe = Join-Path $test 'probe.ps1'
    $env:OMNIX_TEST_WORKSPACE = $workspace
    $env:OMNIX_TEST_BIN = $bin
    $env:OMNIX_TEST_VERSION = $Expected
    $env:OMNIX_TEST_INIT = [int]$Initialize
    @'
$ErrorActionPreference = 'Stop'
$command = Get-Command omnix -ErrorAction SilentlyContinue
if ($env:OMNIX_TEST_VERSION -eq 'absent') {
    if ($command) { throw 'Uninstall left a launcher on PATH' }
    exit 0
}
if ($command.Source -ne (Join-Path $env:OMNIX_TEST_BIN 'omnix.cmd')) { throw 'Wrong launcher on PATH' }
if ((& omnix --version) -ne $env:OMNIX_TEST_VERSION) { throw 'Version mismatch' }
if ($LASTEXITCODE -ne 0) { throw 'Version check failed' }
if ($env:OMNIX_TEST_INIT -eq '1') {
    & omnix init --workspace $env:OMNIX_TEST_WORKSPACE --project-name 'Windows lifecycle'
    if ($LASTEXITCODE -ne 0) { throw 'Workspace initialization failed' }
}
'@ | Set-Content -LiteralPath $probe -Encoding Ascii
    try {
        Push-Location -LiteralPath $test
        try {
            & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $probe
            if ($LASTEXITCODE -ne 0) { throw "Fresh shell failed for version $Expected" }
        } finally {
            Pop-Location
        }
    } finally {
        $env:Path = $priorProcessPath
    }
    Write-Host "Fresh shell verified version state $Expected"
}

$credentialCreated = $false
try {
    [Environment]::SetEnvironmentVariable('Path', "$unrelated;$priorUserPath", 'User')
    Check-Credential 'create'
    $credentialCreated = $true
    & $installer -ReleaseBaseUrl $baseline -InstallRoot $install -Python $python
    Assert-FreshLauncher '0.0.0' $true
    $memory = Join-Path $workspace '.project/project.memory.json'
    if (-not (Test-Path -LiteralPath $memory)) { throw 'Workspace memory missing' }
    Set-Content -LiteralPath (Join-Path $workspace 'notes.txt') -Value 'Disposable project file'
    $workspaceBefore = Workspace-Snapshot

    & $installer -ReleaseBaseUrl $candidate -InstallRoot $install -Python $python
    Assert-FreshLauncher $version
    if ((Workspace-Snapshot) -ne $workspaceBefore) { throw 'Upgrade changed workspace data' }
    Check-Credential 'verify'

    $launcherPath = Join-Path $bin 'omnix.cmd'
    $beforeLauncher = (Get-FileHash -LiteralPath $launcherPath).Hash
    $runtimeRoot = Join-Path $install 'runtimes'
    $count = @(Get-ChildItem -LiteralPath $runtimeRoot).Count
    try {
        & $installer -ReleaseBaseUrl $broken -InstallRoot $install -Python $python
        throw 'Invalid requirements were accepted'
    } catch {
        if ($_ -notmatch 'exited with status 1') { throw }
    }
    if ((Get-FileHash -LiteralPath $launcherPath).Hash -ne $beforeLauncher -or
        @(Get-ChildItem -LiteralPath $runtimeRoot).Count -ne $count -or
        @(Get-ChildItem -LiteralPath $install -Filter 'install-*').Count -ne 0) {
        throw 'Failed upgrade changed the launcher or left incomplete runtime state'
    }
    Assert-FreshLauncher $version
    if ((Workspace-Snapshot) -ne $workspaceBefore) { throw 'Failed upgrade changed workspace data' }
    Check-Credential 'verify'
    Write-Host 'Verified installed version, workspace, and credential after the failed upgrade.'

    $foreign = Join-Path $runtimeRoot 'foreign-directory'
    [void][IO.Directory]::CreateDirectory($foreign)
    $sentinel = Join-Path $foreign 'keep.txt'
    Set-Content -LiteralPath $sentinel -Value 'Unrelated data'
    & $uninstaller -InstallRoot $install
    Assert-FreshLauncher 'absent'
    $pathEntries = [Environment]::GetEnvironmentVariable('Path', 'User') -split ';'
    if ($pathEntries -contains $bin -or $pathEntries -notcontains $unrelated) {
        throw 'Uninstall removed an unrelated PATH entry or kept the managed entry'
    }
    if (-not (Test-Path -LiteralPath $sentinel) -or
        @(Get-ChildItem -LiteralPath $runtimeRoot).Count -ne 1 -or
        (Test-Path -LiteralPath $launcherPath)) {
        throw 'Uninstall removed unrelated files or kept a managed runtime'
    }
    if ((Workspace-Snapshot) -ne $workspaceBefore) { throw 'Uninstall changed workspace data' }
    Check-Credential 'verify'
    & $uninstaller -InstallRoot $install
    Write-Host 'Verified workspace, credential, unrelated files, and PATH after uninstall and retry.'
} finally {
    [Environment]::SetEnvironmentVariable('Path', $priorUserPath, 'User')
    $env:Path = $priorProcessPath
    try {
        if ($credentialCreated) { Check-Credential 'delete' }
    } finally {
        Remove-Item -LiteralPath $test -Recurse -Force
    }
}
