{ MvLua -- Lua commands: extensions written in Lua, run by the server with no new build.

      St := EnableLua('/srv/mvmini/lua', LibPath, ErrMsg);     // before Serve

  Every NAME.lua in the folder returns a table of functions, and each becomes an extension
  command NAME.FUNCTION, which clients call as they call a Pascal extension (CallExtension).
  clients/lua/mvserver.lua says what a script sees: the calling session as db, the Lua
  client's calls, and a sandbox.  LibPath: the folders (';' between) that hold mvrec.lua,
  mvmini.lua and mvserver.lua.

  HOW IT RUNS.  Lua 5.4 (liblua5.4.so.0) is loaded with dlopen the first time EnableLua is
  called; a program that never calls it never needs Lua.  Each session that calls a Lua
  command gets a Lua state of its own, made at its first call and closed when the session
  ends (LuaSessionEnded, through MvExt's hook), so sessions run Lua in parallel with nothing
  shared.  A call may run MaxSteps Lua instructions (counted in 1000s) and a session's Lua may
  use MaxMemMB of memory; past either the command fails with MV_EXTENSION_FAILED, and the
  session goes on.  EnableLua plugs the commands in through MvExt's Lua* hooks.

  LUA'S ERRORS ARE LONGJMPS, and a longjmp over a Pascal frame skips its strings' clean-up and
  its exception frames.  So every Lua call that can raise runs inside lua_pcall, and the
  functions Lua calls back (HInit, HNative, HHook) raise only from frames that hold no Pascal
  string, or not at all.  While a command's results are pushed the memory limit is lifted, so
  a push cannot fail for it.  Lua's arithmetic wants IEEE results (1/0 = inf), so the FPU's
  exceptions are masked while Lua runs. }
unit MvLua;

{$mode objfpc}{$H+}

interface

uses MvEngine;

{ Makes the Lua scripts in Dir commands.  MV_OK, or MV_BAD_ARGUMENT (no Lua, no folder, a name
  taken by a Pascal extension) or MV_EXTENSION_FAILED (a script does not load) with ErrMsg
  saying which.  Call it once, before Serve. }
function EnableLua(const Dir, LibPath: string; var ErrMsg: string; MaxSteps: Int64 = 100000000;
                   MaxMemMB: LongInt = 64): LongInt;
{ The Lua commands, FM between ('' without EnableLua). }
function LuaNames: string;
function IsLuaCommand(const UpperName: string): Boolean;
{ One Lua command, as session Sid of engine E (from RunExtension). }
function RunLua(E: TEngine; Sid: LongInt; const Nm, Args: string; var Result_, Msg: string): LongInt;
{ A session is over: its Lua state goes. }
procedure LuaSessionEnded(E: TEngine; Sid: LongInt);

implementation

uses SysUtils, Classes, Math, DynLibs, {$IFDEF UNIX}BaseUnix{$ELSE}MvOs{$ENDIF}, Generics.Collections, MvMini, MvProto, MvExt;

{ FPC 3.2.2's Generics.Collections specializes an abstract enumerator it never constructs
  (warning 4046): not this unit's, so not shown }
{$WARN 4046 OFF}

{ ---------------------------------------------------------------- Lua 5.4, loaded at run time }

const
  LUA_REGISTRYINDEX = -1001000;          { -LUAI_MAXSTACK - 1000 }
  LUA_TNUMBER = 3;
  LUA_TSTRING = 4;
  LUA_MASKCOUNT = 8;
  LUA_HOOK_EVERY = 1000;
  LUA_RUN_KEY = $4D564D;                 { the registry slot of the run function }
  LuaTooLong: PAnsiChar = 'the Lua command ran too long (mvmini-server --lua-max-steps)';
  ClosingMsg: PAnsiChar = 'no session: the Lua state is closing';
  BadArgsMsg: PAnsiChar = 'a command''s arguments are strings or numbers';

type
  lua_CFunction = function(L: Pointer): LongInt; cdecl;
  lua_Alloc = function(Ud, P: Pointer; OSize, NSize: PtrUInt): Pointer; cdecl;
  lua_Hook = procedure(L, Ar: Pointer); cdecl;

var
  lua_newstate: function(F: lua_Alloc; Ud: Pointer): Pointer; cdecl;
  lua_close: procedure(L: Pointer); cdecl;
  lua_settop: procedure(L: Pointer; Idx: LongInt); cdecl;
  lua_gettop: function(L: Pointer): LongInt; cdecl;
  lua_rotate: procedure(L: Pointer; Idx, N: LongInt); cdecl;
  lua_type: function(L: Pointer; Idx: LongInt): LongInt; cdecl;
  lua_tolstring: function(L: Pointer; Idx: LongInt; Len: PPtrUInt): PAnsiChar; cdecl;
  lua_tointegerx: function(L: Pointer; Idx: LongInt; IsNum: PLongInt): Int64; cdecl;
  lua_pushinteger: procedure(L: Pointer; N: Int64); cdecl;
  lua_pushlstring: function(L: Pointer; S: PAnsiChar; Len: PtrUInt): PAnsiChar; cdecl;
  lua_pushcclosure: procedure(L: Pointer; Fn: lua_CFunction; N: LongInt); cdecl;
  lua_rawgeti: function(L: Pointer; Idx: LongInt; N: Int64): LongInt; cdecl;
  lua_rawseti: procedure(L: Pointer; Idx: LongInt; N: Int64); cdecl;
  lua_pcallk: function(L: Pointer; NArgs, NRes, ErrFn: LongInt; Ctx: PtrInt; K: Pointer): LongInt; cdecl;
  lua_callk: procedure(L: Pointer; NArgs, NRes: LongInt; Ctx: PtrInt; K: Pointer); cdecl;
  lua_error: function(L: Pointer): LongInt; cdecl;
  lua_sethook: procedure(L: Pointer; F: lua_Hook; Mask, Count: LongInt); cdecl;
  lua_gethookcount: function(L: Pointer): LongInt; cdecl;
  lua_checkstack: function(L: Pointer; N: LongInt): LongInt; cdecl;
  luaL_openlibs: procedure(L: Pointer); cdecl;
  luaL_loadbufferx: function(L: Pointer; Buf: PAnsiChar; Sz: PtrUInt; Nm, Mode: PAnsiChar): LongInt; cdecl;

{$IFDEF UNIX}
function c_realloc(P: Pointer; N: PtrUInt): Pointer; cdecl; external 'c' name 'realloc';
procedure c_free(P: Pointer); cdecl; external 'c' name 'free';
{$ELSE}
{ Lua's memory is ours to give (lua_newstate's allocator): any C heap will do }
function c_realloc(P: Pointer; N: PtrUInt): Pointer; cdecl; external 'msvcrt' name 'realloc';
procedure c_free(P: Pointer); cdecl; external 'msvcrt' name 'free';
{$ENDIF}

{ lua_pcall and lua_call, the 5.4 macros }
function lua_pcall(L: Pointer; NArgs, NRes, ErrFn: LongInt): LongInt; inline;
begin
  Result := lua_pcallk(L, NArgs, NRes, ErrFn, 0, nil);
end;

procedure lua_call(L: Pointer; NArgs, NRes: LongInt); inline;
begin
  lua_callk(L, NArgs, NRes, 0, nil);
end;

{ ---------------------------------------------------------------- sessions }

type
  PLuaSession = ^TLuaSession;
  TLuaSession = record
    L: Pointer;
    DbE: TEngine;                        { the calling session of the call running (nil: none) }
    DbSid: LongInt;
    Used, MaxMem: Int64;                 { bytes }
    Lifted: Boolean;                     { the memory limit is lifted (while results are pushed) }
    Steps, MaxSteps: Int64;
    Depth: LongInt;                      { Lua commands running in this session, one inside another }
    Closing: Boolean;
    Lock: TRTLCriticalSection;
    Owner: TThreadID;                    { the thread running it }
  end;

var
  LuaOn: Boolean = False;
  LuaLib: TLibHandle = NilHandle;
  LuaMutex: TRTLCriticalSection;
  LuaSessions: specialize TDictionary<string, PLuaSession> = nil;   { 'engine:sid' -> session }
  LuaCommands: TStringList = nil;        { upper-case names, sorted }
  LuaNamesList: string = '';             { as given, FM between }
  LuaDir, LuaPath, LuaFiles, LuaBoot: string;
  LuaMaxSteps, LuaMaxMem: Int64;

const
  ALL_FPU_EXCEPTIONS = [exInvalidOp, exDenormalized, exZeroDivide, exOverflow, exUnderflow, exPrecision];

function SessOf(L: Pointer): PLuaSession; inline;
begin
  { LUA_EXTRASPACE: a pointer's room just before the state, ours to use; coroutines get a copy }
  Result := PPointer(PByte(L) - SizeOf(Pointer))^;
end;

function HAlloc(Ud, P: Pointer; OSize, NSize: PtrUInt): Pointer; cdecl;
var
  S: PLuaSession;
  Old: Int64;
  Q: Pointer;
begin
  S := PLuaSession(Ud);
  if P = nil then Old := 0 else Old := Int64(OSize);
  if NSize = 0 then
  begin
    if P <> nil then
    begin
      Dec(S^.Used, Old);
      c_free(P);
    end;
    Exit(nil);
  end;
  if (Int64(NSize) > Old) and not S^.Lifted and (S^.Used + Int64(NSize) - Old > S^.MaxMem) then
    Exit(nil);                           { Lua collects garbage, tries again, then fails the call }
  Q := c_realloc(P, NSize);
  if Q <> nil then Inc(S^.Used, Int64(NSize) - Old);
  Result := Q;
end;

{ Every LUA_HOOK_EVERY instructions (of the state or a coroutine of it): counts them.  Past the
  call's limit it raises, and from then on it raises at every instruction, so a pcall that
  catches the error cannot go on: each frame fails as soon as it runs again, up to the call. }
procedure HHook(L, Ar: Pointer); cdecl;
var
  S: PLuaSession;
  Every: LongInt;
begin
  S := SessOf(L);
  Every := lua_gethookcount(L);
  Inc(S^.Steps, Every);
  if S^.Steps > S^.MaxSteps then
  begin
    if Every <> 1 then lua_sethook(L, @HHook, LUA_MASKCOUNT, 1);
    { lifted: a memory error here would run an xpcall handler with hooks off (see LuaBoot) }
    S^.Lifted := True;
    lua_pushlstring(L, LuaTooLong, StrLen(LuaTooLong));
    S^.Lifted := False;
    lua_error(L);                        { no Pascal string is alive here }
  end;
  if Every <> LUA_HOOK_EVERY then lua_sethook(L, @HHook, LUA_MASKCOUNT, LUA_HOOK_EVERY);   { a new call }
end;

procedure PushStatus(L: Pointer; St: LongInt; M: PAnsiChar);
begin
  lua_pushinteger(L, St);
  lua_pushlstring(L, M, StrLen(M));
end;

function LuaStr(L: Pointer; Idx: LongInt): string;
var
  Ln: PtrUInt;
  P: PAnsiChar;
begin
  Ln := 0;
  P := lua_tolstring(L, Idx, @Ln);
  SetString(Result, P, Ln);
end;

{ the work of HNative: it holds strings, so it must not raise (pushes run with the limit lifted) }
function NativeWork(L: Pointer; S: PLuaSession): LongInt;
var
  N, I, St, NRes: LongInt;
  Args, Results: TStringArray;
  M: string;
begin
  Results := nil;
  M := '';
  try
    N := lua_gettop(L);
    SetLength(Args, N);
    for I := 1 to N do
      if lua_type(L, I) = LUA_TNUMBER then
        Args[I - 1] := IntToStr(lua_tointegerx(L, I, nil))
      else
        Args[I - 1] := LuaStr(L, I);
    St := MvProto.Dispatch(S^.DbE, S^.DbSid, Args, Results, M);
  except
    on Ex: TObject do                    { never through Lua's C frames }
    begin
      St := MV_EXTENSION_FAILED;
      M := '';
      if Ex is Exception then M := Exception(Ex).Message;
      if M = '' then M := Ex.ClassName;
      Results := nil;
    end;
  end;
  { Database.Note: no message when it went well, else the message or the status's words }
  if St = MV_OK then M := ''
  else if Length(M) = 0 then M := StatusText(St);
  NRes := Length(Results);
  S^.Lifted := True;
  lua_checkstack(L, NRes + 4);
  lua_pushinteger(L, St);
  lua_pushlstring(L, PAnsiChar(M), Length(M));
  for I := 0 to NRes - 1 do lua_pushlstring(L, PAnsiChar(Results[I]), Length(Results[I]));
  S^.Lifted := False;
  Result := 2 + NRes;
end;

{ native(cmd, args...) -> status, message, results... : one command as the calling session }
function HNative(L: Pointer): LongInt; cdecl;
var
  S: PLuaSession;
  N, I, T, Bad: LongInt;
begin
  S := SessOf(L);
  if S^.Closing or (S^.DbE = nil) then
  begin
    S^.Lifted := True;
    PushStatus(L, MV_NOT_OPEN, ClosingMsg);
    S^.Lifted := False;
    Exit(2);
  end;
  N := lua_gettop(L);
  Bad := 0;
  for I := 1 to N do
  begin
    T := lua_type(L, I);
    if (T <> LUA_TSTRING) and (T <> LUA_TNUMBER) then Bad := I;
  end;
  if (N < 1) or (Bad > 0) then
  begin
    S^.Lifted := True;
    PushStatus(L, MV_BAD_ARGUMENT, BadArgsMsg);
    S^.Lifted := False;
    Exit(2);
  end;
  Result := NativeWork(L, S);
end;

{ protected: open the libraries, run the bootstrap (args: path, files, dir); leaves the command
  names, and the run function in the registry.  No Pascal string here: Lua may raise. }
function HInit(L: Pointer): LongInt; cdecl;
begin
  luaL_openlibs(L);
  if luaL_loadbufferx(L, PAnsiChar(LuaBoot), Length(LuaBoot), '=mvmini', 't') <> 0 then lua_error(L);
  lua_rotate(L, 1, 1);                   { chunk, path, files, dir }
  lua_pushcclosure(L, @HNative, 0);      { ..., native }
  lua_call(L, 4, 2);                     { run, names }
  lua_rotate(L, 1, 1);                   { names, run }
  lua_rawseti(L, LUA_REGISTRYINDEX, LUA_RUN_KEY);
  Result := 1;
end;

{ the error (or other) value on top of the stack, as text, without Lua raising }
function TopText(L: Pointer): string;
begin
  if lua_type(L, -1) <> LUA_TSTRING then Exit('a Lua error');
  Result := LuaStr(L, -1);
end;

function ValueText(L: Pointer; Idx: LongInt): string;
begin
  if lua_type(L, Idx) <> LUA_TSTRING then Exit('');
  Result := LuaStr(L, Idx);
end;

procedure CloseSession(S: PLuaSession);
var
  Fpu: TFPUExceptionMask;
begin
  if S = nil then Exit;
  S^.Closing := True;
  if S^.L <> nil then
  begin
    Fpu := GetExceptionMask;
    SetExceptionMask(ALL_FPU_EXCEPTIONS);
    lua_close(S^.L);                     { finalizers' db calls answer MV_NOT_OPEN }
    SetExceptionMask(Fpu);
  end;
  S^.L := nil;
  DoneCriticalSection(S^.Lock);
  Dispose(S);
end;

{ A new Lua state with every script loaded: the session (L set), or nil and ErrMsg.  Names:
  the command names the scripts give, FM between. }
function NewSession(DbE: TEngine; DbSid: LongInt; var Names, ErrMsg: string): PLuaSession;
var
  S: PLuaSession;
  St: LongInt;
  Fpu: TFPUExceptionMask;
begin
  New(S);
  FillChar(S^, SizeOf(S^), 0);
  S^.MaxMem := LuaMaxMem;
  S^.MaxSteps := LuaMaxSteps;
  S^.DbE := DbE;
  S^.DbSid := DbSid;
  InitCriticalSection(S^.Lock);
  S^.L := lua_newstate(@HAlloc, S);
  if S^.L = nil then
  begin
    ErrMsg := 'Lua: no memory for a new state';
    CloseSession(S);
    Exit(nil);
  end;
  PPointer(PByte(S^.L) - SizeOf(Pointer))^ := S;
  lua_sethook(S^.L, @HHook, LUA_MASKCOUNT, LUA_HOOK_EVERY);   { a script's top level counts too }
  S^.Lifted := True;
  lua_pushcclosure(S^.L, @HInit, 0);
  lua_pushlstring(S^.L, PAnsiChar(LuaPath), Length(LuaPath));
  lua_pushlstring(S^.L, PAnsiChar(LuaFiles), Length(LuaFiles));
  lua_pushlstring(S^.L, PAnsiChar(LuaDir), Length(LuaDir));
  S^.Lifted := False;
  Fpu := GetExceptionMask;
  SetExceptionMask(ALL_FPU_EXCEPTIONS);
  St := lua_pcall(S^.L, 3, 1, 0);
  SetExceptionMask(Fpu);
  if St <> 0 then
  begin
    ErrMsg := 'Lua: ' + TopText(S^.L);
    CloseSession(S);
    Exit(nil);
  end;
  Names := ValueText(S^.L, -1);
  lua_settop(S^.L, 0);
  S^.DbE := nil;
  Result := S;
end;

function KeyOf(E: TEngine; Sid: LongInt): string;
begin
  Result := IntToHex(PtrUInt(E), 1) + ':' + IntToStr(Sid);
end;

{ ---------------------------------------------------------------- the public side }

function LoadLua(var ErrMsg: string): Boolean;
var
  Ok: Boolean;

  procedure Sym(var V; const Nm: string);
  begin
    Pointer(V) := GetProcedureAddress(LuaLib, Nm);
    if Pointer(V) = nil then Ok := False;
  end;

begin
{$IFDEF WINDOWS}
  { from the program's own folder, by full path: never the search path }
  if LuaLib = NilHandle then LuaLib := TLibHandle(LoadOwnDll('lua54.dll'));
  if LuaLib = NilHandle then
  begin
    ErrMsg := 'Lua 5.4 is not installed (lua54.dll in ' + OwnFolder + ')';
    Exit(False);
  end;
{$ELSE}
  if LuaLib = NilHandle then LuaLib := LoadLibrary('liblua5.4.so.0');
  if LuaLib = NilHandle then LuaLib := LoadLibrary('liblua5.4.so');
  if LuaLib = NilHandle then
  begin
    ErrMsg := 'Lua 5.4 is not installed (liblua5.4.so.0; Debian: sudo apt install liblua5.4-0)';
    Exit(False);
  end;
{$ENDIF}
  Ok := True;
  Sym(lua_newstate, 'lua_newstate');
  Sym(lua_close, 'lua_close');
  Sym(lua_settop, 'lua_settop');
  Sym(lua_gettop, 'lua_gettop');
  Sym(lua_rotate, 'lua_rotate');
  Sym(lua_type, 'lua_type');
  Sym(lua_tolstring, 'lua_tolstring');
  Sym(lua_tointegerx, 'lua_tointegerx');
  Sym(lua_pushinteger, 'lua_pushinteger');
  Sym(lua_pushlstring, 'lua_pushlstring');
  Sym(lua_pushcclosure, 'lua_pushcclosure');
  Sym(lua_rawgeti, 'lua_rawgeti');
  Sym(lua_rawseti, 'lua_rawseti');
  Sym(lua_pcallk, 'lua_pcallk');
  Sym(lua_callk, 'lua_callk');
  Sym(lua_error, 'lua_error');
  Sym(lua_sethook, 'lua_sethook');
  Sym(lua_gethookcount, 'lua_gethookcount');
  Sym(lua_checkstack, 'lua_checkstack');
  Sym(luaL_openlibs, 'luaL_openlibs');
  Sym(luaL_loadbufferx, 'luaL_loadbufferx');
  if not Ok then ErrMsg := 'liblua5.4 lacks a function MV Mini needs';
  Result := Ok;
end;

{ the names in Dir, in readdir's order: every entry, as readdir gives it -- a dangling link
  too, which then fails to load (and says so) }
function ScriptsIn(const Dir: string): string;
var
  D: pDir;
  Ent: pDirent;
  Nm, Base: string;
begin
  Result := '';
  D := fpOpenDir(Dir);
  if D = nil then Exit;
  try
    repeat
      Ent := fpReadDir(D^);
      if Ent = nil then Break;
      Nm := StrPas(PChar(@Ent^.d_name[0]));
      if (Nm = '.') or (Nm = '..') then Continue;
      if (Length(Nm) >= 4) and (LowerCase(Copy(Nm, Length(Nm) - 3, 4)) = '.lua') and (Copy(Nm, 1, 1) <> '_') then
      begin
        Base := Copy(Nm, 1, Length(Nm) - 4);
        if IsValidName(Base) then Result := ReplacePart(Result, FM, -1, Base);
      end;
    until False;
  finally
    fpCloseDir(D^);
  end;
end;

function HookIsCommand(const UpperName: string): Boolean;
begin
  Result := IsLuaCommand(UpperName);
end;

function EnableLua(const Dir, LibPath: string; var ErrMsg: string; MaxSteps: Int64; MaxMemMB: LongInt): LongInt;
var
  Names, Nm, P, Taken: string;
  Probe: PLuaSession;
  I, J: LongInt;
begin
  ErrMsg := '';
  if LuaOn then
  begin
    ErrMsg := 'EnableLua was called already';
    Exit(MV_BAD_ARGUMENT);
  end;
  if not {$IFDEF WINDOWS}IsFolder{$ELSE}DirectoryExists{$ENDIF}(Dir) then
  begin
    ErrMsg := 'no folder ' + Dir + ' for Lua scripts';
    Exit(MV_BAD_ARGUMENT);
  end;
  if (MaxSteps < LUA_HOOK_EVERY) or (MaxMemMB < 1) then
  begin
    ErrMsg := 'Lua limits: at least 1000 steps and 1 MB';
    Exit(MV_BAD_ARGUMENT);
  end;
  if not LoadLua(ErrMsg) then Exit(MV_BAD_ARGUMENT);
  { the scripts: every NAME.lua whose NAME is a name and does not start with _ }
  LuaDir := Dir;
  LuaFiles := ScriptsIn(Dir);
  LuaPath := Dir + '/?.lua';
  for I := 1 to DCount(LibPath, ';') do
  begin
    P := Part(LibPath, ';', I);
    if Length(P) > 0 then LuaPath := LuaPath + ';' + P + '/?.lua';
  end;
  { xpcall: a message handler runs inside the error, and an error raised by the step hook
    leaves hooks off until it is caught -- so a handler that loops could never be stopped.
    The handler is skipped for the step limit's error (also when a coroutine.wrap has put
    where it happened in front of it); every other error goes to it as before. }
  LuaBoot := 'local path, files, dir, native = ... package.path = path ' +
             'local real_xpcall, find, toolong = xpcall, string.find, [==[' + StrPas(LuaTooLong) + ']==] ' +
             'xpcall = function(f, h, ...) ' +
             'if type(h) ~= ''function'' then return real_xpcall(f, h, ...) end ' +
             'return real_xpcall(f, function(e) ' +
             'if type(e) == ''string'' and find(e, toolong, 1, true) then return e end ' +
             'return h(e) end, ...) end ' +
             'return require(''mvserver'').start(files, dir, native)';
  LuaMaxSteps := MaxSteps;
  LuaMaxMem := Int64(MaxMemMB) * 1024 * 1024;
  { load them once now, to learn the command names and to report a broken script at once }
  Names := '';
  Probe := NewSession(nil, 0, Names, ErrMsg);
  if Probe = nil then
  begin
    if Pos('module ''mvserver'' not found', ErrMsg) > 0 then
    begin
      ErrMsg := 'Lua: mvserver.lua (with mvmini.lua and mvrec.lua) is not in ' + LibPath +
                ' -- give the folder that holds them';
      Exit(MV_BAD_ARGUMENT);
    end;
    Exit(MV_EXTENSION_FAILED);
  end;
  CloseSession(Probe);
  Taken := UpperCase(ExtensionNames);    { the Pascal extensions (no Lua ones yet) }
  LuaCommands := TStringList.Create;
  LuaCommands.Sorted := True;
  LuaCommands.Duplicates := dupIgnore;
  LuaCommands.CaseSensitive := True;
  for I := 1 to DCount(Names, FM) do
  begin
    Nm := Part(Names, FM, I);
    for J := 1 to DCount(Taken, FM) do
      if Part(Taken, FM, J) = UpperCase(Nm) then
      begin
        ErrMsg := 'the Lua command ' + Nm + ' has the name of a compiled extension';
        FreeAndNil(LuaCommands);
        Exit(MV_BAD_ARGUMENT);
      end;
    LuaCommands.Add(UpperCase(Nm));
  end;
  LuaNamesList := Names;
  InitCriticalSection(LuaMutex);
  LuaSessions := specialize TDictionary<string, PLuaSession>.Create;
  LuaOn := True;
  MvExt.LuaIsCommand := @HookIsCommand;
  MvExt.LuaRun := @RunLua;
  MvExt.LuaCommandNames := @LuaNames;
  MvExt.LuaSessionEnd := @LuaSessionEnded;
  Result := MV_OK;
end;

function LuaNames: string;
begin
  Result := LuaNamesList;
end;

function IsLuaCommand(const UpperName: string): Boolean;
begin
  if not LuaOn then Exit(False);
  Result := LuaCommands.IndexOf(UpperName) >= 0;
end;

function RunLua(E: TEngine; Sid: LongInt; const Nm, Args: string; var Result_, Msg: string): LongInt;
var
  K, Names, U: string;
  S: PLuaSession;
  Have, Nested: Boolean;
  Self_: TThreadID;
  PrevE: TEngine;
  PrevSid, Base, St: LongInt;
  L: Pointer;
  Fpu: TFPUExceptionMask;
begin
  Result_ := '';
  Msg := '';
  K := KeyOf(E, Sid);
  S := nil;
  EnterCriticalSection(LuaMutex);
  Have := LuaSessions.TryGetValue(K, S);
  LeaveCriticalSection(LuaMutex);
  if not Have then
  begin
    Names := '';
    S := NewSession(E, Sid, Names, Msg);
    if S = nil then Exit(MV_EXTENSION_FAILED);
    EnterCriticalSection(LuaMutex);
    LuaSessions.AddOrSetValue(K, S);
    LeaveCriticalSection(LuaMutex);
  end;
  { one thread at a time; a Lua command calling another (db:call) is the same thread }
  Self_ := GetCurrentThreadId;
  Nested := (S^.Depth > 0) and (S^.Owner = Self_);
  if not Nested then
  begin
    EnterCriticalSection(S^.Lock);
    S^.Owner := Self_;
    S^.Steps := 0;
  end;
  if S^.Depth >= 16 then
  begin
    if not Nested then LeaveCriticalSection(S^.Lock);
    Msg := 'Lua commands call each other more than 16 deep';
    Exit(MV_EXTENSION_FAILED);
  end;
  Inc(S^.Depth);
  PrevE := S^.DbE;
  PrevSid := S^.DbSid;
  S^.DbE := E;
  S^.DbSid := Sid;
  L := S^.L;
  Base := lua_gettop(L);
  if not Nested then lua_sethook(L, @HHook, LUA_MASKCOUNT, LUA_HOOK_EVERY);   { after a call that ran too long }
  Fpu := GetExceptionMask;
  try
    lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RUN_KEY);
    S^.Lifted := True;
    U := UpperCase(Nm);
    lua_pushlstring(L, PAnsiChar(U), Length(U));
    lua_pushlstring(L, PAnsiChar(Args), Length(Args));
    S^.Lifted := False;
    SetExceptionMask(ALL_FPU_EXCEPTIONS);
    if lua_pcall(L, 2, 3, 0) <> 0 then
    begin
      SetExceptionMask(Fpu);
      Msg := TopText(L);
      St := MV_EXTENSION_FAILED;
    end
    else
    begin
      SetExceptionMask(Fpu);
      St := LongInt(lua_tointegerx(L, Base + 1, nil));
      Result_ := ValueText(L, Base + 2);
      Msg := ValueText(L, Base + 3);
    end;
  finally
    SetExceptionMask(Fpu);
    S^.Lifted := False;
    lua_settop(L, Base);
    S^.DbE := PrevE;
    S^.DbSid := PrevSid;
    Dec(S^.Depth);
    if not Nested then
    begin
      S^.Owner := TThreadID(0);
      LeaveCriticalSection(S^.Lock);
    end;
  end;
  if (St <> MV_OK) and (Length(Msg) = 0) then Msg := StatusText(St);
  Result := St;
end;

procedure LuaSessionEnded(E: TEngine; Sid: LongInt);
var
  K: string;
  S: PLuaSession;
  Have: Boolean;
begin
  if not LuaOn then Exit;
  K := KeyOf(E, Sid);
  S := nil;
  EnterCriticalSection(LuaMutex);
  Have := LuaSessions.TryGetValue(K, S);
  if Have then LuaSessions.Remove(K);
  LeaveCriticalSection(LuaMutex);
  if Have then CloseSession(S);
end;

end.
