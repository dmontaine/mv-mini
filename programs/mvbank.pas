{ mvbank -- a multi-user load test that proves itself: many clients move money between
  accounts at once, and at the end no money has been made or lost.

    mvbank [--connect HOST:PORT] [--folder DIR] [--port N] [--accounts N] [--workers N]
           [--seconds N] [--server-side]

  --connect   an mvmini-server to use (token from $MVMINI_TOKEN; tls:HOST:PORT for TLS)
  --folder    or: serve DIR (default ./mvbank-data) from inside this program, with the
              accounts extension built in, for the length of the run
  --port      that built-in service's port (default 7272)
  --server-side  each transfer is one call of the ACCOUNTS.TRANSFER extension (extensions/
              accounts.pas): locks, checks and a transaction, all on the server.  The built-in
              service has it; with --connect the server must have it too: custom-server has it
              built in, and mvmini-server --lua-dir extensions/lua has it in Lua (the plain
              mvmini-server does not).
  defaults    20 accounts, 8 workers, 5 seconds

  Each worker is a thread with a connection (a session) of its own.  A transfer:
    1. picks two accounts at random and an amount
    2. locks both with ReadU, the lower id first: every worker takes locks in the same order,
       so two transfers can never wait on each other in a circle (no deadlock)
    3. if the source has enough, writes a ledger record (LEDGER, id from NextId) and both
       balances (Write releases each lock); otherwise unlocks both
  Meanwhile an auditor thread keeps summing the balances, all of them in one ReadMany.
  At the end the total must be what it was at the start and the ledger must hold one record
  per transfer; mvbank exits 1 when either fails.

  FILES   ACCOUNTS  1 balance (cents)  2 number of transfers in  3 number out
          LEDGER    1 from  2 to  3 amount (cents)  4 worker }
program mvbank;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  Classes, SysUtils, {$IFDEF UNIX}Unix, Linux, {$ENDIF}MvMini, MvEmbedded, MvArgs, Accounts;

