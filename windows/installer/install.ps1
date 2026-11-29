<#
  Orion for Windows - installer.
  Installs/updates: Sunshine (streaming service), Orion Agent (tray app started at logon),
  firewall rule for the agent (LAN + Tailscale only), and optionally Tailscale.
  Run from the extracted folder:  right-click install.ps1 > Run with PowerShell
  (or: powershell -ExecutionPolicy Bypass -File .\install.ps1)
#>
param([switch]$Quiet)
$ErrorActionPreference = 'Stop'
# Keep the window open on any error so the message can be read.
trap {
    Write-Host ""
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "At: $($_.InvocationInfo.PositionMessage)" -ForegroundColor DarkGray
    Read-Host "Press Enter to close"
    exit 1
}

# --- elevate (needed for the service, firewall and Program Files) -----------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -NoExit -ExecutionPolicy Bypass -File `"$PSCommandPath`" $(if($Quiet){'-Quiet'})"
    exit
}

$here = Split-Path -Parent $PSCommandPath
$agentSrc = Join-Path $here 'OrionAgent.exe'
$installDir = Join-Path $env:ProgramFiles 'Orion'
$agentExe = Join-Path $installDir 'OrionAgent.exe'
$sunshineExe = Join-Path $env:ProgramFiles 'Sunshine\sunshine.exe'
$user = "$env:USERDOMAIN\$env:USERNAME"

function Ask($q) {
    if ($Quiet) { return $true }
    $a = Read-Host "$q [Y/n]"
    return ($a -eq '' -or $a -match '^[Yy]')
}

if (-not (Test-Path $agentSrc)) { throw "OrionAgent.exe not found next to install.ps1" }

Write-Host ""
Write-Host "Orion will install on this PC:" -ForegroundColor Cyan
Write-Host "  - Sunshine (open-source streaming service by LizardByte, runs as a Windows service)"
Write-Host "  - Orion Agent (tray app, starts when $env:USERNAME signs in; no window)"
Write-Host "  - Firewall rule: TCP 47900 for Orion Agent, only from your local network and Tailscale (100.64.0.0/10)"
Write-Host "Only iPhones you approve on this PC (QR + code check) can connect."
Write-Host ""
if (-not (Ask "Continue?")) { exit 1 }

# --- Sunshine ----------------------------------------------------------------------------
if (-not (Test-Path $sunshineExe)) {
    Write-Host "Installing Sunshine with winget..." -ForegroundColor Cyan
    winget install --id LizardByte.Sunshine -e --silent --accept-source-agreements --accept-package-agreements
    if (-not (Test-Path $sunshineExe)) {
        throw "Sunshine was not installed. Install it from https://github.com/LizardByte/Sunshine/releases and run this script again."
    }
}

# Random admin credentials for Sunshine's local web API (the agent uses them to approve pairing).
$sunUser = 'orion'
$bytes = New-Object byte[] 18
[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$sunPass = [Convert]::ToBase64String($bytes) -replace '[+/=]', 'x'
& $sunshineExe --creds $sunUser $sunPass | Out-Null
Restart-Service -Name SunshineService -ErrorAction SilentlyContinue
Set-Service -Name SunshineService -StartupType Automatic -ErrorAction SilentlyContinue

# --- Orion Agent -------------------------------------------------------------------------
Get-Process OrionAgent -ErrorAction SilentlyContinue | Stop-Process -Force
New-Item -ItemType Directory -Force $installDir | Out-Null
Copy-Item $agentSrc $agentExe -Force
Copy-Item (Join-Path $here 'uninstall.ps1') $installDir -Force -ErrorAction SilentlyContinue

# Store Sunshine credentials DPAPI-encrypted for the current user (never in plain text).
# OrionAgent.exe is a GUI-subsystem program: PowerShell's & would not wait for it or set $LASTEXITCODE.
$p = Start-Process -FilePath $agentExe -ArgumentList '--set-sunshine-creds', $sunUser, $sunPass -Wait -PassThru -WindowStyle Hidden
if ($p.ExitCode -ne 0) { throw "Could not store credentials for Orion Agent (exit $($p.ExitCode))" }
Remove-Variable sunPass

# Firewall: agent port only from LAN + Tailscale. Sunshine adds its own rules during install.
Get-NetFirewallRule -DisplayName 'Orion Agent*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'Orion Agent (TCP 47900)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 47900 `
    -Program $agentExe -RemoteAddress LocalSubnet, '100.64.0.0/10' -Profile Any | Out-Null

# Start at logon for this user, no window, restart if it crashes.
$action = New-ScheduledTaskAction -Execute $agentExe -Argument '--background'
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName 'OrionAgent' -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
Start-ScheduledTask -TaskName 'OrionAgent'

# --- optional extras ----------------------------------------------------------------------
Write-Host ""
Write-Host "Privacy mode (laptop screen off while you control it) needs a virtual display." -ForegroundColor Cyan
Write-Host "  Optional: install the signed Virtual Display Driver from"
Write-Host "  https://github.com/VirtualDrivers/Virtual-Display-Driver/releases  (Orion detects it automatically)."
if (-not (Get-Command tailscale -ErrorAction SilentlyContinue)) {
    if (Ask "Install Tailscale for secure access when your iPhone is away from home Wi-Fi?") {
        winget install --id Tailscale.Tailscale -e --silent --accept-source-agreements --accept-package-agreements
        Write-Host "Sign in to Tailscale on this PC and on your iPhone with the same account." -ForegroundColor Yellow
    }
}

Start-Sleep -Seconds 2
& $agentExe --pair   # shows the pairing QR in the running agent
Write-Host ""
Write-Host "Done. Scan the QR code with Orion on your iPhone." -ForegroundColor Green
Write-Host "Tray menu: right-click the Orion icon. Emergency display restore: Ctrl+Alt+Shift+F12."
if (-not $Quiet) { Read-Host "Press Enter to close" }
