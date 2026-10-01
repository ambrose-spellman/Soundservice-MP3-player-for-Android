; Sound Service - Inno Setup Installer Script
; Installs to AppData\Local\SoundService

#define MyAppName "Sound Service"
#define MyAppVersion "1.4.29"
#define MyAppExeName "SoundService.exe"
#define MyBuildDir "build\windows\x64\runner\Release"

[Setup]
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher=Sound Service
; Unique GUID - do not change after first release
AppId={{A3F8C2D1-4B7E-4A9F-8C3D-2E1F5B6A7C8D}
DefaultDirName={localappdata}\SoundService
; Hide directory selection page
DisableDirPage=yes
; Hide Start Menu group page
DisableProgramGroupPage=yes
; Register in Programs and Features for uninstall
CreateUninstallRegKey=yes
; Icon in Programs and Features
UninstallDisplayIcon={app}\{#MyAppExeName}
DisableStartupPrompt=yes
; Requires admin for VC++ Redistributable install
PrivilegesRequired=admin
; Intentional: app installs to {localappdata}, but admin is needed for VC++ redist
UsedUserAreasWarning=no
OutputDir=installer_output
OutputBaseFilename=SoundService_Setup_{#MyAppVersion}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
LicenseFile=
DisableWelcomePage=no
DisableReadyPage=no
CloseApplications=force
CloseApplicationsFilter={#MyAppExeName}

[Languages]
Name: "russian"; MessagesFile: "compiler:Languages\Russian.isl"

[Files]
; Main executable
Source: "{#MyBuildDir}\{#MyAppExeName}"; DestDir: "{app}"; Flags: ignoreversion

; Flutter runtime
Source: "{#MyBuildDir}\flutter_windows.dll"; DestDir: "{app}"; Flags: ignoreversion

; Plugins
Source: "{#MyBuildDir}\connectivity_plus_plugin.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\flutter_soloud_plugin.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\permission_handler_windows_plugin.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\url_launcher_windows_plugin.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\volume_controller_plugin.dll"; DestDir: "{app}"; Flags: ignoreversion

; Audio codecs
Source: "{#MyBuildDir}\FLAC.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\ogg.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\opus.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\vorbis.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\vorbisfile.dll"; DestDir: "{app}"; Flags: ignoreversion

; Flutter resources (icons, fonts, assets)
Source: "{#MyBuildDir}\data\*"; DestDir: "{app}\data"; Flags: ignoreversion recursesubdirs createallsubdirs

; Visual C++ Redistributable 2015-2022 (required for VCRUNTIME140_1.dll)
; Download vc_redist.x64.exe from microsoft.com and place next to installer.iss
Source: "vc_redist.x64.exe"; DestDir: "{tmp}"; Flags: deleteafterinstall
Source: "vc_redist.x64.exe"; DestDir: "{app}"; DestName: "VC_redist.x64.exe"; Flags: ignoreversion


[Registry]
; Автозапуск на уровне машины (HKLM) — срабатывает для любого пользователя,
; который логинится. Делаем здесь чтобы не требовать UAC в самом приложении.
; uninsdeletevalue — запись удаляется при деинсталляции.
Root: HKLM; Subkey: "SOFTWARE\Microsoft\Windows\CurrentVersion\Run"; \
  ValueType: string; ValueName: "{#MyAppName}"; ValueData: """{app}\{#MyAppExeName}"""; \
  Flags: uninsdeletevalue

[UninstallDelete]
; Remove entire app folder including cache, tracks and settings
Type: filesandordirs; Name: "{app}"

[UninstallRun]
; 1. Завершаем процесс плеера перед удалением файлов
; Без этого Windows блокирует удаление exe и папка остаётся после удаления программы
Filename: "taskkill.exe"; Parameters: "/f /im {#MyAppExeName}"; \
  Flags: runhidden; RunOnceId: "KillSoundService"
Filename: "taskkill.exe"; Parameters: "/f /im music_player_v3.exe"; \
  Flags: runhidden; RunOnceId: "KillLegacyProcess"

; 2. Миграция: удаляем старый Task Scheduler trigger (если остался от 1.4.12 и ниже)
Filename: "schtasks.exe"; Parameters: "/delete /tn ""SoundService"" /f"; \
  Flags: runhidden; RunOnceId: "RemoveLegacyAutostartTask"

; 3. Миграция: удаляем старый HKCU\Run (был fallback в старых версиях)
Filename: "reg.exe"; Parameters: "delete ""HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"" /v ""Sound Service"" /f"; \
  Flags: runhidden; RunOnceId: "RemoveLegacyHKCURun"

; 4. Пауза чтобы ОС освободила файловые дескрипторы после завершения процесса
Filename: "cmd.exe"; Parameters: "/c ping -n 2 127.0.0.1 > nul"; \
  Flags: runhidden; RunOnceId: "WaitForProcessExit"

; 5. Remove desktop shortcut created programmatically via PowerShell (createDesktopShortcut)
; The [Icons] shortcut is removed automatically, but the PowerShell one may be at a different path
Filename: "powershell.exe"; \
  Parameters: "-Command ""Remove-Item -Path '$env:USERPROFILE\Desktop\Sound Service.lnk' -ErrorAction SilentlyContinue"""; \
  Flags: runhidden; RunOnceId: "RemoveDesktopShortcut"

[Icons]
; Desktop shortcut created at install time
Name: "{userdesktop}\Sound Service"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\{#MyAppExeName}"

[Run]
; 1. Install VC++ Redistributable silently (if required version is not installed)
Filename: "{tmp}\vc_redist.x64.exe"; Parameters: "/install /quiet /norestart"; \
  StatusMsg: "Installing Visual C++ Runtime..."; \
  Flags: waituntilterminated; Check: ShouldInstallVCRedist

; 2. Миграция при апгрейде: убираем старый Task Scheduler trigger
; (использовался до 1.4.12, теперь автозапуск через HKLM\Run в [Registry])
Filename: "schtasks.exe"; Parameters: "/delete /tn ""SoundService"" /f"; \
  Flags: runhidden

; 3. Миграция: убираем старый HKCU\Run fallback
Filename: "reg.exe"; Parameters: "delete ""HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"" /v ""Sound Service"" /f"; \
  Flags: runhidden

; 4. Launch Sound Service after installation
Filename: "{app}\{#MyAppExeName}"; Description: "Launch Sound Service"; Flags: nowait postinstall

[Code]
// Check VC++ 2015-2022 version via registry.
// Required version >= 14.40 (Visual Studio 2022 17.x).
function VCRedistInstalled(): Boolean;
var
  installed: Cardinal;
  version: String;
  major, minor: Integer;
  dotPos: Integer;
  verPart: String;
begin
  Result := False;
  // Registry key for VC++ 2015-2022 x64
  if not RegQueryDWordValue(HKLM,
      'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64',
      'Installed', installed) then Exit;
  if installed <> 1 then Exit;

  if not RegQueryStringValue(HKLM,
      'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64',
      'Version', version) then Exit;

  // Format: "v14.XX.YYYYY" - need minimum v14.40
  // Strip leading 'v'
  if (Length(version) > 1) and (version[1] = 'v') then
    version := Copy(version, 2, Length(version) - 1);

  // Get major.minor (up to second dot)
  dotPos := Pos('.', version);
  if dotPos = 0 then Exit;
  major := StrToIntDef(Copy(version, 1, dotPos - 1), 0);

  verPart := Copy(version, dotPos + 1, Length(version) - dotPos);
  dotPos := Pos('.', verPart);
  if dotPos > 0 then
    verPart := Copy(verPart, 1, dotPos - 1);
  minor := StrToIntDef(verPart, 0);

  // major=14, minor>=40 -> VS 2022 (sufficient for the app)
  Result := (major > 14) or ((major = 14) and (minor >= 40));
end;

procedure InstallVCRedistFailed();
begin
  MsgBox(
    'Failed to automatically install Microsoft Visual C++ Redistributable.' + #13#10 +
    'Please install it manually:' + #13#10 +
    '1. Open the installation folder' + #13#10 +
    '2. Run VC_redist.x64.exe' + #13#10 +
    '3. After installation, launch Sound Service',
    mbError, MB_OK
  );
end;

// Принудительно завершаем процесс плеера перед установкой,
// чтобы установщик мог перезаписать файлы без перезагрузки ПК.
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ResultCode: Integer;
begin
  Result := '';
  // Убиваем по имени exe (SoundService.exe) и по внутреннему Flutter-имени
  Exec('taskkill.exe', '/f /im {#MyAppExeName}', '', SW_HIDE,
    ewWaitUntilTerminated, ResultCode);
  Exec('taskkill.exe', '/f /im music_player_v3.exe', '', SW_HIDE,
    ewWaitUntilTerminated, ResultCode);
  // Короткая пауза чтобы ОС освободила файловые дескрипторы
  Sleep(1000);
end;

function InitializeSetup(): Boolean;
begin
  Result := True;
end;

// Only install VC++ if required version is not found
function ShouldInstallVCRedist(): Boolean;
begin
  Result := not VCRedistInstalled();
end;

// After installation check that VC++ is now present
procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    if not VCRedistInstalled() then
      InstallVCRedistFailed();
  end;
end;
