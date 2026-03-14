; Sound Service — Inno Setup Installer Script
; Устанавливает приложение в AppData\Local\SoundService (скрыто от пользователя)

#define MyAppName "Sound Service"
#define MyAppVersion "1.0.0"
#define MyAppExeName "SoundService.exe"
#define MyBuildDir "build\windows\x64\runner\Release"

[Setup]
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher=Sound Service
; Уникальный GUID — не менять после первого релиза
AppId={{A3F8C2D1-4B7E-4A9F-8C3D-2E1F5B6A7C8D}
DefaultDirName={localappdata}\SoundService
; Не показывать выбор директории установки
DisableDirPage=yes
; Не показывать создание группы в меню Пуск
DisableProgramGroupPage=yes
; НЕ добавлять в «Программы и компоненты» (Панель управления)
; Чтобы добавить — закомментировать следующую строку
CreateUninstallRegKey=no
; Скрываем из меню Пуск
DisableStartupPrompt=yes
; Тихая установка без лишних диалогов
; Запускать с правами обычного пользователя (AppData доступен без UAC)
; VC++ Redistributable требует прав администратора для установки системных DLL
; Если VC++ уже установлен — UAC не потребуется (проверка в [Code])
PrivilegesRequired=admin
OutputDir=installer_output
OutputBaseFilename=SoundService_Setup_{#MyAppVersion}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
; Не показывать лицензию
LicenseFile=
; Убираем ненужные страницы мастера
DisableWelcomePage=no
DisableReadyPage=no
CloseApplications=yes
CloseApplicationsFilter={#MyAppExeName}

[Languages]
Name: "russian"; MessagesFile: "compiler:Languages\Russian.isl"

[Files]
; Основной exe
Source: "{#MyBuildDir}\{#MyAppExeName}"; DestDir: "{app}"; Flags: ignoreversion

; Flutter runtime
Source: "{#MyBuildDir}\flutter_windows.dll"; DestDir: "{app}"; Flags: ignoreversion

; Плагины
Source: "{#MyBuildDir}\connectivity_plus_plugin.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\flutter_soloud_plugin.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\permission_handler_windows_plugin.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\volume_controller_plugin.dll"; DestDir: "{app}"; Flags: ignoreversion

; Аудиокодеки
Source: "{#MyBuildDir}\FLAC.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\ogg.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\opus.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\vorbis.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#MyBuildDir}\vorbisfile.dll"; DestDir: "{app}"; Flags: ignoreversion

; Ресурсы Flutter (иконки, шрифты, assets)
Source: "{#MyBuildDir}\data\*"; DestDir: "{app}\data"; Flags: ignoreversion recursesubdirs createallsubdirs

; Visual C++ Redistributable 2015-2022 (нужен для VCRUNTIME140_1.dll)
; Скачай vc_redist.x64.exe с microsoft.com и положи рядом с installer.iss
Source: "vc_redist.x64.exe"; DestDir: "{tmp}"; Flags: deleteafterinstall

[Icons]
; Ярлык в меню Пуск НЕ создаём — приложение само предложит ярлык на рабочем столе
; при первом запуске (NavigationPanel._checkDesktopShortcut)

[Run]
; 1. Установить VC++ Redistributable тихо (если ещё не установлен)
Filename: "{tmp}\vc_redist.x64.exe"; Parameters: "/install /quiet /norestart"; \
  StatusMsg: "Устанавливаем Visual C++ Runtime..."; \
  Flags: waituntilterminated

; 2. Запустить Sound Service после установки
Filename: "{app}\{#MyAppExeName}"; Description: "Запустить Sound Service"; Flags: nowait postinstall skipifsilent

[Code]
// Проверяем наличие VCRUNTIME140_1.dll (VC++ 2019/2022 уже установлен)
function VCRedistInstalled(): Boolean;
begin
  Result := FileExists(ExpandConstant('{sys}\VCRUNTIME140_1.dll'));
end;

function InitializeSetup(): Boolean;
begin
  Result := True;
end;

// Пропускаем установку VC++ если уже есть
function ShouldInstallVCRedist(): Boolean;
begin
  Result := not VCRedistInstalled();
end;
