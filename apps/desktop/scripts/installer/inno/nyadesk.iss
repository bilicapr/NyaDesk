; Keep this AppId and the machine-wide 64-bit install mode across releases.
#define ProductId "{21628DD9-8CCE-4674-A44B-400F99D7AE53}"

[Setup]
AppId={{#ProductId}
AppName=NyaDesk
AppVersion={#AppVersion}
AppPublisher=NyaDesk
AppPublisherURL=https://github.com/bilicapr/NyaDesk
VersionInfoVersion={#AppVersion}.0
VersionInfoProductVersion={#AppVersion}.0
VersionInfoDescription=NyaDesk Installer
DefaultDirName={autopf}\NyaDesk
DefaultGroupName=NyaDesk
DisableDirPage=auto
DisableProgramGroupPage=yes
UsePreviousAppDir=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
SetupMutex=Global\NyaDeskSetup
SetupIconFile={#SetupIcon}
UninstallDisplayIcon={app}\nyadesk.exe
CloseApplications=yes
CloseApplicationsFilter=nyadesk.exe,nyadesk-net.exe,nyadesk-host.exe
RestartApplications=no
Compression=lzma2/max
SolidCompression=yes
OutputBaseFilename=NyaDesk-Setup-{#AppVersion}

[Tasks]
Name: desktopicon; Description: "{cm:CreateDesktopIcon}"; Flags: unchecked

[Files]
Source: "{#PayloadDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\NyaDesk"; Filename: "{app}\nyadesk.exe"; WorkingDir: "{app}"
Name: "{autodesktop}\NyaDesk"; Filename: "{app}\nyadesk.exe"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\nyadesk.exe"; WorkingDir: "{app}"; Description: "{cm:LaunchProgram,NyaDesk}"; Flags: nowait postinstall skipifsilent

[CustomMessages]
ChooseSameDirectory=NyaDesk is already installed in %1. To move it to a different directory, uninstall it first.

[Code]
const
  UninstallRoot = 'Software\Microsoft\Windows\CurrentVersion\Uninstall';
  CurrentKey = UninstallRoot + '\{#ProductId}_is1';
  LegacyTool = 'NyaDeskMaintenance.exe';
  LegacyUninstallArgument = ' --start-uninstaller';

function NormalizedPath(Path: String): String;
begin
  Result := '';
  Path := Trim(Path);
  StringChangeEx(Path, '/', '\', True);
  if (Length(Path) >= 2) and (Path[1] = '"') and (Path[Length(Path)] = '"') then
    Path := Copy(Path, 2, Length(Path) - 2);
  // Use absolute drive or UNC paths only; don't resolve a relative registry value
  // against Setup's working directory or interpret registry text as a constant.
  if (Length(Path) >= 3) and ((Copy(Path, 2, 2) = ':\') or (Copy(Path, 1, 2) = '\\')) then
    Result := RemoveBackslashUnlessRoot(ExpandFileName(Path));
end;

function SamePath(const First, Second: String): Boolean;
var
  Path: String;
begin
  Path := NormalizedPath(First);
  Result := (Path <> '') and (CompareText(Path, NormalizedPath(Second)) = 0);
end;

function IsLegacyId(const Id: String): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (Length(Id) <> 38) or (Id[1] <> '{') or (Id[38] <> '}') then
    Exit;
  for I := 2 to 37 do
    if (I = 10) or (I = 15) or (I = 20) or (I = 25) then begin
      if Id[I] <> '-' then Exit;
    end else if Pos(Uppercase(Id[I]), '0123456789ABCDEF') = 0 then
      Exit;
  Result := True;
end;

function MatchesLegacyUninstaller(const Command, AppDir: String): Boolean;
var
  Executable: String;
begin
  Executable := Trim(Command);
  if (Length(Executable) > Length(LegacyUninstallArgument)) and
     (CompareText(Copy(Executable, Length(Executable) - Length(LegacyUninstallArgument) + 1,
                       Length(LegacyUninstallArgument)), LegacyUninstallArgument) = 0) then
    Executable := Trim(Copy(Executable, 1, Length(Executable) - Length(LegacyUninstallArgument)));
  Result := SamePath(Executable, AddBackslash(AppDir) + LegacyTool);
end;

procedure RemoveLegacyEntries(const Root: Integer; const AppDir: String;
  var Removed, Failed: Boolean);
var
  Ids, Children: TArrayOfString;
  I: Integer;
  Key, Name, Publisher, Location, Command: String;
begin
  if not RegGetSubkeyNames(Root, UninstallRoot, Ids) then Exit;
  for I := 0 to GetArrayLength(Ids) - 1 do begin
    Key := UninstallRoot + '\' + Ids[I];
    if IsLegacyId(Ids[I]) and
       RegQueryStringValue(Root, Key, 'DisplayName', Name) and (CompareText(Name, 'NyaDesk') = 0) and
       RegQueryStringValue(Root, Key, 'Publisher', Publisher) and (CompareText(Publisher, 'NyaDesk') = 0) and
       RegQueryStringValue(Root, Key, 'InstallLocation', Location) and SamePath(Location, AppDir) and
       RegQueryStringValue(Root, Key, 'UninstallString', Command) and MatchesLegacyUninstaller(Command, AppDir) and
       RegGetSubkeyNames(Root, Key, Children) and (GetArrayLength(Children) = 0) then begin
      // Never execute the old uninstaller: its operation log owns the same files
      // we just installed. Delete only the matched legacy registry leaf.
      if RegDeleteKeyIncludingSubkeys(Root, Key) then begin
        Log('Removed legacy NyaDesk uninstall entry: ' + Key);
        Removed := True;
      end else begin
        Failed := True;
        Log('Could not remove legacy NyaDesk uninstall entry: ' + Key);
      end;
    end;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  PreviousDir: String;
begin
  Result := '';
  if RegQueryStringValue(HKA, CurrentKey, 'Inno Setup: App Path', PreviousDir) and
     (PreviousDir <> '') and not SamePath(PreviousDir, WizardDirValue) then
    Result := FmtMessage(CustomMessage('ChooseSameDirectory'), [PreviousDir]);
end;

procedure RetireLegacyUninstaller(const AppDir: String);
var
  OldTool, ShortcutFile: String;
  Shell, Shortcut: Variant;
begin
  OldTool := AddBackslash(AppDir) + LegacyTool;
  if FileExists(OldTool) and not DeleteFile(OldTool) then begin
    Log('Could not retire legacy NyaDesk maintenance tool: ' + OldTool);
    Exit;
  end;
  // Older builds created this per-user uninstaller link. Leave it alone if it
  // was repointed, or if it belongs to a different installation.
  ShortcutFile := ExpandConstant('{userprograms}\NyaDesk\卸载 NyaDesk.lnk');
  if FileExists(ShortcutFile) then begin
    try
      Shell := CreateOleObject('WScript.Shell');
      Shortcut := Shell.CreateShortcut(ShortcutFile);
      if SamePath(Shortcut.TargetPath, OldTool) and not DeleteFile(ShortcutFile) then
        Log('Could not remove legacy NyaDesk uninstaller shortcut.');
    except
      Log('Could not inspect legacy NyaDesk uninstaller shortcut.');
    end;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  AppDir, RegisteredDir, Version: String;
  Removed, Failed: Boolean;
begin
  if CurStep <> ssPostInstall then Exit;
  AppDir := ExpandConstant('{app}');
  if not (RegQueryStringValue(HKA, CurrentKey, 'Inno Setup: App Path', RegisteredDir) and
          SamePath(RegisteredDir, AppDir) and
          RegQueryStringValue(HKA, CurrentKey, 'DisplayVersion', Version) and
          (Version = '{#AppVersion}')) then begin
    Log('New NyaDesk uninstall entry not verified; skipping legacy migration.');
    Exit;
  end;
  Removed := False;
  Failed := False;
  RemoveLegacyEntries(HKCU32, AppDir, Removed, Failed);
  RemoveLegacyEntries(HKCU64, AppDir, Removed, Failed);
  if IsAdminInstallMode then begin
    RemoveLegacyEntries(HKLM32, AppDir, Removed, Failed);
    RemoveLegacyEntries(HKLM64, AppDir, Removed, Failed);
  end;
  if Removed and not Failed then RetireLegacyUninstaller(AppDir);
end;
