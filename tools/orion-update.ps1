# ORION one-click updater (Windows).
# Double-click "Update Orion" on the desktop, or run:
#   powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\Orion\orion-update.ps1"
#
# What it does:
#   1. If a new Orion-x.y.z-update.zip is in Downloads, applies it and pushes it to GitHub.
#   2. Waits for GitHub to build the Windows installer and the iPhone app (shows progress).
#   3. Installs the new Windows version silently (one admin prompt) and restarts Orion.
#   4. Gets the iPhone app ready: opens Sideloadly and the IPA - drag it in, press Start (cable).
# Nothing is reinstalled when you already have the latest build.
param(
    [switch]$SkipZip,      # don't look for update zips, just fetch the latest build
    [switch]$Force         # reinstall even if this build was installed before
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Repo     = 'tarunmeenaofficial-droid/orion'
$Branch   = 'fix/pairing'
$RepoPath = Join-Path $env:USERPROFILE 'Documents\OrionRepo\orion'
$Home2    = Join-Path $env:USERPROFILE 'Orion'
$Work     = Join-Path $Home2 'builds'
$State    = Join-Path $Home2 'update-state.json'
New-Item -ItemType Directory -Force -Path $Work | Out-Null

function Say($text, $color = 'Cyan') { Write-Host $text -ForegroundColor $color }
function Fail($text) { Write-Host "`n$text" -ForegroundColor Red; Read-Host 'Press Enter to close'; exit 1 }

$st = @{ appliedZips = @(); windowsSha = ''; iphoneSha = '' }
if (Test-Path $State) {
    try { $j = Get-Content $State -Raw | ConvertFrom-Json; foreach ($p in $j.PSObject.Properties) { $st[$p.Name] = $p.Value } } catch {}
}
function SaveState { $st | ConvertTo-Json | Set-Content -Path $State -Encoding UTF8 }

# ---------------------------------------------------------------- 0. GitHub CLI (one-time setup)
function Refresh-Path {
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
}
if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Say 'Installing GitHub CLI (one time)...'
    winget install --id GitHub.cli -e --silent --accept-package-agreements --accept-source-agreements | Out-Null
    Refresh-Path
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { Fail 'GitHub CLI did not install. Run: winget install GitHub.cli   then run this updater again.' }
}
gh auth status -h github.com *> $null
if ($LASTEXITCODE -ne 0) {
    Say 'Sign in to GitHub once (a browser window opens; copy the code it shows)...' 'Yellow'
    gh auth login -h github.com -p https -w
    if ($LASTEXITCODE -ne 0) { Fail 'GitHub sign-in failed.' }
}

# ---------------------------------------------------------------- 1. Apply a new update zip (if any)
if (-not $SkipZip) {
    $zips = Get-ChildItem (Join-Path $env:USERPROFILE 'Downloads') -Filter 'Orion-*-update*.zip' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending
    $new = $zips | Where-Object { $st.appliedZips -notcontains "$($_.Name)|$($_.Length)" } | Select-Object -First 1
    if ($new) {
        Say "Applying $($new.Name)..."
        $dest = Join-Path $Work ($new.BaseName)
        if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
        Expand-Archive -Path $new.FullName -DestinationPath $dest -Force
        $script = Get-ChildItem $dest -Recurse -Filter 'apply-update.ps1' | Select-Object -First 1
        if (-not $script) { Fail "No apply-update.ps1 inside $($new.Name)." }
        & powershell -NoProfile -ExecutionPolicy Bypass -File $script.FullName
        if ($LASTEXITCODE -ne 0) {
            Say "Applying $($new.Name) failed (see the message above)." 'Red'
            if ((Read-Host 'If it was already applied earlier, type y to continue with the latest GitHub build') -ne 'y') { Fail 'Stopped.' }
        }
        $st.appliedZips = @($st.appliedZips) + "$($new.Name)|$($new.Length)"
        SaveState
        Say "Pushed. GitHub is building it now." 'Green'
    }
}

# ---------------------------------------------------------------- 2. Wait for the builds
$head = ''
if (Test-Path (Join-Path $RepoPath '.git')) { $head = (git -C $RepoPath rev-parse HEAD).Trim() }

