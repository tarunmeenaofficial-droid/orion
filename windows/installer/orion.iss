; Orion for Windows - installer (Inno Setup 6). Built by .github/workflows/windows.yml:
;   ISCC.exe /DAppVersion=1.5.0 /DBuildDir=<folder with OrionAgent.exe> windows\installer\orion.iss
#ifndef AppVersion
  #define AppVersion "1.5.0"
#endif
#ifndef BuildDir
  #define BuildDir "..\..\build\agent\Release"
#endif

[Setup]
AppId={{6F1C2A4E-0B7D-4E43-9C55-0A6B3D2E91F7}
AppName=Orion
AppVersion={#AppVersion}
AppVerName=Orion {#AppVersion}
AppPublisher=Orion
DefaultDirName={autopf}\Orion
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputBaseFilename=OrionSetup
OutputDir=..\..\dist
SetupIconFile=..\agent\res\orion.ico
UninstallDisplayIcon={app}\OrionAgent.exe
UninstallDisplayName=Orion
WizardStyle=modern
Compression=lzma2
SolidCompression=yes
CloseApplications=no
MinVersion=10.0.17763

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; Flags: unchecked
Name: "vdd"; Description: "Privacy mode: add a virtual display so the laptop screen can turn off while you stream (Windows asks to approve the driver)"
Name: "tailscale"; Description: "Install Tailscale (use Orion away from home Wi-Fi)"; Flags: unchecked

[Files]
Source: "{#BuildDir}\OrionAgent.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "configure.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "README.txt"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
; Signed Virtual Display Driver (github.com/VirtualDrivers/Virtual-Display-Driver, MIT), fetched by CI
; with a pinned SHA-256, plus Orion's settings for it.
Source: "vdd\*"; DestDir: "{app}\vdd"; Flags: ignoreversion skipifsourcedoesntexist
Source: "vdd_settings.xml"; DestDir: "{app}\vdd"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\Orion"; Filename: "{app}\OrionAgent.exe"; Comment: "Control this PC from your iPhone"
Name: "{autodesktop}\Orion"; Filename: "{app}\OrionAgent.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\OrionAgent.exe"; Parameters: "--pair"; Description: "Open Orion and pair your iPhone"; Flags: postinstall nowait skipifsilent runasoriginaluser

[UninstallRun]
Filename: "{app}\OrionAgent.exe"; Parameters: "--quit"; Flags: runhidden waituntilterminated; RunOnceId: "QuitAgent"
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\configure.ps1"" -Uninstall"; Flags: runhidden waituntilterminated; RunOnceId: "Unconfigure"

[Code]
function RunHidden(const Exe, Params: String; var Code: Integer): Boolean;
begin
  Result := Exec(Exe, Params, '', SW_HIDE, ewWaitUntilTerminated, Code);
end;

// Stop a running Orion before its files are replaced (graceful: restores the laptop display).
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
begin
  Result := '';
  if FileExists(ExpandConstant('{app}\OrionAgent.exe')) then
    RunHidden(ExpandConstant('{app}\OrionAgent.exe'), '--quit', Code);
  RunHidden(ExpandConstant('{sys}\taskkill.exe'), '/F /IM OrionAgent.exe', Code);
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Code: Integer;
  Params, Msg: String;
  PublicNets: AnsiString;
begin
  if CurStep <> ssPostInstall then Exit;
  WizardForm.StatusLabel.Caption := 'Setting up the streaming service and starting Orion... (this can take a minute)';
  Params := '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\configure.ps1') + '"';
  if WizardIsTaskSelected('tailscale') then Params := Params + ' -Tailscale';
  if WizardIsTaskSelected('vdd') then Params := Params + ' -Vdd';
  if not RunHidden(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'), Params, Code) then Code := -1;
  if Code <> 0 then
  begin
    case Code of
      10: Msg := 'Orion could not find winget to install Sunshine (the streaming service).' + #13#10 +
                 'Install "App Installer" from the Microsoft Store, or Sunshine from https://github.com/LizardByte/Sunshine/releases, then run this setup again.';
      11: Msg := 'Sunshine (the streaming service) could not be installed automatically.' + #13#10 +
                 'Install it from https://github.com/LizardByte/Sunshine/releases, then run this setup again.';
    else
      Msg := 'Orion was installed, but setup could not finish configuring this PC (code ' + IntToStr(Code) + ').';
    end;
    MsgBox(Msg + #13#10#13#10 + 'Details: ' + ExpandConstant('{commonappdata}\Orion\setup.log'), mbError, MB_OK);
  end
  else if LoadStringFromFile(ExpandConstant('{commonappdata}\Orion\public-networks.txt'), PublicNets) then
  begin
    { The firewall rules only open Orion on Private networks: a Public one blocks the iPhone. }
    if MsgBox('Windows treats this network as Public: ' + Trim(String(PublicNets)) + #13#10#13#10 +
              'On Public networks Windows Firewall blocks the iPhone from reaching Orion. ' +
              'Switch it to Private? Only do this for a network you trust (your home Wi-Fi).' + #13#10#13#10 +
              'You can also do it later: Settings > Network & internet > Wi-Fi > (network) > Private network.',
              mbConfirmation, MB_YESNO) = IDYES then
      RunHidden(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
                '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\configure.ps1') + '" -MakePrivate', Code);
  end;
end;
