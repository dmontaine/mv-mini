{ MvExt -- extensions: server-side Pascal code that adds commands of its own.

  A HANDLER is a function of this shape:

      function PostOrder(Db: TMvDatabase; const Args: string; var Result_: string;
                         var Msg: string): LongInt;

    Db       a database bound to the CALLING session (a TSessionDb): every call it makes (Read,
             ReadU, Write, Find, ReadNamed, CallExtension ...) is that session's, under the same
             locks and rules as if the client had made it.  It is valid only during the call.
    Args     what the client passed: usually a dynamic array (FM between arguments)
    Result_  what the client gets back
    Msg      the client's LastError text when the handler fails
    result   MV_OK, a MV_ status, or an extension's own status from MV_USER (1000) up

  Register handlers when the program starts, before Serve:

      RegisterExtension('ORDERS.POST', @PostOrder);

  Handlers run in mvmini-server, on the calling connection's thread.  Several may run at once on
  different connections; each Database call is atomic, a sequence of them is not -- lock the
  records a handler changes (ReadU ... Write), as a client would.  Handlers are trusted code.

  Names are 1-64 letters, digits, _ . - (starting with a letter), matched in any case.  The
  registry is meant to be filled at startup; it is not locked against registering while
  commands run.

  LUA.  Server-side Lua commands (mvmini-server --lua-dir, unit MvLua) plug in through the Lua* hooks below:
  MvLua.EnableLua sets them; without it they stay nil. }
unit MvExt;

{$mode objfpc}{$H+}

interface

uses SysUtils, MvMini, MvEngine;

type
  TMvExtension = function(Db: TMvDatabase; const Args: string; var Result_: string;
                          var Msg: string): LongInt;

  { A TMvDatabase bound to a session of a served engine: its calls go straight to Dispatch, with
    no socket in between.  Close lets go of the session (it does not end it). }
  TSessionDb = class(TMvDatabase)
  private
    FE: TEngine;
    FSid: LongInt;
  protected
    function LocalExec(const Args: array of string; var Results: TStringArray; var Msg: string;
                       var St: LongInt): Boolean; override;
  public
    constructor CreateFor(E: TEngine; Sid: LongInt);
    procedure Close; override;
    function IsOpen: Boolean; override;
    function IsRemote: Boolean; override;
    function ServerVersion: string; override;
  end;

  { the hooks for server-side Lua commands (nil: none) }
  TLuaIsCommand = function(const UpperName: string): Boolean;
  TLuaRun = function(E: TEngine; Sid: LongInt; const Nm, Args: string; var Result_, Msg: string): LongInt;
  TLuaNames = function: string;                          { FM between }
  TLuaSessionEnd = procedure(E: TEngine; Sid: LongInt);  { a session is over: its Lua state goes }

var
  LuaIsCommand: TLuaIsCommand = nil;
  LuaRun: TLuaRun = nil;
  LuaCommandNames: TLuaNames = nil;
  LuaSessionEnd: TLuaSessionEnd = nil;

{ Adds (or replaces) the handler for command Nm.  MV_OK, or MV_BAD_NAME / MV_BAD_ARGUMENT. }
function RegisterExtension(const Nm: string; Handler: TMvExtension): LongInt;
{ Removes a handler.  MV_OK, or MV_NO_EXTENSION. }
function UnregisterExtension(const Nm: string): LongInt;
{ The registered command names, FM between them. }
function ExtensionNames: string;
function RunExtension(E: TEngine; Sid: LongInt; const Nm, Args: string; var Result_, Msg: string): LongInt;

implementation

uses MvProto, MvServe;

var
  ExtKeys: TStringArray;             { upper case }
  ExtNames: TStringArray;            { as registered }
  ExtHandlers: array of TMvExtension;

function IndexOfKey(const K: string): LongInt;
var
  I: LongInt;
begin
  for I := 0 to High(ExtKeys) do
    if ExtKeys[I] = K then Exit(I);
  Result := -1;
end;

function RegisterExtension(const Nm: string; Handler: TMvExtension): LongInt;
var
  K: string;
  I: LongInt;
