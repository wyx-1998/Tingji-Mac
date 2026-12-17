; 伢记 · 小伢儿的会议助手 (yaji-meeting) Windows 一键安装脚本 (Inno Setup 6)
; 免管理员权限安装至 %LOCALAPPDATA%\Programs\YajiMeeting
; 用户会议数据、模型与配置保存在 %LOCALAPPDATA%\YajiMeeting（升级或卸载不会丢失）

#ifndef AppVersion
  #define AppVersion "0.8.1"
#endif
#ifndef StageDir
  #define StageDir "..\..\dist\stage"
#endif
#ifndef OutputDir
  #define OutputDir "..\..\dist\installer"
#endif

[Setup]
AppId={{8E92D6F4-4B7A-4D7E-A71E-77C9E4F51A09}
AppName=伢记 · 小伢儿的会议助手
AppVersion={#AppVersion}
AppVerName=伢记 {#AppVersion}
AppPublisher=yaji-meeting
AppPublisherURL=https://github.com/wyx-1998/yaji-meeting
AppSupportURL=https://github.com/wyx-1998/yaji-meeting/issues
DefaultDirName={localappdata}\Programs\YajiMeeting
DefaultGroupName=伢记 · 会议助手
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
OutputBaseFilename=YajiMeeting-Setup-{#AppVersion}-win-x64
Compression=lzma2/fast
SolidCompression=no
WizardStyle=modern
CloseApplications=yes
RestartApplications=no
UninstallDisplayIcon={app}\YajiMeeting.exe
UninstallDisplayName=伢记 · 小伢儿的会议助手 ({#AppVersion})

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式 (Create a desktop shortcut)"; GroupDescription: "快捷方式 (Shortcuts):"
Name: "autostart"; Description: "开机自动进驻桌面 (Start YajiMeeting on Windows login)"; GroupDescription: "启动选项 (Startup):"; Flags: unchecked

[Files]
Source: "{#StageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\伢记 · 会议助手"; Filename: "{app}\YajiMeeting.exe"
Name: "{group}\卸载 伢记"; Filename: "{uninstallexe}"
Name: "{autodesktop}\伢记 · 会议助手"; Filename: "{app}\YajiMeeting.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "YajiMeeting"; ValueData: """{app}\YajiMeeting.exe"""; Flags: uninsdeletevalue; Tasks: autostart

[Run]
Filename: "{app}\YajiMeeting.exe"; Description: "立即启动 伢记 · 会议助手 (Launch YajiMeeting)"; Flags: nowait postinstall skipifsilent
