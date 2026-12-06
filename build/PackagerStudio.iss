; Packager Studio + branded PSADT 4.1.8 template - per-user setup (no admin rights needed).
; Built by build\Build-Installer.ps1 (locally or in GitHub Actions):
;   ISCC.exe /DAppVersion=1.0.1 /DStage=<staged files> /O<output folder> PackagerStudio.iss
; The shortcuts start the signed Windows PowerShell with the scripts - no compiled script EXE
; (PS2EXE-style binaries are flagged by Microsoft Defender for Endpoint). No desktop shortcut.

#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif
#ifndef Stage
  #define Stage "out\stage"
#endif
#define PowerShell "{sys}\WindowsPowerShell\v1.0\powershell.exe"

[Setup]
AppId={{6F1B7C1E-3C55-4C3A-9D44-5A7E2B0D9A11}
AppName=Packager Studio
AppVersion={#AppVersion}
AppVerName=Packager Studio {#AppVersion}
AppPublisher=Packager Studio
VersionInfoVersion={#AppVersion}
VersionInfoDescription=Packager Studio and PSADT template setup
DefaultDirName={localappdata}\Programs\PackagerStudio
DefaultGroupName=Packager Studio
DisableProgramGroupPage=yes
DisableDirPage=auto
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputBaseFilename=PackagerStudio-Setup-{#AppVersion}
SetupIconFile=PackagerStudio.ico
UninstallDisplayIcon={app}\PackagerStudio.ico
UninstallDisplayName=Packager Studio
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=no

[Files]
Source: "{#Stage}\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs ignoreversion

[Dirs]
; Packages built by the user are never removed by the uninstaller.
Name: "{app}\Packages"; Flags: uninsneveruninstall

[InstallDelete]
; Shortcuts made by Create-Shortcut.ps1 in older versions.
Type: files; Name: "{userprograms}\Packager Studio.lnk"
Type: files; Name: "{userprograms}\* Packaging Console.lnk"

[Icons]
Name: "{group}\Packager Studio"; Filename: "{#PowerShell}"; Parameters: "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ""{app}\PackagerStudio\PackagerStudio.ps1"""; WorkingDir: "{app}\PackagerStudio"; IconFilename: "{app}\PackagerStudio.ico"; Comment: "Analyze, reverse engineer, research, check and test installers"
Name: "{group}\Packaging Console"; Filename: "{#PowerShell}"; Parameters: "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Minimized -File ""{app}\New-ADTPackage-GUI.ps1"""; WorkingDir: "{app}"; IconFilename: "{app}\PackagerStudio.ico"; Comment: "Build PSAppDeployToolkit packages"
Name: "{group}\Packages folder"; Filename: "{app}\Packages"

[Run]
Filename: "{#PowerShell}"; Parameters: "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ""{app}\PackagerStudio\PackagerStudio.ps1"""; WorkingDir: "{app}\PackagerStudio"; Description: "Start Packager Studio"; Flags: postinstall nowait skipifsilent
