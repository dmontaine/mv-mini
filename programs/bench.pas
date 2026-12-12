{ bench -- times MV Mini's common operations, so one version can be compared with the next
  (and one client with another: the Python and tiko benches do the same steps).

    bench [N] [WHERE]      defaults 20000 and $MVMINI_WHERE, else ./bench-data

  WHERE is a database folder (opened in this program) or a server: HOST:PORT, tls:HOST:PORT
  or unix:/PATH (token from $MVMINI_TOKEN, TLS roots from $MVMINI_TLS_CA).

  Each line is: the operation, how many, the time, and the operations per second.  The files
  BENCH and BENCHS are emptied first; run it on an idle machine, a few times, and keep the best
  of each line.  On a folder it also times opening the folder again. }
program bench;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, {$IFDEF UNIX}BaseUnix, Linux, {$ENDIF}MvMini, MvEmbedded, MvArgs;

const
  USAGE = 'bench [N] [WHERE]';

var
  Db: TMvDatabase;
  Failures: LongInt = 0;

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

procedure Report(const What: string; N: LongInt; Secs: Double);
var
  Rate: Double;
begin
  if Secs > 0 then Rate := N / Secs else Rate := 0;
  WriteLn(Format('%-28s%9d%12s%12d /s', [Copy(What, 1, 28), N, IntToStr(Trunc(Secs * 1000)) + ' ms', Trunc(Rate)]));
end;

procedure Need(St: LongInt; const What: string);
begin
  if St <> MV_OK then
  begin
    Inc(Failures);
    if Failures <= 5 then WriteLn(Format('  ! %s: %d %s', [What, St, Db.LastError]));
  end;
end;

function Shown(const S: string): string;
var
  Parts: TStringArray;
  I: LongInt;
begin
  Result := '';
  Parts := SplitMarks(S);
  for I := 0 to High(Parts) do
  begin
    if I > 0 then Result := Result + ' | ';
    Result := Result + Parts[I];
  end;
end;

function MakeRec(I: LongInt): string;
var
  P: string;
begin
  P := '0000' + IntToStr(I);
  Result := 'Name ' + IntToStr(I) + FM + 'City' + IntToStr(I mod 50) + FM + '555-' + Copy(P, Length(P) - 3, 4) + VM +
            '555-9' + IntToStr(I mod 1000) + FM + IntToStr(18000 + I mod 3000) + FM +
            StringOfChar(Chr(65 + I mod 26), 60);
end;

var
  N, M, I, J, Batch, Pages: LongInt;
  Where, Rec, Ids, Missing, Info, After, Id, Stats_: string;
  T: Double;
  Recs: TStringArray;
