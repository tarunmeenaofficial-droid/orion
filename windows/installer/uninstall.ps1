<#  Orion for Windows - uninstaller. Removes the agent, its startup task and firewall rule.
    Asks before removing paired devices and before uninstalling Sunshine. #>
$ErrorActionPreference = 'Continue'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}

# Stopping the agent normally restores the laptop display if privacy mode was on.
$p = Get-Process OrionAgent -ErrorAction SilentlyContinue
if ($p) { $p.CloseMainWindow() | Out-Null; Start-Sleep 2; $p | Stop-Process -Force -ErrorAction SilentlyContinue }

Unregister-ScheduledTask -TaskName 'OrionAgent' -Confirm:$false -ErrorAction SilentlyContinue
Get-NetFirewallRule -DisplayName 'Orion Agent*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
Remove-Item (Join-Path $env:ProgramFiles 'Orion') -Recurse -Force -ErrorAction SilentlyContinue

$data = Join-Path $env:LOCALAPPDATA 'Orion'
if ((Read-Host "Also forget paired iPhones and the PC identity ($data)? [y/N]") -match '^[Yy]') {
    Remove-Item $data -Recurse -Force -ErrorAction SilentlyContinue
}
if ((Read-Host "Also uninstall Sunshine? [y/N]") -match '^[Yy]') {
    winget uninstall --id LizardByte.Sunshine -e
}
Write-Host "Orion removed." -ForegroundColor Green
