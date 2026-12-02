<#
  Orion for Windows - system configuration, run hidden by OrionSetup.exe (elevated).
  Install:    configure.ps1 [-Tailscale]
  Uninstall:  configure.ps1 -Uninstall
  Network:    configure.ps1 -MakePrivate   (switch Public networks to Private, after asking the user)
  Privacy:    configure.ps1 -Vdd           (install the virtual display used by privacy mode)
  Exit code 0 = OK. Anything else is reported by the installer; details go to
  %ProgramData%\Orion\setup.log.
#>
param([switch]$Tailscale, [switch]$Uninstall, [switch]$MakePrivate, [switch]$Vdd)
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
$publicList = Join-Path $logDir 'public-networks.txt'

# Connected networks Windows treats as Public (the loopback, Tailscale and VPN adapters don't count).
function Get-PublicProfiles {
    @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' } | Where-Object {
        $a = Get-NetAdapter -InterfaceIndex $_.InterfaceIndex -ErrorAction SilentlyContinue
        $a -and $a.InterfaceDescription -notmatch 'KM-TEST|Tailscale|Wintun'
    })
}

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
        Log "uninstall: removing startup task and firewall rules"
        Unregister-ScheduledTask -TaskName 'OrionAgent' -Confirm:$false -ErrorAction SilentlyContinue
        Get-NetFirewallRule -DisplayName 'Orion *' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        if (Test-Path (Join-Path $logDir 'vdd-installed-by-orion')) {
            Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.HardwareID -contains 'Root\MttVDD' } |
                ForEach-Object { & pnputil.exe /remove-device $_.InstanceId *>> $log }
            Remove-Item (Join-Path $logDir 'vdd-installed-by-orion') -ErrorAction SilentlyContinue
            Log "uninstall: virtual display removed"
        }
        exit 0
    }
    if ($MakePrivate) {
        foreach ($p in Get-PublicProfiles) {
            Set-NetConnectionProfile -InterfaceIndex $p.InterfaceIndex -NetworkCategory Private
            Log "network '$($p.Name)' switched from Public to Private (user agreed)"
        }
        Remove-Item $publicList -ErrorAction SilentlyContinue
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

    # --- Firewall ----------------------------------------------------------------------------
    # Orion control (TCP 47900) and the Sunshine stream ports, allowed only from:
    #   * the local subnet on Private/Domain networks (home Wi-Fi; Public networks stay closed),
    #   * the laptop's own phone hotspot (192.168.137.0/24; Windows may label that adapter Public),
    #   * Tailscale (100.64.0.0/10, authenticated by Tailscale itself).
    Get-NetFirewallRule -DisplayName 'Orion *' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    $scopes = @(
        @{ Name = 'home network'; Profile = 'Private, Domain'; Remote = @('LocalSubnet') },
        @{ Name = 'phone hotspot'; Profile = 'Any'; Remote = @('192.168.137.0/24') },
        @{ Name = 'Tailscale'; Profile = 'Any'; Remote = @('100.64.0.0/10') }
    )
    foreach ($s in $scopes) {
        $prof = $s.Profile -split ', '
        New-NetFirewallRule -DisplayName "Orion Agent (TCP 47900, $($s.Name))" -Direction Inbound -Action Allow -Protocol TCP `
            -LocalPort 47900 -Program $agentExe -RemoteAddress $s.Remote -Profile $prof | Out-Null
        New-NetFirewallRule -DisplayName "Orion Streaming (TCP, $($s.Name))" -Direction Inbound -Action Allow -Protocol TCP `
            -LocalPort 47984, 47989, 48010 -RemoteAddress $s.Remote -Profile $prof | Out-Null
        New-NetFirewallRule -DisplayName "Orion Streaming (UDP, $($s.Name))" -Direction Inbound -Action Allow -Protocol UDP `
            -LocalPort 47998, 47999, 48000, 48002, 48010 -RemoteAddress $s.Remote -Profile $prof | Out-Null
    }
    Log "firewall rules added (Private + hotspot + Tailscale)"

    # Public network = the Private rules above don't apply. Tell the installer so it can ask.
    Remove-Item $publicList -ErrorAction SilentlyContinue
    $pub = Get-PublicProfiles
    if ($pub.Count) {
        # ASCII: Inno Setup reads this as plain text (a UTF-8 BOM would show up as junk).
        ($pub | ForEach-Object { $_.Name }) -join ', ' | Set-Content -Encoding Ascii $publicList
        Log "public network(s): $(($pub | ForEach-Object { $_.Name }) -join ', ')"
    }

    # --- Virtual display for privacy mode -------------------------------------------------------
    # Windows needs some screen to keep drawing the desktop on while the laptop panel is off; this
    # signed indirect-display driver provides one. Orion keeps it switched off outside privacy mode.
    if ($Vdd) {
        try {
            $have = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue |
                Where-Object { $_.HardwareID -contains 'Root\MttVDD' -or $_.FriendlyName -match 'Virtual Display Driver' }
            $src = Join-Path $PSScriptRoot 'vdd'
            $dst = 'C:\VirtualDisplayDriver'   # where the driver looks for vdd_settings.xml
            if ($have) {
                Log "virtual display: already installed ($($have[0].FriendlyName))"
            } elseif (-not (Test-Path (Join-Path $src 'MttVDD.inf'))) {
                Log "WARNING: virtual display files missing from this installer; privacy mode unavailable"
            } else {
                New-Item -ItemType Directory -Force $dst | Out-Null
                Copy-Item (Join-Path $src '*') $dst -Force
                $p = Start-Process -FilePath $agentExe -ArgumentList '--install-vdd', "`"$dst`"" -Wait -PassThru
                if ($p.ExitCode -eq 0) {
                    Set-Content -Path (Join-Path $logDir 'vdd-installed-by-orion') -Value (Get-Date -Format o)
                    Log "virtual display: installed"
                } else {
                    Log "WARNING: virtual display driver not installed (code $($p.ExitCode)); privacy mode unavailable. See agent.log."
                }
            }
        } catch {
            Log "WARNING: virtual display: $($_.Exception.Message)"
        }
    }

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