function Get-Run($workflow) {
    # The run for the commit we just pushed (it can take a few seconds to appear), else the newest one.
    for ($i = 0; $i -lt 24; $i++) {
        $runs = gh run list -R $Repo -b $Branch -w $workflow -L 10 --json databaseId,status,conclusion,headSha,displayTitle | ConvertFrom-Json
        if ($head) { $r = $runs | Where-Object { $_.headSha -eq $head } | Select-Object -First 1 } else { $r = $runs | Select-Object -First 1 }
        if ($r) { return $r }
        if ($i -eq 0) { Say "Waiting for GitHub to start the $workflow build..." }
        Start-Sleep -Seconds 5
    }
    $runs | Select-Object -First 1
}
function Wait-Run($workflow, $label) {
    $r = Get-Run $workflow
    if (-not $r) { Fail "No $label build found on GitHub." }
    if ($r.status -ne 'completed') {
        Say "Building $label on GitHub (usually 3-15 min)..."
        gh run watch $r.databaseId -R $Repo -i 15 | Out-Host
        $r = gh run view $r.databaseId -R $Repo --json databaseId,status,conclusion,headSha | ConvertFrom-Json
    }
    $r
}
function Get-Artifact($run, $name, $file) {
    $dir = Join-Path $Work "$name-$($run.headSha.Substring(0,7))"
    if (-not (Test-Path (Join-Path $dir $file))) {
        if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
        gh run download $run.databaseId -R $Repo -n $name -D $dir 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
    }
    $p = Join-Path $dir $file
    if (Test-Path $p) { return $p } else { return $null }
}

$win = Wait-Run 'windows.yml' 'Windows installer'
$ios = Wait-Run 'ios.yml' 'iPhone app'

# ---------------------------------------------------------------- 3. Windows: silent update
$setup = Get-Artifact $win 'OrionSetup' 'OrionSetup.exe'
if (-not $setup) {
    Say "Windows build failed on GitHub - nothing to install. Details: https://github.com/$Repo/actions/runs/$($win.databaseId)" 'Red'
} elseif (-not $Force -and $st.windowsSha -eq $win.headSha) {
    Say 'Windows: already up to date.' 'Green'
} else {
    Say 'Installing the new Orion for Windows (click Yes on the admin prompt)...'
    $p = Start-Process -FilePath $setup -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -Verb RunAs -Wait -PassThru
    if ($p.ExitCode -ne 0) {
        Say "Windows installer exit code $($p.ExitCode). Log: C:\ProgramData\Orion\setup.log" 'Red'
    } else {
        $exe = Join-Path ${env:ProgramFiles} 'Orion\OrionAgent.exe'
        if (Test-Path $exe) { Start-Process -FilePath $exe -ArgumentList '--background' }
        $st.windowsSha = $win.headSha; SaveState
        Say 'Windows: updated and Orion restarted.' 'Green'
    }
}

# ---------------------------------------------------------------- 4. iPhone: ready for Sideloadly (cable)
$ipa = Get-Artifact $ios 'Orion-unsigned-ipa' 'Orion-unsigned.ipa'
if (-not $ipa) {
    Say "iPhone build failed on GitHub - nothing to install. Details: https://github.com/$Repo/actions/runs/$($ios.databaseId)" 'Red'
} elseif (-not $Force -and $st.iphoneSha -eq $ios.headSha) {
    Say 'iPhone: you already have the latest build (only re-sign it in Sideloadly if 7 days have passed).' 'Green'
} else {
    $latest = Join-Path $Home2 'Orion-latest.ipa'
    Copy-Item $ipa $latest -Force
    $sl = @(
        (Join-Path ${env:ProgramFiles} 'Sideloadly\sideloadly.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Sideloadly\sideloadly.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Sideloadly\sideloadly.exe')
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($sl) { Start-Process -FilePath $sl } else { Say 'Sideloadly not found - install it from https://sideloadly.io' 'Yellow' }
    Start-Process explorer.exe "/select,`"$latest`""
    Say "`niPhone: plug in the iPhone, drag Orion-latest.ipa into Sideloadly, press Start." 'Yellow'
    Say '(Same Apple ID as before = it updates in place, your pairing and settings stay.)' 'Yellow'
    $ok = Read-Host 'Type y when Sideloadly says Done (or just Enter to skip)'
    if ($ok -eq 'y') { $st.iphoneSha = $ios.headSha; SaveState }
}

if ($ios.conclusion -eq 'failure') {
    Say "`nNote: some iPhone tests failed on GitHub - send Claude a screenshot of https://github.com/$Repo/actions/runs/$($ios.databaseId)" 'Yellow'
}
Say "`nDone." 'Green'
Read-Host 'Press Enter to close'