begin
  CheckArgs(USAGE, 2);
  N := 20000;
  if ParamCount >= 1 then N := ArgInt(USAGE, 'N', ParamStr(1), 1, 1000000000);
  Where := DefaultWhere(ParamStr(2), './bench-data');
  if OpenWhereEnv(Where, Db) <> MV_OK then
  begin
    WriteLn(StdErr, 'open: ', Db.LastError);
    Halt(1);
  end;
  if Db.Stats(Stats_) <> MV_OK then Stats_ := '';
  if Db.IsRemote then
    WriteLn(Format('MV Mini pascal bench: N = %d, server %s (MV Mini %s)', [N, Where, Extract(Stats_, 1)]))
  else
    WriteLn(Format('MV Mini pascal bench: N = %d, embedded %s (MV Mini %s)', [N, Where, Extract(Stats_, 1)]));
  Db.DeleteFile('BENCH');                       { (fpc 3.2's for-in over ['BENCH', 'BENCHS'] }
  Db.DeleteFile('BENCHS');                      { gives 'BENCH' twice: spelled out instead) }
  Need(Db.CreateFile('BENCH'), 'CreateFile');
  Need(Db.CreateFile('BENCHS'), 'CreateFile');
  Need(Db.SetFileSync('BENCH', MV_SYNC_OFF), 'SetFileSync');

  T := Now_;                                    { writes without fsync: the engine's own cost }
  for I := 1 to N do
    Need(Db.Write('BENCH', IntToStr(I), MakeRec(I)), 'Write');
  Report('write (sync off)', N, Now_ - T);

  M := N div 20;                                { writes with fsync: the disk's cost }
  if M < 50 then M := 50;
  T := Now_;
  for I := 1 to M do
    Need(Db.Write('BENCHS', IntToStr(I), MakeRec(I)), 'Write sync');
  Report('write (sync on)', M, Now_ - T);

  T := Now_;                                    { transactions of 10 writes each }
  for I := 1 to M div 10 do
  begin
    Need(Db.BeginTransaction, 'BeginTransaction');
    for J := 1 to 10 do
      Need(Db.Write('BENCHS', 'T' + IntToStr(I) + '.' + IntToStr(J), MakeRec(J)), 'Write txn');
    Need(Db.Commit, 'Commit');
  end;
  Report('commit of 10 (sync on)', M div 10, Now_ - T);

  T := Now_;                                    { reads, in a scattered order }
  for I := 1 to N do
    Need(Db.Read('BENCH', IntToStr(1 + (Int64(I) * 7919) mod N), Rec), 'Read');
  Report('read', N, Now_ - T);

  M := N div 4;                                 { rewrites under a lock }
  T := Now_;
  for I := 1 to M do
  begin
    Need(Db.ReadU('BENCH', IntToStr(I), Rec), 'ReadU');
    Need(Db.Write('BENCH', IntToStr(I), Rec + FM + 'x'), 'Write after ReadU');
  end;
  Report('ReadU + Write', M, Now_ - T);

  Batch := 100;                                 { many at once }
  T := Now_;
  for I := 1 to N div Batch do
  begin
    Ids := '';
    for J := 1 to Batch do
    begin
      if J > 1 then Ids := Ids + FM;
      Ids := Ids + IntToStr((I - 1) * Batch + J);
    end;
    Need(Db.ReadMany('BENCH', Ids, Recs, Missing), 'ReadMany');
  end;
  Report('ReadMany of 100', N div Batch, Now_ - T);

  T := Now_;
  for I := 1 to 10 do
    Need(Db.SelectAll('BENCH', Ids), 'SelectAll');
  Report('SelectAll (' + IntToStr(N) + ' ids)', 10, Now_ - T);

  T := Now_;                                    { every id, a page at a time }
  After := '';
  repeat
    Need(Db.SelectPage('BENCH', After, 500, Ids), 'SelectPage');
    if DCount(Ids, FM) < 500 then Break;
    After := Part(Ids, FM, 500);
  until False;
  Pages := (N + 499) div 500 + 1;
  Report('SelectPage of 500, all', Pages, Now_ - T);

  T := Now_;                                    { indexes: 50 values, and nearly unique }
  Need(Db.CreateIndex('BENCH', 2), 'CreateIndex 2');
  Report('CreateIndex (50 values)', N, Now_ - T);
  T := Now_;
  Need(Db.CreateIndex('BENCH', 4, 'N'), 'CreateIndex 4');
  Report('CreateIndex (3000 values, N)', N, Now_ - T);

  M := 2000;
  T := Now_;
  for I := 1 to M do
    Need(Db.Find('BENCH', 4, IntToStr(18000 + (1 + (I - 1) mod N) mod 3000), Ids), 'Find indexed');  { a value record 1..N has }
  Report('Find, indexed', M, Now_ - T);
  T := Now_;
  for I := 1 to 200 do
    Need(Db.FindRange('BENCH', 4, '18100', '18200', Ids), 'FindRange');
  Report('FindRange (100 keys)', 200, Now_ - T);

  M := N div 4;                                 { writes that keep two indexes up to date }
  T := Now_;
  for I := 1 to M do
    Need(Db.Write('BENCH', IntToStr(I), MakeRec(I + 7)), 'Write indexed');
  Report('write, 2 indexes', M, Now_ - T);

  M := 2000;
  T := Now_;
  for I := 1 to M do
    Need(Db.NextId('BENCH', Id), 'NextId');
  Report('NextId', M, Now_ - T);

  if Db.FileInfo('BENCH', Info) <> MV_OK then begin Need(Db.LastStatus, 'FileInfo'); Info := ''; end;
  WriteLn('  BENCH before compact (FileInfo): ' + Shown(Info));
  T := Now_;
  Need(Db.Compact('BENCH'), 'Compact');
  Report('Compact', 1, Now_ - T);
  if Db.FileInfo('BENCH', Info) <> MV_OK then begin Need(Db.LastStatus, 'FileInfo'); Info := ''; end;
  WriteLn('  BENCH after compact  (FileInfo): ' + Shown(Info));

  if not Db.IsRemote then                       { opening the folder again: loading every file }
  begin                                         { and rebuilding the indexes }
    Db.Close;
    T := Now_;
    Need(TMvEmbeddedDb(Db).Open(Where), 'Open');
    Need(Db.Find('BENCH', 4, IntToStr(18000 + N mod 3000), Ids), 'Find after open');  { record N's value }
    Report('reopen + first indexed Find', 1, Now_ - T);
  end;
  Db.Close;
  Db.Free;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' calls failed');
    Halt(1);
  end;
end.