begin
  if not IsValidName(Nm) then Exit(MV_BAD_NAME);
  if Handler = nil then Exit(MV_BAD_ARGUMENT);
  K := UpperCase(Nm);
  I := IndexOfKey(K);
  if I < 0 then
  begin
    I := Length(ExtKeys);
    SetLength(ExtKeys, I + 1);
    SetLength(ExtNames, I + 1);
    SetLength(ExtHandlers, I + 1);
    ExtKeys[I] := K;
    ExtNames[I] := Nm;
  end;
  ExtHandlers[I] := Handler;
  Result := MV_OK;
end;

function UnregisterExtension(const Nm: string): LongInt;
var
  I, J: LongInt;
begin
  I := IndexOfKey(UpperCase(Nm));
  if I < 0 then Exit(MV_NO_EXTENSION);
  for J := I to High(ExtKeys) - 1 do
  begin
    ExtKeys[J] := ExtKeys[J + 1];
    ExtNames[J] := ExtNames[J + 1];
    ExtHandlers[J] := ExtHandlers[J + 1];
  end;
  SetLength(ExtKeys, Length(ExtKeys) - 1);
  SetLength(ExtNames, Length(ExtNames) - 1);
  SetLength(ExtHandlers, Length(ExtHandlers) - 1);
  Result := MV_OK;
end;

function ExtensionNames: string;
var
  I: LongInt;
  L: string;
begin
  Result := '';
  for I := 0 to High(ExtNames) do Result := ReplacePart(Result, FM, -1, ExtNames[I]);
  if Assigned(LuaCommandNames) then
  begin
    L := LuaCommandNames();
    for I := 1 to DCount(L, FM) do Result := ReplacePart(Result, FM, -1, Part(L, FM, I));
  end;
end;

function RunExtension(E: TEngine; Sid: LongInt; const Nm, Args: string; var Result_, Msg: string): LongInt;
var
  K: string;
  I: LongInt;
  Db: TSessionDb;
begin
  Result_ := '';
  Msg := '';
  K := UpperCase(Nm);
  I := IndexOfKey(K);
  try
    if I < 0 then
    begin
      if Assigned(LuaIsCommand) and Assigned(LuaRun) and LuaIsCommand(K) then
        Exit(LuaRun(E, Sid, Nm, Args, Result_, Msg));
      Msg := 'no extension command ' + Nm;
      Exit(MV_NO_EXTENSION);
    end;
    Db := TSessionDb.CreateFor(E, Sid);
    try
      Result := ExtHandlers[I](Db, Args, Result_, Msg);
      Db.Close;
    finally
      Db.Free;
    end;
  except
    { a handler that raises fails its command, as one returning MV_EXTENSION_FAILED would: the
      session's locks and transaction stay as the handler left them, and the service goes on }
    on Ex: TObject do
    begin
      Result_ := '';
      if Ex is Exception then Msg := Exception(Ex).Message else Msg := '';
      if Length(Msg) = 0 then Msg := Ex.ClassName;
      Say('mvmini-server: session ' + IntToStr(Sid) + ': the extension command ' + Nm + ' raised ' +
          Ex.ClassName + ': ' + Msg);
      Result := MV_EXTENSION_FAILED;
    end;
  end;
  if (Result <> MV_OK) and (Length(Msg) = 0) then Msg := StatusText(Result);
end;

{ ---------------------------------------------------------------- TSessionDb }

constructor TSessionDb.CreateFor(E: TEngine; Sid: LongInt);
begin
  inherited Create;
  FE := E;
  FSid := Sid;
end;

function TSessionDb.LocalExec(const Args: array of string; var Results: TStringArray; var Msg: string;
                              var St: LongInt): Boolean;
var
  A: TStringArray;
  I: LongInt;
begin
  if FE = nil then Exit(False);          { let go of: the client's own answer, MV_NOT_OPEN }
  SetLength(A, Length(Args));
  for I := 0 to High(Args) do A[I] := Args[I];
  St := MvProto.Dispatch(FE, FSid, A, Results, Msg);
  Result := True;
end;

procedure TSessionDb.Close;
begin
  FE := nil;
  inherited Close;
end;

function TSessionDb.IsOpen: Boolean;
begin
  Result := (FE <> nil) or inherited IsOpen;
end;

function TSessionDb.IsRemote: Boolean;
begin
  Result := False;                       { bound to an engine: no socket }
end;

function TSessionDb.ServerVersion: string;
begin
  Result := MVMINI_VERSION;              { the engine is this program's own }
end;

end.
