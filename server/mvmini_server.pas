{ mvmini-server -- serves one MV Mini database to many client programs, over TCP (with TLS if
  asked) or a Unix socket.  The service itself is unit MvServe; this is its command line.

      mvmini-server FOLDER [--host 127.0.0.1 | --host unix:/PATH] [--port 7171] [--token-file FILE]
                    [--admin-token-file FILE] [--tokens-file FILE] [--backup-dir DIR]
                    [--allow-uid N,..] [--allow-gid N,..] [--tls-cert FILE --tls-key FILE]
                    [--flush-within MS] [--no-sync] [--lua-dir DIR [--lua-path DIRS] [--lua-max-steps N] [--lua-max-mb N]]

  --admin-token-file: a second token, the only one that may DeleteFile, SetFileSync, SetLimits,
  Backup and SetAudit.  --tokens-file: instead of those two, one token per application, a line
  each: NAME TOKEN, or NAME TOKEN admin.  --backup-dir: a client's Backup names a plain folder,
  made inside DIR.  The token is read from --token-file (first line), or else from
  $MVMINI_TOKEN -- never from the command line.  Without either, on TCP, the server makes one
  into FOLDER/server.token (mode 0600) and keeps it there for its next start; on Windows it is
  saved for the user's own programs too (MvSaved).  A token file
  other users may read is refused.  A Unix socket needs no token: it admits the server's own
  user, root and those given by --allow-uid / --allow-gid.  --no-sync: writes are not forced to
  disk one by one.  --tls-cert and --tls-key (PEM; the key in PKCS#8, which other users may not
  read) make every TCP connection use TLS.

  --lua-dir: every NAME.lua in DIR is a set of commands NAME.FUNCTION, which clients run with
  CallExtension / call (clients/lua/mvserver.lua says how to write one).  The server needs Lua 5.4
  (liblua5.4.so.0) for it, and mvserver.lua, mvmini.lua and mvrec.lua: from --lua-path (folders,
  ';' between), else from ../lib/mvmini-lua or ../clients/lua beside this program (an install,
  or the source tree's bin).  A command
  may run --lua-max-steps Lua instructions (default 100000000) and a session's Lua may use
  --lua-max-mb MB (default 64).
  --flush-within MS: writes are answered before they are on the disk, and flushed within MS
  milliseconds.  Much faster for one client writing record by record; a power cut or a system
  crash CAN LOSE THE LAST MOMENT'S ACKNOWLEDGED WRITES, though each file still opens whole,
  as it was a moment before.  Killing the server loses nothing.  Commits over several files, and
  files set to MV_SYNC_ON, are still on the disk before they are answered.
  --check FOLDER: reads every entry of every file of a folder no program has open (a backup, for
  one), checks it, changes nothing, and says what it found; it serves nothing.  Exit status 0:
  all whole; 1: something is damaged or missing; 2: it could not be checked; 3: nothing damaged,
  but a file's end was cut short (a crash, or an incomplete copy).
  --version: the release, the build and the protocols it speaks. }
program mvmini_server;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses
  { cmem: the C library's malloc, whose threads share their heaps -- FPC's own heap gives each
    thread pages of its own, about 110 KB of memory per idle connection }
  {$IFDEF UNIX}cmem, cthreads, {$ENDIF}SysUtils, {$IFDEF UNIX}BaseUnix{$ELSE}MvOs{$ENDIF},
  MvMini, MvEngine, MvProto, MvExt, MvServe, MvCheck, MvLua{$IFDEF WINDOWS}, MvSaved{$ENDIF};

procedure Usage;
begin
{$IFDEF WINDOWS}
  { no Unix sockets here, so neither unix: nor --allow-uid / --allow-gid (still accepted, to no effect) }
  WriteLn('usage: mvmini-server FOLDER [--host 127.0.0.1] [--port 7171] [--token-file FILE]');
  WriteLn('                    [--admin-token-file FILE] [--tokens-file FILE] [--backup-dir DIR]');
  WriteLn('                    [--tls-cert FILE --tls-key FILE]');
{$ELSE}
  WriteLn('usage: mvmini-server FOLDER [--host 127.0.0.1|unix:/PATH] [--port 7171] [--token-file FILE]');
  WriteLn('                    [--admin-token-file FILE] [--tokens-file FILE] [--backup-dir DIR]');
  WriteLn('                    [--allow-uid N,..] [--allow-gid N,..] [--tls-cert FILE --tls-key FILE]');
{$ENDIF}
  WriteLn('                    [--flush-within MS] [--no-sync] [--lua-dir DIR [--lua-path DIRS] [--lua-max-steps N] [--lua-max-mb N]]');
  WriteLn('       mvmini-server --check FOLDER      (reads every entry of every file, changes nothing)');
  Halt(2);
end;

{ --check }
procedure Tell(const S: string);
begin
  WriteLn(S);
end;

procedure Fail(const Msg: string; Code: LongInt = 1);
begin
  WriteLn('mvmini-server: ' + Msg);
  Halt(Code);
end;

{ trimmed of spaces only (not tabs or line ends) }
function TrimSpaces(const S: string): string;
var
  A, B: LongInt;
begin
  A := 1;
  B := Length(S);
  while (A <= B) and (S[A] = ' ') do Inc(A);
  while (B >= A) and (S[B] = ' ') do Dec(B);
  Result := Copy(S, A, B - A + 1);
end;

{ trim( s, any chr( 13, 32, 9 ) ) }
function TrimBlanks(const S: string): string;
var
  A, B: LongInt;
begin
  A := 1;
  B := Length(S);
  while (A <= B) and (S[A] in [#13, ' ', #9]) do Inc(A);
  while (B >= A) and (S[B] in [#13, ' ', #9]) do Dec(B);
  Result := Copy(S, A, B - A + 1);
end;

{ str( valuint( s ) ) = s: a plain number that fits 32 bits, written the one way }
function IsPlainNumber(const S: string): Boolean;
var
  I: LongInt;
  V: QWord;
begin
  if (S = '') or (Length(S) > 10) then Exit(False);
  for I := 1 to Length(S) do
    if not (S[I] in ['0'..'9']) then Exit(False);
  if (Length(S) > 1) and (S[1] = '0') then Exit(False);
  V := StrToQWord(S);
  Result := V <= $FFFFFFFF;
end;

{ the words for an errno (fixed English, whatever the locale) }
function FsWords(Err: LongInt): string;
begin
  case Err of
    ESysENOENT: Result := 'no such file or directory';
    ESysEACCES, ESysEPERM: Result := 'access denied';
    ESysEISDIR: Result := 'is a directory';
    ESysENOTDIR: Result := 'not a directory';
    ESysENOSPC: Result := 'no space left on device';
    ESysEIO: Result := 'input/output error';
    ESysEEXIST: Result := 'already exists';
    ESysEINVAL: Result := 'invalid argument';
  else
    Result := LowerCase(SysErrorMessage(Err));
  end;
end;

{ how to make a secret file the owner's alone. On Windows the commands name the file and the user (DOMAIN\user, so a domain
  account is not taken for a local one), so they run as printed in PowerShell and in cmd alike. takeown makes you its owner
  (the server refuses a file someone else owns); /reset drops entries given to others by hand; /inheritance:r then drops
  those from the folder }
function PrivateHint(const Path: string): string;
{$IFDEF WINDOWS}
var
  Who: string;
{$ENDIF}
begin
{$IFDEF WINDOWS}
  Who := GetEnvironmentVariable('USERNAME');
  if GetEnvironmentVariable('USERDOMAIN') <> '' then Who := GetEnvironmentVariable('USERDOMAIN') + '\' + Who;
  Result := 'make it yours alone first: takeown /f "' + Path + '", icacls "' + Path + '" /reset, then icacls "' + Path +
    '" /inheritance:r /grant:r "' + Who + ':F"';
{$ELSE}
  Result := 'chmod o-rwx it first';
{$ENDIF}
end;

{ fs.GetPosixMode: True with the mode when the file is there }
function PosixMode(const Path: string; out Mode: LongWord): Boolean;
var
  St: Stat;
{$IFDEF WINDOWS}
  Known: Boolean;
{$ENDIF}
begin
  Mode := 0;
  Result := fpStat(Path, St) = 0;
{$IFDEF WINDOWS}
  { no mode bits: 0600, or 0666 when the file's ACL lets anyone else read, write or change it (or
    can't be read) }
  if Result then
    if OthersMayUse(Path, Known) then Mode := &666 else Mode := &600;
{$ELSE}
  if Result then Mode := St.st_mode and &7777;
{$ENDIF}
end;

{ fs.ReadAllText: the whole file, or False with Why }
function ReadAll(const Path: string; out Text, Why: string): Boolean;
var
  Fd: cint;
  N: TSsize;
  Buf: array[0..65535] of Byte;
begin
  Text := '';
  Why := '';
  Fd := fpOpen(Path, O_RDONLY or &2000000);
  if Fd < 0 then
  begin
    Why := FsWords(fpgeterrno);
    Exit(False);
  end;
  repeat
    N := fpRead(Fd, Buf[0], SizeOf(Buf));
    if (N < 0) and (fpgeterrno = ESysEINTR) then Continue;
    if N < 0 then
    begin
      Why := FsWords(fpgeterrno);
      fpClose(Fd);
      Exit(False);
    end;
    if N > 0 then
    begin
      SetLength(Text, Length(Text) + N);
      Move(Buf[0], Text[Length(Text) - N + 1], N);
    end;
  until N = 0;
  fpClose(Fd);
  Result := True;
end;

function TokenFrom(const Path: string): string;
var
  Md: LongWord;
  T, Why: string;
  Nl: LongInt;
begin
  if PosixMode(Path, Md) and ((Md and &007) <> 0) then
    Fail('other users may read the token file ' + Path + ': ' + PrivateHint(Path));
  if not ReadAll(Path, T, Why) then Fail('cannot read the token file ' + Path + ': ' + Why);
  Nl := Pos(#10, T);
  if Nl > 0 then T := Copy(T, 1, Nl - 1);
  Result := TrimBlanks(T);
end;

function ShownList(const S: string): string;
var
  K: LongInt;
begin
  Result := '';
  for K := 1 to DCount(S, FM) do
  begin
    if K > 1 then Result := Result + ' ';
    Result := Result + Part(S, FM, K);
  end;
end;

{ a folder, a file there: on Windows through MvOs (long and non-ASCII paths), not SysUtils }
function DirThere(const D: string): Boolean;
begin
  Result := {$IFDEF WINDOWS}IsFolder(D){$ELSE}DirectoryExists(D){$ENDIF};
end;

function FileThere(const F: string): Boolean;
{$IFDEF WINDOWS}
var
  St: Stat;
begin
  FillChar(St, SizeOf(St), 0);
  Result := (FpStat(F, St) = 0) and not FPS_ISDIR(St.st_mode);
end;
{$ELSE}
begin
  Result := FileExists(F);
end;
{$ENDIF}

{ fs.CreateDirAll( dir, &o700 ) }
procedure MakeDirs(const Dir: string);
var
  Parent: string;
begin
  if (Dir = '') or DirThere(Dir) then Exit;
  Parent := ExtractFileDir(ExcludeTrailingPathDelimiter(Dir));
  if (Parent <> '') and (Parent <> Dir) then MakeDirs(Parent);
  fpMkdir(Dir, &700);
end;

var
  Folder, Host, TokenFile, Token, AdminFile, AdminToken, BackupDir, AllowPeers, TablesFile: string;
  TlsCert, TlsKey, LuaDir, LuaPath, Cmds, A, Kind, Lst, One, Tf, Nt, EnvTok, ErrMsg, Why, TT: string;
  LuaSteps: Int64;
  LuaMB, Port, I, C, St: LongInt;
  SyncWrites, CheckOnly: Boolean;
  Md: LongWord;
  Fd: cint;
  W: TSsize;
{$IFDEF WINDOWS}
  Mine, Before: string;
{$ENDIF}
begin
{$IFDEF WINDOWS}
  Mine := '';
{$ENDIF}
  Host := '127.0.0.1';
  Folder := '';
  TokenFile := '';
  Token := '';
  AdminFile := '';
  AdminToken := '';
  BackupDir := '';
  AllowPeers := '';
  TablesFile := '';
  TlsCert := '';
  TlsKey := '';
  LuaDir := '';
  LuaPath := '';
  LuaSteps := 100000000;
  LuaMB := 64;
  Port := 7171;
  SyncWrites := True;
  CheckOnly := False;
  I := 1;
  while Length(ParamStr(I)) > 0 do
  begin
    A := ParamStr(I);
    if A = '--host' then begin Inc(I); Host := ParamStr(I); end
    else if A = '--port' then begin Inc(I); Port := ValInt(ParamStr(I)); end
    else if A = '--token-file' then begin Inc(I); TokenFile := ParamStr(I); end
    else if A = '--admin-token-file' then begin Inc(I); AdminFile := ParamStr(I); end
    else if (A = '--allow-uid') or (A = '--allow-gid') then
    begin
      { users or groups (numbers) besides the server's own user and root who may use a Unix socket }
      if A = '--allow-uid' then Kind := 'uid:' else Kind := 'gid:';
      Inc(I);
      Lst := ParamStr(I) + ',';
      while Length(Lst) > 1 do
      begin
        C := Pos(',', Lst);
        One := TrimSpaces(Copy(Lst, 1, C - 1));
        Lst := Copy(Lst, C + 1, MaxInt);
        if Length(One) = 0 then Continue;
        if not IsPlainNumber(One) then Fail(A + ' takes numbers: ' + One, 2);
        if Length(AllowPeers) > 0 then AllowPeers := AllowPeers + ',';
        AllowPeers := AllowPeers + Kind + One;
      end;
    end
    else if A = '--tokens-file' then begin Inc(I); TablesFile := ParamStr(I); end
    else if A = '--backup-dir' then begin Inc(I); BackupDir := ParamStr(I); end
    else if A = '--tls-cert' then begin Inc(I); TlsCert := ParamStr(I); end
    else if A = '--tls-key' then begin Inc(I); TlsKey := ParamStr(I); end
    else if A = '--no-sync' then SyncWrites := False
    else if A = '--flush-within' then
    begin
      Inc(I);
      if not IsPlainNumber(ParamStr(I)) or (Length(ParamStr(I)) > 5) or (ValInt(ParamStr(I)) < 1) or
         (ValInt(ParamStr(I)) > 60000) then
        Fail('--flush-within takes 1 to 60000 milliseconds', 2);
      ServeFlushWithin := ValInt(ParamStr(I));
    end
    else if A = '--check' then CheckOnly := True
    else if A = '--lua-dir' then begin Inc(I); LuaDir := ParamStr(I); end
    else if A = '--lua-path' then begin Inc(I); LuaPath := ParamStr(I); end
    else if A = '--lua-max-steps' then begin Inc(I); LuaSteps := ValLng(ParamStr(I)); end
    else if A = '--lua-max-mb' then begin Inc(I); LuaMB := ValInt(ParamStr(I)); end
    else if (A = '--help') or (A = '-h') then Usage
    else if A = '--version' then
    begin
      WriteLn('mvmini-server ' + VERSION + ', protocols ' + IntToStr(SERVER_MIN_PROTOCOL) +
              ' to ' + IntToStr(SERVER_PROTOCOL));
      Halt(0);
    end
    else
    begin
      if (Copy(A, 1, 1) = '-') or (Length(Folder) > 0) then Usage;
      Folder := A;
    end;
    Inc(I);
  end;
  if Length(Folder) = 0 then Usage;
  if (ServeFlushWithin > 0) and not SyncWrites then Fail('--flush-within and --no-sync: give one of them', 2);
  if CheckOnly then Halt(CheckFolder(Folder, @Tell));

  if Length(TlsKey) > 0 then
    { the key proves the server is this server: like a token, it is its owner's alone }
    if PosixMode(TlsKey, Md) and ((Md and &007) <> 0) then
      Fail('other users may read the TLS key ' + TlsKey + ': ' + PrivateHint(TlsKey));

  if Length(TablesFile) > 0 then
  begin
    if (Length(TokenFile) > 0) or (Length(AdminFile) > 0) then
      Fail('--tokens-file replaces --token-file and --admin-token-file: give it alone', 2);
    if PosixMode(TablesFile, Md) and ((Md and &007) <> 0) then
      Fail('other users may read the tokens file ' + TablesFile + ': ' + PrivateHint(TablesFile));
    if not ReadAll(TablesFile, TT, Why) then Fail('cannot read the tokens file ' + TablesFile + ': ' + Why);
    Token := TT + #10;                    { a line feed marks it as a table for Serve }
  end;
  if Length(AdminFile) > 0 then
  begin
    AdminToken := TokenFrom(AdminFile);
    if Length(AdminToken) = 0 then Fail('the admin token file is empty');
  end;
  if Length(TablesFile) > 0 then
    { the table, read above }
  else if Length(TokenFile) > 0 then
    Token := TokenFrom(TokenFile)
  else
  begin
    EnvTok := GetEnvironmentVariable('MVMINI_TOKEN');
    Token := TrimSpaces(EnvTok);
  end;

  { no token on TCP: the folder's own, made once }
  if (Length(Token) = 0) and (LowerCase(Copy(Host, 1, 5)) <> 'unix:') then
  begin
    Tf := Folder + {$IFDEF WINDOWS}'\server.token'{$ELSE}'/server.token'{$ENDIF};   { as Windows writes a path, in the message too }
    if not FileThere(Tf) then
    begin
      MakeDirs(Folder);
      Nt := NewToken;
      Fd := fpOpen(Tf, O_WRONLY or O_CREAT or O_TRUNC or &2000000, &600);
      W := -1;
      if (Fd >= 0) and (Length(Nt) > 0) then W := fpWrite(Fd, Nt[1], Length(Nt));
      if Fd >= 0 then fpClose(Fd);
      if (Fd < 0) or (W <> Length(Nt)) or (Length(Nt) = 0) then Fail('cannot make a token in ' + Tf);
    end;
    Token := TokenFrom(Tf);
    WriteLn('mvmini-server: no token given: clients use the one in ' + Tf);
{$IFDEF WINDOWS}
    { saved for the clients on this computer too (MvSaved), who then need nothing set }
    if (TlsCert = '') and ((Host = '127.0.0.1') or (Host = '::1') or (LowerCase(Host) = 'localhost') or (Host = '0.0.0.0')) then
    begin
      Mine := '127.0.0.1:' + IntToStr(Port);
      Before := SavedToken(Mine);
      if Before = Token then Mine := ''
      else if SaveToken(Mine, Token, Why) then
        WriteLn('mvmini-server: saved for your own programs on this computer')
      else
      begin
        WriteLn('mvmini-server: not saved for your programs (set MVMINI_TOKEN there): ' + Why);
        Mine := '';
      end;
    end;
{$ENDIF}
  end;

  ErrMsg := '';
  if (Length(AdminToken) > 0) and (AdminToken = Token) then Fail('the admin token must differ from the token');
  if Length(LuaDir) > 0 then
  begin
    if Length(LuaPath) = 0 then
      { beside the program: an install's lib/mvmini-lua, or the source tree's clients/lua }
      LuaPath := ExtractFileDir(ParamStr(0)) + '/../lib/mvmini-lua;' + ExtractFileDir(ParamStr(0)) + '/../clients/lua';
    if EnableLua(LuaDir, LuaPath, ErrMsg, LuaSteps, LuaMB) <> MV_OK then Fail(ErrMsg);
    Cmds := LuaNames;
    if Length(Cmds) > 0 then Cmds := ShownList(Cmds) else Cmds := 'none';
    WriteLn('mvmini-server: Lua commands from ' + LuaDir + ': ' + Cmds);
  end;
  ServeGroupCommit := True;                { synced writes of many sessions share their flushes }
  St := Serve(Folder, Host, Port, Token, SyncWrites, ErrMsg, AdminToken, BackupDir, AllowPeers, TlsCert, TlsKey);
{$IFDEF WINDOWS}
  { it did not serve (another server has the port, say): what was saved for that address stands }
  if (St <> MV_OK) and (Mine <> '') then SaveToken(Mine, Before, Why);
{$ENDIF}
  if St <> MV_OK then Fail(StatusText(St) + ': ' + ErrMsg);
  Halt(0);
end.
