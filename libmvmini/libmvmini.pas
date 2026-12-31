{ libmvmini -- the MV Mini engine as a shared library with a plain C face (libmvmini.so), so a
  program in another language opens a database folder in its own process, with no server:
  Python through ctypes (clients/python/mvmini.py, open_folder), LuaJIT's FFI, C.

  The C API is in libmvmini.h beside this file, which is its full description.  It mirrors
  the wire protocol: mv_exec runs one command -- its number, then its arguments, as a client
  sends them to mvmini-server -- and answers the status, the message and the results a server
  would, through the same dispatcher (MvProto.Dispatch).  A handle is a session, made by
  TMvEmbeddedDb (unit MvEmbedded) as a Pascal program's embedded database is.

  Rules this file keeps:
    * no Pascal exception crosses into C: every export catches everything and answers MV_IO
      with the exception's text;
    * every string handed back is one block from the C library's malloc, given back with
      mv_free;
    * threads the caller made (Python's, C's) may call in: FPC's cthreads gives a thread it did
      not create its thread variables the first time it touches one (which every export does on
      entry, in its exception frame) and frees them when the thread ends (a pthread key's
      destructor).  IsMultiThread is set at load, so the RTL's reference counts are atomic from
      the start, before any thread of the library's own;
    * the library installs no signal handler and leaves SIGPIPE alone: the RTL puts back the
      host's handlers after its own start-up (RestoreOldSignalHandlers), and MvMini ignores
      SIGPIPE only in a program (IsLibrary), since no socket is used here;
    * the FPU's control words are the host's (the RTL reads them at load in a library).

  Built by ./build.sh into bin/libmvmini.so. }
library libmvmini;

{$mode objfpc}{$H+}

