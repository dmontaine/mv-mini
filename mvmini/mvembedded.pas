{ MvEmbedded -- MV Mini inside your own program: a database folder opened in this process, with
  no server (embedded mode, like SQLite), and a service run from this process (in-process
  Serve, with your own extensions and hooks).

  EMBEDDED.  TMvEmbeddedDb is a TMvDatabase with Open added: every call is answered by the
  engine in this process, with the same statuses, messages and results a server would give.

      uses MvMini, MvEmbedded;
      var
        Db: TMvEmbeddedDb;
        Rec: string;
      begin
        Db := TMvEmbeddedDb.Create;
        if Db.Open('./data') <> MV_OK then
        begin
          WriteLn(Db.LastError);
          Halt(1);
        end;
        Db.CreateFile('CUSTOMERS');
        Db.Write('CUSTOMERS', '1', 'Ann Lee' + FM + 'Paris');
        if Db.Read('CUSTOMERS', '1', Rec) = MV_OK then WriteLn(Extract(Rec, 2));   // Paris
        Db.Free;                                     // Close, then free: the folder is let go
      end.

    Open(Folder [, SyncWrites])   the folder is made if it is missing.  The program owns it: an
                                  exclusive OS lock on its mvmini.lock keeps a second program,
                                  or a server, out (MV_IN_USE) until Close.  SyncWrites = False:
                                  writes are not flushed to the disk one by one (faster; a
                                  power cut may lose the last ones).
    OpenSession(Owner)            another session on Owner's open database, with locks, a
                                  transaction and watches of its own -- what a second connection
                                  is to a server.  Give each thread of the program its own (a
                                  TMvDatabase is for one thread at a time).  The folder stays
                                  open until the last session closes.
    RegisterHook(File, Before [, After])   hooks for this database only (every session of it),
    UnregisterHook(File)          run before the process's own (RegisterHook below).  A hook
                                  must be quick and must not call a database (see HOOKS in
                                  MvEngine).  On a connected database: MV_BAD_ARGUMENT, since the
                                  server stores the writes.
    Close                         ends this session (its locks, transaction and watches go);
                                  the last session's Close closes the folder and lets go of it.
    Connect, ConnectTo ...        still there: a TMvEmbeddedDb that is not open may connect to a
                                  server instead, as any TMvDatabase.

  Extensions (MvExt.RegisterExtension) and Lua commands (EnableLua below, before Open) run in
  the program itself, as the calling session: CallExtension works embedded as it does through
  a server.  Engine and Session give the engine and the session number, for code that talks to
  the engine directly (MvProto.Dispatch).

  IN-PROCESS SERVICE.  TMvService serves a folder from a thread of this program, with every
  extension, hook and Lua command the program registered -- a server of your own in a few
  lines.  The folder must not be open embedded at the same time (MV_IN_USE).

      Svc := TMvService.Create('./data', '127.0.0.1', 7171, Token);
      if Svc.Start(ErrMsg) <> MV_OK then ...     // returns once it listens, or with why not
      ...                                        // clients connect as to mvmini-server
      Svc.Stop;                                  // stops this service, waits for it to end
      Svc.Free;

  Its fields (set before Start) are MvServe.Serve's arguments: Folder, Host ('unix:/PATH' for
  a Unix socket), Port, Token (one, or a table of named ones), SyncWrites, AdminToken,
  BackupRoot, AllowPeers, TlsCert and TlsKey.  Serve prints a line when it starts and stops,
  and one for each connection it refuses, as mvmini-server does; SIGINT, SIGTERM and SIGHUP
  stop every service in the process.

  Unit structure: MvMini (the client) <- MvEngine <- MvProto, MvExt, MvServe, MvLua <-
  MvEmbedded; nothing below uses MvEmbedded, so there is no circle. }
unit MvEmbedded;

{$mode objfpc}{$H+}

interface

uses SysUtils, Classes, MvMini, MvEngine;

