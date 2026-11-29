<#
  Orion for Windows - system configuration, run hidden by OrionSetup.exe (elevated).
  Install:    configure.ps1 [-Tailscale]
  Uninstall:  configure.ps1 -Uninstall
  Exit code 0 = OK. Anything else is reported by the installer; details go to
  %ProgramData%\Orion\setup.log.
#>
param([switch]$Tailscale, [switch]$Uninstall)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$logDir = Join-Path $env:ProgramData 'Orion'
New-Item -ItemType Directory -Force $logDir | Out-Null
$log = Join-Path $logDir 'setup.log'
function Log($m) { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" | Out-File -Append -Encoding utf8 $log }

$installDir = Split-Path -Parent $PSCommandPath
$agentExe = Join-Path $installDir 'OrionAgent.exe'
$sunshineExe = Join-Path $env:ProgramFiles 'Sunshine\sunshine.exe'
$user = "$env:USERDOMAIN\$env:USERNAME"

function Find-Winget {
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    # Elevated sessions sometimes lack the WindowsApps path: look for the App Installer copy.
    $c = Get-ChildItem "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if ($c) { return $c.FullName }
    $u = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if (Test-Path $u) { return $u }
    return $null
}

try {
    if ($Uninstall) {
        Log "uninstall: removing startup task and firewall rule"
        Unregister-ScheduledTask -TaskName 'OrionAgent' -Confirm:$false -ErrorAction SilentlyContinue
        Get-NetFirewallRule -DisplayName 'Orion Agent*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        exit 0
    }

    Log "install: start (user $user, dir $installDir)"
    if (-not (Test-Path $agentExe)) { throw "OrionAgent.exe missing in $installDir" }

    # --- Sunshine (the streaming service) -------------------------------------------------
    if (-not (Test-Path $sunshineExe)) {
        $winget = Find-Winget
        if (-not $winget) { Log "winget not found"; exit 10 }
        Log "installing Sunshine with winget"
        & $winget install --id LizardByte.Sunshine -e --silent --accept-source-agreements --accept-package-agreements --disable-interactivity *>> $log
        if (-not (Test-Path $sunshineExe)) { Log "Sunshine install failed (winget exit $LASTEXITCODE)"; exit 11 }
    }
    Set-Service -Name SunshineService -StartupType Automatic -ErrorAction SilentlyContinue

    # Fresh random Sunshine admin login, known only to Orion (stored DPAPI-encrypted for this user).
    $bytes = New-Object byte[] 18
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $sunPass = [Convert]::ToBase64String($bytes) -replace '[+/=]', 'x'
    $p = Start-Process -FilePath $sunshineExe -ArgumentList '--creds', 'orion', $sunPass -Wait -PassThru -WindowStyle Hidden
    Log "sunshine --creds exit $($p.ExitCode)"
    Restart-Service -Name SunshineService -ErrorAction SilentlyContinue
    $p = Start-Process -FilePath $agentExe -ArgumentList '--set-sunshine-creds', 'orion', $sunPass -Wait -PassThru -WindowStyle Hidden
    Remove-Variable sunPass
    if ($p.ExitCode -ne 0) { Log "storing credentials failed ($($p.ExitCode))"; exit 12 }

    # --- Firewall: agent port only from the local network and Tailscale ----------------------
    Get-NetFirewallRule -DisplayName 'Orion Agent*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName 'Orion Agent (TCP 47900)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 47900 `
        -Program $agentExe -RemoteAddress LocalSubnet, '100.64.0.0/10' -Profile Any | Out-Null
    Log "firewall rule added"

    # --- Start in the background at sign-in, restart if it ever crashes ----------------------
    $action = New-ScheduledTaskAction -Execute $agentExe -Argument '--background'
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew -StartWhenAvailable
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName 'OrionAgent' -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
    Start-ScheduledTask -TaskName 'OrionAgent'
    Log "startup task registered and started"

    if ($Tailscale -and -not (Get-Command tailscale -ErrorAction SilentlyContinue) -and -not (Test-Path "$env:ProgramFiles\Tailscale\tailscale.exe")) {
        $winget = Find-Winget
        if ($winget) {
            Log "installing Tailscale"
            & $winget install --id Tailscale.Tailscale -e --silent --accept-source-agreements --accept-package-agreements --disable-interactivity *>> $log
        }
    }
    Log "install: done"
    exit 0
} catch {
    Log "ERROR: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
    exit 1
}