uses
{$IFDEF UNIX}
  cmem,           { first: the C library's malloc, one heap for every thread, the host's included; what cthreads
                    allocates as it starts (fpc 3.2.4) must come from the heap that is there when it ends }
  cthreads,       { thread variables for threads the library did not make }
{$ENDIF}
  { Windows (libmvmini.dll): FPC's DLL entry gives a thread the host made its thread variables
    when it attaches, and FPC's own heap serves every thread }
  SysUtils, ctypes, MvMini, MvEngine, MvProto, MvEmbedded;

const
  HANDLE_MAGIC = $4D564442;           { 'MVDB': a handle this library made and has not closed }

type
  PMvHandle = ^TMvHandle;
  PPMvHandle = ^PMvHandle;
  TMvHandle = record
    Magic: LongWord;
    Db: TMvEmbeddedDb;
  end;

  { struct mv_reply in libmvmini.h: one malloc'd block, the arrays and the bytes after it }
  PMvReply = ^TMvReply;
  PPMvReply = ^PMvReply;
  TMvReply = record
    Status: cint32;
    Count: cint32;
    Message: PChar;
    MessageLen: csize_t;
    Results: PPChar;
    Lengths: pcsize_t;
  end;

{$IFDEF UNIX}
function c_malloc(Size: csize_t): Pointer; cdecl; external 'c' name 'malloc';
procedure c_free(P: Pointer); cdecl; external 'c' name 'free';
{$ELSE}
{ what mv_free gives back is only ever this DLL's: one C heap, msvcrt's }
function c_malloc(Size: csize_t): Pointer; cdecl; external 'msvcrt' name 'malloc';
procedure c_free(P: Pointer); cdecl; external 'msvcrt' name 'free';
{$ENDIF}

var
  StatusTexts: array[0..28] of string;      { filled at load, read only after }
  ExtStatusText: string = 'an extension''s own status';
  UnknownStatusText: string = 'unknown status';

{ A malloc'd copy of S with a NUL after it, or nil when there is no memory. }
function CopyOut(const S: string): PChar;
begin
  Result := c_malloc(Length(S) + 1);
  if Result = nil then Exit;
  if Length(S) > 0 then Move(S[1], Result^, Length(S));
  Result[Length(S)] := #0;
end;

procedure SetMessage(Msg: PPChar; const S: string);
begin
  if Msg <> nil then Msg^ := CopyOut(S);
end;

function ExceptionText(Ex: TObject): string;
begin
  if Ex is Exception then Result := Ex.ClassName + ': ' + Exception(Ex).Message
  else if Ex <> nil then Result := Ex.ClassName
  else Result := 'an exception';
end;

function IsHandle(H: PMvHandle): Boolean;
begin
  Result := (H <> nil) and (H^.Magic = HANDLE_MAGIC) and (H^.Db <> nil);
end;

{ The reply as one block: the record, the result pointers, the lengths, then the message and
  each result, each with a NUL after it.  nil when there is no memory. }
function MakeReply(St: LongInt; const Msg: string; const Res: TStringArray): PMvReply;
var
  N, I: LongInt;
  Size: PtrUInt;
  P: PChar;
begin
  N := Length(Res);
  Size := SizeOf(TMvReply) + PtrUInt(N) * (SizeOf(PChar) + SizeOf(csize_t)) + PtrUInt(Length(Msg)) + 1;
  for I := 0 to N - 1 do Inc(Size, PtrUInt(Length(Res[I])) + 1);
  Result := c_malloc(Size);
  if Result = nil then Exit;
  Result^.Status := St;
  Result^.Count := N;
  Result^.Results := PPChar(PByte(Result) + SizeOf(TMvReply));
  Result^.Lengths := pcsize_t(PByte(Result^.Results) + PtrUInt(N) * SizeOf(PChar));
  P := PChar(PByte(Result^.Lengths) + PtrUInt(N) * SizeOf(csize_t));
  Result^.Message := P;
  Result^.MessageLen := Length(Msg);
  if Length(Msg) > 0 then Move(Msg[1], P^, Length(Msg));
  P[Length(Msg)] := #0;
  Inc(P, Length(Msg) + 1);
  for I := 0 to N - 1 do
  begin
    Result^.Results[I] := P;
    Result^.Lengths[I] := Length(Res[I]);
    if Length(Res[I]) > 0 then Move(Res[I][1], P^, Length(Res[I]));
    P[Length(Res[I])] := #0;
    Inc(P, Length(Res[I]) + 1);
  end;
end;

{ ------------------------------------------------------------------ the exports }

function mv_version: PChar; cdecl;
begin
  Result := MVMINI_VERSION;
end;

function mv_protocol: cint; cdecl;
begin
  Result := SERVER_PROTOCOL;
end;

function mv_status_text(Status: cint): PChar; cdecl;
begin
  if (Status >= 0) and (Status <= High(StatusTexts)) then Result := PChar(StatusTexts[Status])
  else if Status >= MV_USER then Result := PChar(ExtStatusText)
  else Result := PChar(UnknownStatusText);
end;

procedure mv_free(P: Pointer); cdecl;
begin
  if P <> nil then c_free(P);
end;

function mv_open(Folder: PChar; SyncWrites: cint; Db: PPMvHandle; Msg: PPChar): cint; cdecl;
var
  E: TMvEmbeddedDb;
  H: PMvHandle;
  St: LongInt;
begin
  E := nil;
  if Msg <> nil then Msg^ := nil;
  try
    if Db = nil then
    begin
      SetMessage(Msg, 'mv_open: no place for the handle');
      Exit(MV_BAD_ARGUMENT);
    end;
    Db^ := nil;
    if (Folder = nil) or (Folder^ = #0) then
    begin
      SetMessage(Msg, 'mv_open: no folder');
      Exit(MV_BAD_ARGUMENT);
    end;
    E := TMvEmbeddedDb.Create;
    St := E.Open(StrPas(Folder), SyncWrites <> 0);
    if St <> MV_OK then
    begin
      SetMessage(Msg, E.LastError);
      FreeAndNil(E);
      Exit(St);
    end;
    New(H);
    H^.Magic := HANDLE_MAGIC;
    H^.Db := E;
    Db^ := H;
    Result := MV_OK;
  except
    on Ex: TObject do
    begin
      try
        if E <> nil then E.Free;
      except
      end;
      if Db <> nil then Db^ := nil;
      SetMessage(Msg, ExceptionText(Ex));
      Result := MV_IO;
    end;
  end;
end;

function mv_open_session(Owner: PMvHandle; Db: PPMvHandle; Msg: PPChar): cint; cdecl;
var
  E: TMvEmbeddedDb;
  H: PMvHandle;
  St: LongInt;
begin
  E := nil;
  if Msg <> nil then Msg^ := nil;
  try
    if Db = nil then
    begin
      SetMessage(Msg, 'mv_open_session: no place for the handle');
      Exit(MV_BAD_ARGUMENT);
    end;
    Db^ := nil;
    if not IsHandle(Owner) then
    begin
      SetMessage(Msg, 'mv_open_session: not an open handle');
      Exit(MV_NOT_OPEN);
    end;
    E := TMvEmbeddedDb.Create;
    St := E.OpenSession(Owner^.Db);
    if St <> MV_OK then
    begin
      SetMessage(Msg, E.LastError);
      FreeAndNil(E);
      Exit(St);
    end;
    New(H);
    H^.Magic := HANDLE_MAGIC;
    H^.Db := E;
    Db^ := H;
    Result := MV_OK;
  except
    on Ex: TObject do
    begin
      try
        if E <> nil then E.Free;
      except
      end;
      if Db <> nil then Db^ := nil;
      SetMessage(Msg, ExceptionText(Ex));
      Result := MV_IO;
    end;
  end;
end;

function mv_exec(Db: PMvHandle; Argc: cint; Argv: PPChar; Lens: pcsize_t; Reply: PPMvReply): cint; cdecl;
var
  Args, Res: TStringArray;
  Msg: string;
  St, I: LongInt;
  N: PtrUInt;
begin
  if Reply <> nil then Reply^ := nil;
  Res := nil;
  Msg := '';
  try
    if not IsHandle(Db) or (Db^.Db.Engine = nil) then
      St := MV_NOT_OPEN
    else if (Argc < 0) or ((Argc > 0) and (Argv = nil)) then
    begin
      St := MV_BAD_ARGUMENT;
      Msg := 'mv_exec: no arguments';
    end
    else
    begin
      SetLength(Args, Argc);
      for I := 0 to Argc - 1 do
      begin
        if Argv[I] = nil then N := 0
        else if Lens <> nil then N := Lens[I]
        else N := StrLen(Argv[I]);
        SetLength(Args[I], N);
        if N > 0 then Move(Argv[I]^, Args[I][1], N);
      end;
      St := MvProto.Dispatch(Db^.Db.Engine, Db^.Db.Session, Args, Res, Msg);
    end;
  except
    on Ex: TObject do
    begin
      St := MV_IO;
      Msg := ExceptionText(Ex);
      Res := nil;
    end;
  end;
  Result := St;
  if Reply <> nil then
    try
      Reply^ := MakeReply(St, Msg, Res);
      if Reply^ = nil then Result := MV_IO;           { no memory for the reply }
    except
      Reply^ := nil;
      Result := MV_IO;
    end;
end;

function mv_close(Db: PMvHandle): cint; cdecl;
var
  E: TMvEmbeddedDb;
begin
  try
    if not IsHandle(Db) then Exit(MV_NOT_OPEN);
    E := Db^.Db;
    Db^.Magic := 0;
    Db^.Db := nil;
    Dispose(Db);
    E.Free;                       { Close: this session ends; the last one closes the folder }
    Result := MV_OK;
  except
    Result := MV_IO;
  end;
end;

exports
  mv_version, mv_protocol, mv_status_text, mv_free, mv_open, mv_open_session, mv_exec, mv_close;

var
  K: LongInt;
begin
  { the RTL's reference counts and heap must be safe between threads from the first call,
    which may come from a thread of the host's (FPC sets this itself only in BeginThread) }
  IsMultiThread := True;
  for K := 0 to High(StatusTexts) do StatusTexts[K] := StatusText(K);
end.