type
  { the hook functions (HOOKS in MvEngine) }
  TMvBeforeWrite = MvEngine.TMvBeforeWrite;
  TMvAfterWrite = MvEngine.TMvAfterWrite;

  TMvEmbeddedDb = class(TMvDatabase)
  private
    FE: TEngine;
    FSid: LongInt;
  protected
    function LocalExec(const Args: array of string; var Results: TStringArray; var Msg: string;
                       var St: LongInt): Boolean; override;
  public
    destructor Destroy; override;
    { Opens Folder in this process.  MV_OK; MV_IN_USE when another program (or a server) has
      it; MV_ALREADY_OPEN when this database is open or connected; MV_VERSION for a folder
      written by a newer MV Mini; MV_IO ... }
    function Open(const Folder: string; SyncWrites: Boolean = True): LongInt;
    { Makes this database another session on Owner's open database.  MV_NOT_OPEN when Owner is
      not open; MV_BAD_ARGUMENT when it is connected to a server (Connect again instead). }
    function OpenSession(Owner: TMvDatabase): LongInt;
    function RegisterHook(const AFile: string; Before: TMvBeforeWrite; After: TMvAfterWrite = nil): LongInt;
    function UnregisterHook(const AFile: string): LongInt;
    procedure Close; override;
    function IsOpen: Boolean; override;
    function IsRemote: Boolean; override;
    function ServerVersion: string; override;
    { the engine and this session's number while open embedded (nil and 0 otherwise) }
    property Engine: TEngine read FE;
    property Session: LongInt read FSid;
  end;

  TMvService = class
  private
    FThread: TThread;
    FControl: LongInt;              { MvServe.Serve's Control cell }
    FStatus: LongInt;
    FErrMsg: string;
  public
    Folder, Host, Token, AdminToken, BackupRoot, AllowPeers, TlsCert, TlsKey: string;
    Port: LongInt;
    SyncWrites: Boolean;
    constructor Create(const AFolder, AHost: string; APort: LongInt; const AToken: string;
                       ASyncWrites: Boolean = True);
    destructor Destroy; override;
    { Starts serving, from a thread of its own.  MV_OK once the service listens; else Serve's
      status and ErrMsg (a port in use, no token on TCP, a bad certificate, MV_IN_USE ...), or
      MV_NETWORK when it is not listening after WaitMs. }
    function Start(var ErrMsg: string; WaitMs: LongInt = 10000): LongInt;
    { Stops this service (connections are closed, commands running finish, the folder is
      closed) and waits for it.  Serve's status: MV_OK after a clean stop. }
    function Stop: LongInt;
    { True from a successful Start until the service ends (Stop, or a stopping signal). }
    function Running: Boolean;
    property Status: LongInt read FStatus;      { Serve's, once it has returned }
    property ErrMsg: string read FErrMsg;
  end;

{ The process's hooks of AFile (or "*"): they run for every database this program opens or
  serves, after a database's own.  MV_OK or MV_BAD_NAME.  Register them at startup. }
function RegisterHook(const AFile: string; Before: TMvBeforeWrite; After: TMvAfterWrite = nil): LongInt;
function UnregisterHook(const AFile: string): LongInt;

{ Lua commands (unit MvLua): every NAME.lua in Dir becomes commands NAME.FUNCTION, for the
  databases this program opens and the services it runs.  LibPath: the folders (';' between)
  holding mvserver.lua, mvmini.lua and mvrec.lua (clients/lua).  Once, before Open or Start.
  MV_OK, or MV_BAD_ARGUMENT / MV_EXTENSION_FAILED with ErrMsg. }
function EnableLua(const Dir, LibPath: string; var ErrMsg: string; MaxSteps: Int64 = 100000000;
                   MaxMemMB: LongInt = 64): LongInt;

{ WHERE: where a program finds its database.  One argument names either a database folder,
  opened in this process, or a server to connect to:

      unix:PATH                   a server's Unix socket (unix:/run/mvmini.sock)
      HOST:PORT, tls:HOST:PORT    a server over TCP (with TLS); [::1]:7171 for IPv6
      anything else               a folder (./data, /srv/mv, data): opened embedded

  A WHERE that starts with unix: is a server; one with a ':' and no '/' is a server; the rest
  are folders.  So a folder whose name holds a ':' is written with a '/' (./a:b).  On Windows a
  '\' or a drive (C:\data, C:data) makes it a folder too, and unix: is refused. }
function IsFolderWhere(const Where: string): Boolean;
{ Where, else $MVMINI_WHERE, else Default, else 127.0.0.1:7171. }
function DefaultWhere(const Where: string; const Default: string = ''): string;
{ Opens Where: a folder through TMvEmbeddedDb.Open, a server through ConnectTo with Token and
  CaFile (extra TLS roots).  Db is always made (a TMvEmbeddedDb), so LastError tells why when
  the status is not MV_OK; the caller frees it. }
function OpenWhere(const Where, Token: string; out Db: TMvDatabase; const CaFile: string = ''): LongInt;
{ OpenWhere(DefaultWhere(Where, Default)), the token from $MVMINI_TOKEN and extra TLS roots
  from $MVMINI_TLS_CA -- as the MV Mini programs open their WHERE argument. }
function OpenWhereEnv(const Where: string; out Db: TMvDatabase; const Default: string = ''): LongInt;

implementation

uses MvProto, MvExt, MvServe, MvLua, MvSaved;

{ ---------------------------------------------------------------- TMvEmbeddedDb }

destructor TMvEmbeddedDb.Destroy;
begin
  Close;
  inherited Destroy;
end;

function TMvEmbeddedDb.LocalExec(const Args: array of string; var Results: TStringArray; var Msg: string;
                                 var St: LongInt): Boolean;
var
  A: TStringArray;
  I: LongInt;
begin
  if FE = nil then Exit(False);          { not open embedded: the connection, if any, answers }
  SetLength(A, Length(Args));
  for I := 0 to High(Args) do A[I] := Args[I];
  St := MvProto.Dispatch(FE, FSid, A, Results, Msg);
  Result := True;
end;

function TMvEmbeddedDb.Open(const Folder: string; SyncWrites: Boolean): LongInt;
var
  E: TEngine;
  St: LongInt;
  M: string;
begin
  if IsOpen then Exit(Note(MV_ALREADY_OPEN, ''));
  E := TEngine.Create;
  E.SyncWrites := SyncWrites;
  St := E.Open(Folder);
  if St <> MV_OK then
  begin
    M := E.LastMsg;
    E.Free;
    Exit(Note(St, M));
  end;
  E.Sessions := 1;
  E.Users := 1;
  E.NextSession := 1;
  FE := E;
  FSid := 1;
  Result := Note(MV_OK, '');
end;

function TMvEmbeddedDb.OpenSession(Owner: TMvDatabase): LongInt;
var
  E: TEngine;
begin
  if IsOpen then Exit(Note(MV_ALREADY_OPEN, ''));
  E := nil;
  if Owner is TMvEmbeddedDb then E := TMvEmbeddedDb(Owner).FE;
  if E = nil then
  begin
    if (Owner <> nil) and Owner.IsOpen then
      Exit(Note(MV_BAD_ARGUMENT, 'a connected Database: Connect again for another session'));
    Exit(Note(MV_NOT_OPEN, ''));
  end;
  EnterCriticalSection(E.Mutex);
  try
    Inc(E.NextSession);
    FSid := E.NextSession;
    Inc(E.Sessions);
    Inc(E.Users);
  finally
    LeaveCriticalSection(E.Mutex);
  end;
  FE := E;
  Result := Note(MV_OK, '');
end;

function TMvEmbeddedDb.RegisterHook(const AFile: string; Before: TMvBeforeWrite; After: TMvAfterWrite): LongInt;
var
  St: LongInt;
begin
  if FE = nil then
  begin
    if IsOpen then
      Exit(Note(MV_BAD_ARGUMENT, 'hooks run where the writes are stored: register them in the server program'));
    Exit(Note(MV_NOT_OPEN, ''));
  end;
  EnterCriticalSection(FE.Mutex);
  try
    St := FE.SetHooks(AFile, Before, After);
  finally
    LeaveCriticalSection(FE.Mutex);
  end;
  Result := Note(St, '');
end;

function TMvEmbeddedDb.UnregisterHook(const AFile: string): LongInt;
var
  St: LongInt;
begin
  if FE = nil then
  begin
    if IsOpen then Exit(Note(MV_BAD_ARGUMENT, ''));
    Exit(Note(MV_NOT_OPEN, ''));
  end;
  EnterCriticalSection(FE.Mutex);
  try
    St := FE.ClearHooks(AFile);
  finally
    LeaveCriticalSection(FE.Mutex);
  end;
  Result := Note(St, '');
end;

procedure TMvEmbeddedDb.Close;
var
  E: TEngine;
  Sid: LongInt;
  Last: Boolean;
begin
  E := FE;
  if E <> nil then
  begin
    { this session ends (its locks, transaction and watches go); the last one closes the folder }
    Sid := FSid;
    FE := nil;
    FSid := 0;
    EnterCriticalSection(E.Mutex);
    try
      E.EndSession(Sid);
      Dec(E.Users);
      Last := E.Users <= 0;
      WakeWaiters(E);                       { its locks are free: those waiting for them look again }
    finally
      LeaveCriticalSection(E.Mutex);
    end;
    if Assigned(LuaSessionEnd) then LuaSessionEnd(E, Sid);    { its Lua state, if any }
    if Last then
    begin
      E.Close;
      ForgetEngine(E);
      E.Free;
    end;
  end;
  inherited Close;                          { a connection, if this database connected instead }
end;

function TMvEmbeddedDb.IsOpen: Boolean;
begin
  Result := (FE <> nil) or inherited IsOpen;
end;

function TMvEmbeddedDb.IsRemote: Boolean;
begin
  if FE <> nil then Result := False else Result := inherited IsRemote;
end;

function TMvEmbeddedDb.ServerVersion: string;
begin
  if FE <> nil then Result := MVMINI_VERSION else Result := inherited ServerVersion;
end;

{ ---------------------------------------------------------------- TMvService }

type
  TServeThread = class(TThread)
  public
    Svc: TMvService;
    procedure Execute; override;
  end;

procedure TServeThread.Execute;
var
  M: string;
begin
  M := '';
  try
    Svc.FStatus := MvServe.Serve(Svc.Folder, Svc.Host, Svc.Port, Svc.Token, Svc.SyncWrites, M,
                                 Svc.AdminToken, Svc.BackupRoot, Svc.AllowPeers, Svc.TlsCert, Svc.TlsKey,
                                 @Svc.FControl);
  except
    on Ex: Exception do
    begin
      Svc.FStatus := MV_IO;
      M := Ex.ClassName + ': ' + Ex.Message;
    end;
  end;
  Svc.FErrMsg := M;
end;

constructor TMvService.Create(const AFolder, AHost: string; APort: LongInt; const AToken: string;
                              ASyncWrites: Boolean);
begin
  inherited Create;
  Folder := AFolder;
  Host := AHost;
  Port := APort;
  Token := AToken;
  SyncWrites := ASyncWrites;
  FStatus := MV_NOT_OPEN;
end;

destructor TMvService.Destroy;
begin
  Stop;
  inherited Destroy;
end;

function TMvService.Start(var ErrMsg: string; WaitMs: LongInt): LongInt;
var
  T: TServeThread;
  GiveUp: QWord;
begin
  ErrMsg := '';
  if FThread <> nil then
  begin
    ErrMsg := 'the service is running';
    Exit(MV_ALREADY_OPEN);
  end;
  FControl := 0;
  FStatus := MV_OK;
  FErrMsg := '';
  T := TServeThread.Create(True, 8 * 1024 * 1024);       { TLS's handshake needs a large stack }
  T.Svc := Self;
  T.FreeOnTerminate := False;
  FThread := T;
  T.Start;
  GiveUp := GetTickCount64 + QWord(WaitMs);
  while (FControl = 0) and not T.Finished and (GetTickCount64 < GiveUp) do Sleep(5);
  if FControl = 1 then Exit(MV_OK);
  if T.Finished then
  begin
    T.WaitFor;
    T.Free;
    FThread := nil;
    ErrMsg := FErrMsg;
    if FStatus = MV_OK then
    begin
      FStatus := MV_NETWORK;                            { stopped by a signal before it listened }
      ErrMsg := 'the service stopped before it listened';
    end;
    Exit(FStatus);
  end;
  Stop;
  ErrMsg := 'the service was not listening after ' + IntToStr(WaitMs) + ' ms';
  Result := MV_NETWORK;
end;

function TMvService.Stop: LongInt;
begin
  if FThread = nil then Exit(FStatus);
  InterLockedExchange(FControl, 2);
  FThread.WaitFor;
  FreeAndNil(FThread);
  Result := FStatus;
end;

function TMvService.Running: Boolean;
begin
  Result := (FThread <> nil) and not FThread.Finished and (FControl = 1);
end;

{ ---------------------------------------------------------------- the process }

function RegisterHook(const AFile: string; Before: TMvBeforeWrite; After: TMvAfterWrite): LongInt;
begin
  Result := MvEngine.RegisterHook(AFile, Before, After);
end;

function UnregisterHook(const AFile: string): LongInt;
begin
  Result := MvEngine.RemoveHook(AFile);
end;

function EnableLua(const Dir, LibPath: string; var ErrMsg: string; MaxSteps: Int64; MaxMemMB: LongInt): LongInt;
begin
  Result := MvLua.EnableLua(Dir, LibPath, ErrMsg, MaxSteps, MaxMemMB);
end;

{ ---------------------------------------------------------------- WHERE }

function IsFolderWhere(const Where: string): Boolean;
begin
  if LowerCase(Copy(Where, 1, 5)) = 'unix:' then Exit(False);
{$IFDEF WINDOWS}
  { Windows: a \ is a folder too, and so is a drive (C:, C:\data, C:data) -- a letter, a ':'
    and then no port number }
  if Pos('\', Where) > 0 then Exit(True);
  if (Length(Where) >= 2) and (Where[1] in ['A'..'Z', 'a'..'z']) and (Where[2] = ':') and
     ((Length(Where) = 2) or not (Where[3] in ['0'..'9'])) then Exit(True);
{$ENDIF}
  Result := (Pos(':', Where) = 0) or (Pos('/', Where) > 0);
end;

function DefaultWhere(const Where: string; const Default: string): string;
begin
  Result := Where;
  if Result = '' then Result := GetEnvironmentVariable('MVMINI_WHERE');
  if Result = '' then Result := Default;
  if Result = '' then Result := '127.0.0.1:7171';
end;

function OpenWhere(const Where, Token: string; out Db: TMvDatabase; const CaFile: string): LongInt;
var
  E: TMvEmbeddedDb;
begin
  E := TMvEmbeddedDb.Create;
  Db := E;
  if IsFolderWhere(Where) then Result := E.Open(Where)
  else Result := E.ConnectTo(Where, Token, CaFile);
end;

function OpenWhereEnv(const Where: string; out Db: TMvDatabase; const Default: string): LongInt;
var
  W: string;
begin
  W := DefaultWhere(Where, Default);
  Result := OpenWhere(W, EnvToken(W), Db,
                      GetEnvironmentVariable('MVMINI_TLS_CA'));
end;

end.
