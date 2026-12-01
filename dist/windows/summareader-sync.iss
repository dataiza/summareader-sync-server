; The Windows download: the console with its server beside it, installed
; instead of unpacked. package-release.sh fills AppVersion from version.go and
; SourceDir with the staged directory, so neither is written down here.
; The installer is unsigned; RUNNING.md says what SmartScreen will do about it.

#ifndef AppVersion
  #error AppVersion is passed by scripts/package-release.sh (/DAppVersion=...)
#endif
#ifndef SourceDir
  #error SourceDir is passed by scripts/package-release.sh (/DSourceDir=...)
#endif
#ifndef OutDir
  #define OutDir "."
#endif

[Setup]
; Fixed for good: a changed AppId makes the next release install beside this
; one instead of over it.
AppId={{8F3B6C1E-52D4-4A7B-9E0A-6D2C41B7A5F3}
AppName=SummaReader Sync
AppVersion={#AppVersion}
AppPublisher=Dataiza
DefaultDirName={autopf}\SummaReader Sync
DefaultGroupName=SummaReader Sync
; Per user without asking by default; the dialog offers all users, which is
; what a machine that will also run the system service wants.
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutDir}
OutputBaseFilename=summareader-sync-console-windows-x64-setup
UninstallDisplayIcon={app}\summareader_sync_console.exe
LicenseFile={#SourceDir}\LICENSE
Compression=lzma2
SolidCompression=yes

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{group}\SummaReader Sync"; Filename: "{app}\summareader_sync_console.exe"
Name: "{autodesktop}\SummaReader Sync"; Filename: "{app}\summareader_sync_console.exe"; Tasks: desktopicon

[Tasks]
Name: "desktopicon"; Description: "Create a desktop icon"; Flags: unchecked

[Run]
; Upgrading over a running user service closes it to replace its file; this
; starts it again. With no user service installed it fails, which Setup
; ignores. As the user who ran Setup, whose service it is, even when Setup
; was elevated for an all-users install.
Filename: "{app}\summareader-sync.exe"; Parameters: "service start --user"; Flags: runhidden runasoriginaluser
Filename: "{app}\summareader_sync_console.exe"; Description: "Start SummaReader Sync"; Flags: nowait postinstall skipifsilent

; The server's own service entries are removed with the program, so a Run key
; or a Windows service never points at a deleted file. A failure (nothing
; installed, or no administrator rights for the system one) is ignored. The
; library is not removed.
[UninstallRun]
Filename: "{app}\summareader-sync.exe"; Parameters: "service uninstall --user"; Flags: runhidden; RunOnceId: "ServiceUninstallUser"
Filename: "{app}\summareader-sync.exe"; Parameters: "service uninstall --system"; Flags: runhidden; RunOnceId: "ServiceUninstallSystem"