const
  START_BALANCE = 100000;                 { $1,000.00 each }
  USAGE_TEXT = 'mvbank [--connect HOST:PORT] [--folder DIR] [--port N] [--accounts N] [--workers N] ' +
          '[--seconds N] [--server-side]';
  { emptied at the start (a typed array: fpc 3.2 cuts an array constructor's strings to the
    first one's length) }
  FRESH_FILES: array[0..1] of string = ('ACCOUNTS', 'LEDGER');

type
  TWorker = class(TThread)
  public
    N: LongInt;
    Where, Token: string;
    Accounts: LongInt;
    Until_: Double;
    ServerSide: Boolean;
    Seed: QWord;
    Transfers, Refused, Timeouts, Errors: LongInt;
    Problem: string;
    function NextRandom(Range: LongInt): LongInt;
    procedure Fail(Db: TMvDatabase);
    procedure Execute; override;
  end;

  { Sums every balance, all in one ReadMany: one command, so one moment. }
  TAuditor = class(TThread)
  public
    Where, Token: string;
    Accounts: LongInt;
    StopNow: Boolean;
    Passes, Unbalanced: LongInt;
    procedure Execute; override;
  end;

var
  Service: TMvService = nil;              { the built-in service (--folder) }

{$IFDEF WINDOWS}
function QueryPerformanceCounter(var C: Int64): LongBool; stdcall; external 'kernel32';
function QueryPerformanceFrequency(var F: Int64): LongBool; stdcall; external 'kernel32';

function Now_: Double;                    { monotonic seconds }
var
  C, F: Int64;
begin
  C := 0; F := 1;
  QueryPerformanceCounter(C);
  QueryPerformanceFrequency(F);
  Result := C / F;
end;
{$ELSE}
function Now_: Double;                    { monotonic seconds }
var
  Ts: TTimeSpec;
begin
  clock_gettime(CLOCK_MONOTONIC, @Ts);
  Result := Ts.tv_sec + Ts.tv_nsec / 1e9;
end;
{$ENDIF}

{$IFDEF WINDOWS}
function BCryptGenRandom(Alg: Pointer; Buf: PByte; N: LongWord; Flags: LongWord): LongInt; stdcall; external 'bcrypt';
{$ENDIF}

function RandomBytes(N: LongInt): string;
var
  F: THandle;
begin
  SetLength(Result, N);
{$IFDEF WINDOWS}
  F := 0;
  if BCryptGenRandom(nil, PByte(Result), N, 2 { BCRYPT_USE_SYSTEM_PREFERRED_RNG }) <> 0 then
    raise Exception.Create('cannot read the system''s random numbers');
{$ELSE}
  F := FileOpen('/dev/urandom', fmOpenRead);
  if (F = THandle(-1)) or (FileRead(F, Result[1], N) <> N) then
    raise Exception.Create('cannot read /dev/urandom');
  FileClose(F);
{$ENDIF}
end;

function Hex(const S: string): string;
var
  I: LongInt;
begin
  Result := '';
  for I := 1 to Length(S) do Result := Result + LowerCase(IntToHex(Ord(S[I]), 2));
end;

function RandomSeed: QWord;
var
  S: string;
begin
  S := RandomBytes(8);
  Move(S[1], Result, 8);
  if Result = 0 then Result := 88172645463325252;
end;

function AccountId(I: LongInt): string;
begin
  Result := Format('A%.3d', [I]);
end;

function Money(Cents: Int64): string;
var
  S: string;
begin
  OConv(IntToStr(Cents), 'MD2,', S);
  Result := '$' + S;
end;

function Num(const S: string): Int64;
begin
  if not TryStrToInt64(S, Result) then Result := 0;
end;

function Connected(const Where, Token: string; Db: TMvDatabase): LongInt;
begin
  Result := Db.ConnectTo(Where, Token, GetEnvironmentVariable('MVMINI_TLS_CA'));
end;

{ ---------------------------------------------------------------- the worker }

function TWorker.NextRandom(Range: LongInt): LongInt;
begin
  { xorshift64: each worker has its own generator, so no shared state between threads }
  Seed := Seed xor (Seed shl 13);
  Seed := Seed xor (Seed shr 7);
  Seed := Seed xor (Seed shl 17);
  Result := LongInt(Seed mod QWord(Range));
end;

procedure TWorker.Fail(Db: TMvDatabase);
begin
  Inc(Errors);
  Problem := Db.LastError;
end;

procedure TWorker.Execute;
var
  Db: TMvDatabase;
  A, B, Amount, St: LongInt;
  Src, Dst, First_, Second_, R1, R2, RecSrc, RecDst, Reply, Lid: string;
  Balance: Int64;
begin
  Db := TMvDatabase.Create;
  try
    if Connected(Where, Token, Db) <> MV_OK then
    begin
      Problem := 'connect: ' + Db.LastError;
      Exit;
    end;
    while Now_ < Until_ do
    begin
      A := NextRandom(Accounts) + 1;
      B := NextRandom(Accounts - 1) + 1;
      if B >= A then Inc(B);                  { b is any account but a }
      Amount := NextRandom(5000) + 1;
      Src := AccountId(A);
      Dst := AccountId(B);
      if ServerSide then
      begin
        St := Db.CallExtension('ACCOUNTS.TRANSFER', Join([Src, Dst, IntToStr(Amount), IntToStr(N)]), Reply);
        case St of
          MV_OK: Inc(Transfers);
          INSUFFICIENT: Inc(Refused);
          MV_LOCKED: Inc(Timeouts);
        else
          Fail(Db);
        end;
        Continue;
      end;
      if Src < Dst then begin First_ := Src; Second_ := Dst; end
      else begin First_ := Dst; Second_ := Src; end;
      St := Db.ReadU('ACCOUNTS', First_, R1, 2000);
      if St = MV_LOCKED then begin Inc(Timeouts); Continue; end;
      if St <> MV_OK then begin Fail(Db); Continue; end;
      St := Db.ReadU('ACCOUNTS', Second_, R2, 2000);
      if St <> MV_OK then
      begin
        if St = MV_LOCKED then Inc(Timeouts) else Fail(Db);
        Db.Unlock('ACCOUNTS', First_);
        Continue;
      end;
      if Src = First_ then begin RecSrc := R1; RecDst := R2; end
      else begin RecSrc := R2; RecDst := R1; end;
      Balance := Num(Extract(RecSrc, 1));
      if Balance < Amount then
      begin
        Inc(Refused);
        Db.Unlock('ACCOUNTS', First_);
        Db.Unlock('ACCOUNTS', Second_);
        Continue;
      end;
      RecSrc := Replace(RecSrc, 1, 0, 0, IntToStr(Balance - Amount));
      RecSrc := Replace(RecSrc, 3, 0, 0, IntToStr(Num(Extract(RecSrc, 3)) + 1));
      RecDst := Replace(RecDst, 1, 0, 0, IntToStr(Num(Extract(RecDst, 1)) + Amount));
      RecDst := Replace(RecDst, 2, 0, 0, IntToStr(Num(Extract(RecDst, 2)) + 1));
      { the ledger first: in the ledger before money moves }
      if (Db.NextId('LEDGER', Lid) <> MV_OK) or
         (Db.Write('LEDGER', Lid, Join([Src, Dst, IntToStr(Amount), IntToStr(N)])) <> MV_OK) then
      begin
        Fail(Db);
        Db.Unlock('ACCOUNTS', First_);
        Db.Unlock('ACCOUNTS', Second_);
        Continue;
      end;
      if (Db.Write('ACCOUNTS', Src, RecSrc) <> MV_OK) or (Db.Write('ACCOUNTS', Dst, RecDst) <> MV_OK) then
      begin
        Fail(Db);
        Db.UnlockAll;
        Continue;
      end;
      Inc(Transfers);
    end;
    Db.Close;
  finally
    Db.Free;
  end;
end;

{ ---------------------------------------------------------------- the auditor }

procedure TAuditor.Execute;
var
  Db: TMvDatabase;
  Ids, Missing: string;
  Recs: TStringArray;
  I: LongInt;
  Total: Int64;
begin
  Db := TMvDatabase.Create;
  try
    if Connected(Where, Token, Db) <> MV_OK then Exit;
    Ids := '';
    for I := 1 to Accounts do
    begin
      if I > 1 then Ids := Ids + FM;
      Ids := Ids + AccountId(I);
    end;
    while not StopNow do
    begin
      Total := 0;
      Db.ReadMany('ACCOUNTS', Ids, Recs, Missing);
      for I := 0 to High(Recs) do
        Total := Total + Num(Extract(Recs[I], 1));
      Inc(Passes);
      if Total <> Int64(Accounts) * START_BALANCE then Inc(Unbalanced);
    end;
    Db.Close;
  finally
    Db.Free;
  end;
end;

{ ---------------------------------------------------------------- the built-in service }

procedure StopServer;
begin
  if Service = nil then Exit;
  Service.Stop;
  FreeAndNil(Service);
end;

procedure Die(const Msg: string; Code: LongInt = 1);
begin
  StopServer;
  WriteLn(StdErr, Msg);
  Halt(Code);
end;

{ ---------------------------------------------------------------- main }

var
  Where, Folder, Token, Names, Rec, S, ErrMsg: string;
  Port, NAccounts, Workers, Seconds, I, K, St: LongInt;
  ServerSide, Ok, Found: Boolean;
  Db: TMvDatabase;
  Ws: array of TWorker;
  Aud: TAuditor;
  T0, Elapsed: Double;
  Transfers, Refused, Timeouts, Errors, Ins, Outs, Ledger: LongInt;
  Total, Expected: Int64;
  Kind: string;

procedure BadUsage(const Msg: string);
begin
  BadArgs(USAGE_TEXT, Msg);
end;

begin
  if HelpAsked then ShowHelp(USAGE_TEXT);
  Where := ''; Folder := './mvbank-data'; Port := 7272;
  NAccounts := 20; Workers := 8; Seconds := 5; ServerSide := False;
  I := 1;
  while I <= ParamCount do
  begin
    S := ParamStr(I);
    if S = '--server-side' then ServerSide := True
    else if ((S = '--connect') or (S = '--folder') or (S = '--port') or (S = '--accounts') or
             (S = '--workers') or (S = '--seconds')) and (I < ParamCount) then
    begin
      Inc(I);
      if S = '--connect' then Where := ParamStr(I)
      else if S = '--folder' then Folder := ParamStr(I)
      else
      begin
        K := ArgInt(USAGE_TEXT, S, ParamStr(I), 0, 1000000000);
        if S = '--port' then Port := K
        else if S = '--accounts' then NAccounts := K
        else if S = '--workers' then Workers := K
        else Seconds := K;
      end;
    end
    else if (S = '--connect') or (S = '--folder') or (S = '--port') or (S = '--accounts') or
            (S = '--workers') or (S = '--seconds') then
      BadUsage(S + ' needs a value')
    else if Copy(S, 1, 1) = '-' then BadUsage('unknown option ' + S)
    else BadUsage('unexpected argument ' + S);
    Inc(I);
  end;
  if not ((NAccounts >= 2) and (NAccounts <= 999) and (Workers >= 1) and (Workers <= 200) and (Seconds >= 1)) then
  begin
    BadUsage('2-999 accounts, 1-200 workers, at least 1 second');
  end;

  if Where = '' then
  begin
    { the service inside this program: the folder, the accounts extension, a token of its own }
    Accounts.Register;
    Token := Hex(RandomBytes(16));
    if not ForceDirectories(Folder) then Die('mvbank: cannot make the folder ' + Folder);
    Service := TMvService.Create(Folder, '127.0.0.1', Port, Token, False);
    ErrMsg := '';
    if Service.Start(ErrMsg) <> MV_OK then
    begin
      FreeAndNil(Service);
      Die('mvbank: the built-in service did not start: ' + ErrMsg);
    end;
    Where := '127.0.0.1:' + IntToStr(Port);
    WriteLn(Format('mvbank: built-in service on %s, port %d (writes not synced one by one)', [Folder, Port]));
  end
  else
    Token := GetEnvironmentVariable('MVMINI_TOKEN');

  Db := TMvDatabase.Create;
  if Connected(Where, Token, Db) <> MV_OK then Die('mvbank: ' + Db.LastError);
  if ServerSide then
  begin
    Found := False;
    if Db.ListExtensions(Names) = MV_OK then
      for S in SplitMarks(Names) do
        if UpperCase(S) = 'ACCOUNTS.TRANSFER' then Found := True;
    if not Found then
      Die('mvbank: --server-side needs ACCOUNTS.TRANSFER: custom-server, or mvmini-server --lua-dir extensions/lua');
  end;
  { a fresh start: the accounts, each with the same balance, and an empty ledger }
  for S in FRESH_FILES do
  begin
    St := Db.DeleteFile(S);
    if (St <> MV_OK) and (St <> MV_NO_FILE) then Die('mvbank: ' + Db.LastError);
    if Db.CreateFile(S) <> MV_OK then Die('mvbank: ' + Db.LastError);
  end;
  for K := 1 to NAccounts do
    if Db.Write('ACCOUNTS', AccountId(K), Join([IntToStr(START_BALANCE), '0', '0'])) <> MV_OK then
      Die('mvbank: ' + Db.LastError);
  if ServerSide then S := ', transfers on the server (ACCOUNTS.TRANSFER)' else S := '';
  WriteLn(Format('mvbank: %d accounts of %s, %d workers, %d s%s',
                 [NAccounts, Money(START_BALANCE), Workers, Seconds, S]));

  T0 := Now_;
  SetLength(Ws, Workers);
  for K := 0 to Workers - 1 do
  begin
    Ws[K] := TWorker.Create(True);
    Ws[K].N := K + 1;
    Ws[K].Where := Where;
    Ws[K].Token := Token;
    Ws[K].Accounts := NAccounts;
    Ws[K].Until_ := T0 + Seconds;
    Ws[K].ServerSide := ServerSide;
    Ws[K].Seed := RandomSeed;
  end;
  for K := 0 to Workers - 1 do Ws[K].Start;
  Aud := TAuditor.Create(True);
  Aud.Where := Where;
  Aud.Token := Token;
  Aud.Accounts := NAccounts;
  Aud.Start;
  for K := 0 to Workers - 1 do Ws[K].WaitFor;
  Elapsed := Now_ - T0;
  Aud.StopNow := True;
  Aud.WaitFor;

  Transfers := 0; Refused := 0; Timeouts := 0; Errors := 0;
  for K := 0 to Workers - 1 do
  begin
    Inc(Transfers, Ws[K].Transfers);
    Inc(Refused, Ws[K].Refused);
    Inc(Timeouts, Ws[K].Timeouts);
    Inc(Errors, Ws[K].Errors);
  end;
  for K := 0 to Workers - 1 do
    if Ws[K].Problem <> '' then WriteLn(Format('  worker %d: %s', [Ws[K].N, Ws[K].Problem]));
  Total := 0; Ins := 0; Outs := 0;
  for K := 1 to NAccounts do
  begin
    if Db.Read('ACCOUNTS', AccountId(K), Rec) <> MV_OK then Rec := '';
    Total := Total + Num(Extract(Rec, 1));
    Inc(Ins, Num(Extract(Rec, 2)));
    Inc(Outs, Num(Extract(Rec, 3)));
  end;
  if Db.Count('LEDGER', Ledger) <> MV_OK then Ledger := -1;
  Db.Close;
  Db.Free;
  StopServer;

  Expected := Int64(NAccounts) * START_BALANCE;
  if ServerSide then Kind := 'each 1 round trip' else Kind := 'each 2 locks + 3 writes + 1 NextId';
  WriteLn(Format('  transfers      %d  (%d a second, %s)', [Transfers, Trunc(Transfers / Elapsed), Kind]));
  WriteLn(Format('  refused        %d  (not enough money)', [Refused]));
  WriteLn(Format('  lock timeouts  %d', [Timeouts]));
  WriteLn(Format('  errors         %d', [Errors]));
  WriteLn(Format('  auditor        %d passes, %d saw a transfer half done', [Aud.Passes, Aud.Unbalanced]));
  WriteLn(Format('  total money    %s  (expected %s)', [Money(Total), Money(Expected)]));
  WriteLn(Format('  ledger         %d records; transfers in %d, out %d', [Ledger, Ins, Outs]));
  Ok := (Total = Expected) and (Ledger = Transfers) and (Ins = Transfers) and (Outs = Transfers) and (Errors = 0);
  if Ok then WriteLn('mvbank: CONSISTENT') else WriteLn('mvbank: INCONSISTENT');
  for K := 0 to Workers - 1 do Ws[K].Free;
  Aud.Free;
  if Ok then Halt(0) else Halt(1);
end.
