{ selftest -- MV Mini's own tests, against the library in this process: dynamic arrays,
  conversions, the embedded database (records, UTF-8, indexes, the dictionary, persistence,
  crash-tail repair, compaction, the saved key map, the index B+tree), the service run in-process
  (sessions, mandatory locks, lock waits, release when a session ends, tokens, admin rights, Unix
  sockets, TLS, the HELLO deadline, frame claims, accept back-off, StopServe), transactions and
  the journal, many-record calls, stamps, pages, ranges, shared and file locks, limits, sequences,
  audit, backup, hooks, watches, dictionary maintenance, the client-side helpers, extensions and
  Lua.

      ./build.sh test          (or bin/selftest)

  It works in a temporary folder of its own ($TMPDIR, else /tmp), which it removes, and serves
  on ports 7701-7710.  The TLS tests need openssl and the Lua tests Lua 5.4; each set is skipped
  without them.  Prints "MV Mini selftest: N passed, M failed" and exits 1 when M > 0. }
program selftest;

{$mode objfpc}{$H+}
{$WARN 4046 OFF}   { Generics.Collections' own warning, as in the engine's units }
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ELSE}Windows,{$ENDIF}
  Classes, SysUtils, {$IFDEF UNIX}BaseUnix, Unix, Linux, {$ELSE}MvOs, MvTls, MvSaved, ctypes, {$ENDIF}Sockets, MvMini, MvEngine, MvStore, MvProto, MvExt, MvServe,
  MvEmbedded, MvBTree, MvKeyMap, Generics.Collections, Orders, Accounts, Search, BookKeys;

const
  PORT_MAIN = 7701;      { the first service }
  PORT_ADMIN = 7702;     { an admin token and a backup folder }
  PORT_NOTOKEN = 7703;   { refused: no token }
  PORT_TABLE = 7704;     { named tokens; the pre-auth limit }
  PORT_SHORT = 7705;     { refused: short tokens off loopback }
  PORT_TLS = 7706;
  PORT_LIMIT = 7707;     { the HELLO deadline, frame claims, accept back-off }
  PORT_STOP = 7708;      { StopServe }
  PORT_SAVED = 7709;     { a token saved for the address (Windows) }
  PORT_WITHIN = 7710;    { a flush within some milliseconds }
{$IFDEF UNIX}
  MSG_NOSIGNAL_ = $4000;
{$ELSE}
  MSG_NOSIGNAL_ = 0;     { Windows raises no SIGPIPE }
{$ENDIF}

var
  Passed, Failed: LongInt;
  Tmp: string;           { the temporary folder }

{ ---------------------------------------------------------------- checking }

procedure Check(Ok: Boolean; const What: string);
begin
  if Ok then Inc(Passed)
  else
  begin
    Inc(Failed);
    WriteLn('FAIL: ', What);
  end;
end;

function Marked(const S: string): string;
var
  I: LongInt;
begin
  Result := S;
  for I := 1 to Length(Result) do
    if (Ord(Result[I]) >= 26) and (Ord(Result[I]) <= 31) then Result[I] := '^';
end;

procedure CheckEq(const Got, Want, What: string);
begin
  if Got = Want then Inc(Passed)
  else
  begin
    Inc(Failed);
    WriteLn('FAIL: ', What, ': got [', Marked(Got), '] want [', Marked(Want), ']');
  end;
end;

procedure CheckSt(Got, Want: LongInt; const What: string);
begin
  if Got = Want then Inc(Passed)
  else
  begin
    Inc(Failed);
    WriteLn('FAIL: ', What, ': got ', StatusText(Got), ', want ', StatusText(Want));
  end;
end;

{ ---------------------------------------------------------------- small helpers }

{$IFDEF UNIX}
function c_mkdtemp(Template: PChar): PChar; cdecl; external 'c' name 'mkdtemp';
function c_getrusage(Who: LongInt; Ru: Pointer): LongInt; cdecl; external 'c' name 'getrusage';

function NowSecs: Double;
var
  Ts: TTimeSpec;
begin
  clock_gettime(CLOCK_MONOTONIC, @Ts);
  Result := Ts.tv_sec + Ts.tv_nsec / 1e9;
end;
{$ELSE}
type
  TProcMem = record
    cb, PageFaultCount: LongWord;
    PeakWorkingSetSize, WorkingSetSize, QuotaPeakPagedPoolUsage, QuotaPagedPoolUsage,
    QuotaPeakNonPagedPoolUsage, QuotaNonPagedPoolUsage, PagefileUsage, PeakPagefileUsage: PtrUInt;
  end;

function QueryPerformanceCounter(var C: Int64): LongBool; stdcall; external 'kernel32';
function QueryPerformanceFrequency(var F: Int64): LongBool; stdcall; external 'kernel32';
function GetCurrentProcess_: PtrUInt; stdcall; external 'kernel32' name 'GetCurrentProcess';
function GetProcessTimes(P: PtrUInt; var C, E, K, U: Int64): LongBool; stdcall; external 'kernel32';
function K32GetProcessMemoryInfo(P: PtrUInt; var M: TProcMem; Cb: LongWord): LongBool; stdcall; external 'kernel32';

function NowSecs: Double;
var
  C, F: Int64;
begin
  C := 0; F := 1;
  QueryPerformanceCounter(C);
  QueryPerformanceFrequency(F);
  Result := C / F;
end;

