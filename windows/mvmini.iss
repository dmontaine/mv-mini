; MV Mini -- the Windows installer, made with Inno Setup 7 (jrsoftware.org).  For the person who installs it alone: no
; administrator's rights, in a folder of their choosing (%LOCALAPPDATA%\Programs\MV Mini unless changed), with the server and
; the record browser in the Start menu, the programs on PATH when asked for, and an uninstaller in Windows' Settings.
; The files are the ones of the zip (.\build.ps1 release), so both give the same programs.  A newer version installs over the
; older one.  The database folder is made by the server, outside the program's folder, and no install or uninstall touches it.
; Nothing starts by itself when Windows does.
; Compile:  .\build.ps1 installer
;      or:  ISCC /DVersion=0.3.0.1 /DFiles=C:\path\win-mvmini-0.3.0.1 /OC:\out windows\mvmini.iss

#ifndef Version
  #error Version is not given
#endif

[Setup]
AppId={{B1B6C5F4-0C0B-4E0C-9C57-3B7C1E6C2D19}
AppName=MV Mini
AppVersion={#Version}
AppVerName=MV Mini {#Version}
AppPublisher=Donald Montaine
AppCopyright=Copyright (c) Donald Montaine
AppPublisherURL=https://www.mv-mini.org
AppSupportURL=https://www.mv-mini.org
VersionInfoVersion={#Version}
VersionInfoDescription=MV Mini Setup
VersionInfoProductName=MV Mini
DefaultDirName={localappdata}\Programs\MV Mini
DisableDirPage=no
DisableProgramGroupPage=yes
DefaultGroupName=MV Mini
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
; 1903: the UTF-8 code page the programs ask for
MinVersion=10.0.18362
ChangesEnvironment=yes
UninstallDisplayName=MV Mini
UninstallDisplayIcon={app}\bin\mvbrowser.exe
OutputBaseFilename=win-mvmini-{#Version}-setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
; a server that is running is asked to stop first, so its files can be replaced
CloseApplications=yes
RestartApplications=no

[Tasks]
Name: "addpath"; Description: "Add MV Mini's programs to PATH, so that they run from any window opened afterwards"

[Files]
Source: "{#Files}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
; through cmd, so that the window stays and says why when the server could not start
Name: "{group}\MV Mini Server"; Filename: "{cmd}"; Parameters: "/d /s /c ""title MV Mini Server & ""{app}\bin\mvmini-server.exe"" ""{code:DataFolder}"" || pause"""; WorkingDir: "{app}"; IconFilename: "{app}\bin\mvbrowser.exe"; Comment: "Serves {code:DataFolder} on this computer until its window is closed"
Name: "{group}\MV Mini Browser"; Filename: "{app}\bin\mvbrowser.exe"; Comment: "Looks at and changes the records of a running server"
Name: "{group}\Using MV Mini"; Filename: "{app}\book\Using-MV-Mini.pdf"
Name: "{group}\Uninstall MV Mini"; Filename: "{uninstallexe}"

[Code]
const
  EnvKey = 'Environment';

var
  DataPage: TInputDirWizardPage;

function DataFolder(Param: String): String;
begin
  Result := RemoveBackslashUnlessRoot(DataPage.Values[0]);
end;

procedure InitializeWizard;
begin
  DataPage := CreateInputDirPage(wpSelectDir, 'Database Folder', 'Where should MV Mini keep your databases?',
    'The MV Mini Server in the Start menu serves this folder, and makes it when it first starts.  Uninstalling MV Mini never removes it.' + #13#10#13#10 +
    'Choose a folder on this computer''s own disk, inside your user folder, and not one that a service such as OneDrive copies.',
    False, 'mvmini-data');
  DataPage.Add('');
  { /DATADIR=... for an install without questions; else what was chosen the last time }
  DataPage.Values[0] := ExpandConstant('{param:DATADIR|}');
  if DataPage.Values[0] = '' then
    DataPage.Values[0] := GetPreviousData('DataFolder', ExpandConstant('{%USERPROFILE}\mvmini-data'));
end;

procedure RegisterPreviousData(PreviousDataKey: Integer);
begin
  SetPreviousData(PreviousDataKey, 'DataFolder', DataFolder(''));
end;

{ A is B, or a folder inside it }
function Inside(A, B: String): Boolean;
begin
  Result := Pos(AddBackslash(Lowercase(B)), AddBackslash(Lowercase(A))) = 1;
end;

{ what is wrong with the database folder; '' when nothing }
function DataFault: String;
var
  D: String;
begin
  Result := '';
  D := DataFolder('');
  if (Length(D) < 3) or (Copy(D, 2, 2) <> ':\') then
    Result := 'Give the database folder as a full path on this computer, such as C:\Users\you\mvmini-data.'
  else if (Pos('%', D) > 0) or (Pos('"', D) > 0) then
    Result := 'The database folder''s name may not hold % or ".'
  else if Inside(D, WizardDirValue) or Inside(WizardDirValue, D) then
    Result := 'Keep the database folder apart from the folder MV Mini is installed in.';
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  Why: String;
begin
  Result := True;
  { without questions there is nobody to answer a message: PrepareToInstall stops it, with an exit code and a line in the log }
  if (CurPageID = DataPage.ID) and not WizardSilent then
  begin
    Why := DataFault;
    Result := Why = '';
    if not Result then MsgBox(Why, mbError, MB_OK);
  end;
end;

{ an install without questions never shows the page }
function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  Result := DataFault;
end;

function UpdateReadyMemo(Space, NewLine, MemoUserInfoInfo, MemoDirInfo, MemoTypeInfo, MemoComponentsInfo, MemoGroupInfo, MemoTasksInfo: String): String;
begin
  Result := MemoDirInfo + NewLine + NewLine + 'Database folder:' + NewLine + Space + DataFolder('');
  if MemoTasksInfo <> '' then Result := Result + NewLine + NewLine + MemoTasksInfo;
end;

{ Dir put at the end of the person's own PATH, or taken out of it.  All else in it stays to the letter, and one that needs no
  change is not written. }
procedure SetPath(Dir: String; There: Boolean);
var
  Old, Now: String;
  P: Integer;
begin
  if not RegQueryStringValue(HKCU, EnvKey, 'Path', Old) then
  begin
    { there, but not read: never written over }
    if RegValueExists(HKCU, EnvKey, 'Path') then Exit;
    Old := '';
  end;
  Now := Old;
  P := Pos(';' + Lowercase(Dir) + ';', ';' + Lowercase(Now) + ';');
  if There then
  begin
    if P > 0 then Exit;
    { one that ends in ; ends so again }
    if (Now <> '') and (Now[Length(Now)] = ';') then Now := Now + Dir + ';'
    else if Now <> '' then Now := Now + ';' + Dir
    else Now := Dir;
  end
  else
    while P > 0 do
    begin
      { with the ; after it, or, when it is the last, the one before }
      if P + Length(Dir) <= Length(Now) then Delete(Now, P, Length(Dir) + 1)
      else if P > 1 then Delete(Now, P - 1, Length(Dir) + 1)
      else Now := '';
      P := Pos(';' + Lowercase(Dir) + ';', ';' + Lowercase(Now) + ';');
    end;
  if Now = Old then Exit;
  if Now = '' then RegDeleteValue(HKCU, EnvKey, 'Path')
  else RegWriteExpandStringValue(HKCU, EnvKey, 'Path', Now);
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then SetPath(ExpandConstant('{app}\bin'), WizardIsTaskSelected('addpath'));
end;

{ a server that is running holds its own file }
function ServerRuns: Boolean;
var
  F: TFileStream;
  Exe: String;
begin
  Result := False;
  Exe := ExpandConstant('{app}\bin\mvmini-server.exe');
  if not FileExists(Exe) then Exit;
  try
    F := TFileStream.Create(Exe, fmOpenReadWrite or fmShareDenyNone);
    F.Free;
  except
    Result := True;
  end;
end;

function InitializeUninstall: Boolean;
begin
  Result := True;
  while Result and ServerRuns do
    if UninstallSilent then Result := False
    else Result := MsgBox('MV Mini Server is running.  Close its window, then choose Retry.', mbError, MB_RETRYCANCEL) = IDRETRY;
end;

var
  KeptData: String;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
  begin
    SetPath(ExpandConstant('{app}\bin'), False);
    KeptData := GetPreviousData('DataFolder', '');
  end
  else if (CurUninstallStep = usDone) and not UninstallSilent and (KeptData <> '') and DirExists(KeptData) then
    MsgBox('Your databases are still in ' + KeptData + '.  Delete that folder yourself if you no longer want them.', mbInformation, MB_OK);
end;