{ mkdtemp: the template's XXXXXX made unique, the folder made private (MvOs: mode 0700) }
function c_mkdtemp(Template: PChar): PChar;
var
  S, T: string;
  I, Try_: LongInt;
begin
  S := StrPas(Template);
  Randomize;
  for Try_ := 1 to 100 do
  begin
    T := S;
    for I := Length(T) - 5 to Length(T) do T[I] := Chr(Ord('a') + Random(26));
    if FpMkdir(T, &700) = 0 then
    begin
      Move(T[1], Template^, Length(T));
      Exit(Template);
    end;
  end;
  Result := nil;
end;
{$ENDIF}

{ Removes a folder and everything in it (links are removed, not followed). }
procedure RemoveTree(const Path: string);
var
  D: pDir;
  Ent: pDirent;
  Nm, P: string;
  St: Stat;
  Names: TStringArray;
begin
  Names := nil;
  D := fpOpenDir(Path);
  if D <> nil then
  begin
    repeat
      Ent := fpReadDir(D^);
      if Ent = nil then Break;
      Nm := StrPas(PChar(@Ent^.d_name[0]));
      if (Nm <> '.') and (Nm <> '..') then Names := Concat(Names, [Nm]);
    until False;
    fpCloseDir(D^);
  end;
  for Nm in Names do
  begin
    P := Path + '/' + Nm;
    if (fpLStat(P, St) = 0) and fpS_ISDIR(St.st_mode) then RemoveTree(P)
    else fpUnlink(P);
  end;
  fpRmdir(Path);
end;

function Exists_(const Path: string): Boolean;
var
  St: Stat;
begin
  Result := fpLStat(Path, St) = 0;
end;

function ModeOf(const Path: string): LongWord;
var
  St: Stat;
{$IFDEF WINDOWS}
  Known: Boolean;
{$ENDIF}
begin
{$IFDEF WINDOWS}
  { no mode bits: 0700 / 0600 when the ACL is private (MvOs), 0755 / 0644 when anyone else may read }
  if fpStat(Path, St) <> 0 then Exit(&7777);
  if OthersMayUse(Path, Known) then Result := &644 else Result := &600;
  if fpS_ISDIR(St.st_mode) then Result := Result or &100 or ((Result and &044) shr 2);
{$ELSE}
  if fpStat(Path, St) = 0 then Result := St.st_mode and &777 else Result := &7777;
{$ENDIF}
end;

function SizeOf_(const Path: string): Int64;
var
  St: Stat;
begin
  if fpStat(Path, St) = 0 then Result := St.st_size else Result := -1;
end;

function ReadWhole(const Path: string): string;
var
  F: THandle;
  N: Int64;
begin
  Result := '';
  F := FileOpen(Path, fmOpenRead);
  if F = THandle(-1) then Exit;
  N := FileSeek(F, Int64(0), fsFromEnd);
  FileSeek(F, 0, fsFromBeginning);
  SetLength(Result, N);
  if N > 0 then FileRead(F, Result[1], N);
  FileClose(F);
end;

procedure PutBytes(const Path, Bytes: string);
var
  F: THandle;
begin
  F := FileCreate(Path);
  if F = THandle(-1) then Exit;
  if Bytes <> '' then FileWrite(F, Bytes[1], Length(Bytes));
  FileClose(F);
end;

function WriteAt(const Path: string; At: Int64; const Bytes: string): Boolean;
var
  F: THandle;
begin
  Result := False;
  F := FileOpen(Path, fmOpenReadWrite);
  if F = THandle(-1) then Exit;
  Result := (FileSeek(F, At, fsFromBeginning) = At) and (FileWrite(F, Bytes[1], Length(Bytes)) = Length(Bytes));
  FileClose(F);
end;

{ Appends bytes at the physical end of a file. }
function AppendBytes(const Path, Bytes: string): Boolean;
begin
  Result := WriteAt(Path, SizeOf_(Path), Bytes);
end;

{ Where a file's log ends: before the reserved zeros. }
function LogEnd(const Path: string): Int64;
var
  All: string;
begin
  All := ReadWhole(Path);
  Result := Length(All);
  while (Result > 0) and (All[Result] = #0) do Dec(Result);
end;

{ Appends raw bytes at the end of a file's log (before any reserved zeros). }
function AppendRaw(const Path, Bytes: string): Boolean;
begin
  Result := WriteAt(Path, LogEnd(Path), Bytes);
end;

{ One store entry, as the store writes it. }
function RawEntry(Op: LongInt; const K, V: string): string;
var
  Body: string;
  Crc: LongWord;
begin
  Body := Chr(Op) + K + V;
  Crc := Crc32(0, PByte(PChar(Body)), Length(Body));
  Result := 'MVR1' + Chr(Op) + MkL(Length(K)) + MkL(Length(V)) + MkL(LongInt(Crc)) + K + V;
end;

{ A whole journal around a body (entry count and entries). }
function RawJournal(const Body: string): string;
var
  Crc: LongWord;
begin
  Crc := Crc32(0, PByte(PChar(Body)), Length(Body));
  Result := 'MVJ1' + MkL(Length(Body)) + MkL(LongInt(Crc)) + Body;
end;

function Rep(C: Char; N: LongInt): string;
begin
  SetLength(Result, N);
  if N > 0 then FillChar(Result[1], N, C);
end;

{ One command straight to the engine of an embedded database, as Dispatch takes it. }
function Raw(Db: TMvEmbeddedDb; const Args: array of string): LongInt;
var
  A, R: TStringArray;
  M: string;
  I: LongInt;
begin
  SetLength(A, Length(Args));
  for I := 0 to High(Args) do A[I] := Args[I];
  R := nil;
  M := '';
  Result := Dispatch(Db.Engine, Db.Session, A, R, M);
end;

{ This process's CPU time, user and system, in seconds. }
function ProcessCpu: Double;
{$IFDEF WINDOWS}
var
  C, E, K, U: Int64;
begin
  C := 0; E := 0; K := 0; U := 0;
  GetProcessTimes(GetCurrentProcess_, C, E, K, U);
  Result := (K + U) / 1e7;                { 100 ns units }
{$ELSE}
var
  Ru: array[0..17] of Int64;              { struct rusage begins with two timevals }
begin
  FillChar(Ru, SizeOf(Ru), 0);
  c_getrusage(0, @Ru[0]);                 { RUSAGE_SELF }
  Result := Ru[0] + Ru[1] / 1e6 + Ru[2] + Ru[3] / 1e6;
{$ENDIF}
end;

{ This process's resident memory in KB, from /proc/self/status. }
function ProcessRssKB: Int64;
var
  Fd: cint;
  Buf: array[0..8191] of Char;
  N, P: LongInt;
  T: string;
{$IFDEF WINDOWS}
var
  M: TProcMem;
begin
  FillChar(M, SizeOf(M), 0);
  M.cb := SizeOf(M);
  if K32GetProcessMemoryInfo(GetCurrentProcess_, M, SizeOf(M)) then Result := M.WorkingSetSize div 1024
  else Result := -1;
end;
{$ELSE}
begin
  Result := -1;
  Fd := fpOpen('/proc/self/status', O_RDONLY);
  if Fd < 0 then Exit;
  N := fpRead(Fd, Buf[0], SizeOf(Buf));
  fpClose(Fd);
  if N <= 0 then Exit;
  SetString(T, PChar(@Buf[0]), N);
  P := Pos('VmRSS:', T);
  if P = 0 then Exit;
  T := Trim(Copy(T, P + 6, 40));
  P := 1;
  while (P <= Length(T)) and (T[P] in ['0'..'9']) do Inc(P);
  Result := StrToInt64Def(Copy(T, 1, P - 1), -1);
end;
{$ENDIF}

{ ---- raw TCP, for the service's limits }

function TcpOpen(Port: LongInt): cint;
var
  A: TInetSockAddr;
begin
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Result < 0 then Exit;
  FillChar(A, SizeOf(A), 0);
  A.sin_family := AF_INET;
  A.sin_port := htons(Port);
  A.sin_addr := StrToNetAddr('127.0.0.1');
  if fpConnect(Result, @A, SizeOf(A)) <> 0 then
  begin
    CloseSocket(Result);
    Result := -1;
  end;
end;

procedure TcpTimeout(Fd: cint; Ms: LongInt);
{$IFDEF WINDOWS}
var
  T: LongWord;                            { Windows: milliseconds }
begin
  T := Ms;
  fpSetSockOpt(Fd, SOL_SOCKET, SO_RCVTIMEO, @T, SizeOf(T));
end;
{$ELSE}
var
  Tv: TTimeVal;
begin
  Tv.tv_sec := Ms div 1000;
  Tv.tv_usec := (Ms mod 1000) * 1000;
  fpSetSockOpt(Fd, SOL_SOCKET, SO_RCVTIMEO, @Tv, SizeOf(Tv));
end;
{$ENDIF}

function TcpSend(Fd: cint; const S: string): Boolean;
var
  P, K: LongInt;
begin
  P := 1;
  while P <= Length(S) do
  begin
    K := fpSend(Fd, @S[P], Length(S) - P + 1, MSG_NOSIGNAL_);
    if K <= 0 then Exit(False);
    Inc(P, K);
  end;
  Result := True;
end;

function TcpRecv(Fd: cint; N: LongInt; out S: string): Boolean;
var
  P, K: LongInt;
begin
  SetLength(S, N);
  P := 1;
  while P <= N do
  begin
    K := fpRecv(Fd, @S[P], N - P + 1, 0);
    if K <= 0 then Exit(False);
    Inc(P, K);
  end;
  Result := True;
end;

function RawFrame(const Parts: array of string): string;
var
  Body: string;
  I: LongInt;
begin
  Body := MkL(Length(Parts));
  for I := 0 to High(Parts) do Body := Body + MkL(Length(Parts[I])) + Parts[I];
  Result := MkL(Length(Body)) + Body;
end;

function RawHello: string;
begin
  Result := RawFrame(['1', 'lim1tlim1t', 'p' + IntToStr(PROTOCOL) + ' selftest']);
end;

{ ---- threads }

type
  TThreadProc = procedure(P: Pointer);

  TRunner = class(TThread)
  public
    Proc: TThreadProc;
    Arg: Pointer;
    procedure Execute; override;
  end;

procedure TRunner.Execute;
begin
  Proc(Arg);
end;

function Run(Proc: TThreadProc; Arg: Pointer; Stack: SizeUInt = 4 * 1024 * 1024): TRunner;
begin
  Result := TRunner.Create(True, Stack);
  Result.Proc := Proc;
  Result.Arg := Arg;
  Result.FreeOnTerminate := False;
  Result.Start;
end;

procedure Join(var T: TRunner);
begin
  T.WaitFor;
  FreeAndNil(T);
end;

{ Starts a service in this process; nil (and a FAIL) when it does not start. }
function StartService(const Folder, Host: string; Port: LongInt; const Token: string;
                      const AdminToken: string = ''; const BackupRoot: string = ''): TMvService;
var
  M: string;
begin
  Result := TMvService.Create(Folder, Host, Port, Token);
  Result.AdminToken := AdminToken;
  Result.BackupRoot := BackupRoot;
  M := '';
  if Result.Start(M) <> MV_OK then
  begin
    Check(False, 'service on ' + Host + ' ' + IntToStr(Port) + ': ' + M);
    FreeAndNil(Result);
  end;
end;

procedure StopService(var Svc: TMvService);
begin
  if Svc = nil then Exit;
  Svc.Stop;
  FreeAndNil(Svc);
end;

{ ---------------------------------------------------------------- test extensions and hooks }

{ TEST.UPPER: locks a record, copies field 1 in upper case to field 2, returns the old field 2 }
function UpperHandler(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
var
  Rec: string;
  St: LongInt;
begin
  St := Db.ReadU(Extract(Args, 1), Extract(Args, 2), Rec);
  if St <> MV_OK then
  begin
    Msg := Db.LastError;
    Exit(St);
  end;
  Result_ := Extract(Rec, 2);
  Result := Db.Write(Extract(Args, 1), Extract(Args, 2), Replace(Rec, 2, 0, 0, UpperCase(Extract(Rec, 1))));
end;

{ TEST.FAIL: an extension's own status and message }
function FailHandler(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
begin
  Msg := 'nope: ' + Args;
  Result := MV_USER + 5;
end;

{ TEST.RAISE: a handler that raises (the command fails; the program goes on) }
function RaiseHandler(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
begin
  Result := MV_OK;
  raise Exception.Create('raised: ' + Args);
end;

function TagBefore(const AFile, Id, OldRec: string; var NewRec: string; Deleting: Boolean;
                   var Msg: string): LongInt;
begin
  if NewRec = 'refuse' then
  begin
    Msg := 'refused';
    Exit(MV_REFUSED);
  end;
  if NewRec = 'raise' then raise Exception.Create('the hook raised');
  if not Deleting then NewRec := NewRec + '|tagged';
  Result := MV_OK;
end;

var
  AfterCount: LongInt = 0;

procedure CountAfter(const AFile, Id, OldRec, NewRec: string; Deleting: Boolean);
begin
  Inc(AfterCount);
end;

function KeepNumeric(const Id, Rec: string; Ctx: Pointer): Boolean;
begin
  Result := (Rec <> '') and (Rec[1] in ['0'..'9']);
end;

{ ---------------------------------------------------------------- dynamic arrays }

procedure TestDynamicArrays;
var
  R: string;
  P: LongInt;
begin
  R := 'A' + FM + 'B1' + VM + 'B2' + SVM + 'B2b' + FM + 'C';
  CheckEq(Extract(R, 1), 'A', 'extract field 1');
  CheckEq(Extract(R, 2), 'B1' + VM + 'B2' + SVM + 'B2b', 'extract field 2');
  CheckEq(Extract(R, 2, 2), 'B2' + SVM + 'B2b', 'extract value');
  CheckEq(Extract(R, 2, 2, 2), 'B2b', 'extract subvalue');
  CheckEq(Extract(R, 9), '', 'extract missing field');
  CheckEq(Replace('', 3, 0, 0, 'x'), FM + FM + 'x', 'replace pads fields');
  CheckEq(Replace(R, 2, 3, 0, 'B3'), 'A' + FM + 'B1' + VM + 'B2' + SVM + 'B2b' + VM + 'B3' + FM + 'C', 'replace adds value');
  CheckEq(Replace(R, 3, -1, 0, 'C2'), 'A' + FM + 'B1' + VM + 'B2' + SVM + 'B2b' + FM + 'C' + VM + 'C2', 'replace appends value');
  CheckEq(Replace(R, 1, 1, 2, 's'), 'A' + SVM + 's' + FM + 'B1' + VM + 'B2' + SVM + 'B2b' + FM + 'C', 'replace subvalue');
  CheckEq(MvInsert(R, 2, 1, 0, 'B0'), 'A' + FM + 'B0' + VM + 'B1' + VM + 'B2' + SVM + 'B2b' + FM + 'C', 'insert value');
  CheckEq(MvInsert(R, 1, 0, 0, 'Z'), 'Z' + FM + R, 'insert field');
  CheckEq(Remove(R, 2, 1), 'A' + FM + 'B2' + SVM + 'B2b' + FM + 'C', 'remove value');
  CheckEq(Remove(R, 3), 'A' + FM + 'B1' + VM + 'B2' + SVM + 'B2b', 'remove last field');
  CheckEq(Remove(R, 2, 2, 1), 'A' + FM + 'B1' + VM + 'B2b' + FM + 'C', 'remove subvalue');
  Check(DCount('', VM) = 0, 'dcount empty');
  Check(DCount('a' + VM + 'b' + VM, VM) = 3, 'dcount trailing mark');
  Check(Locate('B2' + SVM + 'B2b', R, 2, 0, P) and (P = 2), 'locate value');
  Check((not Locate('nope', R, 0, 0, P)) and (P = 4), 'locate missing');
  Check(IsValidUtf8('Zoë 東京 🎉'), 'utf8 valid');
  Check(CharCount('Zoë 東京') = 6, 'char count');
  CheckEq(PadText('Zoë', 5), 'Zoë  ', 'pad utf-8');
  CheckEq(PadText('東京タワー', 2), '東京', 'cut at a character');
  CheckEq(ShowMarks('a' + FM + 'b' + VM + 'c' + SVM + 'd'), 'a^b]c\d', 'show marks');
  Check(not IsValidUtf8(#$C3), 'utf8 truncated');
  Check(not IsValidUtf8(#$C0#$AF), 'utf8 overlong');
  Check(not IsValidUtf8(#$ED#$A0#$80), 'utf8 surrogate');
end;

{ ---------------------------------------------------------------- conversions }

procedure TestConversions;
var
  O: string;
begin
  OConv('0', 'D', O); CheckEq(O, '31 DEC 1967', 'D day 0');
  { numbers too large are refused, never wrapped around into a wrong answer }
  CheckSt(OConv('9999999999999999999', 'D', O), MV_BAD_CONVERSION, 'a 19-digit day is refused');
  CheckSt(OConv('2933628', 'DISO', O), MV_OK, 'the last day of 9999 converts');
  CheckEq(O, '9999-12-31', 'and is 9999-12-31');
  CheckSt(OConv('2933629', 'DISO', O), MV_BAD_CONVERSION, 'a year past 9999 is refused');
  CheckSt(IConv('07/20/99999', 'D4/', O), MV_BAD_CONVERSION, 'a five-digit year is refused');
  CheckSt(OConv('99999999999999999999', 'MT', O), MV_BAD_CONVERSION, 'a 20-digit time is refused');
  CheckSt(IConv('999999999999:00', 'MT', O), MV_BAD_CONVERSION, '12-digit hours are refused');
  CheckSt(OConv('x', 'L99999', O), MV_BAD_CONVERSION, 'a width over 9999 is refused');
  CheckSt(OConv('5', 'MD99999999999', O), MV_BAD_CONVERSION, 'MD with 11 digits of places is refused');
  OConv('21530', 'DISO', O); CheckEq(O, '2026-12-11', 'DISO');
  IConv('12/11/2026', 'D4/', O); CheckEq(O, '21530', 'iconv D4/');
  IConv('11/12/2026', 'D4/E', O); CheckEq(O, '21530', 'iconv D4/E');
  IConv('11 DEC 2026', 'D', O); CheckEq(O, '21530', 'iconv D');
  CheckSt(IConv('02/30/2026', 'D4/', O), MV_BAD_CONVERSION, 'iconv bad date');
  OConv('-1', 'D2-', O); CheckEq(O, '12-30-67', 'D2- negative day');
  OConv('123456', 'MD2', O); CheckEq(O, '1234.56', 'MD2');
  OConv('-5', 'MD2', O); CheckEq(O, '-0.05', 'MD2 small negative');
  OConv('123456789', 'MD2,', O); CheckEq(O, '1,234,567.89', 'MD2,');
  IConv('12.345', 'MD2', O); CheckEq(O, '1235', 'iconv MD2 rounds');
  IConv('1,234.5', 'MD2', O); CheckEq(O, '123450', 'iconv MD2 commas');
  OConv('50700', 'MT', O); CheckEq(O, '14:05', 'MT');
  OConv('50709', 'MTS', O); CheckEq(O, '14:05:09', 'MTS');
  IConv('14:05:09', 'MT', O); CheckEq(O, '50709', 'iconv MT');
  OConv('ada lovelace-byron', 'MCT', O); CheckEq(O, 'Ada Lovelace-Byron', 'MCT');
  OConv('100' + VM + '' + VM + '250', 'MD2', O); CheckEq(O, '1.00' + VM + '' + VM + '2.50', 'multivalued conversion');
  CheckSt(OConv('1', 'QQ', O), MV_BAD_CONVERSION, 'unknown code');
end;

{ ---------------------------------------------------------------- the embedded database }

procedure TestEmbedded(const Dir1: string);
const
  { a typed array: fpc 3.2 cuts an array constructor's strings to the first one's length }
  BIGS: array[0..3] of string = ('4294967297', '2147483648', '-2147483649', '99999999999999999999');
var
  Db, Db2: TMvEmbeddedDb;
  Rec, Ids, V, Nid, Reply, Big: string;
  N: LongInt;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(Dir1), MV_OK, 'open');
    Check(Db.IsOpen and not Db.IsRemote, 'open embedded, not remote');
    CheckSt(Db.Open(Dir1), MV_ALREADY_OPEN, 'open twice');
    CheckSt(Db.CreateFile('CUSTOMERS'), MV_OK, 'create file');
    CheckSt(Db.CreateFile('CUSTOMERS'), MV_FILE_EXISTS, 'create twice');
    CheckSt(Db.CreateFile('bad name!'), MV_BAD_NAME, 'bad file name');
    Rec := 'Zoë Müller' + FM + '東京' + FM + '555-1111' + VM + '555-2222' + FM + '21530';
    CheckSt(Db.Write('CUSTOMERS', 'C1', Rec), MV_OK, 'write');
    CheckSt(Db.Write('CUSTOMERS', 'C2', 'Bob' + FM + 'Paris' + FM + '555-2222'), MV_OK, 'write 2');
    CheckSt(Db.Write('CUSTOMERS', 'C3', 'bad' + #$FF), MV_BAD_UTF8, 'bad utf8 refused');
    CheckSt(Db.Write('CUSTOMERS', 'a' + FM + 'b', 'x'), MV_BAD_NAME, 'id with a mark refused');
    CheckSt(Db.Read('CUSTOMERS', 'C1', V), MV_OK, 'read');
    CheckEq(V, Rec, 'read back utf-8');
    CheckSt(Db.Read('CUSTOMERS', 'NOPE', V), MV_NOT_FOUND, 'read missing');
    CheckSt(Db.Read('NOFILE', 'C1', V), MV_NO_FILE, 'read no file');

    CheckSt(Db.CreateIndex('CUSTOMERS', 3), MV_OK, 'create index');
    CheckSt(Db.Find('CUSTOMERS', 3, '555-2222', Ids), MV_OK, 'find shared value');
    Check(DCount(Ids, FM) = 2, 'find gives two ids');
    CheckSt(Db.Find('CUSTOMERS', 3, '555-1111', Ids), MV_OK, 'find');
    CheckEq(Ids, 'C1', 'find by second-level value');
    CheckSt(Db.Find('CUSTOMERS', 2, 'Paris', Ids), MV_NO_INDEX, 'find without index');
    CheckSt(Db.WriteV('CUSTOMERS', 'C1', 3, '555-3333'), MV_OK, 'writev');
    CheckSt(Db.Find('CUSTOMERS', 3, '555-1111', Ids), MV_NOT_FOUND, 'index drops old value');
    CheckSt(Db.Find('CUSTOMERS', 3, '555-3333', Ids), MV_OK, 'index has new value');
    CheckSt(Db.ReadV('CUSTOMERS', 'C1', 2, V), MV_OK, 'readv');
    CheckEq(V, '東京', 'readv value');

    CheckSt(Db.DefineField('CUSTOMERS', 'NAME', 1, 'MCU', '', 'Customer name'), MV_OK, 'define field');
    CheckSt(Db.DefineField('CUSTOMERS', 'SINCE', 4, 'D4/', 'D4/'), MV_OK, 'define date field');
    CheckSt(Db.DefineField('CUSTOMERS', 'PHONES', 3), MV_OK, 'define plain field');
    CheckSt(Db.DefineField('CUSTOMERS', 'X', 1, 'ZZ'), MV_BAD_CONVERSION, 'define with bad code');
    { a number too large for a LongInt is refused, not wrapped (4294967297 would be field 1);
      raw commands straight to the engine }
    for Big in BIGS do
      CheckSt(Raw(Db, [IntToStr(CMD_DEFINEFIELD), 'CUSTOMERS', 'BIG', Big, '', '', '']), MV_BAD_ARGUMENT,
              'define field ' + Big);
    Check(Raw(Db, [IntToStr(CMD_FIND), 'CUSTOMERS', '00000000002', 'x']) <> MV_BAD_ARGUMENT, 'leading zeros still fit');
    CheckSt(Raw(Db, [IntToStr(CMD_READU), 'CUSTOMERS', 'C1', '5000000000']), MV_BAD_ARGUMENT, 'a wait too long');
    Check(Db.FieldNo('CUSTOMERS', 'BIG') = 0, 'nothing defined by the refused numbers');
    Check(Db.FieldNo('CUSTOMERS', 'phones') = 3, 'field no, any case');
    CheckSt(Db.ReadNamed('CUSTOMERS', 'C1', 'SINCE', V), MV_OK, 'read named');
    CheckEq(V, '12/11/2026', 'read named converts');
    CheckSt(Db.WriteNamed('CUSTOMERS', 'C2', 'SINCE', '01/02/2027'), MV_OK, 'write named');
    CheckSt(Db.ReadV('CUSTOMERS', 'C2', 4, V), MV_OK, 'readv after write named');
    CheckEq(V, '21552', 'write named stores internal');
    CheckSt(Db.WriteNamed('CUSTOMERS', 'C2', 'SINCE', '13/45/2027'), MV_BAD_CONVERSION, 'write named bad input');
    CheckSt(Db.FindNamed('CUSTOMERS', 'PHONES', '555-2222', Ids), MV_OK, 'find named');
    CheckSt(Db.ListFields('CUSTOMERS', V), MV_OK, 'list fields');
    CheckEq(V, 'NAME' + FM + 'SINCE' + FM + 'PHONES', 'field names');
    CheckSt(Db.RemoveField('CUSTOMERS', 'SINCE'), MV_OK, 'remove field');
    Check(Db.FieldNo('CUSTOMERS', 'PHONES') = 3, 'dictionary still associated after remove');

    CheckSt(Db.NextId('CUSTOMERS', Nid), MV_OK, 'next id');
    CheckEq(Nid, '1', 'first sequential id');
    Db.Write('CUSTOMERS', '2', 'taken');
    Db.NextId('CUSTOMERS', Nid);
    CheckEq(Nid, '3', 'next id skips used');
    CheckSt(Db.Count('CUSTOMERS', N), MV_OK, 'count');
    Check(N = 3, 'count is 3');
    CheckSt(Db.DeleteRecord('CUSTOMERS', '2'), MV_OK, 'delete');
    CheckSt(Db.Exists('CUSTOMERS', '2'), MV_NOT_FOUND, 'deleted');
    CheckSt(Db.SelectAll('CUSTOMERS', Ids), MV_OK, 'select all');
    Check(DCount(Ids, FM) = 2, 'two records left');

    { SelectAll's order: numbers by number, then the rest by byte }
    CheckSt(Db.CreateFile('SORTED'), MV_OK, 'create SORTED');
    Db.Write('SORTED', 'b', ''); Db.Write('SORTED', '10', ''); Db.Write('SORTED', 'a', '');
    Db.Write('SORTED', '2', ''); Db.Write('SORTED', 'Zoë', ''); Db.Write('SORTED', '007', '');
    Db.SelectAll('SORTED', Ids);
    CheckEq(Ids, '2' + FM + '007' + FM + '10' + FM + 'Zoë' + FM + 'a' + FM + 'b', 'select all sorted');
    Db.DeleteFile('SORTED');

    { locks in one session never block that session }
    CheckSt(Db.ReadU('CUSTOMERS', 'C1', V), MV_OK, 'readu');
    CheckSt(Db.WriteU('CUSTOMERS', 'C1', V), MV_OK, 'writeu');
    CheckSt(Db.Unlock('CUSTOMERS', 'C1'), MV_OK, 'unlock');
    CheckSt(Db.Unlock('CUSTOMERS', 'C1'), MV_NOT_LOCKED, 'unlock twice');

    { extensions, embedded }
    Db.Write('CUSTOMERS', 'E1', 'ada' + FM + 'old');
    CheckSt(Db.CallExtension('test.upper', 'CUSTOMERS' + FM + 'E1', Reply), MV_OK, 'call extension (any case)');
    CheckEq(Reply, 'old', 'extension result');
    Db.Read('CUSTOMERS', 'E1', V);
    CheckEq(V, 'ada' + FM + 'ADA', 'extension wrote through its session');
    CheckSt(Db.Unlock('CUSTOMERS', 'E1'), MV_NOT_LOCKED, 'extension''s write released its lock');
    CheckSt(Db.CallExtension('TEST.FAIL', 'x', Reply), MV_USER + 5, 'extension''s own status');
    CheckEq(Db.LastError, 'nope: x', 'extension''s message');
    CheckSt(Db.CallExtension('NO.SUCH', '', Reply), MV_NO_EXTENSION, 'unknown extension');
    CheckSt(Db.ListExtensions(V), MV_OK, 'list extensions');
    CheckEq(V, 'TEST.UPPER' + FM + 'TEST.FAIL' + FM + 'ORDERS.POST', 'extension names');

    { the example module, orders }
    Db.CreateFile('STOCK');
    Db.CreateFile('ORDERS');
    Db.Write('STOCK', 'WIDGET', '5');
    CheckSt(Db.CallExtension('ORDERS.POST', 'C1' + FM + 'WIDGET' + FM + '3', Reply), MV_OK, 'post an order');
    CheckEq(Reply, '1', 'order id');
    Db.ReadV('STOCK', 'WIDGET', 1, V);
    CheckEq(V, '2', 'stock taken');
    Db.ReadV('ORDERS', '1', 2, V);
    CheckEq(V, 'WIDGET', 'order written');
    CheckSt(Db.CallExtension('ORDERS.POST', 'C1' + FM + 'WIDGET' + FM + '3', Reply), OUT_OF_STOCK, 'out of stock');
    CheckSt(Db.CallExtension('ORDERS.POST', 'C1' + FM + 'GADGET' + FM + '1', Reply), MV_NOT_FOUND, 'unknown item');
    CheckSt(Db.Lock('STOCK', 'GADGET'), MV_OK, 'unknown item left unlocked');
    Db.Unlock('STOCK', 'GADGET');

    { a handler that raises fails its command, and the program goes on }
    CheckSt(RegisterExtension('TEST.RAISE', @RaiseHandler), MV_OK, 'register a handler that raises');
    CheckSt(Db.CallExtension('TEST.RAISE', 'x', Reply), MV_EXTENSION_FAILED, 'a raising handler: MV_EXTENSION_FAILED');
    CheckEq(Db.LastError, 'raised: x', 'with the exception''s message');
    CheckSt(Db.Ping, MV_OK, 'and the database goes on');
    UnregisterExtension('TEST.RAISE');

    { one owner: a second Open of the folder is refused }
    Db2 := TMvEmbeddedDb.Create;
    CheckSt(Db2.Open(Dir1), MV_IN_USE, 'second open refused');
    Db2.Free;
    Db.Close;
    Check(not Db.IsOpen, 'closed');
    CheckSt(Db.Read('CUSTOMERS', 'C1', V), MV_NOT_OPEN, 'a closed database answers MV_NOT_OPEN');
  finally
    Db.Free;
  end;
end;

{ persistence, the index rebuilt, a torn tail cut off, compaction }
procedure TestPersistence(const Dir1: string);
var
  Db: TMvEmbeddedDb;
  V, Ids: string;
  K, Fp: LongInt;
begin
  { a crash in the middle of a write: half an entry at the end of the file }
  Check(AppendBytes(Dir1 + '/CUSTOMERS.mvf', 'MVR1' + #1 + 'garbage'), 'append torn tail');
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(Dir1), MV_OK, 'reopen');
    CheckSt(Db.ReadV('CUSTOMERS', 'C1', 1, V), MV_OK, 'read after reopen');
    CheckEq(V, 'Zoë Müller', 'data survived');
    CheckSt(Db.Find('CUSTOMERS', 3, '555-3333', Ids), MV_OK, 'index rebuilt');
    CheckSt(Db.Write('CUSTOMERS', 'C9', 'after the tear'), MV_OK, 'write after tear');
    for K := 1 to 200 do Db.Write('CUSTOMERS', 'C1', 'rewrite ' + IntToStr(K));
    CheckSt(Db.Compact('CUSTOMERS'), MV_OK, 'compact');
    CheckSt(Db.Read('CUSTOMERS', 'C1', V), MV_OK, 'read after compact');
    CheckEq(V, 'rewrite 200', 'latest after compact');
    CheckSt(Db.Read('CUSTOMERS', 'C9', V), MV_OK, 'other record after compact');
    CheckSt(Db.DeleteFile('CUSTOMERS'), MV_OK, 'delete file');
    CheckSt(Db.ListFiles(V), MV_OK, 'list files');
    Check(not Locate('CUSTOMERS', V, 0, 0, Fp), 'deleted file not listed');
    Check(DCount(V, FM) = 2, 'the orders files remain');
    Db.Close;
  finally
    Db.Free;
  end;
end;

{ ---------------------------------------------------------------- the service }

procedure TestService(const Dir2: string);
var
  Svc, Svc2: TMvService;
  A, B, Bad, C: TMvDatabase;
  Local: TMvEmbeddedDb;
  V, Reply: string;
begin
  Svc := StartService(Dir2, '127.0.0.1', PORT_MAIN, 's3cret');
  if Svc = nil then Exit;
  A := TMvDatabase.Create;
  B := TMvDatabase.Create;
  Bad := TMvDatabase.Create;
  C := TMvDatabase.Create;
  Local := TMvEmbeddedDb.Create;
  try
    Check(Svc.Running, 'the service runs');
    CheckSt(Bad.Connect('127.0.0.1', PORT_MAIN, 'wrong'), MV_DENIED, 'bad token refused');
    CheckSt(A.Connect('127.0.0.1', PORT_MAIN, 's3cret'), MV_OK, 'connect a');
    CheckSt(B.Connect('127.0.0.1', PORT_MAIN, 's3cret'), MV_OK, 'connect b');
    Check(A.IsRemote, 'is remote');
    CheckSt(Local.Open(Dir2), MV_IN_USE, 'embedded open of a served folder refused');

    CheckSt(A.CreateFile('ORDERS'), MV_OK, 'remote create file');
    CheckSt(A.Write('ORDERS', 'O1', 'first' + FM + 'Zoë'), MV_OK, 'remote write');
    CheckSt(B.Read('ORDERS', 'O1', V), MV_OK, 'b reads a''s write');
    CheckEq(V, 'first' + FM + 'Zoë', 'remote utf-8 round trip');

    CheckSt(A.ReadU('ORDERS', 'O1', V), MV_OK, 'a readu locks');
    CheckSt(B.Write('ORDERS', 'O1', 'b''s'), MV_LOCKED, 'b write refused (mandatory lock)');
    CheckSt(B.DeleteRecord('ORDERS', 'O1'), MV_LOCKED, 'b delete refused');
    CheckSt(B.Lock('ORDERS', 'O1', 100), MV_LOCKED, 'b lock times out');
    CheckSt(B.Read('ORDERS', 'O1', V), MV_OK, 'b may still read');
    CheckSt(A.Write('ORDERS', 'O1', 'second'), MV_OK, 'a write releases');
    CheckSt(B.Lock('ORDERS', 'O1'), MV_OK, 'b locks now');
    CheckSt(A.Unlock('ORDERS', 'O1'), MV_NOT_LOCKED, 'a cannot unlock b''s lock');
    CheckSt(A.ReadU('ORDERS', 'NEW', V), MV_NOT_FOUND, 'readu of a new id');
    CheckSt(B.Write('ORDERS', 'NEW', 'b'), MV_LOCKED, 'new id stays locked to a');
    B.Close;                                      { b's session ends: its lock goes }
    Sleep(100);
    CheckSt(A.Lock('ORDERS', 'O1'), MV_OK, 'lock released when session ended');

    CheckSt(A.CreateIndex('ORDERS', 2), MV_OK, 'remote index');
    A.Write('ORDERS', 'O2', 'x' + FM + 'Zoë' + VM + 'Ann');
    CheckSt(A.Find('ORDERS', 2, 'Ann', V), MV_OK, 'remote find');
    CheckEq(V, 'O2', 'remote find id');

    { extensions through the service: the handler runs as the calling session }
    CheckSt(C.Connect('127.0.0.1', PORT_MAIN, 's3cret'), MV_OK, 'connect c');
    A.Write('ORDERS', 'E1', 'zoë' + FM + '-');
    CheckSt(C.Lock('ORDERS', 'E1'), MV_OK, 'c locks E1');
    CheckSt(A.CallExtension('TEST.UPPER', 'ORDERS' + FM + 'E1', Reply), MV_LOCKED, 'extension obeys c''s lock');
    CheckSt(C.CallExtension('TEST.UPPER', 'ORDERS' + FM + 'E1', Reply), MV_OK, 'c''s own extension call may');
    A.Read('ORDERS', 'E1', V);
    CheckEq(V, 'zoë' + FM + 'ZOë', 'remote extension wrote (ASCII-only upper case)');
    CheckSt(C.CallExtension('TEST.FAIL', 'y', Reply), MV_USER + 5, 'remote extension status');
    CheckEq(C.LastError, 'nope: y', 'remote extension message');
    C.Close;
    A.Close;

    { a second service on the same port does not start }
    Svc2 := TMvService.Create(Dir2 + '-x', '127.0.0.1', PORT_MAIN, 's3cret');
    Check(Svc2.Start(V) <> MV_OK, 'a second service on a port in use does not start');
    Check(Pos('in use', V) > 0, 'saying why: ' + V);
    Svc2.Free;
    CheckSt(Svc.Stop, MV_OK, 'the service stops cleanly');
    Check(not Svc.Running, 'and is no longer running');
    CheckSt(Local.Open(Dir2), MV_OK, 'its folder may then be opened embedded');
    CheckSt(Local.Read('ORDERS', 'O2', V), MV_OK, 'with what was written through the service');
    Local.Close;
  finally
    A.Free;
    B.Free;
    Bad.Free;
    C.Free;
    Local.Free;
    StopService(Svc);
  end;
end;

{ ---------------------------------------------------------------- client-side helpers }

procedure TestHelpers;
var
  R, Rec: string;
  Rc: TMvRecord;
  Rows: TStringArray;
begin
  OConv('123456', 'MR2,$', R); CheckEq(R, '$1,234.56', 'MR2,$');
  IConv('$1,234.56', 'MR2,', R); CheckEq(R, '123456', 'MR2, input with $');
  OConv('abcdefg', 'L5', R); CheckEq(R, 'abcde', 'L5 cuts');
  OConv('ab', 'L5', R); CheckEq(R, 'ab   ', 'L5 pads');
  OConv('ab', 'R5', R); CheckEq(R, '   ab', 'R5 aligns right');
  OConv('a/b/c', 'G1/1', R); CheckEq(R, 'b', 'G1/1');
  OConv('a/b/c', 'G0/2', R); CheckEq(R, 'a/b', 'G0/2');
  OConv('Zürich', 'T3', R); CheckEq(R, 'Zür', 'T3 counts characters');
  OConv('Zürich', 'T2,3', R); CheckEq(R, 'üri', 'T2,3');
  OConv('Hi', 'MX', R); CheckEq(R, '4869', 'MX out');
  IConv('4869', 'MX', R); CheckEq(R, 'Hi', 'MX in');
  CheckSt(IConv('48z', 'MX', R), MV_BAD_CONVERSION, 'MX refuses bad hex');
  Check(IsValidConversion('MR2,$') and IsValidConversion('L10') and IsValidConversion('G1/1') and
        IsValidConversion('T2,3') and IsValidConversion('MX') and IsValidConversion('D4/'), 'new codes are valid');
  Check((not IsValidConversion('Q')) and (not IsValidConversion('L0')), 'unknown codes are not');

  Rc := MvRecord('a' + FM + 'b' + VM + 'c');
  CheckEq(Rc.V(2, 2), 'c', 'TMvRecord.V');
  Rc.Append(2, 'd');
  Check(Rc.Values(2) = 3, 'TMvRecord.Append');
  Check(Rc.Find(2, 'd') = 3, 'TMvRecord.Find');
  Rc.SetSV(3, 1, 2, 'x');
  CheckEq(Rc.F(3), SVM + 'x', 'TMvRecord.SetSV');
  Rc.RemoveV(2, 1);
  CheckEq(Rc.F(2), 'c' + VM + 'd', 'TMvRecord.RemoveV');
  Check(Rc.Fields = 3, 'TMvRecord.Fields');
  Rc.Append(4, 'new');
  CheckEq(Rc.F(4), 'new', 'TMvRecord.Append to an empty field');

  Rec := '';
  AssocAppend(Rec, '6,7', 'Ann' + FM + '21600');
  AssocAppend(Rec, '6,7', 'Bob' + FM + '21601');
  Check(AssocCount(Rec, '6,7') = 2, 'AssocCount');
  Check(AssocFind(Rec, 6, 'Bob') = 2, 'AssocFind');
  CheckEq(AssocGet(Rec, '6,7', 2), 'Bob' + FM + '21601', 'AssocGet');
  AssocRemove(Rec, '6,7', 1);
  CheckEq(Extract(Rec, 6) + '|' + Extract(Rec, 7), 'Bob|21601', 'AssocRemove keeps them together');
  AssocSet(Rec, '6,7', 1, 'Cy' + FM + '1');
  CheckEq(Extract(Rec, 6) + '|' + Extract(Rec, 7), 'Cy|1', 'AssocSet');

  CheckEq(Columns('ab' + FM + '7', '4,-3'), 'ab     7', 'Columns');
  CheckEq(Columns('Zürich' + FM + '12', '3,-4', '|'), 'Zür|  12', 'Columns by characters');

  Check(ParseCsv('a,"b,c"' + #10 + '1,2', Rows), 'ParseCsv');
  Check(Length(Rows) = 2, 'ParseCsv rows');
  if Length(Rows) > 0 then CheckEq(Rows[0], 'a' + IM + 'b,c', 'ParseCsv cells') else Check(False, 'ParseCsv cells');
  CheckEq(CsvLine('a' + FM + 'b,c'), 'a,"b,c"', 'CsvLine');
  CheckEq(RecordToJson('1', 'x' + FM + '' + FM + 'p' + VM + 'q', 'name'),
          '{"_id":"1","name":"x","3":["p","q"]}', 'RecordToJson');
end;

{ ---------------------------------------------------------------- the embedded database, more }

procedure TestEmbeddedMore(const Dir3: string);
var
  Db, Other, Bk: TMvEmbeddedDb;
  V, Ids, Stamp, Missing, St1, St2, Wids, Fo, Fi, D, Text, Problems, Dn, Df, Dout, Din, Dd, Id: string;
  N, I, Fno, Wn: LongInt;
  Recs: TStringArray;
  WRecs: array of string;
  W0, Took: Double;
  Sl: TSelectList;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(Dir3), MV_OK, 'open db3');
    Db.CreateFile('T');

    { transactions }
    CheckSt(Db.BeginTransaction, MV_OK, 'begin');
    Check(Db.InTransaction, 'in a transaction');
    CheckSt(Db.BeginTransaction, MV_IN_TRANSACTION, 'no nested begin');
    Db.Write('T', '1', 'one');
    CheckSt(Db.Read('T', '1', V), MV_OK, 'a transaction reads its own write');
    CheckEq(V, 'one', 'its own write''s record');
    CheckSt(Db.Rollback, MV_OK, 'rollback');
    CheckSt(Db.Exists('T', '1'), MV_NOT_FOUND, 'rolled back write is gone');
    Check(not Db.InTransaction, 'transaction over');
    CheckSt(Db.Commit, MV_NO_TRANSACTION, 'commit with none begun');
    Db.BeginTransaction;
    Db.Write('T', '1', 'one'); Db.Write('T', '2', 'two'); Db.Write('T', '3', 'three');
    CheckSt(Db.DeleteRecord('T', '2'), MV_OK, 'delete inside a transaction');
    CheckSt(Db.Exists('T', '2'), MV_NOT_FOUND, 'deleted inside the transaction');
    CheckSt(Db.DeleteFile('T'), MV_IN_TRANSACTION, 'a file a transaction writes cannot be deleted');
    CheckSt(Db.Commit, MV_OK, 'commit');
    Db.Count('T', N);
    Check(N = 2, 'commit stored all its writes');
    Check(not Exists_(Dir3 + '/_journal.mvj'), 'no journal left after commit');

    { hooks (bookkeys on BOOKS) }
    Db.CreateFile('BOOKS');
    CheckSt(Db.Write('BOOKS', 'B1', '' + FM + 'ann'), MV_REFUSED, 'hook refuses a book with no title');
    CheckEq(Db.LastError, 'book B1 has no title', 'hook''s message');
    CheckSt(Db.Write('BOOKS', 'B1', 'Title' + FM + 'ann' + VM + 'bob'), MV_OK, 'hook allows a titled book');
    CheckSt(Db.ReadV('BOOKS', 'B1', 8, V), MV_OK, 'read hook''s field');
    CheckEq(V, 'ANN' + VM + 'BOB', 'hook keeps field 8');
    Db.BeginTransaction;
    Db.Write('T', '9', 'nine');
    Db.Write('BOOKS', 'B2', '');
    CheckSt(Db.Commit, MV_REFUSED, 'commit refused by a hook');
    CheckSt(Db.Exists('T', '9'), MV_NOT_FOUND, 'a refused commit stores nothing');

    { many at once, stamps }
    CheckSt(Db.WriteMany('T', 'a' + FM + 'b', ['ra', 'rb']), MV_OK, 'WriteMany');
    CheckSt(Db.ReadMany('T', 'a' + FM + 'zz' + FM + 'b', Recs, Missing), MV_NOT_FOUND, 'ReadMany with one missing');
    Check((Length(Recs) = 3) and (Recs[2] = 'rb') and (Recs[1] = ''), 'ReadMany records');
    CheckEq(Missing, 'zz', 'ReadMany missing');
    CheckSt(Db.WriteMany('T', 'c' + FM + 'd', ['rc', #255]), MV_BAD_UTF8, 'WriteMany checks all first');
    CheckSt(Db.Exists('T', 'c'), MV_NOT_FOUND, 'WriteMany wrote none');
    CheckSt(Db.ReadStamp('T', 'a', V, Stamp), MV_OK, 'ReadStamp');
    Check(Stamp <> '0', 'a stamp');
    CheckSt(Db.WriteIf('T', 'a', 'ra2', Stamp), MV_OK, 'WriteIf unchanged');
    CheckSt(Db.WriteIf('T', 'a', 'ra3', Stamp), MV_CHANGED, 'WriteIf after a change');
    CheckSt(Db.ReadStamp('T', 'new', V, Stamp), MV_NOT_FOUND, 'ReadStamp of no record');
    CheckEq(Stamp, '0', 'no record''s stamp');
    CheckSt(Db.WriteIf('T', 'new', 'n', '0'), MV_OK, 'WriteIf creates');
    Db.ReadStamp('T', 'new', V, St1);
    Db.Compact('T');
    Db.ReadStamp('T', 'new', V, St2);
    CheckEq(St2, St1, 'a stamp survives compaction');
    CheckSt(Db.WriteIf('T', 'new', 'n2', St1), MV_OK, 'so WriteIf after Compact is not refused');

    { pages }
    Db.CreateFile('P');
    for I := 1 to 12 do Db.Write('P', IntToStr(I), 'p');
    Db.Write('P', 'x', 'p');
    Db.SelectPage('P', '', 5, Ids); CheckEq(Ids, '1' + FM + '2' + FM + '3' + FM + '4' + FM + '5', 'first page');
    Db.SelectPage('P', '5', 5, Ids); CheckEq(Ids, '6' + FM + '7' + FM + '8' + FM + '9' + FM + '10', 'next page');
    Db.SelectPage('P', '12', 5, Ids); CheckEq(Ids, 'x', 'last page');
    Db.SelectPage('P', 'x', 5, Ids); CheckEq(Ids, '', 'past the end');
    { a page as large as a LongInt allows: clamped to the ids left }
    CheckSt(Db.SelectPage('P', '6', 2147483647, Ids), MV_OK, 'SelectPage with n = 2147483647');
    CheckEq(Ids, '7' + FM + '8' + FM + '9' + FM + '10' + FM + '11' + FM + '12' + FM + 'x', 'gives the rest');
    CheckSt(Db.SelectPage('P', '', 2147483647, Ids), MV_OK, 'from the start too');
    Check(DCount(Ids, FM) = 13, 'every id');

    { WriteMany is linear }
    Db.CreateFile('WM');
    Wids := '';
    SetLength(WRecs, 20000);
    for I := 1 to 20000 do
    begin
      if I > 1 then Wids := Wids + FM;
      Wids := Wids + 'k' + IntToStr(I);
      WRecs[I - 1] := 'record ' + IntToStr(I);
    end;
    W0 := NowSecs;
    CheckSt(Db.WriteMany('WM', Wids, WRecs), MV_OK, 'WriteMany of 20,000');
    Took := NowSecs - W0;
    Check(Took < 3, 'takes well under 3 s: ' + FloatToStrF(Took, ffFixed, 0, 3) + ' s');
    Db.Count('WM', Wn); Check(Wn = 20000, 'all of them');
    Db.Read('WM', 'k20000', V); CheckEq(V, 'record 20000', 'the last');
    WRecs := nil;

    { numeric and case-blind indexes }
    Db.CreateFile('N');
    Db.Write('N', 'n1', '10'); Db.Write('N', 'n2', '9'); Db.Write('N', 'n3', '100');
    Db.Write('N', 'n4', '-3'); Db.Write('N', 'n5', 'abc');
    CheckSt(Db.CreateIndex('N', 1, 'N'), MV_OK, 'numeric index');
    CheckSt(Db.FindRange('N', 1, '5', '50', Ids), MV_OK, 'FindRange');
    CheckEq(Ids, 'n2' + FM + 'n1', 'FindRange in numeric order');
    Db.FindRange('N', 1, '', '0', Ids); CheckEq(Ids, 'n4', 'FindRange open below');
    Db.FindRange('N', 1, '50', '', Ids); CheckEq(Ids, 'n3' + FM + 'n5', 'FindRange open above: text after numbers');
    CheckSt(Db.FindPrefix('N', 1, '1', Ids), MV_BAD_ARGUMENT, 'no prefixes on a numeric index');
    Db.IndexConversion('N', 1, V); CheckEq(V, 'N', 'IndexConversion');
    CheckSt(Db.CreateIndex('N', 2, 'Q'), MV_BAD_CONVERSION, 'index conversion checked');
    Db.CreateFile('U');
    Db.Write('U', 'u1', 'Smith'); Db.Write('U', 'u2', 'smithers'); Db.Write('U', 'u3', 'Jones');
    CheckSt(Db.CreateIndex('U', 1, 'MCU'), MV_OK, 'case-blind index');
    Db.Find('U', 1, 'SMITH', Ids); CheckEq(Ids, 'u1', 'Find in any case');
    Db.FindPrefix('U', 1, 'smi', Ids); CheckEq(Ids, 'u1' + FM + 'u2', 'FindPrefix');
    Db.Write('U', 'u1', 'Brown');
    CheckSt(Db.FindPrefix('U', 1, 'SMITH', Ids), MV_OK, 'index follows a rewrite');
    CheckEq(Ids, 'u2', 'old value gone from the index');

    { limits, sync, info }
    Db.CreateFile('L');
    CheckSt(Db.SetLimits('L', 10, 2), MV_OK, 'SetLimits');
    CheckSt(Db.Write('L', 'a', '12345678901'), MV_TOO_LARGE, 'record too large');
    Db.Write('L', 'a', 'x'); Db.Write('L', 'b', 'y');
    CheckSt(Db.Write('L', 'c', 'z'), MV_FULL, 'file full');
    CheckSt(Db.Write('L', 'a', 'x2'), MV_OK, 'a full file still takes rewrites');
    CheckSt(Db.SetFileSync('L', MV_SYNC_OFF), MV_OK, 'SetFileSync');
    CheckSt(Db.SetFileSync('L', 7), MV_BAD_ARGUMENT, 'bad sync mode');
    CheckSt(Db.FileInfo('L', V), MV_OK, 'FileInfo');
    CheckEq(Extract(V, 1) + '/' + Extract(V, 4) + '/' + Extract(V, 5) + '/' + Extract(V, 6), '2/2/10/2', 'FileInfo fields');

    { sequences }
    Db.NextSeq('INV', V); CheckEq(V, '1', 'NextSeq starts at 1');
    Db.NextSeq('INV', V); CheckEq(V, '2', 'NextSeq counts');
    CheckSt(Db.SetSeq('INV', '100'), MV_OK, 'SetSeq');
    Db.NextSeq('INV', V); CheckEq(V, '101', 'NextSeq after SetSeq');
    CheckSt(Db.NextSeq('bad name', V), MV_BAD_NAME, 'sequence names checked');

    { audit }
    Db.CreateFile('AUDIT');
    CheckSt(Db.SetAudit('AUDIT'), MV_OK, 'SetAudit');
    Db.GetAudit(V); CheckEq(V, 'AUDIT', 'GetAudit');
    Db.Write('T', 'q', 'x'); Db.DeleteRecord('T', 'q');
    Db.Count('AUDIT', N); Check(N = 2, 'two writes audited');
    Db.Read('AUDIT', '2', V);
    CheckEq(Extract(V, 4) + Extract(V, 5) + Extract(V, 6), 'DTq', 'audit record');
    Db.SetAudit('');
    Db.ListFiles(V);
    Check(Pos('_', V) = 0, 'ListFiles hides the catalog''s own records');

    { dictionary maintenance }
    Db.DefineField('BOOKS', 'TITLE', 1);
    Db.DefineField('BOOKS', 'AUTHORS', 2, '', '', 'who wrote it');
    Db.DefineField('BOOKS', 'DUE', 7, 'D4/', 'D4/');
    CheckSt(Db.RenameField('BOOKS', 'TITLE', 'NAME'), MV_OK, 'RenameField');
    Check((Db.FieldNo('BOOKS', 'NAME') = 1) and (Db.FieldNo('BOOKS', 'TITLE') = 0), 'renamed');
    CheckSt(Db.RenameField('BOOKS', 'NAME', 'DUE'), MV_BAD_ARGUMENT, 'rename onto a name in use');
    CheckSt(Db.SetFieldConversions('BOOKS', 'DUE', 'D2/', 'D2/'), MV_OK, 'SetFieldConversions');
    Db.GetField('BOOKS', 'DUE', Fno, Fo, Fi, D);
    CheckEq(Fo + ' ' + Fi + ' ' + IntToStr(Fno), 'D2/ D2/ 7', 'conversions changed, number kept');
    Db.SetFieldDescription('BOOKS', 'DUE', 'when it is due back');
    Db.GetField('BOOKS', 'DUE', Fno, Fo, Fi, D);
    CheckEq(D, 'when it is due back', 'SetFieldDescription');
    CheckSt(Db.ExportDictionary('BOOKS', Text), MV_OK, 'ExportDictionary');
    CheckEq(Text, 'AUTHORS'#9'2'#9#9#9'who wrote it'#10 +
                  'DUE'#9'7'#9'D2/'#9'D2/'#9'when it is due back'#10 +
                  'NAME'#9'1'#9#9#9#10, 'export text');
    Db.CreateFile('BOOKS2');
    CheckSt(Db.ImportDictionary('BOOKS2', '# a comment'#10 + Text), MV_OK, 'ImportDictionary');
    Db.ListFields('BOOKS2', V); Check(DCount(V, FM) = 3, 'imported 3 fields');
    CheckSt(Db.ImportDictionary('BOOKS2', 'X'#9'1'#10'bad line', True), MV_BAD_NAME, 'import checks every line first');
    Db.ListFields('BOOKS2', V); Check(DCount(V, FM) = 3, 'a failed import changes nothing');
    CheckSt(Db.ImportDictionary('BOOKS2', 'X'#9'1'#10'Y'#9'2'#9#9#9'caf'#$E9, True), MV_BAD_ARGUMENT, 'a description that is not UTF-8');
    CheckSt(Db.ImportDictionary('BOOKS2', 'X'#9'1'#10'Y'#9'2'#9#9#9'a' + VM + 'b', True), MV_BAD_ARGUMENT, 'or holds a mark');
    CheckSt(Db.ImportDictionary('BOOKS2', 'X'#9'12abc', True), MV_BAD_ARGUMENT, 'a number with more after it');
    CheckSt(Db.ImportDictionary('BOOKS2', 'X'#9'4294967297', True), MV_BAD_ARGUMENT, 'a number too large');
    CheckSt(Db.ImportDictionary('BOOKS2', 'X'#9, True), MV_BAD_ARGUMENT, 'no number');
    Db.ListFields('BOOKS2', V); Check(DCount(V, FM) = 3, 'nor do these change anything');
    Db.CreateFile('BOOKS3');
    CheckSt(Db.CopyDictionary('BOOKS', 'BOOKS3'), MV_OK, 'CopyDictionary');
    Db.GetField('BOOKS3', 'DUE', Fno, Fo, Fi, D); Check(Fno = 7, 'copied field');
    Db.DefineField('BOOKS', 'ALSO', 1);
    Db.FieldNames('BOOKS', 1, V); CheckEq(V, 'NAME' + FM + 'ALSO', 'FieldNames');
    CheckSt(Db.CheckRecord('BOOKS', 't' + FM + 'a' + FM + FM + FM + FM + FM + 'abc' + VM + '21530', Problems),
            MV_BAD_CONVERSION, 'CheckRecord finds a bad date');
    CheckEq(Problems, 'DUE' + VM + '1' + VM + 'abc', 'CheckRecord''s problem');
    CheckSt(Db.CheckRecord('BOOKS', 't' + FM + FM + FM + FM + FM + FM + '21530', Problems), MV_OK, 'CheckRecord passes a good one');
    CheckSt(Db.ClearDictionary('BOOKS2'), MV_OK, 'ClearDictionary');
    Db.ListFields('BOOKS2', V); CheckEq(V, '', 'dictionary cleared');
    Db.GetDictionary('BOOKS', Dn, Df, Dout, Din, Dd);
    Check(DCount(Dn, FM) = 4, 'GetDictionary');
    Db.CacheDictionary(True);
    CheckSt(Db.ReadNamed('BOOKS', 'B1', 'NAME', V), MV_OK, 'ReadNamed with the cache');
    CheckEq(V, 'Title', 'cached field number');
    Db.DefineField('BOOKS', 'NAME', 2);
    Db.ReadNamed('BOOKS', 'B1', 'NAME', V); CheckEq(V, 'ann' + VM + 'bob', 'own change clears the cache');
    Db.CacheDictionary(False);

    { arrays, sorting, filtering, select lists }
    Db.WriteArray('T', 'arr', ['a', 'b']);
    Db.Read('T', 'arr', V); CheckEq(V, 'a' + FM + 'b', 'WriteArray');
    Db.ReadArray('T', 'arr', Recs); Check((Length(Recs) = 2) and (Recs[1] = 'b'), 'ReadArray');
    Db.CreateFile('S');
    Db.Write('S', 's1', '10'); Db.Write('S', 's2', '9'); Db.Write('S', 's3', 'b'); Db.Write('S', 's4', 'a');
    Ids := 's1' + FM + 's2' + FM + 's3' + FM + 's4';
    SortIds(Db, 'S', Ids, 1, True); CheckEq(Ids, 's2' + FM + 's1' + FM + 's4' + FM + 's3', 'SortIds numeric');
    SortIds(Db, 'S', Ids, 1); CheckEq(Ids, 's1' + FM + 's2' + FM + 's4' + FM + 's3', 'SortIds text');
    SortIds(Db, 'S', Ids, 1, True, True); CheckEq(Ids, 's3' + FM + 's4' + FM + 's1' + FM + 's2', 'SortIds descending');
    FilterIds(Db, 'S', Ids, @KeepNumeric); CheckEq(Ids, 's1' + FM + 's2', 'FilterIds');
    Sl.SelectAll(Db, 'S');
    N := 0;
    while Sl.ReadNext(Id) do Inc(N);
    Check((N = 4) and (Sl.Count = 4), 'TSelectList');

    { an extension in a transaction (embedded) }
    Db.CreateFile('ACCOUNTS');
    Db.CreateFile('LEDGER');
    Db.Write('ACCOUNTS', 'A1', '100'); Db.Write('ACCOUNTS', 'A2', '0');
    CheckSt(Db.CallExtension('ACCOUNTS.TRANSFER', 'A1' + FM + 'A2' + FM + '30' + FM + 'rent', V), MV_OK, 'ACCOUNTS.TRANSFER');
    CheckEq(V, '1', 'transfer''s ledger id');
    CheckSt(Db.CallExtension('ACCOUNTS.TRANSFER', 'A1' + FM + 'A2' + FM + '500', V), INSUFFICIENT, 'transfer refused');
    Db.ReadV('ACCOUNTS', 'A1', 1, V); CheckEq(V, '70', 'transfer took');
    Db.ReadV('ACCOUNTS', 'A2', 1, V); CheckEq(V, '30', 'transfer gave');
    CheckSt(Db.Lock('ACCOUNTS', 'A1'), MV_OK, 'no lock left behind by a transfer');
    Db.Unlock('ACCOUNTS', 'A1');
    { inside the caller's transaction: it writes into that one, and the caller decides }
    Other := TMvEmbeddedDb.Create;
    try
      CheckSt(Other.OpenSession(Db), MV_OK, 'another session');
      Check(Other.Session <> Db.Session, 'with a number of its own');
      Db.BeginTransaction;
      CheckSt(Db.CallExtension('ACCOUNTS.TRANSFER', 'A1' + FM + 'A2' + FM + '5', V), MV_OK, 'a transfer in the caller''s transaction');
      Check(Db.InTransaction, 'leaves the caller''s transaction open');
      CheckSt(Other.Lock('ACCOUNTS', 'A1'), MV_LOCKED, 'its locks are kept until the caller commits');
      Db.Rollback;
      Db.ReadV('ACCOUNTS', 'A1', 1, V); CheckEq(V, '70', 'the caller''s rollback undoes it');
      Db.ReadV('ACCOUNTS', 'A2', 1, V); CheckEq(V, '30', 'both sides');
      { a failed one leaves the caller's transaction and its other locks as they were }
      CheckSt(Db.Lock('ACCOUNTS', 'A9'), MV_OK, 'the caller holds a lock');
      Db.BeginTransaction;
      Db.Write('ACCOUNTS', 'A8', '8');
      CheckSt(Db.CallExtension('ACCOUNTS.TRANSFER', 'A1' + FM + 'A2' + FM + '500', V), INSUFFICIENT, 'a refused transfer in a transaction');
      Check(Db.InTransaction, 'does not roll the caller back');
      CheckSt(Other.Lock('ACCOUNTS', 'A9'), MV_LOCKED, 'nor drop the caller''s other locks');
      CheckSt(Other.Lock('ACCOUNTS', 'A1'), MV_OK, 'only its own');
      Other.Unlock('ACCOUNTS', 'A1');
      CheckSt(Db.Commit, MV_OK, 'the caller commits');
      Db.ReadV('ACCOUNTS', 'A8', 1, V); CheckEq(V, '8', 'its own write');
      Db.Unlock('ACCOUNTS', 'A9');
      Other.Close;
    finally
      Other.Free;
    end;
    CheckSt(Db.CallExtension('SEARCH.CONTAINS', 'U' + FM + 'SMI', V), MV_OK, 'SEARCH.CONTAINS');
    CheckEq(V, 'u2', 'search result');
    Db.CallExtension('SEARCH.COUNT', 'P' + FM + 'p', V); CheckEq(V, '13', 'SEARCH.COUNT');

    { statistics, backup }
    Db.Stats(V); CheckEq(Extract(V, 1) + ' ' + Extract(V, 2), MVMINI_VERSION + ' 1', 'Stats');
    CheckSt(Db.Backup(Dir3 + '-bak'), MV_OK, 'Backup');
    CheckSt(Db.Backup(Dir3 + '-bak'), MV_FILE_EXISTS, 'Backup needs a new folder');
    Db.Close;
  finally
    Db.Free;
  end;
  Bk := TMvEmbeddedDb.Create;
  try
    CheckSt(Bk.Open(Dir3 + '-bak'), MV_OK, 'open the backup');
    Bk.Read('T', 'arr', V); CheckEq(V, 'a' + FM + 'b', 'the backup has the data');
    Bk.Find('U', 1, 'smithers', V); CheckEq(V, 'u2', 'the backup has its indexes');
    Bk.Close;
  finally
    Bk.Free;
  end;
end;

{ a journal left by a commit that never finished is finished when the folder is opened; a torn
  one, or one whose lengths cannot be right, is discarded }
procedure TestJournal(const Dir3: string);
var
  Db: TMvEmbeddedDb;
  V, Body: string;
begin
  Body := MkL(2) + #1 + MkL(1) + 'T' + MkL(2) + 'J1' + MkL(9) + 'journaled' +
          #2 + MkL(1) + 'T' + MkL(1) + 'a' + MkL(0);
  PutBytes(Dir3 + '/_journal.mvj', RawJournal(Body));
  Db := TMvEmbeddedDb.Create;
  try
    Check(Exists_(Dir3 + '/_journal.mvj'), 'journal in place');
    CheckSt(Db.Open(Dir3), MV_OK, 'open with a journal');
    Db.Read('T', 'J1', V); CheckEq(V, 'journaled', 'journal''s write stored');
    CheckSt(Db.Exists('T', 'a'), MV_NOT_FOUND, 'journal''s delete done');
    Check(not Exists_(Dir3 + '/_journal.mvj'), 'journal removed');
    Db.Close;
    PutBytes(Dir3 + '/_journal.mvj', 'MVJ1' + MkL(99) + 'torn');
    Check(Exists_(Dir3 + '/_journal.mvj'), 'torn journal in place');
    CheckSt(Db.Open(Dir3), MV_OK, 'open with a torn journal');
    Check(not Exists_(Dir3 + '/_journal.mvj'), 'torn journal discarded');
    Db.Read('T', 'J1', V); CheckEq(V, 'journaled', 'data untouched by a torn journal');
    Db.Close;
    { whole and CRC-valid, but a length past the end, or below zero: discarded as a bad one }
    PutBytes(Dir3 + '/_journal.mvj', RawJournal(MkL(1) + #1 + MkL(-5) + 'T' + MkL(2) + 'J1' + MkL(3) + 'bad'));
    CheckSt(Db.Open(Dir3), MV_OK, 'open with a journal whose length is negative');
    Check(not Exists_(Dir3 + '/_journal.mvj'), 'that journal is discarded');
    Db.Read('T', 'J1', V); CheckEq(V, 'journaled', 'and the data is untouched');
    Db.Close;
    PutBytes(Dir3 + '/_journal.mvj', RawJournal(MkL(1) + #1 + MkL(1) + 'T' + MkL(2) + 'J1' + MkL(100000) + 'bad'));
    CheckSt(Db.Open(Dir3), MV_OK, 'open with a journal whose length runs past its end');
    Check(not Exists_(Dir3 + '/_journal.mvj'), 'discarded too');
    Db.Read('T', 'J1', V); CheckEq(V, 'journaled', 'nothing of it stored');
    Db.Close;
    { ids no write would take (300 bytes, empty, a control character): those entries are skipped,
      the rest stored, so the file keeps no key its log cannot read back }
    Body := MkL(4) + #1 + MkL(1) + 'T' + MkL(300) + StringOfChar('x', 300) + MkL(4) + 'long' +
            #1 + MkL(1) + 'T' + MkL(0) + MkL(5) + 'empty' +
            #1 + MkL(1) + 'T' + MkL(3) + 'a'#29'b' + MkL(2) + 'fm' +
            #1 + MkL(1) + 'T' + MkL(2) + 'J2' + MkL(4) + 'good';
    PutBytes(Dir3 + '/_journal.mvj', RawJournal(Body));
    CheckSt(Db.Open(Dir3), MV_OK, 'open with a journal holding bad ids');
    Check(not Exists_(Dir3 + '/_journal.mvj'), 'that journal is done');
    Db.Read('T', 'J2', V); CheckEq(V, 'good', 'its good entry stored');
    Check(Db.Exists('T', StringOfChar('x', 300)) <> MV_OK, 'no 300-byte id');
    Check(Db.Exists('T', 'a'#29'b') <> MV_OK, 'no id with a control character');
    CheckSt(Db.Write('T', 'J3', 'after'), MV_OK, 'a write after it');
    Db.Close;
    CheckSt(Db.Open(Dir3), MV_OK, 'reopen after a journal with bad ids');
    CheckSt(Db.Read('T', 'J1', V), MV_OK, 'T reads after the reopen');
    CheckEq(V, 'journaled', 'J1 after the reopen');
    Db.Read('T', 'J2', V); CheckEq(V, 'good', 'J2 after the reopen');
    Db.Read('T', 'J3', V); CheckEq(V, 'after', 'J3 after the reopen');
    Db.Close;
  finally
    Db.Free;
  end;
end;

{ damage in the middle of a data file is reported, and the file is left as it is }
procedure TestDamage(const Dir5: string);
var
  Db: TMvEmbeddedDb;
  V, Path: string;
  Before, After: Int64;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(Dir5), MV_OK, 'open db5');
    Db.CreateFile('C');
    Db.Write('C', 'r1', 'first'); Db.Write('C', 'r2', 'second'); Db.Write('C', 'r3', 'third');
    Db.Close;
    Path := Dir5 + '/C.mvf';
    Before := SizeOf_(Path);
    WriteAt(Path, 19, 'Z');              { the first record's value: its CRC no longer matches }
    Check(Before > 0, 'damaged a byte of C.mvf');
    CheckSt(Db.Open(Dir5), MV_OK, 'open db5 again');
    CheckSt(Db.Read('C', 'r3', V), MV_CORRUPT, 'damage in the middle is MV_CORRUPT');
    Check(Pos('damaged', Db.LastError) > 0, 'the message says where');
    Db.Close;
    After := SizeOf_(Path);
    CheckEq(IntToStr(After), IntToStr(Before), 'a damaged file is not cut short');
  finally
    Db.Free;
  end;
end;

{ The packed-page B+tree (MvBTree) against a plain set: random adds and removes of short, long
  and very long keys with shared prefixes; every invariant, the order and Ceiling checked as it
  goes; then the same after BuildSorted; then emptied. }
procedure SortStrs(var A: TStringArray; Lo, Hi: LongInt);
var
  I, J: LongInt;
  P, T: string;
begin
  while Lo < Hi do
  begin
    I := Lo;
    J := Hi;
    P := A[(Lo + Hi) div 2];
    repeat
      while CompareStr(A[I], P) < 0 do Inc(I);
      while CompareStr(A[J], P) > 0 do Dec(J);
      if I <= J then
      begin
        T := A[I]; A[I] := A[J]; A[J] := T;
        Inc(I);
        Dec(J);
      end;
    until I > J;
    if J - Lo < Hi - I then
    begin
      SortStrs(A, Lo, J);
      Lo := I;
    end
    else
    begin
      SortStrs(A, I, Hi);
      Hi := J;
    end;
  end;
end;

procedure TestPackedTree;
type
  TSet = specialize TDictionary<string, Byte>;
var
  T: TPackedTree;
  Ref: TSet;
  Keys: TStringArray;
  K, Why, Got: string;
  I, J, N, Bad, OpBad, Step, RankBad: LongInt;
  C: TBtCursor;

  function RandKey: string;
  begin
    case Random(10) of
      0: Result := IntToStr(Random(5)) + #0 + StringOfChar('v', Random(300)) + #0 + IntToStr(Random(100000));
      1: if Random(50) = 0 then Result := StringOfChar(Chr(65 + Random(3)), 20000 + Random(5000))
         else Result := IntToStr(Random(3)) + #0 + 'city ' + IntToStr(Random(40));
    else
      Result := IntToStr(Random(3)) + #0 + 'city ' + IntToStr(Random(500)) + #0 + IntToStr(Random(200000));
    end;
  end;

  function SortedRef: TStringArray;
  var
    S: string;
    M: LongInt;
  begin
    Result := nil;
    SetLength(Result, Ref.Count);
    M := 0;
    for S in Ref.Keys do
    begin
      Result[M] := S;
      Inc(M);
    end;
    if M > 1 then SortStrs(Result, 0, M - 1);
  end;

  { the tree's invariants, its whole order, and Ceiling at a few points, against Ref }
  procedure Compare(const What: string);
  var
    S: TStringArray;
    M, P, Lo, Hi, Mid: LongInt;
    Probe: string;
  begin
    Why := T.CheckTree;
    CheckEq(Why, '', What + ': the tree''s invariants');
    CheckEq(IntToStr(T.Count), IntToStr(Ref.Count), What + ': Count');
    S := SortedRef;
    M := 0;
    Bad := 0;
    C := T.First;
    while C.Valid do
    begin
      if (M >= Length(S)) or (C.Key <> S[M]) then Inc(Bad);
      Inc(M);
      C.Next;
    end;
    Check((Bad = 0) and (M = Length(S)), What + ': every key, in order');
    Bad := 0;
    for P := 1 to 300 do
    begin
      Probe := RandKey;
      Lo := 0;
      Hi := Length(S);
      while Lo < Hi do
      begin
        Mid := (Lo + Hi) div 2;
        if CompareStr(S[Mid], Probe) < 0 then Lo := Mid + 1 else Hi := Mid;
      end;
      C := T.Ceiling(Probe);
      if T.Rank(Probe) <> Lo then Inc(RankBad);
      if Lo = Length(S) then
      begin
        if C.Valid then Inc(Bad);
      end
      else if (not C.Valid) or (C.Key <> S[Lo]) or (C.HasPrefix(Probe) <> (Copy(S[Lo], 1, Length(Probe)) = Probe)) then
        Inc(Bad);
    end;
    CheckEq(IntToStr(Bad), '0', What + ': Ceiling and HasPrefix');
    if (Length(S) > 0) and ((T.Rank(S[0]) <> 0) or (T.Rank(S[High(S)] + #255) <> Length(S))) then Inc(RankBad);
    CheckEq(IntToStr(RankBad), '0', What + ': Rank (the keys below a key, from the pages'' counts)');
    RankBad := 0;
  end;

begin
  RandSeed := 20261217;
  RankBad := 0;
  T := TPackedTree.Create;
  Ref := TSet.Create;
  try
    Check(not T.First.Valid and not T.Ceiling('x').Valid and (T.CheckTree = ''), 'an empty tree');
    { growing, with some removes }
    OpBad := 0;
    for Step := 1 to 4 do
    begin
      for I := 1 to 15000 do
      begin
        K := RandKey;
        if Random(4) = 0 then
        begin
          Got := BoolToStr(T.Remove(K), True);
          if Got <> BoolToStr(Ref.ContainsKey(K), True) then Inc(OpBad);
          Ref.Remove(K);
        end
        else
        begin
          if T.Add(K) = Ref.ContainsKey(K) then Inc(OpBad);
          Ref.AddOrSetValue(K, 1);
        end;
      end;
      Compare('grow ' + IntToStr(Step));
    end;
    CheckEq(IntToStr(OpBad), '0', 'Add and Remove say whether the key was there');
    { shrinking: most keys go, so pages empty and merge }
    Keys := SortedRef;
    N := 0;
    for I := 0 to High(Keys) do
      if Random(10) < 9 then
      begin
        if not T.Remove(Keys[I]) then Inc(N);
        Ref.Remove(Keys[I]);
      end;
    CheckEq(IntToStr(N), '0', 'every present key removes');
    Compare('shrink');
    Check(not T.Remove('no such key'), 'removing a missing key: False');
    Check(not T.Add(SortedRef[0]), 'adding a present key: False');
    { built in one go from sorted keys, then changed }
    for I := 1 to 40000 do Ref.AddOrSetValue(RandKey, 1);
    Keys := SortedRef;
    T.BuildSorted(Keys, Length(Keys));
    Compare('BuildSorted');
    for I := 1 to 20000 do
    begin
      K := RandKey;
      if Random(2) = 0 then
      begin
        T.Remove(K);
        Ref.Remove(K);
      end
      else
      begin
        T.Add(K);
        Ref.AddOrSetValue(K, 1);
      end;
    end;
    Compare('BuildSorted, then changed');
    Check(T.MemoryUsed > 0, 'MemoryUsed');
    { emptied }
    Keys := SortedRef;
    for J := High(Keys) downto 0 do T.Remove(Keys[J]);
    Ref.Clear;
    Compare('emptied');
    Check(not T.First.Valid, 'nothing left');
    T.Add('again');
    Check(T.Contains('again') and (T.Count = 1) and (T.CheckTree = ''), 'usable again after emptying');
    T.Add('2'#0'city 7'#0'id42');
    C := T.Ceiling('2'#0'city 7'#0);
    Check(C.Valid and (C.ZeroAt(3) = 9) and (C.Tail(10) = 'id42') and (C.Tail(99) = '') and
          (C.CmpPart(3, 6, 'city 7') = 0) and (C.CmpPart(3, 6, 'city 8') < 0) and (C.ZeroAt(10) = 0),
          'the cursor''s Tail, ZeroAt and CmpPart');
    T.BuildSorted(Keys, 0);
    Check((T.Count = 0) and (T.CheckTree = ''), 'BuildSorted of nothing');
  finally
    Ref.Free;
    T.Free;
  end;
end;

{ FindRange and FindPrefix list each record once, in the index's order (by the smallest
  matching value, then the id), when records have several matching values: against a plain
  computation over every record.  Then a range of 40,000 ids (a large id set) and small ranges
  after it (the set made small again). }
procedure TestFindDistinct(const Dir: string);
var
  E: TEngine;
  Vals: array of TStringArray;
  I, J, K, N, Round, Bad: LongInt;
  Rec, Lo, Hi, Pfx, Got, Want, M, V: string;
  Keys: TStringArray;

  function Expect(const ALo, AHi, APfx: string): string;
  var
    R, Q: LongInt;
    Best: string;
    Have: Boolean;
  begin
    Keys := nil;
    for R := 1 to N do
    begin
      Have := False;
      Best := '';
      for Q := 0 to High(Vals[R]) do
      begin
        V := Vals[R][Q];
        if APfx <> '' then
        begin
          if Copy(V, 1, Length(APfx)) <> APfx then Continue;
        end
        else if (CompareStr(V, ALo) < 0) or (CompareStr(V, AHi) > 0) then Continue;
        if not Have or (CompareStr(V, Best) < 0) then Best := V;
        Have := True;
      end;
      if Have then
      begin
        SetLength(Keys, Length(Keys) + 1);
        Keys[High(Keys)] := Best + #0 + IntToStr(R);
      end;
    end;
    if Length(Keys) > 1 then SortStrs(Keys, 0, High(Keys));
    Result := '';
    for R := 0 to High(Keys) do
    begin
      if R > 0 then Result := Result + FM;
      Result := Result + Copy(Keys[R], Pos(#0, Keys[R]) + 1, MaxInt);
    end;
  end;

begin
  RandSeed := 2026;
  ForceDirectories(Dir);
  E := TEngine.Create;
  try
    CheckSt(E.Open(Dir), MV_OK, 'open ' + Dir);
    E.CreateFile('MV');
    N := 3000;
    Vals := nil;
    SetLength(Vals, N + 1);
    for I := 1 to N do
    begin
      K := 1 + Random(4);
      SetLength(Vals[I], K);
      Rec := '';
      for J := 0 to K - 1 do
      begin
        Vals[I][J] := 'v' + Format('%.3d', [Random(200)]);     { repeats within a record too }
        if J > 0 then Rec := Rec + VM;
        Rec := Rec + Vals[I][J];
      end;
      E.Write(1, 'MV', IntToStr(I), 'r' + FM + Rec, False);
    end;
    CheckSt(E.CreateIndex('MV', 2, ''), MV_OK, 'index MV field 2');
    Bad := 0;
    for Round := 1 to 300 do
    begin
      if Round mod 3 = 0 then
      begin
        Pfx := 'v' + IntToStr(Random(2)) + IntToStr(Random(10));
        Want := Expect('', '', Pfx);
        if E.FindPrefix('MV', 2, Pfx, Got) <> MV_OK then Got := '';
      end
      else
      begin
        Lo := 'v' + Format('%.3d', [Random(200)]);
        Hi := 'v' + Format('%.3d', [Random(200)]);
        if CompareStr(Lo, Hi) > 0 then begin M := Lo; Lo := Hi; Hi := M; end;
        Want := Expect(Lo, Hi, '');
        if E.FindRange('MV', 2, Lo, Hi, Got) <> MV_OK then Got := '';
      end;
      if Got <> Want then Inc(Bad);
    end;
    CheckEq(IntToStr(Bad), '0', 'FindRange and FindPrefix: each record once, in index order (300 calls)');
    { 40,000 ids in one range, then small ranges }
    E.CreateFile('WIDE');
    for I := 1 to 40000 do E.Write(1, 'WIDE', IntToStr(I), 'r' + FM + 'w' + IntToStr(I mod 3) + VM + 'w' + IntToStr(I mod 5), False);
    E.CreateIndex('WIDE', 2, '');
    CheckSt(E.FindRange('WIDE', 2, 'w0', 'w9', Got), MV_OK, 'a range of every WIDE record');
    CheckEq(IntToStr(DCount(Got, FM)), '40000', 'each of the 40,000 once');
    CheckSt(E.FindRange('MV', 2, 'v010', 'v012', Got), MV_OK, 'a small range after it');
    CheckEq(Got, Expect('v010', 'v012', ''), 'and its ids are right');
    CheckSt(E.FindPrefix('WIDE', 2, 'w4', Got), MV_OK, 'a prefix of WIDE');
    CheckEq(IntToStr(DCount(Got, FM)), '8000', 'w4: every fifth record');
    E.Close;
  finally
    E.Free;
  end;
end;

{ Index entries after records change between several values, with repeats, subvalues, empty
  values, a chr( 0 ) in a value and values that become one through a conversion (MCU, N):
  only the entries that differ go out and in (IndexChange).  Checked against a model: for every
  value of every index, Find's ids and CountFind's count; again after a reopen. }
procedure TestIndexDiff(const Dir: string);
const
  P2: array[0..6] of string = ('a', 'b', 'c', 'dd', 'x'#0'y', 'x'#1'y', '');
  P3: array[0..5] of string = ('ohio', 'OHIO', 'Iowa', 'iowa', 'utah', '');
  P4: array[0..6] of string = ('1', '01', '-3', 'x', '7', '-0', '');
var
  E: TEngine;
  Recs: array[0..199] of string;
  Live: array[0..199] of Boolean;
  Round, I, Bad, Checks: LongInt;

  function Fld(Which: LongInt): string;
  var
    K, J: LongInt;
    V: string;
  begin
    Result := '';
    K := Random(5);
    for J := 1 to K do
    begin
      case Which of
        2: V := P2[Random(Length(P2))];
        3: V := P3[Random(Length(P3))];
      else
        V := P4[Random(Length(P4))];
      end;
      if J > 1 then
        if Random(4) = 0 then Result := Result + SVM else Result := Result + VM;
      Result := Result + V;
    end;
  end;

  { the model's index value }
  function IV(Which: LongInt; const V: string): string;
  var
    N: Int64;
    K: LongInt;
  begin
    case Which of
      2: begin
           Result := V;
           for K := 1 to Length(Result) do if Result[K] = #0 then Result[K] := #1;
         end;
      3: Result := UpperCase(V);
    else
      if TryStrToInt64(V, N) and (V <> '') and (V[1] in ['-', '0'..'9']) then Result := 'n' + IntToStr(N)
      else Result := 't' + V;
    end;
  end;

  function Has(Which: LongInt; const Rec, V: string): Boolean;
  var
    F, W: string;
    P, Q: LongInt;
  begin
    F := Part(Rec, FM, Which);
    P := 1;
    while P <= Length(F) + 1 do
    begin
      Q := P;
      while (Q <= Length(F)) and (F[Q] <> VM) and (F[Q] <> SVM) do Inc(Q);
      W := Copy(F, P, Q - P);
      if (W <> '') and (IV(Which, W) = IV(Which, V)) then Exit(True);
      P := Q + 1;
    end;
    Result := False;
  end;

  { an FM list's entries in byte order, as an FM list again }
  function Sorted(const L: string): string;
  var
    G: TStringArray;
    K: LongInt;
  begin
    G := nil;
    if L <> '' then
    begin
      SetLength(G, DCount(L, FM));
      for K := 0 to High(G) do G[K] := Part(L, FM, K + 1);
    end;
    if Length(G) > 1 then SortStrs(G, 0, High(G));
    Result := MvMini.Join(G, FM);
  end;

  procedure CheckAll(const What: string);
  var
    Which, K, J, N: LongInt;
    V, Got, Want: string;
  begin
    Bad := 0;
    Checks := 0;
    for Which := 2 to 4 do
      for K := 0 to 6 do
      begin
        case Which of
          2: V := P2[K];
          3: if K < Length(P3) then V := P3[K] else Continue;
        else
          V := P4[K];
        end;
        if V = '' then Continue;
        Want := '';
        N := 0;
        for J := 0 to High(Recs) do
          if Live[J] and Has(Which, Recs[J], V) then
          begin
            if Want <> '' then Want := Want + FM;
            Want := Want + IntToStr(J);
            Inc(N);
          end;
        if E.Find('IX', Which, V, Got) <> MV_OK then Got := '';
        if Sorted(Got) <> Sorted(Want) then Inc(Bad);
        if (E.FindCount('IX', Which, 'V', V, '', J) <> MV_OK) or (J <> N) then Inc(Bad);
        Inc(Checks);
      end;
    CheckEq(IntToStr(Bad), '0', What + ' (' + IntToStr(Checks) + ' values)');
  end;

begin
  RandSeed := 12181;
  ForceDirectories(Dir);
  E := TEngine.Create;
  try
    CheckSt(E.Open(Dir), MV_OK, 'open ' + Dir);
    E.CreateFile('IX');
    E.CreateIndex('IX', 2, '');
    E.CreateIndex('IX', 3, 'MCU');
    E.CreateIndex('IX', 4, 'N');
    for I := 0 to High(Recs) do Live[I] := False;
    for Round := 1 to 6 do
    begin
      for I := 1 to 1500 do
      begin
        Checks := Random(200);
        if Random(10) = 0 then
        begin
          E.DeleteRecord(1, 'IX', IntToStr(Checks));
          Live[Checks] := False;
        end
        else
        begin
          Recs[Checks] := 'r' + FM + Fld(2) + FM + Fld(3) + FM + Fld(4);
          E.Write(1, 'IX', IntToStr(Checks), Recs[Checks], False);
          Live[Checks] := True;
        end;
      end;
      CheckAll('index entries after changes, round ' + IntToStr(Round));
    end;
    E.Close;
    CheckSt(E.Open(Dir), MV_OK, 'reopen ' + Dir);
    CheckAll('index entries after a reopen');
    E.Close;
  finally
    E.Free;
  end;
end;

{ FindCount against the lists it counts: Find, FindRange and FindPrefix on a text, an "N" and an
  "MCU" index, while records change between one value, several and none, so the indexes go in
  and out of having records of two entries.  Then after a reopen (the indexes from the .mvx, the
  count of such records worked out again), and its errors. }
{ A record damaged in a cleanly closed file: opening from the .mvx reads no entry before it,
  so the first read of the damaged record checks it and answers MV_CORRUPT; nothing that needs
  its old contents (an index entry to take out, an index to build) goes ahead.  Then the .mvx
  claiming more keys than it holds, cut at several lengths, and a field of many values. }
procedure TestDamagedRecord(const Dir: string);
var
  Db: TMvEmbeddedDb;
  St: TMvStore;
  Mvf, Mvx, B, V, Ids, Fields, Snap: string;
  I, N, At: LongInt;
  T0: QWord;
  P: PByte;
begin
  ForceDirectories(Dir);
  Mvf := Dir + '/T.mvf';
  Mvx := Dir + '/T.mvx';
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(Dir), MV_OK, 'open db31');
    Db.CreateFile('T');
    Db.CreateIndex('T', 2);
    Db.CreateFile('U');                          { no index: a write over a damaged record repairs it }
    for I := 1 to 3000 do
    begin
      Db.Write('T', IntToStr(I), 'payload-' + Format('%.5d', [I]) + '-' + StringOfChar('x', 100) + FM + 'k' + IntToStr(I mod 10));
      Db.Write('U', IntToStr(I), 'upay-' + Format('%.5d', [I]) + '-' + StringOfChar('y', 100));
    end;
    Db.Close;
    Check(FileExists(Mvx), 'a clean close saves T.mvx');
    { six bytes of record 1000's value changed, far from what the .mvx fingerprint covers }
    B := ReadWhole(Mvf);
    At := Pos('payload-01000-', B);
    Check(At > 70000, 'record 1000 is in the middle of T.mvf');
    for I := 0 to 5 do B[At + 20 + I] := 'Z';
    PutBytes(Mvf, B);
    B := ReadWhole(Dir + '/U.mvf');
    At := Pos('upay-01000-', B);
    for I := 0 to 5 do B[At + 20 + I] := 'Z';
    PutBytes(Dir + '/U.mvf', B);

    CheckSt(Db.Open(Dir), MV_OK, 'open db31 again (from T.mvx)');
    N := -1;
    CheckSt(Db.Count('T', N), MV_OK, 'T opens from its .mvx');
    CheckEq(IntToStr(N), '3000', 'T holds 3000 records');
    CheckSt(Db.Read('T', '999', V), MV_OK, 'record 999 reads');
    CheckSt(Db.Read('T', '1000', V), MV_CORRUPT, 'the damaged record 1000 answers MV_CORRUPT');
    CheckSt(Db.Read('T', '1000', V), MV_CORRUPT, 'and again on a second read');
    CheckSt(Db.Read('T', '1001', V), MV_OK, 'record 1001 reads');
    CheckSt(Db.Write('T', '1000', 'new' + FM + 'k5'), MV_CORRUPT,
            'a write over it is refused (its old index entries cannot be found)');
    CheckSt(Db.DeleteRecord('T', '1000'), MV_CORRUPT, 'so is its delete');
    CheckSt(Db.BeginTransaction, MV_OK, 'begin');
    Db.Write('T', '5', 'five' + FM + 'k5');
    Db.Write('T', '1000', 'new' + FM + 'k5');
    CheckSt(Db.Commit, MV_CORRUPT, 'a transaction that writes it is refused');
    CheckSt(Db.Read('T', '5', V), MV_OK, 'record 5 reads');
    Check(Pos('five', V) = 0, 'and nothing of the refused transaction was stored');
    CheckSt(Db.CreateIndex('T', 1), MV_CORRUPT, 'an index over the damaged record is refused');
    Fields := '';
    Db.ListIndexes('T', Fields);
    CheckEq(Fields, '2', 'and taken away again');
    Ids := '';
    CheckSt(Db.Find('T', 2, 'k1', Ids), MV_OK, 'Find on T still works');
    CheckEq(IntToStr(DCount(Ids, FM)), '300', 'k1: 300 records');
    CheckSt(Db.Read('U', '1000', V), MV_CORRUPT, 'U''s damaged record answers MV_CORRUPT');
    Db.Close;
    { the store alone (no index, no hook needs the old record): a write over it mends it }
    St := TMvStore.Create;
    try
      St.UseSnapshot := True;
      CheckSt(St.Open(Dir + '/U.mvf'), MV_OK, 'open U.mvf from U.mvx');
      Check(St.FromSnapshot, 'U.mvf opened from its .mvx');
      CheckSt(St.Get('1000', V), MV_CORRUPT, 'the store''s Get of the damaged entry: MV_CORRUPT');
      CheckSt(St.Get('999', V), MV_OK, 'the store''s Get of 999');
      CheckSt(St.Put('1000', 'mended'), MV_OK, 'a Put over it');
      CheckSt(St.Get('1000', V), MV_OK, 'reads again');
      CheckEq(V, 'mended', 'with what was written');
      St.Close;
    finally
      St.Free;
    end;
    { without the .mvx the whole log is read at open, and the damage is found there }
    Db.Free;
    Db := TMvEmbeddedDb.Create;
    DeleteFile(Mvx);
    CheckSt(Db.Open(Dir), MV_OK, 'open db31 without T.mvx');
    CheckSt(Db.Count('T', N), MV_CORRUPT, 'reading T''s whole log finds the damage');
    Db.Close;
  finally
    Db.Free;
  end;

  { an .mvx whose count is more than it can hold, with a good CRC: refused at once }
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(Dir), MV_OK, 'open db31 for V');
    Db.CreateFile('V');
    for I := 1 to 500 do Db.Write('V', IntToStr(I), 'v' + IntToStr(I));
    Db.Close;
    Snap := ReadWhole(Dir + '/V.mvx');
    Check(Length(Snap) > 100, 'V.mvx saved');
    B := Snap;
    P := PByte(B);
    P[28] := $FF; P[29] := $FF; P[30] := $FF; P[31] := $7F;
    PLongWord(P + Length(B) - 4)^ := NtoLE(Crc32(0, P, Length(B) - 4));
    PutBytes(Dir + '/V.mvx', B);
    T0 := GetTickCount64;
    Db.Open(Dir);
    N := -1;
    CheckSt(Db.Count('V', N), MV_OK, 'V opens with an .mvx counting 2^31 keys');
    CheckEq(IntToStr(N), '500', 'from its log: 500 records');
    Check(GetTickCount64 - T0 < 5000, 'and at once');
    Db.Close;
    { cut at many lengths: never used, never a failure }
    for I := 1 to 12 do
    begin
      PutBytes(Dir + '/V.mvx', Copy(Snap, 1, (Length(Snap) * I) div 13));
      Db.Open(Dir);
      N := -1;
      CheckSt(Db.Count('V', N), MV_OK, 'V with its .mvx cut to ' + IntToStr(I) + '/13');
      CheckEq(IntToStr(N), '500', 'V cut to ' + IntToStr(I) + '/13: 500 records');
      Db.Close;
    end;
  finally
    Db.Free;
  end;

  { one record whose indexed field holds 100,000 values, in descending order }
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(Dir), MV_OK, 'open db31 for M');
    Db.CreateFile('M');
    Db.SetFileSync('M', MV_SYNC_OFF);
    Db.CreateIndex('M', 1);
    B := '';
    for I := 100000 downto 1 do
    begin
      if B <> '' then B := B + VM;
      B := B + Format('%.6d', [I]);
    end;
    T0 := GetTickCount64;
    CheckSt(Db.Write('M', 'many', B), MV_OK, 'write a field of 100,000 values');
    CheckSt(Db.Write('M', 'many', B + VM + '000000'), MV_OK, 'and again with one value more');
    Check(GetTickCount64 - T0 < 10000, 'in well under 10 s (' + IntToStr(GetTickCount64 - T0) + ' ms)');
    Ids := '';
    Db.Find('M', 1, '054321', Ids);
    CheckEq(Ids, 'many', 'a value in the middle finds the record');
    N := -1;
    Db.CountRange('M', 1, '000000', '000009', N);
    CheckEq(IntToStr(N), '1', 'a range over the low values counts the record once');
    Db.Close;
  finally
    Db.Free;
  end;
end;

procedure TestFindCount(const Dir: string);
var
  E: TEngine;
  I, Round, Bad, Calls, St, N, Want, F: LongInt;
  Kind, A, B, Got, T: string;

  function Word_: string;
  const
    W: array[0..5] of string = ('ohio', 'Ohio', 'OHIO', 'iowa', 'Idaho', 'utah');
  begin
    Result := W[Random(6)];
  end;

  function Num: string;
  begin
    if Random(15) = 0 then Result := 'x' + IntToStr(Random(3)) else Result := IntToStr(Random(101) - 50);
  end;

  function Txt: string;
  begin
    Result := 'c' + Format('%.2d', [Random(60)]);
  end;

  { 0 to 3 values, a repeat now and then }
  function Many(Which: LongInt): string;
  var
    K, J: LongInt;
    V: string;
  begin
    Result := '';
    case Random(6) of
      0: K := 0;
      1, 2: K := 2 + Random(2);
    else
      K := 1;
    end;
    for J := 1 to K do
    begin
      case Which of
        2: V := Txt;
        3: V := Num;
      else
        V := Word_;
      end;
      if J > 1 then Result := Result + VM;
      Result := Result + V;
    end;
  end;

  procedure Change(Id: LongInt);
  begin
    if Random(8) = 0 then
      E.DeleteRecord(1, 'CT', IntToStr(Id))
    else
      E.Write(1, 'CT', IntToStr(Id), 'r' + FM + Many(2) + FM + Many(3) + FM + Many(4), False);
  end;

  procedure Probe;
  begin
    F := 2 + Random(3);
    case Random(3) of
      0: begin Kind := 'V'; B := ''; end;
      1: begin Kind := 'R'; end;
    else
      begin Kind := 'P'; B := ''; end;
    end;
    if (Kind = 'P') and (F = 3) then Kind := 'R';
    case F of
      2: begin A := Txt; if Kind = 'R' then B := Txt; if Kind = 'P' then A := Copy(A, 1, Random(4)); end;
      3: begin
           A := Num;
           if Random(6) = 0 then A := '';
           if Kind = 'R' then
           begin
             B := Num;
             if Random(6) = 0 then B := '';
           end;
         end;
    else
      begin A := Word_; if Kind = 'R' then B := Word_; if Kind = 'P' then A := Copy(A, 1, Random(3)); end;
    end;
    if Kind = 'V' then St := E.Find('CT', F, A, Got)
    else if Kind = 'R' then St := E.FindRange('CT', F, A, B, Got)
    else St := E.FindPrefix('CT', F, A, Got);
    if St = MV_OK then Want := DCount(Got, FM) else Want := 0;
    if (E.FindCount('CT', F, Kind, A, B, N) <> MV_OK) or (N <> Want) then Inc(Bad);
    Inc(Calls);
  end;

begin
  RandSeed := 1218;
  ForceDirectories(Dir);
  E := TEngine.Create;
  try
    CheckSt(E.Open(Dir), MV_OK, 'open ' + Dir);
    E.CreateFile('CT');
    E.CreateIndex('CT', 2, '');
    E.CreateIndex('CT', 3, 'N');
    E.CreateIndex('CT', 4, 'MCU');
    { first every record of one value: counts straight from the pages }
    for I := 1 to 2000 do
      E.Write(1, 'CT', IntToStr(I), 'r' + FM + Txt + FM + Num + FM + Word_, False);
    Bad := 0;
    Calls := 0;
    for Round := 1 to 200 do Probe;
    { then records changing between one value, several and none }
    for Round := 1 to 1500 do
    begin
      Change(1 + Random(2400));
      if Round mod 3 = 0 then Probe;
    end;
    { and back to one value each (the count of records of two entries back to 0) }
    for I := 1 to 2400 do
    begin
      T := Word_;                                { twice, but one entry through MCU }
      E.Write(1, 'CT', IntToStr(I), 'r' + FM + Txt + FM + Num + FM + T + VM + UpperCase(T), False);
    end;
    for Round := 1 to 200 do Probe;
    CheckEq(IntToStr(Bad), '0', 'FindCount agrees with Find, FindRange and FindPrefix (' + IntToStr(Calls) + ' calls)');
    { from an .mvx: not known until the first count, then kept up to date again }
    E.Close;
    CheckSt(E.Open(Dir), MV_OK, 'reopen ' + Dir);
    Bad := 0;
    Calls := 0;
    for Round := 1 to 100 do Probe;
    for Round := 1 to 600 do
    begin
      Change(1 + Random(2400));
      if Round mod 3 = 0 then Probe;
    end;
    CheckEq(IntToStr(Bad), '0', 'and after a reopen from the .mvx (' + IntToStr(Calls) + ' calls)');
    { a record of two values in a range counts once; a range from high to low counts nothing }
    E.Write(1, 'CT', '1', 'r' + FM + 'c00' + VM + 'c01' + FM + '7' + FM + 'utah', False);
    CheckSt(E.FindRange('CT', 2, 'c00', 'c01', Got), MV_OK, 'FindRange c00-c01');
    CheckSt(E.FindCount('CT', 2, 'R', 'c00', 'c01', N), MV_OK, 'FindCount R c00-c01');
    CheckEq(IntToStr(N), IntToStr(DCount(Got, FM)), 'record 1 counted once');
    CheckSt(E.FindCount('CT', 2, 'R', 'c50', 'c10', N), MV_OK, 'a range from high to low');
    CheckEq(IntToStr(N), '0', 'counts nothing');
    CheckSt(E.FindCount('CT', 2, 'V', 'no such', '', N), MV_OK, 'a value no record has: MV_OK');
    CheckEq(IntToStr(N), '0', 'and 0');
    CheckSt(E.FindCount('CT', 9, 'V', 'a', '', N), MV_NO_INDEX, 'a field with no index');
    CheckSt(E.FindCount('CT', 2, 'X', 'a', '', N), MV_BAD_ARGUMENT, 'a kind other than V, R, P');
    CheckSt(E.FindCount('CT', 2, 'V', 'a', 'b', N), MV_BAD_ARGUMENT, 'a second value but not a range');
    CheckSt(E.FindCount('CT', 3, 'P', '1', '', N), MV_BAD_ARGUMENT, 'a prefix of a numeric index');
    CheckSt(E.FindCount('NOFILE', 2, 'V', 'a', '', N), MV_NO_FILE, 'a file that is not there');
    E.Close;
  finally
    E.Free;
  end;
end;

{ The store's packed key map (MvKeyMap) against a plain dictionary: random puts, updates and
  removes, with enough removes to repack the arena and clear tombstones; every invariant,
  every key and value, and the walk checked as it goes }
procedure TestKeyMap;
type
  TRef = specialize TDictionary<string, TEntryLoc>;
var
  M: TKeyMap;
  Ref: TRef;
  Pair: specialize TPair<string, TEntryLoc>;
  K, Why: string;
  L, G: TEntryLoc;
  I, Round, Bad, OpBad, Walked: LongInt;
  Cur: Int64;

  function RandKey: string;
  begin
    case Random(5) of
      0: if Random(40) = 0 then
           Result := StringOfChar('o', Random(2) * (256 + Random(300)))   { empty or over 255: kept apart }
         else
           Result := StringOfChar('k', 1 + Random(255));
      1: Result := 'C' + IntToStr(Random(20000));
    else
      Result := IntToStr(Random(300000));
    end;
  end;

  procedure Compare(const What: string);
  begin
    Why := M.CheckMap;
    CheckEq(Why, '', What + ': the map''s invariants');
    CheckEq(IntToStr(M.Count), IntToStr(Ref.Count), What + ': Count');
    Bad := 0;
    for Pair in Ref do
      if not M.TryGet(Pair.Key, G) or (G.At <> Pair.Value.At) or (G.VLen <> Pair.Value.VLen) then Inc(Bad);
    Walked := 0;
    Cur := 0;
    while M.Next(Cur, K, G) do
    begin
      Inc(Walked);
      if not Ref.TryGetValue(K, L) or (L.At <> G.At) or (L.VLen <> G.VLen) then Inc(Bad);
    end;
    CheckEq(IntToStr(Bad), '0', What + ': every key and its value');
    CheckEq(IntToStr(Walked), IntToStr(Ref.Count), What + ': the walk sees each key once');
  end;

begin
  RandSeed := 4242;
  M := TKeyMap.Create;
  Ref := TRef.Create;
  OpBad := 0;
  try
    Check(not M.Has('x') and not M.Remove('x') and (M.CheckMap = ''), 'an empty map');
    for Round := 1 to 6 do
    begin
      for I := 1 to 60000 do
      begin
        K := RandKey;
        if Random(10) < 3 + Round mod 3 * 2 then
        begin
          if M.Remove(K) <> Ref.ContainsKey(K) then Inc(OpBad);
          Ref.Remove(K);
        end
        else
        begin
          L.At := Random(MaxInt) * Int64(1000);
          L.VLen := Random(MaxInt);
          M.Put(K, L);
          Ref.AddOrSetValue(K, L);
        end;
        if M.Has(K) <> Ref.ContainsKey(K) then Inc(OpBad);
      end;
      Compare('round ' + IntToStr(Round));
    end;
    CheckEq(IntToStr(OpBad), '0', 'Remove and Has agree with a dictionary');
    { most keys go: the arena is repacked }
    for Pair in Ref.ToArray do
      if Random(5) > 0 then
      begin
        M.Remove(Pair.Key);
        Ref.Remove(Pair.Key);
      end;
    Compare('after most removed');
    M.Reserve(500000);
    Compare('after Reserve');
    for Pair in Ref.ToArray do
    begin
      M.Remove(Pair.Key);
      Ref.Remove(Pair.Key);
    end;
    Compare('emptied');
    Check(M.MemoryUsed = 0, 'an emptied map lets its memory go');
    L.At := 7; L.VLen := 3;
    M.Put('again', L);
    Check(M.TryGet('again', G) and (G.At = 7) and (M.Count = 1), 'usable again after emptying');
    Check(not M.TryGet('', G) and not M.Has(StringOfChar('x', 256)), 'no empty or 256-byte key there');
    { the arena is repacked once most of a large one is dead: its memory goes down }
    M.Clear;
    for I := 1 to 100000 do
    begin
      L.At := I;
      M.Put('K' + IntToStr(I), L);
    end;
    Cur := M.MemoryUsed;
    for I := 1 to 80000 do M.Remove('K' + IntToStr(I));
    Check((M.MemoryUsed < Cur) and (M.CheckMap = '') and (M.Count = 20000) and M.TryGet('K99999', G) and (G.At = 99999),
          'a mostly dead arena is repacked (' + IntToStr(Cur) + ' -> ' + IntToStr(M.MemoryUsed) + ' bytes)');
  finally
    Ref.Free;
    M.Free;
  end;
end;

{ THE SAVED KEY MAP (<file>.mvx): opening from it gives what reading the whole log gives, with
  the log after it, with changed index definitions, and when it is damaged, stale or missing }
function SnapDump(Db: TMvEmbeddedDb): string;
var
  I, N: LongInt;
  Ids: string;
begin
  Result := '';
  N := -1;
  Db.Count('S', N);
  Result := IntToStr(N);
  for I := 0 to 9 do
  begin
    Ids := '';
    Db.Find('S', 2, 'c' + IntToStr(I), Ids);
    Result := Result + '|' + Ids;
  end;
  for I := 0 to 6 do
  begin
    Ids := '';
    Db.Find('S', 3, 'd' + IntToStr(I), Ids);     { no index on 3 at first: '' }
    Result := Result + '|' + Ids;
  end;
end;

procedure TestSavedKeyMap(const D27: string);
var
  Db: TMvEmbeddedDb;
  St: TMvStore;
  Snap, Aside1, Aside2, A, B, C, Ref, V, Ids: string;
  I, N: LongInt;
  L: TEntryLoc;
begin
  Snap := D27 + '/S.mvx';
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(D27), MV_OK, 'open db27');
    Db.CreateFile('S');
    Db.CreateIndex('S', 2);
    for I := 1 to 200 do
      Db.Write('S', IntToStr(I), 'n' + IntToStr(I) + FM + 'c' + IntToStr(I mod 10) + FM + 'd' + IntToStr(I mod 7));
    Db.Close;
    Check(FileExists(Snap), 'a clean close saves S.mvx');
    Aside1 := ReadWhole(Snap);
    { changes after the first .mvx: index values moved, records deleted and added }
    CheckSt(Db.Open(D27), MV_OK, 'open db27 from S.mvx');
    for I := 1 to 50 do
      Db.Write('S', IntToStr(I), 'm' + IntToStr(I) + FM + 'c' + IntToStr((I + 1) mod 10) + FM + 'd' + IntToStr(I mod 7));
    for I := 51 to 60 do Db.DeleteRecord('S', IntToStr(I));
    for I := 201 to 230 do
      Db.Write('S', IntToStr(I), 'n' + IntToStr(I) + FM + 'c' + IntToStr(I mod 10) + FM + 'd' + IntToStr(I mod 7));
    Db.Close;
    CheckSt(Db.Open(D27), MV_OK, 'open db27 from the second S.mvx');
    A := SnapDump(Db);
    Db.Close;
    PutBytes(Snap, Aside1);                     { the first .mvx: the log after it changed 90 records }
    CheckSt(Db.Open(D27), MV_OK, 'open db27 from an .mvx with log after it');
    B := SnapDump(Db);
    Db.Read('S', '7', V);
    CheckEq(Part(V, FM, 1), 'm7', 'a record changed after the .mvx reads its new value');
    CheckSt(Db.Read('S', '55', V), MV_NOT_FOUND, 'a record deleted after the .mvx is gone');
    Db.Close;
    DeleteFile(Snap);
    CheckSt(Db.Open(D27), MV_OK, 'open db27 without S.mvx');
    Ref := SnapDump(Db);
    Db.Close;
    CheckEq(Copy(Ref, 1, 4), '220|', '220 records');
    Ids := '';
    Db.Open(D27); Db.Find('S', 2, 'c3', Ids); Db.Close;
    CheckEq(IntToStr(DCount(Ids, FM)), '22', 'c3: 22 records (from 2, 12, ... 42 moved; 52-60 gone)');
    CheckEq(A, Ref, 'indexes from the .mvx = indexes built from the log');
    CheckEq(B, Ref, 'indexes from an older .mvx and the log after it = built from the log');
    { a new index: an .mvx saved without it is not used for indexes }
    Aside2 := ReadWhole(Snap);
    Db.Open(D27); Db.CreateIndex('S', 3); Db.Close;
    DeleteFile(Snap);
    Db.Open(D27); Ref := SnapDump(Db); Db.Close;
    Check(Pos('|' + FM, Ref) = 0, 'the index on field 3 finds records');
    PutBytes(Snap, Aside2);
    Db.Open(D27); C := SnapDump(Db); Db.Close;
    CheckEq(C, Ref, 'an .mvx from before CreateIndex: the indexes are built again');
    Db.Open(D27); C := SnapDump(Db); Db.Close;
    CheckEq(C, Ref, 'and the .mvx saved then has the new index');
    { damaged: one byte changed, or cut short }
    V := ReadWhole(Snap);
    V[Length(V) div 2] := Chr(Ord(V[Length(V) div 2]) xor $55);
    PutBytes(Snap, V);
    Db.Open(D27); C := SnapDump(Db); Db.Close;
    CheckEq(C, Ref, 'a damaged .mvx is not used');
    PutBytes(Snap, Copy(ReadWhole(Snap), 1, 100));
    Db.Open(D27); C := SnapDump(Db); Db.Close;
    CheckEq(C, Ref, 'a short .mvx is not used');
    { stale: the log was compacted since (as an older MV Mini would, leaving the .mvx) }
    Db.Open(D27); CheckSt(Db.Compact('S'), MV_OK, 'compact S'); Db.Close;
    PutBytes(Snap, Aside2);
    Db.Open(D27); C := SnapDump(Db); Db.Close;
    CheckEq(C, Ref, 'an .mvx of the log before it was compacted is not used');
    { a write of the .mvx cut short leaves a .tmp: removed at open }
    PutBytes(Snap + '.tmp', 'half');
    Db.Open(D27); Db.Count('S', N); Db.Close;
    Check(not FileExists(Snap + '.tmp'), 'a left-over S.mvx.tmp is removed');
    { DeleteFile takes the .mvx with it; a file made again with the name starts empty }
    Db.Open(D27);
    CheckSt(Db.DeleteFile('S'), MV_OK, 'delete S');
    Check(not FileExists(Snap), 'DeleteFile removes S.mvx');
    Db.CreateFile('S');
    N := -1; Db.Count('S', N);
    CheckEq(IntToStr(N), '0', 'S made again is empty');
    Db.Close;
  finally
    Db.Free;
  end;
  { the store: Touched, and no .mvx in the middle of a group }
  St := TMvStore.Create;
  try
    St.UseSnapshot := True;
    CheckSt(St.Open(D27 + '/T.mvf'), MV_OK, 'open T.mvf');
    St.Put('a', '1'); St.Put('b', '2'); St.Put('c', '3');
    Check(St.SaveSnapshot('extra'), 'SaveSnapshot');
    St.Put('b', '22'); St.Del('c'); St.Put('d', '4');
    St.Close;
    CheckSt(St.Open(D27 + '/T.mvf'), MV_OK, 'open T.mvf again');
    Check(St.FromSnapshot, 'opened from T.mvx');
    CheckEq(St.SnapExtra, 'extra', 'the engine''s part comes back');
    CheckEq(IntToStr(St.Count), '3', 'a, b, d');
    St.Get('b', V); CheckEq(V, '22', 'b''s new value');
    Check((St.Touched <> nil) and (St.Touched.Count = 3), 'three keys touched after the .mvx');
    Check(St.Touched.TryGetValue('d', L) and (L.At = -1), 'd was new');
    Check(St.Touched.TryGetValue('c', L) and (L.At >= 0) and (St.GetAt('c', L, V) = MV_OK) and (V = '3'),
          'c''s old value is still readable');
    St.DropSnapState;
    St.BeginGroup;
    Check(not St.SaveSnapshot(''), 'no .mvx in the middle of a group');
    St.EndGroup;
    St.Close;
    { a key the log can't read back (empty, or over 255 bytes) is refused, and nothing of it
      written: the file still saves its .mvx and opens from it }
    CheckSt(St.Open(D27 + '/U.mvf'), MV_OK, 'open U.mvf');
    St.Put('a', '1');
    CheckSt(St.Put(StringOfChar('x', 300), 'long'), MV_BAD_ARGUMENT, 'a 300-byte key refused');
    CheckSt(St.Put('', 'empty'), MV_BAD_ARGUMENT, 'an empty key refused');
    CheckEq(IntToStr(St.Count), '1', 'only a stored');
    Check(St.SaveSnapshot(''), 'the .mvx saved');
    St.Close;
    CheckSt(St.Open(D27 + '/U.mvf'), MV_OK, 'open U.mvf again');
    Check(St.FromSnapshot, 'from its .mvx');
    St.Get('a', V); CheckEq(V, '1', 'a''s value');
    St.Close;
  finally
    St.Free;
  end;
end;

{ a folder written by a newer MV Mini is refused, not misread }
procedure TestNewerFormat(const Dir6: string);
var
  Db: TMvEmbeddedDb;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(Dir6), MV_OK, 'open db6');
    CheckEq(Db.ServerVersion, MVMINI_VERSION, 'embedded: this library''s version');
    Db.Close;
    { one more catalog entry, as a future version would write it: _format = 99 }
    Check(AppendRaw(Dir6 + '/_catalog.mvf', RawEntry(1, '_format', '99')), 'mark db6 as format 99');
    CheckSt(Db.Open(Dir6), MV_VERSION, 'a newer format is refused');
    Check(Pos('newer', Db.LastError) > 0, 'and the message says why');
  finally
    Db.Free;
  end;
end;

{$IFDEF WINDOWS}
{ MvSaved: tokens kept by address in %APPDATA%\MV Mini\tokens, here a folder of the test's own (its name
  outside every Western code page), and the programs' way of connecting with one }
procedure TestSavedTokens(const AppData, Dir: string);
var
  Was: array[0..32767] of WideChar;
  WasTok: array[0..32767] of WideChar;
  HadTok, Known: Boolean;
  Svc: TMvService;
  Db: TMvDatabase;
  Why, F: string;
begin
  Was[0] := #0;
  Windows.GetEnvironmentVariableW('APPDATA', @Was[0], Length(Was));
  HadTok := Windows.GetEnvironmentVariableW('MVMINI_TOKEN', @WasTok[0], Length(WasTok)) > 0;
  Windows.SetEnvironmentVariableW('MVMINI_TOKEN', nil);
  FpMkdir(AppData, &700);
  Windows.SetEnvironmentVariableW('APPDATA', PWideChar(UTF8Decode(AppData)));
  try
    F := SavedTokensFile;
    Check((SavedToken('127.0.0.1:7171') = '') and (SavedWheres = ''), 'no token saved yet');
    Check(SaveToken('localhost:7171', 'one', Why), 'a token saved: ' + Why);
    Check(not OthersMayUse(F, Known) and Known, 'its file is the user''s alone');
    CheckEq(SavedToken('127.0.0.1:7171'), 'one', 'localhost is 127.0.0.1');
    CheckEq(SavedToken('[::1]:7171'), 'one', 'and so is [::1]');
    CheckEq(SavedToken('127.0.0.1:7172'), '', 'not another port''s');
    CheckEq(SavedToken('tls:127.0.0.1:7171'), '', 'nor the TLS address''s');
    Check(SaveToken('tls:DBhost:7171', 'two words', Why), 'a second: ' + Why);
    Check(SaveToken('127.0.0.1:7171', 'three', Why), 'the first replaced: ' + Why);
    CheckEq(SavedToken('localhost:7171'), 'three', 'its new token');
    CheckEq(SavedToken('tls:dbhost:7171'), 'two words', 'the second untouched');
    CheckEq(SavedWheres, 'tls:dbhost:7171'#10'127.0.0.1:7171'#10, 'the addresses');
    Check(not SaveToken('127.0.0.1:7171', 'a'#10'b', Why), 'a token of two lines is refused');
    CheckEq(EnvToken('localhost:7171'), 'three', 'EnvToken: the saved one');
    Windows.SetEnvironmentVariableW('MVMINI_TOKEN', 'mine');
    CheckEq(EnvToken('localhost:7171'), 'mine', 'EnvToken: MVMINI_TOKEN comes first');
    Windows.SetEnvironmentVariableW('MVMINI_TOKEN', nil);
    Svc := StartService(Dir, '127.0.0.1', PORT_SAVED, 'saved-token-0123456789');
    if Svc <> nil then
    begin
      Db := TMvDatabase.Create;
      try
        CheckSt(Db.ConnectEnv('127.0.0.1:' + IntToStr(PORT_SAVED)), MV_DENIED, 'ConnectEnv with none saved');
        Check(SaveToken('127.0.0.1:' + IntToStr(PORT_SAVED), 'saved-token-0123456789', Why), 'saved for it: ' + Why);
        CheckSt(Db.ConnectEnv('localhost:' + IntToStr(PORT_SAVED)), MV_OK, 'ConnectEnv with the saved token');
        Db.Close;
      finally
        Db.Free;
        Svc.Free;
      end;
    end;
    Check(SaveToken('127.0.0.1:7171', '', Why) and (SavedToken('127.0.0.1:7171') = '') and (SavedToken('tls:dbhost:7171') <> ''), 'one taken out, the others kept');
  finally
    Windows.SetEnvironmentVariableW('APPDATA', @Was[0]);
    if HadTok then Windows.SetEnvironmentVariableW('MVMINI_TOKEN', @WasTok[0]);
  end;
end;

{ Windows: a junction is a link, as lstat says on Linux: removing a folder that holds one removes
  the junction, never what it points at }
procedure TestWindowsLinks(const Dir26: string);
var
  Outer, Target: string;
begin
  Outer := StringReplace(Dir26, '/', '\', [rfReplaceAll]) + '\outer';   { cmd takes / for a switch }
  Target := StringReplace(Dir26, '/', '\', [rfReplaceAll]) + '\target';
  ForceDirectories(Outer);
  ForceDirectories(Target);
  with TStringList.Create do
    try
      Text := 'kept';
      SaveToFile(Target + '\keep.txt');
    finally
      Free;
    end;
  if (ExecuteProcess(GetEnvironmentVariable('ComSpec'), ['/c', 'mklink', '/J', Outer + '\j', Target]) <> 0) or
     not Exists_(Outer + '\j') then
  begin
    WriteLn('  (junction test skipped: mklink /J failed)');
    Exit;
  end;
  Check(IsDirPath(Outer + '\j\'), 'the junction leads to its folder');
  Check(RemoveDirAll(Outer), 'a folder holding a junction is removed');
  Check(not Exists_(Outer), 'all of it');
  Check(FileExists(Target + '\keep.txt'), 'and what the junction pointed at is untouched');
end;
{$ENDIF}

{ ---------------------------------------------------------------- the service on a Unix socket }

{$IFDEF WINDOWS}
procedure TestUnixSocket(const Dir4, SockPath: string);
var
  ErrMsg: string;
  A: TMvEmbeddedDb;
begin
  ErrMsg := '';
  CheckSt(Serve(Dir4, 'unix:' + SockPath, 0, '', True, ErrMsg), MV_BAD_ARGUMENT, 'no Unix socket service on Windows');
  Check(Pos('not available on Windows', ErrMsg) > 0, 'and it says so: ' + ErrMsg);
  A := TMvEmbeddedDb.Create;
  try
    CheckSt(A.ConnectTo('unix:' + SockPath), MV_NETWORK, 'no Unix socket client on Windows');
  finally
    A.Free;
  end;
end;
{$ELSE}
procedure TestUnixSocket(const Dir4, SockPath: string);
var
  Svc: TMvService;
  A, B, C: TMvEmbeddedDb;
  V, Ch: string;
begin
  Svc := StartService(Dir4, 'unix:' + SockPath, 0, '');
  if Svc = nil then Exit;
  A := TMvEmbeddedDb.Create;                   { connected, not open embedded }
  B := TMvEmbeddedDb.Create;
  C := TMvEmbeddedDb.Create;
  try
    CheckSt(A.Connect('unix:' + SockPath), MV_OK, 'connect over a Unix socket');
    CheckSt(B.Connect('unix:' + SockPath), MV_OK, 'second Unix connection');
    CheckSt(A.Ping, MV_OK, 'Ping');
    CheckEq(A.ServerVersion, MVMINI_VERSION, 'the server''s version, from the HELLO');
    A.Stats(V); CheckEq(Extract(V, 2), '2', 'Stats counts sessions');
    Check(ModeOf(SockPath) = &660, 'the socket is 0660, whatever the umask');

    { watching }
    A.CreateFile('W');
    CheckSt(A.Watch('W'), MV_OK, 'Watch');
    B.Write('W', 'k1', 'v');
    CheckSt(A.WaitChange(1000, Ch), MV_OK, 'WaitChange');
    CheckEq(Ch, 'W' + VM + 'k1' + VM + 'W', 'the change');
    A.WaitChange(100, Ch); CheckEq(Ch, '', 'nothing more');
    A.Write('W', 'k2', 'mine');
    A.WaitChange(100, Ch); CheckEq(Ch, '', 'own writes are not reported');
    B.DeleteRecord('W', 'k2');
    A.WaitChange(1000, Ch); CheckEq(Ch, 'W' + VM + 'k2' + VM + 'D', 'a delete reported');
    A.Unwatch;

    { shared and file locks }
    CheckSt(A.LockShared('W', 'k1'), MV_OK, 'a shares');
    CheckSt(B.LockShared('W', 'k1'), MV_OK, 'b shares too');
    CheckSt(B.Lock('W', 'k1'), MV_LOCKED, 'no exclusive lock while shared');
    CheckSt(B.Write('W', 'k1', 'x'), MV_LOCKED, 'no write while another shares');
    A.Unlock('W', 'k1');
    CheckSt(B.Write('W', 'k1', 'x'), MV_OK, 'write when only you share');
    CheckSt(A.LockFile('W'), MV_OK, 'LockFile');
    CheckSt(B.Write('W', 'k3', 'y'), MV_LOCKED, 'a locked file refuses others'' writes');
    CheckSt(B.LockFile('W', 100), MV_LOCKED, 'LockFile waits and times out');
    CheckSt(A.Write('W', 'k3', 'a''s'), MV_OK, 'the file''s locker writes');
    A.UnlockFile('W');
    CheckSt(B.Write('W', 'k3', 'y'), MV_OK, 'unlocked file');
    CheckSt(B.Lock('W', 'k3'), MV_OK, 'b locks k3');
    CheckSt(A.LockFile('W'), MV_LOCKED, 'no file lock while a record is held');
    B.UnlockAll;

    { a session's transaction ends with it }
    CheckSt(C.Connect('unix:' + SockPath), MV_OK, 'connect c');
    C.BeginTransaction;
    C.Write('W', 't1', 'pending');
    CheckSt(A.Exists('W', 't1'), MV_NOT_FOUND, 'others do not see a transaction''s writes');
    C.Close;
    Sleep(100);
    CheckSt(A.Exists('W', 't1'), MV_NOT_FOUND, 'a closed session''s transaction is rolled back');

    CheckSt(A.Reconnect, MV_OK, 'Reconnect');
    CheckSt(A.Ping, MV_OK, 'Ping after Reconnect');
    CheckSt(A.CallExtension('SEARCH.CONTAINS', 'W' + FM + 'Y', V), MV_OK, 'extension over a Unix socket');
    CheckEq(V, 'k3', 'search over the socket');
    CheckSt(A.RegisterHook('W', @TagBefore), MV_BAD_ARGUMENT, 'no hooks on a connected Database');
    CheckSt(A.Open(Tmp + '/never'), MV_ALREADY_OPEN, 'no Open of a connected Database');
    CheckSt(C.OpenSession(A), MV_BAD_ARGUMENT, 'no OpenSession on a connected Database');
    A.Close;
    B.Close;
  finally
    A.Free;
    B.Free;
    C.Free;
    StopService(Svc);
  end;
  Check(not Exists_(SockPath), 'the socket file is removed when the service stops');
end;
{$ENDIF}

{ ---------------------------------------------------------------- embedded sessions, a database's own hooks }

procedure TestSessionsAndHooks(const Dir7, Dir8: string);
var
  A, B, Other, C: TMvEmbeddedDb;
  V, Ch: string;
begin
  A := TMvEmbeddedDb.Create;
  B := TMvEmbeddedDb.Create;
  Other := TMvEmbeddedDb.Create;
  C := TMvEmbeddedDb.Create;
  try
    CheckSt(B.OpenSession(A), MV_NOT_OPEN, 'OpenSession of a database not open');
    CheckSt(A.Open(Dir7), MV_OK, 'open db7');
    CheckSt(B.OpenSession(A), MV_OK, 'a second embedded session');
    CheckSt(B.OpenSession(A), MV_ALREADY_OPEN, 'OpenSession of an open Database');
    A.CreateFile('S');
    CheckSt(A.Lock('S', 'x'), MV_OK, 'session 1 locks');
    CheckSt(B.Lock('S', 'x'), MV_LOCKED, 'session 2 is refused the same lock');
    CheckSt(B.Write('S', 'x', 'b''s'), MV_LOCKED, 'and may not write the locked record');
    A.Unlock('S', 'x');
    CheckSt(B.Watch('S'), MV_OK, 'session 2 watches');
    A.Write('S', 'y', 'from a');
    CheckSt(B.WaitChange(500, Ch), MV_OK, 'embedded WaitChange');
    CheckEq(Ch, 'S' + VM + 'y' + VM + 'W', 'sees session 1''s write');
    B.BeginTransaction;
    B.Write('S', 't', 'pending');
    CheckSt(A.Exists('S', 't'), MV_NOT_FOUND, 'session 1 does not see session 2''s transaction');
    Check(not A.InTransaction, 'the transaction is session 2''s alone');
    B.Commit;
    CheckSt(A.Exists('S', 't'), MV_OK, 'until it commits');

    { a database's own hooks run for it, and not for another database in the same process }
    CheckSt(A.RegisterHook('S', @TagBefore, @CountAfter), MV_OK, 'RegisterHook');
    CheckSt(A.RegisterHook('bad name', @TagBefore), MV_BAD_NAME, 'hook file names checked');
    AfterCount := 0;
    B.Write('S', 'h', 'plain');
    B.Read('S', 'h', V); CheckEq(V, 'plain|tagged', 'the hook ran for another session''s write');
    Check(AfterCount = 1, 'and the after hook');
    CheckSt(B.Write('S', 'h', 'refuse'), MV_REFUSED, 'and may refuse');
    CheckEq(B.LastError, 'refused', 'with its message');
    CheckSt(B.Write('S', 'h', 'raise'), MV_REFUSED, 'a hook that raises refuses the write');
    CheckEq(B.LastError, 'the hook raised', 'with the exception''s message');
    B.Read('S', 'h', V); CheckEq(V, 'plain|tagged', 'and nothing is stored');
    CheckSt(Other.Open(Dir8), MV_OK, 'open db8');
    Other.CreateFile('S');
    Other.Write('S', 'h', 'plain');
    Other.Read('S', 'h', V); CheckEq(V, 'plain', 'another database has no such hook');
    Other.Close;
    CheckSt(A.UnregisterHook('S'), MV_OK, 'UnregisterHook');
    CheckSt(A.UnregisterHook('S'), MV_NOT_FOUND, 'UnregisterHook of no hook');
    B.Write('S', 'h2', 'plain');
    B.Read('S', 'h2', V); CheckEq(V, 'plain', 'no hook after UnregisterHook');

    { the process's hooks run for every database, after a database's own }
    CheckSt(MvEmbedded.RegisterHook('S', @TagBefore), MV_OK, 'the process''s RegisterHook');
    B.Write('S', 'h3', 'p');
    B.Read('S', 'h3', V); CheckEq(V, 'p|tagged', 'the process''s hook runs');
    CheckSt(MvEmbedded.UnregisterHook('S'), MV_OK, 'the process''s UnregisterHook');

    { the database stays open until its last session closes }
    A.Close;
    CheckSt(B.Read('S', 'y', V), MV_OK, 'session 2 carries on after session 1 closes');
    CheckSt(C.Open(Dir7), MV_IN_USE, 'the folder is still in use');
    B.Close;
    CheckSt(C.Open(Dir7), MV_OK, 'free once the last session closes');
    C.Close;
  finally
    A.Free;
    B.Free;
    Other.Free;
    C.Free;
  end;
end;

{ ---------------------------------------------------------------- an admin token }

procedure TestAdminToken(const Dir10, BkRoot: string);
var
  Svc: TMvService;
  U, Adm: TMvDatabase;
  ARec: string;
begin
  Svc := StartService(Dir10, '127.0.0.1', PORT_ADMIN, 'data1', 'adm1', BkRoot);
  if Svc = nil then Exit;
  U := TMvDatabase.Create;
  Adm := TMvDatabase.Create;
  try
    CheckSt(U.Connect('127.0.0.1', PORT_ADMIN, 'data1'), MV_OK, 'connect with the data token');
    CheckSt(Adm.Connect('127.0.0.1', PORT_ADMIN, 'adm1'), MV_OK, 'connect with the admin token');
    CheckSt(U.CreateFile('P'), MV_OK, 'the data token creates files');
    CheckSt(U.Write('P', '1', 'x'), MV_OK, 'and writes');
    CheckSt(U.Backup('b1'), MV_DENIED, 'but may not back up');
    CheckSt(U.SetFileSync('P', MV_SYNC_OFF), MV_DENIED, 'or change syncing');
    CheckSt(U.DeleteFile('P'), MV_DENIED, 'or delete files');
    CheckSt(U.SetAudit(''), MV_DENIED, 'or the audit');
    CheckSt(Adm.Backup('b1'), MV_OK, 'the admin token backs up');
    Check(Exists_(BkRoot + '/b1/P.mvf'), 'into the server''s backup folder');
    CheckSt(Adm.Backup('../escape'), MV_BAD_NAME, 'and only by a plain name');
{$IFDEF WINDOWS}
    CheckSt(Adm.Backup('CON'), MV_BAD_NAME, 'not a device name, on Windows');
    CheckSt(Adm.Backup('bk.'), MV_BAD_NAME, 'nor a name ending in a dot, on Windows');
{$ENDIF}
    Adm.CreateFile('AUD');
    CheckSt(Adm.SetAudit('AUD'), MV_OK, 'the admin token sets the audit');
    U.Write('P', '2', 'y');
    CheckSt(U.Write('AUD', '9', 'forged'), MV_DENIED, 'nobody writes the audit file');
    CheckSt(U.DeleteRecord('AUD', '1'), MV_DENIED, 'a data session may not delete from it');
    Adm.Read('AUD', '1', ARec);
    Check(Copy(Part(ARec, FM, 7), 1, 4) = 'tcp ', 'an audit entry says who wrote: ' + Part(ARec, FM, 7));
    Check(Pos(' data', Part(ARec, FM, 7)) > 0, 'and with which token');
    CheckSt(Adm.DeleteRecord('AUD', '1'), MV_OK, 'the admin prunes old entries');
    U.Close;
    Adm.Close;
  finally
    U.Free;
    Adm.Free;
    StopService(Svc);
  end;
end;

{ ---------------------------------------------------------------- transactions: WriteIf, limits, rollback }

procedure TestTxnRules(const Dir11: string);
var
  A, B: TMvEmbeddedDb;
  V, Stamp: string;
begin
  A := TMvEmbeddedDb.Create;
  B := TMvEmbeddedDb.Create;
  try
    CheckSt(A.Open(Dir11), MV_OK, 'open db11');
    B.OpenSession(A);
    A.CreateFile('T');
    A.Write('T', 'r', 'one');
    A.ReadStamp('T', 'r', V, Stamp);
    A.BeginTransaction;
    CheckSt(A.WriteIf('T', 'r', 'mine', Stamp), MV_OK, 'WriteIf in a transaction is held');
    B.Write('T', 'r', 'theirs');
    CheckSt(A.Commit, MV_CHANGED, 'Commit finds the record changed since it was read');
    A.Read('T', 'r', V); CheckEq(V, 'theirs', 'and stores nothing');

    A.CreateFile('L');
    A.Write('L', '1', 'x');
    A.SetLimits('L', 0, 2);
    CheckSt(A.WriteMany('L', '2' + FM + '3' + FM + '4', ['a', 'b', 'c']), MV_FULL,
            'WriteMany counts every new record against the limit');
    CheckSt(A.Exists('L', '2'), MV_NOT_FOUND, 'and stores none of them');

    A.BeginTransaction;
    CheckSt(A.ReadU('T', 'r', V), MV_OK, 'lock in a transaction');
    A.Write('T', 'r', 'pending');
    CheckSt(B.Lock('T', 'r'), MV_LOCKED, 'held until the transaction ends');
    A.Rollback;
    CheckSt(B.Lock('T', 'r'), MV_OK, 'Rollback lets go of it');
    B.Close;
    A.Close;
  finally
    A.Free;
    B.Free;
  end;
end;

{ ---------------------------------------------------------------- lock queues }

var
  WaiterSt: LongInt;

procedure LockWaiter(P: Pointer);
begin
  WaiterSt := TMvDatabase(P).Lock('Q', 'x', 3000);
end;

procedure LockWaiterS(P: Pointer);
begin
  WaiterSt := TMvDatabase(P).Lock('S', '1', 30000);
end;

procedure TestLockQueues(const Dir12: string);
var
  A, B, C: TMvEmbeddedDb;
  T: TRunner;
  T0: Double;
begin
  A := TMvEmbeddedDb.Create;
  B := TMvEmbeddedDb.Create;
  C := TMvEmbeddedDb.Create;
  try
    CheckSt(A.Open(Dir12), MV_OK, 'open db12');
    B.OpenSession(A);
    C.OpenSession(A);
    A.CreateFile('Q');
    A.Lock('Q', 'x');
    WaiterSt := -1;
    T := Run(@LockWaiter, B);
    Sleep(100);
    CheckSt(C.Lock('Q', 'x'), MV_LOCKED, 'a newcomer is refused while someone waits');
    A.Unlock('Q', 'x');
    CheckSt(C.Lock('Q', 'x'), MV_LOCKED, 'even once the lock is free: it is the waiter''s');
    Join(T);
    CheckSt(WaiterSt, MV_OK, 'the waiter gets the lock');
    B.Unlock('Q', 'x');

    A.LockShared('Q', 'x');
    B.LockShared('Q', 'x');
    WaiterSt := -1;
    T := Run(@LockWaiter, B);                    { b waits to make its shared lock exclusive }
    Sleep(100);
    T0 := NowSecs;
    CheckSt(A.Lock('Q', 'x', 3000), MV_LOCKED, 'a second sharer''s upgrade is refused');
    Check(NowSecs - T0 < 1, 'at once, not at the deadline');
    Check(Pos('never end', A.LastError) > 0, 'and the message says why');
    A.Unlock('Q', 'x');
    Join(T);
    CheckSt(WaiterSt, MV_OK, 'then the first one''s upgrade goes through');
    C.Close;
    B.Close;
    A.Close;
  finally
    A.Free;
    B.Free;
    C.Free;
  end;
end;

{ ---------------------------------------------------------------- backup while writing }

var
  WriterStop: Boolean;
  WriterCount: LongInt;

procedure BusyWriter(P: Pointer);
var
  S: string;
begin
  S := Rep('w', 200);
  while not WriterStop do
  begin
    Inc(WriterCount);
    TMvDatabase(P).Write('BK', 'w' + IntToStr(WriterCount), S);
  end;
end;

procedure TestBackupWhileWriting(const Dir13: string);
var
  A, B, Copy_: TMvEmbeddedDb;
  BDir, X: string;
  T: TRunner;
  I, Before, During, N: LongInt;
begin
  BDir := Dir13 + '-backup';
  A := TMvEmbeddedDb.Create;
  B := TMvEmbeddedDb.Create;
  Copy_ := TMvEmbeddedDb.Create;
  try
    CheckSt(A.Open(Dir13), MV_OK, 'open db13');
    B.OpenSession(A);
    A.CreateFile('BK');
    A.SetFileSync('BK', MV_SYNC_OFF);
    X := Rep('x', 2000);
    for I := 1 to 3000 do A.Write('BK', IntToStr(I), X);
    WriterStop := False;
    WriterCount := 0;
    T := Run(@BusyWriter, B);
    Sleep(20);
    Before := WriterCount;
    CheckSt(A.Backup(BDir), MV_OK, 'Backup while another session writes');
    During := WriterCount - Before;
    WriterStop := True;
    Join(T);
    Check(not Exists_(BDir + '.partial'), 'no .partial folder is left');
    CheckSt(A.Backup(BDir), MV_FILE_EXISTS, 'Backup into an existing folder is refused');
    B.Close;
    A.Close;
    CheckSt(Copy_.Open(BDir), MV_OK, 'the backup opens');
    Copy_.Count('BK', N);
    Check(N >= 3000, 'with every record written before it (' + IntToStr(N) + ', ' + IntToStr(During) +
          ' written during it)');
    Copy_.Close;
  finally
    A.Free;
    B.Free;
    Copy_.Free;
  end;
end;

{ a data file that goes missing is reported, not made again empty }
procedure TestMissingFile(const D14: string);
var
  Db: TMvEmbeddedDb;
  V: string;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(D14), MV_OK, 'open db14');
    Db.CreateFile('M');
    Check(Exists_(D14 + '/M.mvf'), 'CreateFile makes the data file at once');
    Db.Write('M', '1', 'kept');
    Db.Close;
    fpUnlink(D14 + '/M.mvf');
    CheckSt(Db.Open(D14), MV_OK, 'open db14 again');
    CheckSt(Db.Read('M', '1', V), MV_CORRUPT, 'a missing data file is MV_CORRUPT');
    Check(not Exists_(D14 + '/M.mvf'), 'and is not made again');
    CheckSt(Db.Backup(D14 + '-bk'), MV_CORRUPT, 'a backup refuses to leave it out');
    Db.Close;
  finally
    Db.Free;
  end;
end;

{ a file compacts itself while open once more than half of it is dead }
procedure TestAutoCompact(const Dir9: string);
var
  Db: TMvEmbeddedDb;
  Info, Big, V: string;
  I: LongInt;
begin
  Db := TMvEmbeddedDb.Create;
  try
    Big := Rep('x', 100000);
    CheckSt(Db.Open(Dir9), MV_OK, 'open db9');
    Db.CreateFile('G');
    Db.SetFileSync('G', MV_SYNC_OFF);
    for I := 1 to 40 do Db.Write('G', 'one', Big + IntToStr(I));   { 4 MB written, 100 KB live }
    Db.FileInfo('G', Info);
    Check(StrToInt64Def(Extract(Info, 2), MaxLongInt) < 1300000, 'a rewritten file stays small (' + Extract(Info, 2) + ' bytes)');
    Db.Read('G', 'one', V); CheckEq(Copy(V, Length(V) - 1, 2), '40', 'the latest copy survives compaction');
    Db.Close;
  finally
    Db.Free;
  end;
end;

{ permissions: what MV Mini makes is its owner's alone; TCP always needs a token }
procedure TestPermissions(const D16, D17: string);
var
  Db: TMvEmbeddedDb;
  ErrMsg, Tk: string;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(D16), MV_OK, 'open db16');
    Db.CreateFile('P');
    Db.Write('P', '1', 'private');
    Db.BeginTransaction; Db.Write('P', '2', 'a'); Db.Write('P', '3', 'b'); Db.Commit;
    CheckSt(Db.Backup(D16 + '-bk'), MV_OK, 'backup db16');
    Db.Close;
  finally
    Db.Free;
  end;
  Check(ModeOf(D16) = &700, 'a new database folder is 0700');
  Check(ModeOf(D16 + '/P.mvf') = &600, 'a data file is 0600');
  Check(ModeOf(D16 + '/_catalog.mvf') = &600, 'the catalog is 0600');
  Check(ModeOf(D16 + '/mvmini.lock') = &600, 'the lock file is 0600');
  Check(ModeOf(D16 + '-bk') = &700, 'a backup folder is 0700');
  Check(ModeOf(D16 + '-bk/P.mvf') = &600, 'a backup''s files are 0600');
  ErrMsg := '';
  CheckSt(Serve(D17, '127.0.0.1', PORT_NOTOKEN, '', True, ErrMsg), MV_DENIED,
          'Serve on loopback TCP without a token is refused');
  Tk := NewToken;
  Check((Length(Tk) = 32) and (Tk <> NewToken), 'NewToken makes 32 random hex digits');
end;

{ ---------------------------------------------------------------- named tokens; the pre-auth limit }

procedure TestTokenTable(const D18, D19: string);
var
  Svc: TMvService;
  Shop, Ops, Nobody, Late: TMvDatabase;
  ErrMsg, ARec: string;
  Idle: array[1..16] of cint;
  I: LongInt;
begin
  ErrMsg := '';
  CheckSt(Serve(D19, '0.0.0.0', PORT_SHORT, 'short', True, ErrMsg), MV_DENIED, 'a short token is refused off loopback');
  CheckSt(Serve(D19, '127.0.0.1', PORT_SHORT, 'a b c d'#10, True, ErrMsg), MV_BAD_ARGUMENT, 'a bad token line is refused');
  Svc := StartService(D18, '127.0.0.1', PORT_TABLE, '# apps'#10'shop shoptoken'#10'ops opstoken admin'#10);
  if Svc = nil then Exit;
  Shop := TMvDatabase.Create;
  Ops := TMvDatabase.Create;
  Nobody := TMvDatabase.Create;
  Late := TMvDatabase.Create;
  try
    CheckSt(Shop.Connect('127.0.0.1', PORT_TABLE, 'shoptoken'), MV_OK, 'an application''s own token');
    CheckSt(Ops.Connect('127.0.0.1', PORT_TABLE, 'opstoken'), MV_OK, 'the admin''s token');
    CheckSt(Nobody.Connect('127.0.0.1', PORT_TABLE, ''), MV_DENIED, 'no token: refused');
    Ops.CreateFile('AU');
    Ops.CreateFile('X');
    CheckSt(Ops.SetAudit('AU'), MV_OK, 'the admin may set the audit');
    CheckSt(Shop.SetAudit(''), MV_DENIED, 'an application token is not admin');
    Shop.Write('X', '1', 'sold');
    Ops.Read('AU', '1', ARec);
    Check(Pos(' app shop data', Part(ARec, FM, 7)) > 0, 'the audit names the application: ' + Part(ARec, FM, 7));

    { 16 connections that never send their token; the 17th is turned away, and served once they go }
    for I := 1 to 16 do Idle[I] := TcpOpen(PORT_TABLE);
    Sleep(200);
    Check(Late.Connect('127.0.0.1', PORT_TABLE, 'shoptoken') <> MV_OK, 'a 17th connection waiting for its token is refused');
    for I := 1 to 16 do
      if Idle[I] >= 0 then CloseSocket(Idle[I]);
    Sleep(300);
    CheckSt(Late.Connect('127.0.0.1', PORT_TABLE, 'shoptoken'), MV_OK, 'and accepted once the others have gone');
    Late.Close;
    Shop.Close;
    Ops.Close;
  finally
    Shop.Free;
    Ops.Free;
    Nobody.Free;
    Late.Free;
    StopService(Svc);
  end;
end;

{ a transaction's pending writes have a limit }
procedure TestTxnLimit(const D20: string);
var
  Db: TMvEmbeddedDb;
  Big: string;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(D20), MV_OK, 'open db20');
    Db.CreateFile('T');
    Db.BeginTransaction;
    Big := Rep('t', 100 * 1024 * 1024);
    CheckSt(Db.Write('T', '1', Big), MV_OK, '100 MB in a transaction');
    CheckSt(Db.Write('T', '2', Big), MV_OK, '200 MB');
    CheckSt(Db.Write('T', '3', Big), MV_TOO_LARGE, '300 MB is past the limit');
    Check(Pos('in parts', Db.LastError) > 0, 'and the message says what to do');
    CheckSt(Db.Write('T', '2', 'small'), MV_OK, 'rewriting a pending record frees its room');
    CheckSt(Db.Write('T', '3', Big), MV_OK, 'so 100 MB more fits');
    Db.Rollback;
    Big := '';
    Db.Close;
  finally
    Db.Free;
  end;
end;

{ reserved space: a file grows ahead of its writes; zeros at the end are kept, anything else is cut }
procedure TestReservedSpace(const D21: string);
var
  Db: TMvEmbeddedDb;
  V, Info: string;
  LEnd, Phys: Int64;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(D21), MV_OK, 'open db21');
    Db.CreateFile('R');
    Db.Write('R', '1', 'one');
    Db.FileInfo('R', Info);
    LEnd := StrToInt64Def(Extract(Info, 2), -1);
    Db.Close;
    Phys := SizeOf_(D21 + '/R.mvf');
    Check(Phys >= LEnd + 60000, 'the file is grown ahead (' + IntToStr(Phys) + ' bytes for a ' + IntToStr(LEnd) + '-byte log)');
    CheckSt(Db.Open(D21), MV_OK, 'reopen with reserved space');
    CheckSt(Db.Read('R', '1', V), MV_OK, 'the record is there');
    Db.FileInfo('R', Info);
    CheckEq(Extract(Info, 2), IntToStr(LEnd), 'and the log''s end is where it was');
    CheckSt(Db.Write('R', '2', 'two'), MV_OK, 'a write goes into the reserved space');
    Db.Close;
    { a torn write: half an entry's worth of bytes after the log, in the reserved space }
    Db.Open(D21);
    Db.FileInfo('R', Info);
    LEnd := StrToInt64Def(Extract(Info, 2), -1);
    Db.Close;
    WriteAt(D21 + '/R.mvf', LEnd, 'MVR1' + #1 + 'garbage');
    CheckSt(Db.Open(D21), MV_OK, 'reopen after a torn write in the reserved space');
    CheckSt(Db.Read('R', '2', V), MV_OK, 'the writes before it are there');
    CheckSt(Db.Write('R', '3', 'three'), MV_OK, 'and writing goes on');
    Db.Close;
    CheckSt(Db.Open(D21), MV_OK, 'and once more');
    CheckSt(Db.Read('R', '3', V), MV_OK, 'the write after the cut is there');
    Db.Close;
  finally
    Db.Free;
  end;
end;

{ OrderSortedIds (Find's one-pass order) gives what SortIdArray gives, on random sets of ids in
  byte order: numbers of many lengths, numbers with leading zeros, other ids, a mix; and on
  ids not in byte order }
procedure TestOrderSortedIds;
var
  Seen: specialize TDictionary<string, Byte>;
  A, B: TStringArray;
  Round, I, N, Bad, Kind: LongInt;
  S: string;

  function RandId: string;
  begin
    case Random(Kind) of
      0, 1, 2: Result := IntToStr(Random(1000000));
      3: Result := IntToStr(Random(100));
      4: Result := 'C' + IntToStr(Random(5000));
      5: Result := Chr(97 + Random(26)) + Chr(97 + Random(26));
      6: Result := 'Zo'#$C3#$AB + IntToStr(Random(50));
      7: Result := '0' + IntToStr(Random(100));     { a leading zero: the full sort }
    else
      Result := IntToStr(Random(10));
    end;
  end;

begin
  RandSeed := 1217;
  Bad := 0;
  Seen := specialize TDictionary<string, Byte>.Create;
  try
    for Round := 1 to 3000 do
    begin
      { kinds 0-3: numbers only; 0-6: no leading zeros; 0-8: everything }
      case Round mod 3 of
        0: Kind := 4;
        1: Kind := 7;
      else
        Kind := 9;
      end;
      Seen.Clear;
      N := Random(60);
      if Round mod 50 = 0 then N := 3000;
      for I := 1 to N do Seen.AddOrSetValue(RandId, 1);
      A := nil;
      SetLength(A, Seen.Count);
      I := 0;
      for S in Seen.Keys do
      begin
        A[I] := S;
        Inc(I);
      end;
      N := Length(A);
      if N > 1 then SortStrs(A, 0, N - 1);       { byte order, as an index gives them }
      if Round mod 97 = 0 then SetLength(A, N + 5);   { room past N, as Find's array has }
      if (Round mod 89 = 0) and (N > 2) then
      begin
        S := A[0]; A[0] := A[N - 1]; A[N - 1] := S;  { not in byte order }
      end;
      B := Copy(A, 0, Length(A));
      OrderSortedIds(A, N);
      SortIdArray(B, N);
      for I := 0 to N - 1 do
        if A[I] <> B[I] then
        begin
          Inc(Bad);
          Break;
        end;
    end;
  finally
    Seen.Free;
  end;
  CheckEq(IntToStr(Bad), '0', 'OrderSortedIds = SortIdArray (3,000 random sets)');
end;

{ the id order: numbers by number, leading zeros ignored (then plain order), numbers first }
procedure TestIdOrder;
begin
  Check(IdLess('2', '10'), '2 before 10');
  Check(not IdLess('10', '2'), 'not 10 before 2');
  Check(IdLess('007', '8'), '007 before 8');
  Check(IdLess('07', '7'), '07 before 7 (same number: plain order)');
  Check(not IdLess('7', '07'), 'not 7 before 07');
  Check(IdLess('0', '00') and not IdLess('00', '0'), '0 before 00 (same number: plain order)');
  Check(IdLess('99', 'A1'), 'numbers before other ids');
  Check(IdLess('A10', 'A9'), 'other ids in plain order');
  Check(not IdLess('5', '5'), 'an id is not before itself');
  TestOrderSortedIds;
end;

{ one-file transactions are a group in the log: a group cut short by a crash leaves nothing }
procedure TestGroups(const D22: string);
var
  Db: TMvEmbeddedDb;
  V: string;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(D22), MV_OK, 'open db22');
    Db.CreateFile('G');
    Db.Write('G', 'keep', 'k');
    Db.BeginTransaction;
    Db.Write('G', 'a', '1'); Db.Write('G', 'b', '2'); Db.DeleteRecord('G', 'keep');
    CheckSt(Db.Commit, MV_OK, 'a one-file transaction commits');
    Check(not Exists_(D22 + '/_journal.mvj'), 'with no journal');
    Db.Close;
    CheckSt(Db.Open(D22), MV_OK, 'reopen');
    CheckSt(Db.Read('G', 'b', V), MV_OK, 'its writes are there after a reopen');
    CheckSt(Db.Read('G', 'keep', V), MV_NOT_FOUND, 'and its delete');
    Db.Close;
    { a crash in the middle of a group: the opening marker and one write, no closing marker }
    Check(AppendRaw(D22 + '/G.mvf', RawEntry(2, GROUP_BEGIN, '') + RawEntry(1, 'torn', 'half') + RawEntry(2, 'a', '')),
          'write half a group');
    CheckSt(Db.Open(D22), MV_OK, 'reopen after a group cut short');
    CheckSt(Db.Read('G', 'torn', V), MV_NOT_FOUND, 'none of the group''s writes are there');
    CheckSt(Db.Read('G', 'a', V), MV_OK, 'not even its delete');
    CheckSt(Db.Write('G', 'after', 'x'), MV_OK, 'writing goes on');
    Db.Close;
    CheckSt(Db.Open(D22), MV_OK, 'reopen once more');
    CheckSt(Db.Read('G', 'after', V), MV_OK, 'the later write is there');
    CheckSt(Db.Read('G', 'torn', V), MV_NOT_FOUND, 'and the torn group is gone for good');
    Db.Close;
    { a two-file transaction still goes through the journal }
    CheckSt(Db.Open(D22), MV_OK, 'open db22 again');
    Db.CreateFile('H');
    Db.BeginTransaction;
    Db.Write('G', 'x', '1'); Db.Write('H', 'y', '2');
    CheckSt(Db.Commit, MV_OK, 'a two-file transaction commits');
    CheckSt(Db.Read('H', 'y', V), MV_OK, 'both its writes are there');
    Db.Close;
  finally
    Db.Free;
  end;
end;

{ ---------------------------------------------------------------- TLS }

var
  SmallSt: LongInt;
  SmallDir, SmallCert, SmallKey: string;

{ Serve with TLS on a thread whose stack is too small for OpenSSL's handshake }
procedure SmallStackTls(P: Pointer);
var
  M: string;
begin
  M := '';
  SmallSt := Serve(SmallDir, '127.0.0.1', PORT_TLS, 'tlstoken', True, M, '', '', '', SmallCert, SmallKey);
end;

procedure TestTls(const TlsDir, D23: string);
var
  Svc: TMvService;
  A, Plain, Untrusted, WrongName, ViaWhere, BadTok: TMvDatabase;
  ErrMsg, V, Big, Cert, Key: string;
  T: TRunner;
begin
  ForceDirectories(TlsDir);
  Cert := TlsDir + '/cert.pem';
  Key := TlsDir + '/key.pem';
{$IFDEF WINDOWS}
  if (ExeSearch('openssl.exe', GetEnvironmentVariable('PATH')) = '') or
     (ExecuteProcess(ExeSearch('openssl.exe', GetEnvironmentVariable('PATH')),
        ['req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-keyout', Key,
         '-out', Cert, '-days', '2', '-subj', '/CN=MV Mini self-test',
         '-addext', 'subjectAltName=IP:127.0.0.1,DNS:localhost']) <> 0) or not Exists_(Cert) then
{$ELSE}
  if (fpSystem('openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout ''' + Key +
               ''' -out ''' + Cert + ''' -days 2 -subj ''/CN=MV Mini self-test'' ' +
               '-addext subjectAltName=IP:127.0.0.1,DNS:localhost >/dev/null 2>&1') <> 0) or not Exists_(Cert) then
{$ENDIF}
  begin
    WriteLn('  (TLS tests skipped: openssl could not make a test certificate)');
    Exit;
  end;
{$IFDEF WINDOWS}
  { the DLLs do not come with Windows: beside the program, or no TLS }
  if TlsAvailable <> '' then
  begin
    WriteLn('  (TLS tests skipped: ' + TlsAvailable + ')');
    Exit;
  end;
{$ENDIF}
  ErrMsg := '';
  CheckSt(Serve(D23, '127.0.0.1', PORT_TLS, 'tlstoken', True, ErrMsg, '', '', '', Cert, ''), MV_BAD_ARGUMENT,
          'TLS needs the key as well as the certificate');
  CheckSt(Serve(D23, 'unix:' + TlsDir + '/s', 0, '', True, ErrMsg, '', '', '', Cert, Key), MV_BAD_ARGUMENT,
          'TLS is not for Unix sockets');
  CheckSt(Serve(D23, '127.0.0.1', PORT_TLS, 'tlstoken', True, ErrMsg, '', '', '', TlsDir + '/nope.pem', Key),
          MV_BAD_ARGUMENT, 'a missing certificate is refused');
  SmallDir := D23;
  SmallCert := Cert;
  SmallKey := Key;
  SmallSt := -1;
  T := Run(@SmallStackTls, nil, 128 * 1024);
  Join(T);
  CheckSt(SmallSt, MV_BAD_ARGUMENT, 'TLS on a thread with a small stack is refused, not a crash');

  Svc := TMvService.Create(D23, '127.0.0.1', PORT_TLS, 'tlstoken');
  Svc.TlsCert := Cert;
  Svc.TlsKey := Key;
  if Svc.Start(ErrMsg) <> MV_OK then
  begin
    Check(False, 'the TLS service starts: ' + ErrMsg);
    Svc.Free;
    Exit;
  end;
  A := TMvDatabase.Create;
  Plain := TMvDatabase.Create;
  Untrusted := TMvDatabase.Create;
  WrongName := TMvDatabase.Create;
  ViaWhere := TMvDatabase.Create;
  BadTok := TMvDatabase.Create;
  try
    CheckSt(A.UseTls(Cert), MV_OK, 'UseTls with the test certificate as a root');
    CheckSt(A.Connect('127.0.0.1', PORT_TLS, 'tlstoken'), MV_OK, 'connect with TLS');
    A.CreateFile('T');
    CheckSt(A.Write('T', '1', 'secret'), MV_OK, 'write over TLS');
    CheckSt(A.Read('T', '1', V), MV_OK, 'read over TLS');
    Check(V = 'secret', 'the record comes back whole');
    Big := Rep('x', 3 * 1024 * 1024);
    CheckSt(A.Write('T', 'big', Big), MV_OK, 'a 3 MB record over TLS');
    CheckSt(A.Read('T', 'big', V), MV_OK, 'and back');
    Check(V = Big, 'the 3 MB record comes back whole');
    Check(Plain.Connect('127.0.0.1', PORT_TLS, 'tlstoken', 3000) <> MV_OK, 'a client without TLS is refused');
    CheckSt(Untrusted.UseTls, MV_OK, 'UseTls with the system''s roots only');
    CheckSt(Untrusted.Connect('127.0.0.1', PORT_TLS, 'tlstoken'), MV_NETWORK, 'an untrusted certificate is refused');
    WrongName.UseTls(Cert, 'db.example.com');
    CheckSt(WrongName.Connect('127.0.0.1', PORT_TLS, 'tlstoken'), MV_NETWORK, 'a certificate for another name is refused');
    CheckSt(ViaWhere.ConnectTo('tls:localhost:' + IntToStr(PORT_TLS), 'tlstoken', Cert), MV_OK,
            'ConnectTo tls:HOST:PORT, the name checked against localhost');
    CheckSt(ViaWhere.Read('T', '1', V), MV_OK, 'and it reads');
    CheckSt(A.Reconnect, MV_OK, 'Reconnect keeps TLS');
    CheckSt(A.Ping, MV_OK, 'and the reconnected session answers');
    BadTok.UseTls(Cert);
    CheckSt(BadTok.Connect('127.0.0.1', PORT_TLS, 'wrong'), MV_DENIED, 'a bad token over TLS is still refused');
    A.Close;
    ViaWhere.Close;
  finally
    A.Free;
    Plain.Free;
    Untrusted.Free;
    WrongName.Free;
    ViaWhere.Free;
    BadTok.Free;
    StopService(Svc);
  end;
end;

{ ---------------------------------------------------------------- the service's limits }

var
  SlowSecs: Double;

{ Sends the HELLO a byte every 3 seconds; SlowSecs: when the server closed the connection. }
procedure SlowHello(P: Pointer);
var
  Fd: cint;
  Hello: string;
  B: Byte;
  I, K: LongInt;
  T0: Double;
begin
  SlowSecs := -1;
  Fd := TcpOpen(PORT_LIMIT);
  if Fd < 0 then Exit;
  TcpTimeout(Fd, 3000);
  Hello := RawHello;
  T0 := NowSecs;
  for I := 1 to 8 do                     { 24 s at most; the server must close it at 10 }
  begin
    if fpSend(Fd, @Hello[I], 1, MSG_NOSIGNAL_) <> 1 then Break;
    K := fpRecv(Fd, @B, 1, 0);
    if K = 0 then Break;                  { closed }
{$IFDEF WINDOWS}
    if (K < 0) and (SockErrno <> ESysEAGAIN) then Break;   { a socket's error is Winsock's }
{$ELSE}
    if (K < 0) and (fpgeterrno <> ESysEAGAIN) and (fpgeterrno <> ESysEWOULDBLOCK) then Break;
{$ENDIF}
  end;
  SlowSecs := NowSecs - T0;
  CloseSocket(Fd);
end;

procedure TestLimits(const D24: string);
var
  Svc: TMvService;
  Slow: TRunner;
  Rss0, Grew: Int64;
  Claim: array[1..4] of cint;
  Fill: array[1..20] of cint;
  Hello, Claimed, Ans, Big, Back: string;
  HelloOk, I, NFill, Used: LongInt;
  D, E2: TMvDatabase;
{$IFDEF UNIX}
  Lim, Low: TRLimit;
{$ENDIF}
  Sr: TSearchRec;
  C0, Spent: Double;
begin
  Svc := StartService(D24, '127.0.0.1', PORT_LIMIT, 'lim1tlim1t');
  if Svc = nil then Exit;
  Slow := Run(@SlowHello, nil);
  D := TMvDatabase.Create;
  E2 := TMvDatabase.Create;
  try
    { four clients claim 300 MB frames and send 1000 bytes: the server must not hold 1.2 GB }
    Rss0 := ProcessRssKB;
    Hello := RawHello;
    Claimed := MkL(300 * 1024 * 1024) + Rep(#0, 1000);
    HelloOk := 0;
    for I := 1 to 4 do
    begin
      Claim[I] := TcpOpen(PORT_LIMIT);
      if Claim[I] < 0 then Continue;
      TcpTimeout(Claim[I], 3000);
      TcpSend(Claim[I], Hello);
      if TcpRecv(Claim[I], 4, Ans) and TcpRecv(Claim[I], CvL(Ans, 1), Ans) then Inc(HelloOk);
      TcpSend(Claim[I], Claimed);
    end;
    Sleep(500);
    Grew := ProcessRssKB - Rss0;
    Check(HelloOk = 4, 'four clients in');
    Check(Rss0 > 0, 'the process''s memory is known');
    Check(Grew < 64 * 1024, '4 claims of 300 MB cost little memory before the bytes come: ' + IntToStr(Grew div 1024) + ' MB');
    for I := 1 to 4 do
      if Claim[I] >= 0 then CloseSocket(Claim[I]);
    CheckSt(D.Connect('127.0.0.1', PORT_LIMIT, 'lim1tlim1t'), MV_OK, 'and the service goes on');
    CheckSt(D.CreateFile('B'), MV_OK, 'a command after the claims');
    { a frame that does arrive in full, larger than the first read: the buffer grows to it }
    Big := Rep('b', 5 * 1024 * 1024 + 3);
    CheckSt(D.Write('B', 'big', Big), MV_OK, 'a 5 MB record through the service');
    CheckSt(D.Read('B', 'big', Back), MV_OK, 'read back');
    Check(Back = Big, 'the same');
    Big := '';
    Back := '';

    { the slow HELLO: cut at 10 s from the connection, not 10 s after its last byte }
    Join(Slow);
    Check((SlowSecs > 8.9) and (SlowSecs < 11.9), 'a HELLO a byte every 3 s is cut off at 10 s: ' +
          FloatToStrF(SlowSecs, ffFixed, 0, 2));

    { out of file descriptors: the accept loop pauses (Linux: Windows has no such limit to lower) }
{$IFDEF UNIX}
    if fpGetRLimit(RLIMIT_NOFILE, @Lim) = 0 then
    begin
      Used := 0;
      if FindFirst('/proc/self/fd/*', faAnyFile, Sr) = 0 then
      begin
        repeat
          if (Sr.Name <> '.') and (Sr.Name <> '..') then Inc(Used);
        until FindNext(Sr) <> 0;
        FindClose(Sr);
      end;
      Low.rlim_cur := Used + 4;
      Low.rlim_max := Lim.rlim_max;
      NFill := 0;
      if fpSetRLimit(RLIMIT_NOFILE, @Low) = 0 then
      begin
        for I := 1 to 20 do
        begin
          Fill[I] := TcpOpen(PORT_LIMIT);
          NFill := I;
          if Fill[I] < 0 then Break;
          Sleep(50);
        end;
        Sleep(300);
        C0 := ProcessCpu;
        Sleep(1000);
        Spent := ProcessCpu - C0;
        for I := 1 to NFill do
          if Fill[I] >= 0 then CloseSocket(Fill[I]);
        fpSetRLimit(RLIMIT_NOFILE, @Lim);
        Check(Spent < 0.5, 'accept out of file descriptors does not spin: ' + FloatToStrF(Spent, ffFixed, 0, 2) +
              ' s of CPU in 1 s');
        Sleep(300);
        CheckSt(E2.Connect('127.0.0.1', PORT_LIMIT, 'lim1tlim1t'), MV_OK, 'and accepts again once there are some');
        E2.Close;
      end;
    end;
{$ENDIF}
    D.Close;
  finally
    if Slow <> nil then Join(Slow);
    D.Free;
    E2.Free;
    StopService(Svc);
  end;
end;

{ ---------------------------------------------------------------- StopServe }

procedure TestStopServe(const D15: string);
var
  Svc: TMvService;
  A, B: TMvDatabase;
  V: string;
  W: TRunner;
  T0: Double;
begin
  Svc := StartService(D15, '127.0.0.1', PORT_STOP, 'st0p');
  if Svc = nil then Exit;
  A := TMvDatabase.Create;
  B := TMvDatabase.Create;
  try
    CheckSt(A.Connect('127.0.0.1', PORT_STOP, 'st0p'), MV_OK, 'connect to the server to stop');
    B.Connect('127.0.0.1', PORT_STOP, 'st0p');
    A.CreateFile('S');
    A.Write('S', '1', 'before');
    A.Lock('S', '1');
    WaiterSt := -1;
    W := Run(@LockWaiterS, B);                  { b waits 30 s for a's lock }
    Sleep(100);
    T0 := NowSecs;
    StopServe;                                  { every service in the process, as Ctrl-C }
    CheckSt(Svc.Stop, MV_OK, 'Serve returns MV_OK');
    Check(NowSecs - T0 < 3, 'StopServe returns at once, waiting sessions and all');
    Join(W);
    Check(WaiterSt <> MV_OK, 'the waiting session is told no');
    Check(A.Read('S', '1', V) <> MV_OK, 'the connections are closed');
    A.Close;
    B.Close;
    CheckSt(Svc.Start(V), MV_OK, 'the folder is served again in the same process');
    CheckSt(A.Connect('127.0.0.1', PORT_STOP, 'st0p'), MV_OK, 'and connected to again');
    CheckSt(A.Read('S', '1', V), MV_OK, 'with its data');
    CheckEq(V, 'before', 'unchanged');
    A.Close;
    StopServe;
    CheckSt(Svc.Stop, MV_OK, 'and stopped again');
  finally
    A.Free;
    B.Free;
    StopService(Svc);
  end;
end;

{ ---------------------------------------------------------------- Lua commands }

{ --flush-within: a write is answered before its flush, which follows in time; a file set to
  MV_SYNC_ON and a commit over two files still wait; a flush that fails stops the engine }
procedure TestFlushWithin(const D33: string);
var
  Svc: TMvService;
  A: TMvDatabase;
  Was: Int64;
  I, St: LongInt;
  T0: Double;
  WasGroup: Boolean;
begin
  WasGroup := ServeGroupCommit;
  ServeGroupCommit := True;
  ServeFlushWithin := 400;
  Svc := StartService(D33, '127.0.0.1', PORT_WITHIN, 'w1th1n');
  A := TMvDatabase.Create;
  try
    if Svc = nil then Exit;
    CheckSt(A.Connect('127.0.0.1', PORT_WITHIN, 'w1th1n'), MV_OK, 'connect to a server that flushes within 400 ms');
    A.CreateFile('F');
    A.CreateFile('G');
    A.CreateFile('ON');
    A.SetFileSync('ON', MV_SYNC_ON);
    A.Write('F', '0', 'x');
    A.Write('G', '0', 'x');
    A.Write('ON', '0', 'x');
    { just after a flush there are 400 ms to the next }
    Was := FlushCount;
    T0 := NowSecs;
    while (FlushCount = Was) and (NowSecs - T0 < 5) do Sleep(1);
    Check(NowSecs - T0 < 2, 'what was written is flushed in time');
    Sleep(20);
    Was := FlushCount;
    T0 := NowSecs;
    for I := 1 to 50 do A.Write('F', IntToStr(I), 'x');
    if NowSecs - T0 < 0.3 then CheckEq(IntToStr(FlushCount - Was), '0', '50 writes are answered with no flush');
    T0 := NowSecs;
    while (FlushCount = Was) and (NowSecs - T0 < 5) do Sleep(1);
    Sleep(20);
    CheckEq(IntToStr(FlushCount - Was), '1', 'which one flush then makes durable');
    Was := FlushCount;
    A.Write('ON', '1', 'x');
    Check(FlushCount > Was, 'a file set to MV_SYNC_ON is flushed before the answer');
    Was := FlushCount;
    A.BeginTransaction;
    A.Write('F', '1', 'y');
    A.Write('G', '1', 'y');
    CheckSt(A.Commit, MV_OK, 'a commit over two files');
    Check(FlushCount >= Was + 5, 'is on the disk before the answer');
    { a flush that fails }
    FailFlush := 1;
    St := A.Write('F', '2', 'y');
    CheckSt(St, MV_OK, 'a write whose flush will fail is answered');
    T0 := NowSecs;
    while (FailFlush > 0) and (NowSecs - T0 < 5) do Sleep(1);
    Sleep(50);
    CheckSt(A.Write('F', '3', 'y'), MV_IO, 'the next one is told that the database stopped');
    A.Close;
  finally
    FailFlush := 0;
    ServeFlushWithin := 0;
    ServeGroupCommit := WasGroup;
    A.Free;
    T0 := NowSecs;
    StopService(Svc);
    Check(NowSecs - T0 < 3, 'and the server stops at once');
  end;
end;

procedure WriteText(const Path, Text: string);
begin
  PutBytes(Path, Text);
end;

{ FILE NAMES (mvengine.pas): no two names that differ only in case, and no Windows device names,
  in new files; a folder that has such a pair already (made before this rule) goes on working }
procedure TestFileNames(const D25: string);
const
  DEVICES: array[0..8] of string = ('CON', 'con', 'Prn', 'AUX', 'nul', 'COM1', 'lpt9', 'CON.X', 'Com3.old.bak');
  NOT_DEVICES: array[0..6] of string = ('CONS', 'COM', 'COM0', 'COM10', 'LPTX', 'X.CON', 'NULL');
var
  Db: TMvEmbeddedDb;
  Cat, St2: TMvStore;
  V, Marked_: string;
  I: LongInt;
begin
  Db := TMvEmbeddedDb.Create;
  try
    CheckSt(Db.Open(D25), MV_OK, 'names: open');
    CheckSt(Db.CreateFile('TITLES'), MV_OK, 'names: TITLES');
    CheckSt(Db.Write('TITLES', '1', 'kept'), MV_OK, 'names: write');
    CheckSt(Db.CreateFile('Titles'), MV_BAD_NAME, 'names: Titles refused beside TITLES');
    Check(Pos('TITLES', Db.LastError) > 0, 'names: the message names the file there is');
    CheckSt(Db.CreateFile('TITLES'), MV_FILE_EXISTS, 'names: the same name is still MV_FILE_EXISTS');
    CheckSt(Db.Read('TITLES', '1', V), MV_OK, 'names: TITLES untouched');
    CheckEq(V, 'kept', 'names: and its record');
    CheckSt(Db.Read('Titles', '1', V), MV_NO_FILE, 'names: still case-sensitive');
    CheckSt(Db.CreateFile('TITLES2'), MV_OK, 'names: a longer name is another name');
    for I := 0 to High(DEVICES) do
      CheckSt(Db.CreateFile(DEVICES[I]), MV_BAD_NAME, 'names: device ' + DEVICES[I]);
    for I := 0 to High(NOT_DEVICES) do
      CheckSt(Db.CreateFile(NOT_DEVICES[I]), MV_OK, 'names: no device ' + NOT_DEVICES[I]);
    CheckSt(Db.DeleteFile('TITLES2'), MV_OK, 'names: delete');
    CheckSt(Db.CreateFile('Titles2'), MV_OK, 'names: free again in another case');
    Db.Close;

    { a folder from before the rule with both names: Titles put there as its CreateFile did }
    Cat := TMvStore.Create;
    St2 := TMvStore.Create;
    try
      CheckSt(Cat.Open(D25 + '/_catalog.mvf'), MV_OK, 'names: the catalog');
      Marked_ := '';
      CheckSt(Cat.Get('TITLES', Marked_), MV_OK, 'names: its record');
      CheckSt(Cat.Put('Titles', Marked_), MV_OK, 'names: a pair in it');
      CheckSt(St2.Open(D25 + '/Titles.mvf'), MV_OK, 'names: its data file');
      St2.Close;
      Cat.Close;
    finally
      Cat.Free;
      St2.Free;
    end;
{$IFDEF UNIX}
    CheckSt(Db.Open(D25), MV_OK, 'names: a folder with a pair opens');
    CheckSt(Db.Write('Titles', '1', 'other'), MV_OK, 'names: both usable');
    CheckSt(Db.Read('TITLES', '1', V), MV_OK, 'names: read the first');
    CheckEq(V, 'kept', 'names: they stay two files');
    CheckSt(Db.DeleteFile('Titles'), MV_OK, 'names: one can be deleted');
    CheckSt(Db.CreateFile('Titles'), MV_BAD_NAME, 'names: but not made again');
    CheckSt(Db.Read('TITLES', '1', V), MV_OK, 'names: the first is still there');
    Db.Close;
{$ELSE}
    { on NTFS the pair is one file: refused at open, naming both, and nothing written }
    Marked_ := ReadWhole(D25 + '/_catalog.mvf');
    CheckSt(Db.Open(D25), MV_BAD_NAME, 'names: a folder with a pair is refused on Windows');
    Check((Pos('TITLES', Db.LastError) > 0) and (Pos('Titles', Db.LastError) > 0),
          'names: naming both: ' + Db.LastError);
    Check(ReadWhole(D25 + '/_catalog.mvf') = Marked_, 'names: and nothing in it was written');
{$ENDIF}
  finally
    Db.Free;
  end;
end;

procedure TestLua(const LDir, LuaDb: string);
const
  Spins: array[0..3] of string = ('LT.PCALLSPIN', 'LT.XPCALLSPIN', 'LT.HANDLERSPIN', 'LT.COROSPIN');
var
  Lib, Em, V, Scr: string;
  St, I: LongInt;
  A, B, C: TMvEmbeddedDb;
  L0: Double;
begin
  Lib := ExtractFilePath(ExpandFileName({$IFDEF UNIX}fpReadLink('/proc/self/exe'){$ELSE}ParamStr(0){$ENDIF})) + '../clients/lua';
  ForceDirectories(LDir);
  Em := '';
  CheckSt(EnableLua(Tmp + '/no-such', Lib, Em), MV_BAD_ARGUMENT, 'EnableLua: no folder');
  WriteText(LDir + '/lt.lua', 'return { broken = function( }');
  St := EnableLua(LDir, Lib, Em);
  if (St = MV_BAD_ARGUMENT) and (Pos('not installed', Em) > 0) then
  begin
    WriteLn('  (Lua tests skipped: ', Em, ')');
    Exit;
  end;
  CheckSt(St, MV_EXTENSION_FAILED, 'EnableLua: a broken script is reported');
  Check(Pos('lt.lua', Em) > 0, 'naming the script: ' + Em);
  WriteText(LDir + '/test.lua', 'return { upper = function() return ''x'' end }');
  WriteText(LDir + '/lt.lua', 'return {}');
  CheckSt(EnableLua(LDir, Lib, Em), MV_BAD_ARGUMENT, 'EnableLua: a Pascal extension''s name is refused');
  CheckEq(Em, 'the Lua command test.upper has the name of a compiled extension', 'saying so');
  fpUnlink(LDir + '/test.lua');
  CheckSt(EnableLua(LDir, '/nowhere', Em), MV_BAD_ARGUMENT, 'EnableLua: without mvserver.lua');
  Check(Pos('mvserver.lua', Em) > 0, 'which says so');
  Scr := 'local mvmini = require ''mvmini'''#10 +
         'local calls = 0'#10 +
         'local M = {}'#10 +
         'function M.echo(db, args) return ''echo:'' .. args end'#10 +
         'function M.put(db, args) assert(db:write(''L'', mvmini.extract(args, 1), mvmini.extract(args, 2))) return db:read(''L'', mvmini.extract(args, 1)) end'#10 +
         'function M.hold(db, args) return db:read_u(''L'', args) end'#10 +
         'function M.count() calls = calls + 1 return calls end'#10 +
         'function M.spin() while true do end end'#10 +
         'function M.status() return nil, ''out of stock'', mvmini.MV_USER + 1 end'#10 +
         'function M.boom() error(''boom'') end'#10 +
         'function M.nested(db, args) return ''n('' .. assert(db:call(''LT.ECHO'', args)) .. '')'' end'#10 +
         'function M.utf8() return ''Zoë '' .. mvmini.oconv(''21530'', ''D4/'') end'#10 +
         'function M.pcallspin() while true do pcall(function() while true do end end) end end'#10 +
         'function M.xpcallspin() while true do xpcall(function() while true do end end, function(e) while true do end end) end end'#10 +
         'function M.handlerspin() return xpcall(function() error(''x'') end, function(e) while true do end end) end'#10 +
         'function M.corospin() coroutine.wrap(function() while true do pcall(function() while true do end end) end end)() return ''escaped'' end'#10 +
         'function M.work() local n = 0 for i = 1, 100000 do n = n + i end return n end'#10 +
         'function M.gc() setmetatable({}, { __gc = function() while true do end end }) return ''set'' end'#10 +
         'function M.etc() package.path = ''/etc/?'' local ok, e = pcall(require, ''passwd'') return tostring(e) end'#10 +
         'return M'#10;
  WriteText(LDir + '/lt.lua', Scr);
  CheckSt(EnableLua(LDir, Lib, Em, 2000000, 16), MV_OK, 'EnableLua: ' + Em);
  CheckSt(EnableLua(LDir, Lib, Em), MV_BAD_ARGUMENT, 'EnableLua only once');
  Check(Pos('lt.echo', ExtensionNames) > 0, 'the Lua commands are listed');
  A := TMvEmbeddedDb.Create;
  B := TMvEmbeddedDb.Create;
  C := TMvEmbeddedDb.Create;
  try
    CheckSt(A.Open(LuaDb), MV_OK, 'open for Lua');
    CheckSt(B.OpenSession(A), MV_OK, 'a second session for Lua');
    A.CreateFile('L');
    CheckSt(A.CallExtension('lt.echo', 'hi', V), MV_OK, 'a Lua command');
    CheckEq(V, 'echo:hi', 'its result');
    CheckSt(A.CallExtension('LT.PUT', '1' + FM + 'one', V), MV_OK, 'a Lua command that writes');
    CheckEq(V, 'one', 'and reads back');
    CheckSt(B.Read('L', '1', V), MV_OK, 'what it wrote is there');
    CheckSt(A.CallExtension('LT.UTF8', '', V), MV_OK, 'the record functions in Lua');
    CheckEq(V, 'Zoë 12/11/2026', 'give the library''s answers');
    CheckSt(A.CallExtension('LT.STATUS', '', V), MV_USER + 1, 'a Lua command''s own status');
    CheckEq(A.LastError, 'out of stock', 'and message');
    CheckSt(A.CallExtension('LT.BOOM', '', V), MV_EXTENSION_FAILED, 'a Lua error');
    Check(Pos('boom', A.LastError) > 0, 'says what: ' + A.LastError);
    CheckSt(A.CallExtension('LT.SPIN', '', V), MV_EXTENSION_FAILED, 'a runaway loop is stopped');
    Check(Pos('too long', A.LastError) > 0, 'as too long');
    CheckSt(A.CallExtension('LT.ECHO', 'after', V), MV_OK, 'and the session goes on');
    { the step limit cannot be escaped by catching its error }
    for I := 0 to 3 do
    begin
      L0 := NowSecs;
      CheckSt(A.CallExtension(Spins[I], '', V), MV_EXTENSION_FAILED, Spins[I] + ' is stopped');
      Check(Pos('too long', A.LastError) > 0, 'as too long: ' + A.LastError);
      Check(NowSecs - L0 < 5, 'at once');
    end;
    CheckSt(A.CallExtension('LT.WORK', '', V), MV_OK, 'the next call has its full count again');
    CheckEq(V, '5000050000', 'and finishes');
    CheckSt(A.CallExtension('LT.GC', '', V), MV_EXTENSION_FAILED, 'a __gc finalizer is refused (mvserver.lua)');
    CheckSt(A.CallExtension('LT.ETC', '', V), MV_OK, 'require with package.path set to /etc');
    Check(Pos('root:', V) = 0, 'reads nothing outside the Lua folders: ' + Copy(V, 1, 60));
    CheckSt(A.CallExtension('LT.NESTED', 'x', V), MV_OK, 'a Lua command calling another');
    CheckEq(V, 'n(echo:x)', 'nested result');
    A.CallExtension('LT.COUNT', '', V);
    A.CallExtension('LT.COUNT', '', V);
    CheckEq(V, '2', 'a session keeps its Lua state between calls');
    CheckSt(B.CallExtension('LT.COUNT', '', V), MV_OK, 'another session');
    CheckEq(V, '1', 'has a state of its own');
    CheckSt(A.CallExtension('LT.HOLD', '1', V), MV_OK, 'a Lua command locks');
    CheckSt(B.ReadU('L', '1', V, 50), MV_LOCKED, 'as the calling session');
    CheckSt(A.Unlock('L', '1'), MV_OK, 'which can unlock it');
    CheckSt(A.CallExtension('LT.NOPE', '', V), MV_NO_EXTENSION, 'an unknown command');
    CheckSt(A.ListExtensions(V), MV_OK, 'list extensions');
    Check((Pos('lt.echo', V) > 0) and (Pos('TEST.UPPER', V) > 0), 'Pascal and Lua commands together');
    B.Close;
    CheckSt(C.OpenSession(A), MV_OK, 'a session after one closed');
    CheckSt(C.CallExtension('LT.COUNT', '', V), MV_OK, 'starts its own state');
    CheckEq(V, '1', 'fresh');
    C.Close;
    A.Close;
  finally
    A.Free;
    B.Free;
    C.Free;
  end;
end;

{ ---------------------------------------------------------------- main }

var
  Templ: string;
begin
  Passed := 0;
  Failed := 0;
  CheckSt(RegisterExtension('TEST.UPPER', @UpperHandler), MV_OK, 'register extension');
  CheckSt(RegisterExtension('TEST.FAIL', @FailHandler), MV_OK, 'register second extension');
  CheckSt(RegisterExtension('bad name', @FailHandler), MV_BAD_NAME, 'extension name checked');
  Orders.Register;

  TestDynamicArrays;
  TestConversions;

  Templ := GetEnvironmentVariable('TMPDIR');
{$IFDEF WINDOWS}
  if Templ = '' then Templ := ExcludeTrailingPathDelimiter(GetTempDir(False));
{$ELSE}
  if Templ = '' then Templ := '/tmp';
{$ENDIF}
  Templ := ExcludeTrailingPathDelimiter(Templ) + '/mvmini-selftest-XXXXXX';
  UniqueString(Templ);
  if c_mkdtemp(PChar(Templ)) = nil then
  begin
    WriteLn('cannot make a temporary folder');
    Halt(1);
  end;
  Tmp := Templ;
  try
    TestEmbedded(Tmp + '/db1');
    TestPersistence(Tmp + '/db1');
    TestService(Tmp + '/db2');
    TestHelpers;
    BookKeys.Register;
    Accounts.Register;
    Search.Register;
    TestEmbeddedMore(Tmp + '/db3');
    TestJournal(Tmp + '/db3');
    TestDamage(Tmp + '/db5');
    TestNewerFormat(Tmp + '/db6');
    TestSavedKeyMap(Tmp + '/db27');
    TestPackedTree;
    TestKeyMap;
    TestFindDistinct(Tmp + '/db28');
    TestFindCount(Tmp + '/db29');
    TestIndexDiff(Tmp + '/db30');
    TestDamagedRecord(Tmp + '/db31');
{$IFDEF WINDOWS}
    TestWindowsLinks(Tmp + '\db26');
    Check((GetTextCodePage(Output) = CP_UTF8) and (GetTextCodePage(StdErr) = CP_UTF8), 'a program writes UTF-8 whatever the console''s code page');
    TestSavedTokens(Tmp + '\приложение', Tmp + '\db32');
{$ENDIF}
    TestUnixSocket(Tmp + '/db4', Tmp + '/mvmini.sock');
    TestSessionsAndHooks(Tmp + '/db7', Tmp + '/db8');
    TestAdminToken(Tmp + '/db10', Tmp + '/backups');
    TestTxnRules(Tmp + '/db11');
    TestLockQueues(Tmp + '/db12');
    TestBackupWhileWriting(Tmp + '/db13');
    TestMissingFile(Tmp + '/db14');
    TestAutoCompact(Tmp + '/db9');
    TestPermissions(Tmp + '/db16', Tmp + '/db17');
    TestTokenTable(Tmp + '/db18', Tmp + '/db19');
    TestTxnLimit(Tmp + '/db20');
    TestReservedSpace(Tmp + '/db21');
    TestIdOrder;
    TestGroups(Tmp + '/db22');
    TestTls(Tmp + '/tls', Tmp + '/db23');
    TestLimits(Tmp + '/db24');
    TestStopServe(Tmp + '/db15');
    TestFlushWithin(Tmp + '/db33');
    TestFileNames(Tmp + '/db25');
    TestLua(Tmp + '/lua', Tmp + '/luadb');
  finally
    RemoveTree(Tmp);
  end;
  WriteLn('MV Mini selftest: ', Passed, ' passed, ', Failed, ' failed');
  if Failed > 0 then Halt(1);
end.
