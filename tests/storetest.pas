{ storetest -- the data engine under faults: a full disk, files a killed program left behind, power
  cuts (played on copies of the files), damage, and flushes that fail.  Apart from selftest so the
  two can run at the same time; it opens no ports.

      ./build.sh test          (or bin/storetest)

  It works in a temporary folder of its own ($TMPDIR, else /tmp), which it removes.  Prints
  "MV Mini storetest: N passed, M failed" and exits 1 when M > 0. }
program storetest;

{$mode objfpc}{$H+}
{$WARN 4046 OFF}   { Generics.Collections' own warning, as in the engine's units }
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ELSE}MvOs,{$ENDIF}
  SysUtils, Classes, MvMini, MvStore, MvEngine, MvCheck;

var
  Passed, Failed: LongInt;
  Tmp: string;

procedure Check(Ok: Boolean; const What: string);
begin
  if Ok then Inc(Passed)
  else
  begin
    Inc(Failed);
    WriteLn('FAIL: ', What);
  end;
end;

procedure CheckSt(Got, Want: LongInt; const What: string);
begin
  Check(Got = Want, What + ': got ' + StatusText(Got) + ', want ' + StatusText(Want));
end;

procedure CheckNum(Got, Want: Int64; const What: string);
begin
  Check(Got = Want, What + ': got ' + IntToStr(Got) + ', want ' + IntToStr(Want));
end;

function Rep(C: Char; N: LongInt): string;
begin
  Result := StringOfChar(C, N);
end;

function ReadWhole(const Path: string): string;
var
  F: THandle;
  N: Int64;
begin
  Result := '';
  F := FileOpen(Path, fmOpenRead or fmShareDenyNone);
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

function Min_(A, B: Int64): Int64;
begin
  if A < B then Result := A else Result := B;
end;

{ the file of write I of a commit over two }
function FileFor(I: LongInt): string;
begin
  if Odd(I) then Result := 'A' else Result := 'B';
end;

function OpenEngine(const Dir: string; Sync: Boolean = True): TEngine;
begin
  Result := TEngine.Create;
  Result.SyncWrites := Sync;
  CheckSt(Result.Open(Dir), MV_OK, 'open ' + ExtractFileName(Dir) + ' (' + Result.LastMsg + ')');
end;

{ A file more than half dead: 600 records of 3 KB, two thirds of them written again.  Compaction is
  kept from happening by a folder where its new file would be. }
procedure MakeHalfDead(const Path: string);
var
  S: TMvStore;
  I: LongInt;
begin
  S := TMvStore.Create;
  try
    S.SyncWrites := False;
    fpMkdir(Path + '.compact', &700);
    CheckSt(S.Open(Path), MV_OK, 'make a file');
    for I := 1 to 1800 do S.Put('k' + IntToStr(I mod 600), Rep('x', 3000) + IntToStr(I));
    Check(S.LiveSize * 2 < S.SizeOnDisk, 'more than half of it is dead');
  finally
    S.Free;
  end;
  fpRmdir(Path + '.compact');
end;

{ ---- a full disk: opening goes on without compacting }

{$IFDEF UNIX}
var
  WasLimit: TRLimit;

{ no file may grow past N bytes: writing beyond it fails, as on a full disk }
procedure LimitFiles(N: Int64);
var
  L: TRLimit;
begin
  FpGetRLimit(RLIMIT_FSIZE, @WasLimit);
  FpSignal(SIGXFSZ, SignalHandler(SIG_IGN));
  L := WasLimit;
  L.rlim_cur := N;
  Check(FpSetRLimit(RLIMIT_FSIZE, @L) = 0, 'limit the size of files');
end;

procedure UnlimitFiles;
begin
  FpSetRLimit(RLIMIT_FSIZE, @WasLimit);
end;

procedure TestFullDisk(const Dir: string);
var
  S: TMvStore;
  E: TEngine;
  V: string;
begin
  fpMkdir(Dir, &700);
  MakeHalfDead(Dir + '/F.mvf');
  LimitFiles(512 * 1024);
  S := TMvStore.Create;
  try
    CheckSt(S.Open(Dir + '/F.mvf'), MV_OK, 'a half dead file opens on a full disk');
    CheckSt(S.Get('k599', V), MV_OK, 'and its records are there');
    Check(not PathExists(Dir + '/F.mvf.compact'), 'the new file begun is taken away');
  finally
    S.Free;
    UnlimitFiles;
  end;
  { the catalog: the folder itself must open }
  E := OpenEngine(Dir + '/db');
  CheckSt(E.CreateFile('A'), MV_OK, 'a file');
  E.Free;
  PutBytes(Dir + '/db/_catalog.keep', ReadWhole(Dir + '/db/_catalog.mvf'));
  RenamePath(Dir + '/F.mvf', Dir + '/db/F.mvf');
  { a catalog of 5 MB, mostly dead, made from the half dead file and the real one after it }
  V := ReadWhole(Dir + '/db/F.mvf');
  while (V <> '') and (V[Length(V)] = #0) do SetLength(V, Length(V) - 1);
  PutBytes(Dir + '/db/_catalog.mvf', V + ReadWhole(Dir + '/db/_catalog.keep'));
  LimitFiles(512 * 1024);
  E := TEngine.Create;
  try
    CheckSt(E.Open(Dir + '/db'), MV_OK, 'a folder with a half dead catalog opens on a full disk');
  finally
    E.Free;
    UnlimitFiles;
  end;
end;
{$ENDIF}

{ ---- a failed compaction is not tried again at every write }

procedure TestCompactRetry(const Dir: string);
var
  S: TMvStore;
  I: LongInt;
  Was: Int64;
begin
  fpMkdir(Dir, &700);
  MakeHalfDead(Dir + '/F.mvf');
  fpMkdir(Dir + '/F.mvf.compact', &700);
  S := TMvStore.Create;
  try
    S.SyncWrites := False;
    CheckSt(S.Open(Dir + '/F.mvf'), MV_OK, 'a file opens when it cannot be compacted');
    fpRmdir(Dir + '/F.mvf.compact');
    Was := S.SizeOnDisk;
    for I := 1 to 5 do CheckSt(S.Put('w', 'x'), MV_OK, 'a write');
    CheckSt(S.BeginGroup, MV_OK, 'a group');
    S.Put('w', 'y');
    CheckSt(S.EndGroup, MV_OK, 'its end');
    Check(S.SizeOnDisk > Was, 'the writes after a failed compaction do not try it again at once');
    CheckSt(S.Compact, MV_OK, 'one that is asked for is made');
    Check(S.SizeOnDisk < Was, 'and makes the file small');
  finally
    S.Free;
  end;
end;

{ ---- the new file of a compaction cut short }

procedure TestLeftover(const Dir: string);
var
  E: TEngine;
  V: string;
begin
  E := OpenEngine(Dir);
  E.CreateFile('A');
  E.CreateFile('B');
  E.Write(1, 'A', '1', 'one', False);
  E.Close;
  PutBytes(Dir + '/A.mvf.compact', 'half a file');
  PutBytes(Dir + '/B.mvf.compact', 'half a file');
  PutBytes(Dir + '/_catalog.mvf.compact', 'half a file');
  CheckSt(E.Open(Dir), MV_OK, 'open with files of compactions cut short');
  Check(not PathExists(Dir + '/_catalog.mvf.compact'), 'the catalog''s is taken away');
  CheckSt(E.Read(1, 'A', '1', V), MV_OK, 'a file with one opens');
  Check(V = 'one', 'its record is there');
  Check(not PathExists(Dir + '/A.mvf.compact'), 'its leftover is taken away');
  E.Read(1, 'B', '1', V);
  PutBytes(Dir + '/B.mvf.compact', 'half a file');
  CheckSt(E.DeleteFile('B'), MV_OK, 'delete a file with a leftover');
  Check(not PathExists(Dir + '/B.mvf.compact'), 'it goes with the file');
  E.Free;
end;

{ ---- power cuts: some of what was written since the last flush is on the disk and some is not

  A power cut is played on a copy of the file: zeros in place of sectors or pages written after
  the last flush (never before it: what was there then is there now), or a shorter file.  The
  file must open with the first writes, up to the first one harmed, and none after it. }

type
  THow = (hwDeferred,      { group commit: the flush is left to the one who answers }
          hwNoSync,        { --no-sync }
          hwGroup,         { a transaction in one file, its closing marker written, not flushed }
          hwHalfGroup,     { the same without its closing marker }
          hwCommit);       { a file of a transaction over several: written unflushed, SyncNow to come }

const
  HowName: array[THow] of string = ('deferred', 'no-sync', 'group', 'half group', 'commit');

type
  TRun = record
    Bytes: string;                               { the file as it was before the flush }
    From, UpTo: Int64;                           { written since the last flush }
    N: LongInt;                                  { writes since then: ids r1, r2 ... }
    Ends: array of Int64;                        { where each ended }
  end;

var
  RunGroup: TSyncGroup;

{ Five flushed writes (b1 to b5), then N unflushed ones of about Size bytes made as How says. }
procedure StartRun(S: TMvStore; const Path: string; How: THow; N, Size: LongInt; out R: TRun);
var
  I: LongInt;
begin
  CheckSt(S.Open(Path), MV_OK, 'a new file');
  for I := 1 to 5 do S.Put('b' + IntToStr(I), Rep('b', 60) + IntToStr(I));
  R.From := S.SizeOnDisk;
  R.N := N;
  SetLength(R.Ends, N + 1);
  case How of
    hwDeferred: S.Group := RunGroup;
    hwNoSync, hwCommit: S.SyncWrites := False;
    hwGroup, hwHalfGroup: S.BeginGroup;
  end;
  for I := 1 to N do
  begin
    S.Put('r' + IntToStr(I), Rep('r', Size + (I * 37) mod 90) + IntToStr(I));
    R.Ends[I] := S.SizeOnDisk;
  end;
  if How = hwGroup then
  begin
    S.Group := RunGroup;
    S.EndGroup;
  end;
  R.UpTo := S.SizeOnDisk;
  R.Bytes := Copy(ReadWhole(Path), 1, R.UpTo);
end;

{ Opens Bytes as a file: it must open, hold the flushed writes, and of the run the first ones up
  to byte Whole (for a group: all when it is whole to its end, else none); then take a write. }
procedure OpensAsPrefix(const Path, Bytes: string; const R: TRun; How: THow; Whole: Int64; const What: string);
var
  S: TMvStore;
  I, Want, Got, St: LongInt;
  V: string;
  InOrder: Boolean;
begin
  PutBytes(Path, Bytes);
  Want := 0;
  while (Want < R.N) and (R.Ends[Want + 1] <= Whole) do Inc(Want);
  if (How = hwHalfGroup) or ((How = hwGroup) and (Whole < R.UpTo)) then Want := 0;
  S := TMvStore.Create;
  try
    St := S.Open(Path);
    if St <> MV_OK then
    begin
      Check(False, What + ': ' + S.LastMsg);
      Exit;
    end;
    for I := 1 to 5 do
      if S.Get('b' + IntToStr(I), V) <> MV_OK then Check(False, What + ': a flushed write is gone');
    Got := 0;
    InOrder := True;
    for I := 1 to R.N do
      if S.Has('r' + IntToStr(I)) then
      begin
        Inc(Got);
        if Got <> I then InOrder := False;
      end;
    Check(InOrder, What + ': the writes kept are the first ones');
    CheckNum(Got, Want, What + ': writes kept');
    S.Put('after', 'x');
    S.Close;
    CheckSt(S.Open(Path), MV_OK, What + ': and opens again');
    Check(S.Has('after'), What + ': with the write made after it');
  finally
    S.Free;
  end;
end;

{ Bytes with zeros from A up to B, both held inside [Lo, its length) }
function Holed(const Bytes: string; A, B, Lo: Int64): string;
begin
  Result := Bytes;
  UniqueString(Result);
  if A < Lo then A := Lo;
  if B > Length(Bytes) then B := Length(Bytes);
  if B > A then FillChar(Result[A + 1], B - A, 0);
end;

{ A second power cut, after a first one cut the file: what is written after the cut must not lean
  on a mark that went with it, nor on one before it. }
procedure TestTornTwice(const Dir: string);
var
  How, How2: THow;
  S: TMvStore;
  R: TRun;
  P, V: string;
  I, U, St: LongInt;
  D, E, At: Int64;
begin
  fpMkdir(Dir, &700);
  RunGroup := TSyncGroup.Create;
  for How := Low(THow) to High(THow) do
    for How2 := hwDeferred to hwNoSync do
      for U := 0 to 15 do
      begin
        P := Dir + '/f' + IntToStr(Ord(How)) + IntToStr(Ord(How2)) + '-' + IntToStr(U);
        S := TMvStore.Create;
        StartRun(S, P + '.mvf', How, 8 + U, 30 + U * 5, R);
        S.Free;
        PutBytes(P + '-c.mvf', Holed(R.Bytes, (R.From div 512 + U mod 3) * 512, (R.From div 512 + 1 + U mod 3) * 512, R.From));
        S := TMvStore.Create;
        St := S.Open(P + '-c.mvf');
        CheckSt(St, MV_OK, 'the first power cut');
        D := S.SizeOnDisk;
        if How2 = hwDeferred then S.Group := RunGroup else S.SyncWrites := False;
        for I := 1 to 12 do S.Put('s' + IntToStr(I), Rep('s', 100));
        E := S.SizeOnDisk;
        V := Copy(ReadWhole(P + '-c.mvf'), 1, E);
        S.Free;
        { the second: the first page of what followed is missing }
        At := (D div 512 + 1) * 512;
        PutBytes(P + '-d.mvf', Holed(V, D, At, D));
        S := TMvStore.Create;
        CheckSt(S.Open(P + '-d.mvf'), MV_OK, 'the second power cut (' + HowName[How] + ', ' + IntToStr(U) + ') ' + S.LastMsg);
        CheckNum(S.SizeOnDisk, D, 'cut where the first one was');
        S.Free;
      end;
  FreeAndNil(RunGroup);
end;

{ Damage to what was flushed is refused, as long as something flushed later says that it was: a
  write, a group, or the clean close.  The file is left as it is. }
procedure TestFlushedDamage(const Dir: string);
type
  TAfter = (afWrite, afDeferred, afGroup, afRun, afClose, afReopened);
const
  AfName: array[TAfter] of string = ('a write', 'a deferred write', 'a group', 'another run', 'the close', 'a write after a reopen');
var
  How: THow;
  Af: TAfter;
  Sz, K, I: LongInt;
  S: TMvStore;
  R: TRun;
  P, B, D, What: string;
  At: Int64;
begin
  fpMkdir(Dir, &700);
  RunGroup := TSyncGroup.Create;
  for How := Low(THow) to High(THow) do
    if How <> hwHalfGroup then
      for Sz in [20, 200, 255] do
        for Af := Low(TAfter) to High(TAfter) do
        begin
          P := Dir + '/' + HowName[How] + IntToStr(Sz) + '-' + IntToStr(Ord(Af));
          S := TMvStore.Create;
          StartRun(S, P + '.mvf', How, 40, Sz, R);
          if Af < afClose then CheckSt(S.SyncNow, MV_OK, 'flush the run');
          S.SyncWrites := True;
          S.Group := nil;
          case Af of
            afWrite: S.Put('z', 'z');
            afDeferred: begin S.Group := RunGroup; S.Put('z', 'z'); end;
            afGroup: begin S.BeginGroup; S.Put('z', 'z'); S.EndGroup; end;
            afRun: begin S.Group := RunGroup; for I := 1 to 20 do S.Put('z' + IntToStr(I), 'z'); end;
            afClose: S.Close;
            afReopened: begin S.Close; S.Open(P + '.mvf'); S.Put('z', 'z'); end;
          end;
          B := ReadWhole(P + '.mvf');
          S.Free;
          for K := 0 to 24 do
          begin
            { a byte changed, or a sector lost, somewhere in the run }
            At := R.From + 5 + (R.UpTo - R.From - 10) * K div 25;
            if Odd(K) then D := Holed(B, At div 512 * 512, At div 512 * 512 + 512, R.From)
            else
            begin
              D := B;
              UniqueString(D);
              D[At + 1] := Chr(Ord(D[At + 1]) xor $55);
            end;
            PutBytes(P + '-c.mvf', D);
            What := HowName[How] + ' ' + IntToStr(Sz) + ', then ' + AfName[Af] + ', damage at ' + IntToStr(At);
            S := TMvStore.Create;
            { (damage that reaches into what was written last leaves nothing after it to tell by) }
            if not (Odd(K) and (At div 512 * 512 + 512 > R.UpTo)) then
            begin
              CheckSt(S.Open(P + '-c.mvf'), MV_CORRUPT, What);
              Check(ReadWhole(P + '-c.mvf') = D, What + ': left as it is');
            end;
            S.Free;
          end;
        end;
  FreeAndNil(RunGroup);
end;

{ Random writes, deletes, groups, flushes, closes and kills on one file, with power cuts among
  them: each sector is then as it was at the last flush or as it is now, by chance.  After each
  the file must open and hold exactly the operations whole up to the first harmed byte, and never
  fewer than were flushed.  After a clean close, a byte changed anywhere before the last entry must
  be refused. }
procedure TestPowerModel(const Dir: string; Seed, Rounds: LongInt);
type
  TOp = record
    Till: Int64;                                 { the log's end after it }
    Keys, Vals: TStringArray;                    { #0: a delete }
  end;
var
  Ops: array of TOp;
  NOps: LongInt;
  S: TMvStore;
  Path, OnDisk, Now_: string;
  Killed: Boolean;                               { opened after a kill, nothing written since }
  Deferring: Boolean;

  function Image: string;
  begin
    Result := Copy(ReadWhole(Path), 1, S.SizeOnDisk);
  end;

  procedure NewStore;
  begin
    S := TMvStore.Create;
    if Deferring then S.Group := RunGroup;
  end;

  { one put or delete; into Op }
  procedure One(var Op: TOp);
  var
    K, V: string;
    N: LongInt;
  begin
    K := 'k' + IntToStr(Random(25));
    if (Random(5) = 0) and S.Has(K) then
    begin
      V := #0;
      S.Del(K);
    end
    else
    begin
      case Random(6) of
        0: V := '';
        1: V := Rep('v', Random(3000));
        2: V := Rep('v', 440 + Random(60));
      else V := Rep('v', Random(120));
      end;
      V := V + IntToStr(Random(1000000));
      S.Put(K, V);
    end;
    N := Length(Op.Keys);
    SetLength(Op.Keys, N + 1);
    SetLength(Op.Vals, N + 1);
    Op.Keys[N] := K;
    Op.Vals[N] := V;
  end;

  procedure Add(const Op: TOp);
  begin
    if NOps >= Length(Ops) then SetLength(Ops, NOps * 2 + 64);
    Ops[NOps] := Op;
    Ops[NOps].Till := S.SizeOnDisk;
    Inc(NOps);
  end;

  { the store holds what the operations ending at or before Whole made, and no others }
  procedure Verify(Whole: Int64; const What: string);
  var
    I, J, K, Count_: LongInt;
    Want: array[0..24] of string;
    V: string;
    Good: Boolean;
  begin
    while (NOps > 0) and (Ops[NOps - 1].Till > Whole) do Dec(NOps);
    for K := 0 to 24 do Want[K] := #0;
    for I := 0 to NOps - 1 do
      for J := 0 to High(Ops[I].Keys) do
        Want[StrToInt(Copy(Ops[I].Keys[J], 2, 9))] := Ops[I].Vals[J];
    Good := True;
    Count_ := 0;
    for K := 0 to 24 do
    begin
      V := #0;
      if S.Get('k' + IntToStr(K), V) <> MV_OK then V := #0;
      if V <> #0 then Inc(Count_);
      if V <> Want[K] then Good := False;
    end;
    Check(Good and (S.Count = Count_), What);
  end;

var
  R, I, Sec, St: LongInt;
  Op: TOp;
  Was, H, Durable, Before: Int64;
  Tag, D: string;
  F: TMvStore;
begin
  RandSeed := Seed;
  Path := Dir + '/m' + IntToStr(Seed) + '.mvf';
  Ops := nil;
  NOps := 0;
  Killed := False;
  Deferring := True;
  NewStore;
  CheckSt(S.Open(Path), MV_OK, 'the model''s file');
  OnDisk := '';
  Durable := 0;
  Before := 0;
  for R := 1 to Rounds do
  begin
    Tag := 'model ' + IntToStr(Seed) + '/' + IntToStr(R) + ': ';
    I := Random(100);
    Op := Default(TOp);
    if (I < 75) and Killed then
    begin
      { the first write after a kill flushes what was there }
      OnDisk := Image;
      Durable := Length(OnDisk);
      Killed := False;
    end;
    if I < 75 then Before := S.SizeOnDisk;
    if I < 60 then
    begin
      One(Op);
      Add(Op);
    end
    else if I < 75 then
    begin
      S.BeginGroup;
      for St := 0 to Random(12) do One(Op);
      if Random(8) = 0 then
      begin
        { killed in the middle of it }
        S.Group := nil;
        D := ReadWhole(Path);
        S.Failed := True;
        S.Free;
        PutBytes(Path, D);
        NewStore;
        CheckSt(S.Open(Path), MV_OK, Tag + 'opens after a kill in a group');
        Verify(Before, Tag + 'without the group');
        OnDisk := Image;                         { (cutting it off flushed the file) }
        Durable := Length(OnDisk);
        Continue;
      end;
      S.EndGroup;
      Add(Op);
    end
    else if I < 85 then
    begin
      if not Killed then
      begin
        S.SyncNow;
        OnDisk := Image;
        Durable := Length(OnDisk);
      end;
    end
    else if I < 88 then
    begin
      Deferring := not Deferring;
      if Deferring then S.Group := RunGroup else S.Group := nil;
    end
    else if I < 91 then
    begin
      { killed: what was written stays, flushed or not }
      D := ReadWhole(Path);
      S.Group := nil;
      S.Failed := True;                          { (so that closing neither flushes nor marks) }
      S.Free;
      PutBytes(Path, D);
      NewStore;
      CheckSt(S.Open(Path), MV_OK, Tag + 'opens after a kill');
      Verify(MaxInt, Tag + 'with everything');
      Killed := True;
      Continue;
    end
    else if I < 95 then
    begin
      { a clean close; then damage anywhere before the last entry is refused }
      Was := S.SizeOnDisk;
      S.Close;
      D := ReadWhole(Path);
      CheckSt(S.Open(Path), MV_OK, Tag + 'opens after a close');
      if S.SizeOnDisk > Was then Before := Was;
      Verify(MaxInt, Tag + 'with everything');
      OnDisk := Image;
      Durable := Length(OnDisk);
      Killed := False;
      if Before > 0 then
      begin
        H := Random(Before);
        D[H + 1] := Chr(Ord(D[H + 1]) xor (1 + Random(255)));
        PutBytes(Path + '.bad', D);
        F := TMvStore.Create;
        CheckSt(F.Open(Path + '.bad'), MV_CORRUPT, Tag + 'damage at ' + IntToStr(H) + ' of ' + IntToStr(Was));
        F.Free;
      end;
      Continue;
    end
    else
    begin
      { a power cut }
      Now_ := Image;
      D := OnDisk + StringOfChar(#0, Length(Now_) - Length(OnDisk));
      St := 1 + Random(9);
      if Random(2) = 0 then I := 512 else I := 4096;
      for Sec := 0 to (Length(Now_) - 1) div I do
        if Random(10) < St then
          Move(Now_[Int64(Sec) * I + 1], D[Int64(Sec) * I + 1],
               LongInt(Min_(I, Length(Now_) - Int64(Sec) * I)));
      H := 0;
      while (H < Length(D)) and (D[H + 1] = Now_[H + 1]) do Inc(H);
      if H = Length(D) then H := MaxInt;
      S.Group := nil;
      S.Failed := True;
      S.Free;
      PutBytes(Path, D);
      NewStore;
      St := S.Open(Path);
      if St <> MV_OK then
      begin
        Check(False, Tag + 'after a power cut: ' + S.LastMsg);
        Break;
      end;
      Check(S.SizeOnDisk >= Durable, Tag + 'nothing flushed is lost');
      Verify(H, Tag + 'a power cut at ' + IntToStr(H));
      OnDisk := Image;                           { (what was read after a power cut is on the disk) }
      Durable := Length(OnDisk);
      Killed := False;
      Before := 0;
      Continue;
    end;
    if S.Group = nil then
    begin
      if I < 75 then begin OnDisk := Image; Durable := Length(OnDisk); end;
    end;
    { a new file before it would compact }
    if S.SizeOnDisk > 600000 then
    begin
      S.Free;
      DeleteFile(Path);
      DeleteFile(Path + '.bad');
      NOps := 0;
      NewStore;
      S.Open(Path);
      OnDisk := '';
      Durable := 0;
      Before := 0;
      Killed := False;
    end;
  end;
  S.Free;
end;

{ A store opened after a kill flushes what it found before it writes on top of it; one whose .mvx
  covers the log knows it is on the disk. }
procedure TestFirstWrite(const Dir: string);
var
  S: TMvStore;
  D: string;
  Was: Int64;
begin
  fpMkdir(Dir, &700);
  RunGroup := TSyncGroup.Create;
  S := TMvStore.Create;
  S.Open(Dir + '/A.mvf');
  S.Put('1', 'one');
  D := ReadWhole(Dir + '/A.mvf');
  S.Free;
  PutBytes(Dir + '/B.mvf', D);
  S := TMvStore.Create;
  S.UseSnapshot := True;
  S.Open(Dir + '/B.mvf');
  S.Group := RunGroup;
  Was := FlushCount;
  S.Put('2', 'two');
  CheckNum(FlushCount - Was, 1, 'the first write after an open flushes what was there');
  S.Put('3', 'three');
  CheckNum(FlushCount - Was, 1, 'and the next does not');
  S.SaveSnapshot('');
  S.Close;
  S.Open(Dir + '/B.mvf');
  S.Group := RunGroup;
  Was := FlushCount;
  S.Put('4', 'four');
  CheckNum(FlushCount - Was, 0, 'nor the first one after a clean close');
  S.Free;
  FreeAndNil(RunGroup);
end;

{ ---- the journal and its files }

{ the entry of a journal: a write }
function JPut(const F, Id, Rec: string): string;
begin
  Result := #1 + MkL(Length(F)) + F + MkL(Length(Id)) + Id + MkL(Length(Rec)) + Rec;
end;

function Journal(N: LongInt; const Entries: string): string;
var
  B: string;
begin
  B := MkL(N) + Entries;
  Result := 'MVJ1' + MkL(Length(B)) + MkL(LongInt(Crc32(0, PByte(B), Length(B)))) + B;
end;

var
  Noted: string;

procedure TakeNote(const S: string);
begin
  Noted := Noted + S;
end;

{ A power cut in the middle of a commit over two files: the journal is on the disk, and any part
  of what was written to the files.  Opening the folder finishes the commit. }
procedure TestJournalTorn(const Dir: string);
var
  E: TEngine;
  J, V, A, B: string;
  I, U, K, Gone: LongInt;
  FromA, FromB, Was: Int64;
begin
  Gone := 0;
  E := OpenEngine(Dir);
  E.CreateFile('A');
  E.CreateFile('B');
  for I := 1 to 5 do
  begin
    E.Write(1, 'A', 'old' + IntToStr(I), 'kept', False);
    E.Write(1, 'B', 'old' + IntToStr(I), 'kept', False);
  end;
  FromA := 0;
  FromB := 0;
  E.Close;
  { (as a kill would leave them: no .mvx) }
  DeleteFile(Dir + '/A.mvx');
  DeleteFile(Dir + '/B.mvx');
  E.Open(Dir);
  E.Read(1, 'A', 'old1', V);
  E.FileInfo('A', V);
  FromA := StrToInt64(Extract(V, 2));
  E.Read(1, 'B', 'old1', V);
  E.FileInfo('B', V);
  FromB := StrToInt64(Extract(V, 2));
  E.BeginTxn(1);
  J := '';
  for I := 1 to 60 do
  begin
    E.Write(1, 'A', 'n' + IntToStr(I), Rep('a', 100 + I), False);
    E.Write(1, 'B', 'n' + IntToStr(I), Rep('b', 100 + I), False);
    J := J + JPut('A', 'n' + IntToStr(I), Rep('a', 100 + I)) + JPut('B', 'n' + IntToStr(I), Rep('b', 100 + I));
  end;
  CheckSt(E.CommitTxn(1), MV_OK, 'a commit over two files');
  J := Journal(120, J);
  A := ReadWhole(Dir + '/A.mvf');
  B := ReadWhole(Dir + '/B.mvf');
  E.Close;
  for K := 1 to 12 do
  begin
    if Odd(K) then U := 4096 else U := 512;
    DeleteFile(Dir + '/A.mvx');
    DeleteFile(Dir + '/B.mvx');
    PutBytes(Dir + '/A.mvf', Holed(A, FromA div U * U + (K mod 2) * U, (FromA div U + 1 + K mod 2) * U, FromA));
    PutBytes(Dir + '/B.mvf', Holed(B, FromB div U * U + ((K div 2) mod 2) * U, (FromB div U + 1 + (K div 2) mod 2) * U, FromB));
    PutBytes(Dir + '/_journal.mvj', J);
    Noted := '';
    E.OnNote := @TakeNote;
    Was := FlushCount;
    CheckSt(E.Open(Dir), MV_OK, 'open after a power cut in a commit: ' + E.LastMsg);
    { each file: the cut, what the first write finds, the end }
    Check(FlushCount - Was <= 6, 'a journal of 120 writes is stored with a few flushes, not ' + IntToStr(FlushCount - Was));
    Check(not PathExists(Dir + '/_journal.mvj'), 'the journal is done');
    Check((Pos('A.mvf', Noted) > 0) and (Pos('B.mvf', Noted) > 0), 'and what was cut off is told');
    for I := 1 to 60 do
    begin
      E.Read(1, 'A', 'n' + IntToStr(I), V);
      Check(V = Rep('a', 100 + I), 'its write to A');
      E.Read(1, 'B', 'n' + IntToStr(I), V);
      Check(V = Rep('b', 100 + I), 'its write to B');
    end;
    CheckSt(E.Read(1, 'A', 'old5', V), MV_OK, 'and what was there before');
    E.Close;
  end;
  { a flush that fails at the end: the journal is kept, and the next open finishes it }
  PutBytes(Dir + '/_journal.mvj', J);
  Was := FlushCount;
  E.Open(Dir);
  E.Close;
  K := FlushCount - Was;
  PutBytes(Dir + '/_journal.mvj', J);
  for I := 1 to K do
  begin
    FailFlush := I;
    if E.Open(Dir) = MV_OK then
    begin
      FailFlush := 0;
      E.Close;
      Break;
    end;
    FailFlush := 0;
    if not PathExists(Dir + '/_journal.mvj') then
    begin
      { only the last, the folder's, comes after the journal: everything must be stored }
      CheckSt(E.Open(Dir), MV_OK, 'open when the journal is gone');
      CheckSt(E.Read(1, 'A', 'n60', V), MV_OK, 'its last write to A');
      CheckSt(E.Read(1, 'B', 'n60', V), MV_OK, 'its last write to B');
      E.Close;
      Inc(Gone);
      PutBytes(Dir + '/_journal.mvj', J);
    end;
  end;
  Check(I > 3, 'a flush made to fail stops the open');
  CheckNum(Gone, 1, 'the journal is kept until all is stored: gone after a failure');
  { real damage is still refused, and the journal kept }
  DeleteFile(Dir + '/A.mvx');
  A := ReadWhole(Dir + '/A.mvf');
  A[60] := Chr(Ord(A[60]) xor 1);
  PutBytes(Dir + '/A.mvf', A);
  PutBytes(Dir + '/_journal.mvj', J);
  CheckSt(E.Open(Dir), MV_CORRUPT, 'a journal over a damaged file');
  Check(PathExists(Dir + '/_journal.mvj'), 'is kept');
  E.Free;
end;

{ ---- checking a folder, and backups that check }

{ Every file of a folder, its name, size and bytes: to see that nothing changed }
function FolderBytes(const Dir: string): string;
var
  R: TSearchRec;
  L: TStringList;
begin
  L := TStringList.Create;
  if FindFirst(Dir + '/*', faAnyFile, R) = 0 then
  repeat
    if (R.Attr and faDirectory) = 0 then
      L.Add(R.Name + ' ' + IntToStr(R.Size) + ' ' + DateTimeToStr(R.TimeStamp) + ' ' + IntToStr(Crc32(0, PByte(ReadWhole(Dir + '/' + R.Name)), R.Size)));
  until FindNext(R) <> 0;
  FindClose(R);
  L.Sort;
  Result := L.Text;
  L.Free;
end;

procedure CheckIs(const Dir: string; Want: LongInt; const Says, What: string);
var
  Was: string;
  Got: LongInt;
begin
  Was := FolderBytes(Dir);
  Noted := '';
  Got := CheckFolder(Dir, @TakeNote);
  Check(Got = Want, What + ': check answers ' + IntToStr(Got) + ', want ' + IntToStr(Want) + ' (' + Noted + ')');
  Check(Pos(Says, Noted) > 0, What + ': says "' + Says + '": ' + Noted);
  Check(FolderBytes(Dir) = Was, What + ': nothing is changed');
end;

procedure TestCheck(const Dir: string);
var
  E: TEngine;
  A, B, L: string;
  I, N: LongInt;
begin
  E := OpenEngine(Dir + '/db');
  E.CreateFile('A');
  E.CreateFile('B');
  E.CreateFile('GONE');
  for I := 1 to 400 do E.Write(1, 'A', IntToStr(I), Rep('a', (I * 97) mod 700), False);
  E.Write(1, 'A', 'large', Rep('l', 9 * 1024 * 1024), False);
  E.BeginTxn(1);
  for I := 1 to 50 do E.Write(1, 'B', IntToStr(I), 'b', False);
  E.CommitTxn(1);
  E.DeleteFile('GONE');
  CheckIs(Dir + '/db', 2, 'open in another program', 'a folder in use');
  CheckSt(E.Backup(Dir + '/bk'), MV_OK, 'a backup ' + E.LastMsg);
  E.Close;
  CheckIs(Dir + '/db', 0, 'A: whole', 'a folder closed');
  CheckIs(Dir + '/bk', 0, 'every file is as', 'its backup');
  CheckIs(Dir + '/nothing', 2, 'no folder', 'no folder');
  { copies of the backup that are not whole }
  A := ReadWhole(Dir + '/bk/A.mvf');
  B := ReadWhole(Dir + '/bk/B.mvf');
  PutBytes(Dir + '/bk/A.mvf', Copy(A, 1, Length(A) div 2));
  CheckIs(Dir + '/bk', 1, 'A.mvf: DAMAGED: not as it was backed up', 'half a file');
  I := 1;
  while CvL(A, I + 5) + CvL(A, I + 9) + 17 + I < 5000 do I := I + 17 + CvL(A, I + 5) + CvL(A, I + 9);
  PutBytes(Dir + '/bk/A.mvf', Copy(A, 1, I - 1));
  CheckIs(Dir + '/bk', 1, 'A.mvf: DAMAGED: not as it was backed up', 'a file cut between two entries');
  PutBytes(Dir + '/bk/A.mvf', A);
  L := ReadWhole(Dir + '/bk/' + BACKUP_LIST);
  PutBytes(Dir + '/bk/' + BACKUP_LIST, Copy(L, 1, Length(L) - 9));
  CheckIs(Dir + '/bk', 1, 'not a whole list', 'half a list');
  PutBytes(Dir + '/bk/' + BACKUP_LIST, L);
  for N := 1 to 12 do
  begin
    I := (Length(A) div 13) * N;
    L := A;
    L[I] := Chr(Ord(L[I]) xor 64);
    PutBytes(Dir + '/bk/A.mvf', L);
    CheckIs(Dir + '/bk', 1, 'A: ', 'a byte changed at ' + IntToStr(I));
  end;
  PutBytes(Dir + '/bk/A.mvf', A);
  DeleteFile(Dir + '/bk/B.mvf');
  CheckIs(Dir + '/bk', 1, 'B.mvf is missing', 'a file missing');
  PutBytes(Dir + '/bk/B.mvf', B);
  { opened and written to, the list means nothing }
  E.Open(Dir + '/bk');
  E.Write(1, 'B', 'new', 'x', False);
  E.Close;
  CheckIs(Dir + '/bk', 0, 'B: whole', 'a backup opened since');
  { a crash: the end of a file is not whole }
  DeleteFile(Dir + '/db/B.mvx');
  B := ReadWhole(Dir + '/db/B.mvf');
  while B[Length(B)] = #0 do SetLength(B, Length(B) - 1);
  PutBytes(Dir + '/db/B.mvf', B + 'MVR1'#1'half');
  CheckIs(Dir + '/db', 3, 'B: not whole at its end', 'a write cut short');
  E.Open(Dir + '/db');
  CheckSt(E.Backup(Dir + '/bk2'), MV_OK, 'a backup of a folder with it');
  CheckIs(Dir + '/bk2', 0, 'every file is as', 'which is whole');
  { damage: the backup is refused and leaves nothing }
  E.Close;
  A := ReadWhole(Dir + '/db/A.mvf');
  A[20000] := Chr(Ord(A[20000]) xor 1);
  PutBytes(Dir + '/db/A.mvf', A);
  E.Open(Dir + '/db');
  CheckSt(E.Backup(Dir + '/bk3'), MV_CORRUPT, 'a backup of a damaged file not opened yet');
  Check(Pos('A is damaged at byte', E.LastMsg) > 0, 'says which: ' + E.LastMsg);
  Check(not PathExists(Dir + '/bk3') and not PathExists(Dir + '/bk3.partial'), 'and leaves no folder');
  E.Read(1, 'A', '400', L);                      { opened from its .mvx: the damage is not met }
  CheckSt(E.Backup(Dir + '/bk3'), MV_CORRUPT, 'nor of one that is open');
  { damage in the last entry, under an .mvx: flushed data, not a write cut short }
  E.DeleteFile('A');
  E.Close;
  E.Open(Dir + '/db');
  E.CreateFile('C');
  E.Write(1, 'C', '1', 'one', False);
  E.Write(1, 'C', '2', 'two', False);
  E.Close;
  A := ReadWhole(Dir + '/db/C.mvf');
  I := Pos('two', A);
  A[I] := 'T';
  PutBytes(Dir + '/db/C.mvf', A);
  CheckIs(Dir + '/db', 1, 'C: DAMAGED', 'damage in the last entry of a file closed cleanly');
  E.Open(Dir + '/db');
  CheckSt(E.Backup(Dir + '/bk4'), MV_CORRUPT, 'and no backup of it');
  CheckSt(E.Read(1, 'C', '1', L), MV_CORRUPT, 'nor does it open');
  Check(Pos('when the file was last closed', E.LastMsg) > 0, 'and says why: ' + E.LastMsg);
  Check(ReadWhole(Dir + '/db/C.mvf') = A, 'and it is left as it is');
  E.Free;
end;

{ ---- flushes counted, and flushes made to fail }

procedure TestFlushCount(const Dir: string);
var
  E: TEngine;
  M: string;
  Was: Int64;
  I: LongInt;

  procedure Took(Want: LongInt; const What: string);
  begin
    CheckNum(FlushCount - Was, Want, 'flushes: ' + What);
    Was := FlushCount;
  end;

begin
  E := OpenEngine(Dir);
  E.CreateFile('A');
  E.CreateFile('B');
  E.Write(1, 'A', '0', 'x', False);
  E.Write(1, 'B', '0', 'x', False);
  Was := FlushCount;
  E.Write(1, 'A', '1', 'x', False);
  Took(1, 'a write');
  E.Read(1, 'A', '1', M);
  Took(0, 'a read');
  E.BeginTxn(1);
  for I := 1 to 50 do E.Write(1, 'A', IntToStr(I), 'y', False);
  Took(0, 'a transaction''s writes');
  E.CommitTxn(1);
  Took(1, 'a commit of 50 writes to one file');
  E.BeginTxn(1);
  for I := 1 to 50 do E.Write(1, FileFor(I), IntToStr(I), 'z', False);
  E.CommitTxn(1);
  Took(5, 'a commit over two files: the journal, its name, the files, its end');
  E.GroupCommit := True;
  for I := 1 to 50 do E.Write(1, FileFor(I), IntToStr(I), 'w', False);
  Took(0, 'group commit: 50 writes not answered yet');
  CheckSt(E.WaitDurable(E.DurableTicket, M), MV_OK, 'wait');
  Took(2, 'group commit: one for each file, however many writes');
  CheckSt(E.WaitDurable(E.DurableTicket, M), MV_OK, 'wait again');
  Took(0, 'and none when nothing was written');
  E.Close;
  E.GroupCommit := False;
  E.SyncWrites := False;
  E.Open(Dir);
  E.Read(1, 'A', '1', M);
  Was := FlushCount;
  for I := 1 to 50 do E.Write(1, 'A', IntToStr(I), 'v', False);
  Took(0, '--no-sync');
  E.Free;
end;

{ A flush that fails: the write is refused and does not come back, nothing more is written, and
  opening the folder again goes on from what was flushed. }
procedure TestFlushFails(const Dir: string);
var
  E: TEngine;
  S: TMvStore;
  V, M: string;
  I, N, St, Tried: LongInt;
  Both: Boolean;
begin
  { one write }
  E := OpenEngine(Dir + '/one');
  E.CreateFile('A');
  E.Write(1, 'A', '1', 'old', False);
  FailFlush := 1;
  CheckSt(E.Write(1, 'A', '1', 'new', False), MV_IO, 'a write whose flush fails');
  CheckNum(FailFlush, 0, 'it was the one that failed');
  CheckSt(E.Read(1, 'A', '1', V), MV_OK, 'reading goes on');
  Check(V = 'old', 'with the record as it was');
  CheckSt(E.Write(1, 'A', '2', 'x', False), MV_IO, 'the next write is refused');
  E.Close;
  E.Open(Dir + '/one');
  E.Read(1, 'A', '1', V);
  Check(V = 'old', 'the refused write does not come back');
  CheckSt(E.Read(1, 'A', '2', V), MV_NOT_FOUND, 'nor the one after it');
  CheckSt(E.Write(1, 'A', '2', 'x', False), MV_OK, 'and writing goes on');
  E.Free;
  { group commit }
  E := OpenEngine(Dir + '/group');
  E.CreateFile('A');
  E.Write(1, 'A', '1', 'old', False);
  E.GroupCommit := True;
  CheckSt(E.Write(1, 'A', '1', 'new', False), MV_OK, 'a deferred write');
  E.Write(1, 'A', '2', 'new', False);
  FailFlush := 1;
  CheckSt(E.WaitDurable(E.DurableTicket, M), MV_IO, 'whose flush fails is not acknowledged');
  Check(E.Failed, 'and the engine stops');
  Check(Pos('must be opened again', M) > 0, 'saying so: ' + M);
  E.Close;
  E.Open(Dir + '/group');
  E.Read(1, 'A', '1', V);
  Check(V = 'old', 'neither write comes back');
  CheckSt(E.Read(1, 'A', '2', V), MV_NOT_FOUND, 'neither of them');
  E.Free;
  { a commit to one file }
  E := OpenEngine(Dir + '/txn');
  E.CreateFile('A');
  E.Write(1, 'A', '1', 'old', False);
  E.BeginTxn(1);
  E.Write(1, 'A', '1', 'new', False);
  E.Write(1, 'A', '2', 'new', False);
  FailFlush := 1;
  CheckSt(E.CommitTxn(1), MV_IO, 'a commit whose flush fails');
  Check(E.Failed, 'the engine stops');
  E.Close;
  E.Open(Dir + '/txn');
  E.Read(1, 'A', '1', V);
  Check(V = 'old', 'the refused commit does not come back');
  CheckSt(E.Read(1, 'A', '2', V), MV_NOT_FOUND, 'no part of it');
  E.Free;
  { a commit over two files, each of its flushes failing in turn: all of it or nothing }
  E := OpenEngine(Dir + '/two');
  E.CreateFile('A');
  E.CreateFile('B');
  E.Write(1, 'A', '0', 'x', False);
  E.Write(1, 'B', '0', 'x', False);
  Tried := 0;
  for I := 1 to 6 do
  begin
    E.BeginTxn(1);
    for N := 1 to 20 do E.Write(1, FileFor(N), IntToStr(N), 'round ' + IntToStr(I), False);
    FailFlush := I;
    St := E.CommitTxn(1);
    if FailFlush = 0 then
    begin
      Inc(Tried);
      CheckSt(St, MV_IO, 'a commit whose flush ' + IntToStr(I) + ' fails');
    end
    else
      CheckSt(St, MV_OK, 'a commit whose flushes are all made');
    FailFlush := 0;
    E.Close;
    CheckSt(E.Open(Dir + '/two'), MV_OK, 'open after it');
    N := 0;
    Both := True;
    while N < 20 do
    begin
      Inc(N);
      V := '';
      E.Read(1, FileFor(N), IntToStr(N), V);
      if N = 1 then M := V else if V <> M then Both := False;
    end;
    Check(Both, 'all of the commit or nothing, when flush ' + IntToStr(I) + ' fails');
    { (what was flushed before the first of them) }
    CheckSt(E.Write(1, 'A', '0', 'x', False), MV_OK, 'and writing goes on');
    CheckSt(E.Write(1, 'B', '0', 'x', False), MV_OK, 'in both');
  end;
  CheckNum(Tried, 5, 'every flush of the commit was made to fail');
  E.Free;
  { a compaction }
  fpMkdir(Dir + '/compact', &700);
  MakeHalfDead(Dir + '/compact/F.mvf');
  S := TMvStore.Create;
  FailFlush := 1;
  CheckSt(S.Open(Dir + '/compact/F.mvf'), MV_OK, 'an open whose compaction cannot be flushed');
  CheckNum(FailFlush, 0, 'it was tried');
  Check(S.LiveSize * 2 < S.SizeOnDisk, 'the file is as it was');
  CheckSt(S.Put('w', 'x'), MV_OK, 'and takes writes');
  { the new file is in place, its name perhaps not: what is written now could be lost with it }
  FailFlush := 2;
  CheckSt(S.Compact, MV_IO, 'a compaction whose swap cannot be flushed');
  CheckNum(FailFlush, 0, 'it was that one');
  CheckSt(S.Get('w', V), MV_OK, 'reading goes on');
  CheckSt(S.Put('w', 'y'), MV_IO, 'writing does not');
  S.Close;
  CheckSt(S.Open(Dir + '/compact/F.mvf'), MV_OK, 'until it is opened again');
  CheckSt(S.Put('w', 'y'), MV_OK, 'then it does');
  S.Free;
end;

{ No marks where there is nothing to say: writes flushed one by one, or by one client of a server. }
procedure TestNoMarks(const Dir: string);
var
  S: TMvStore;
  I: LongInt;
begin
  fpMkdir(Dir, &700);
  RunGroup := TSyncGroup.Create;
  S := TMvStore.Create;
  S.Open(Dir + '/A.mvf');
  for I := 1 to 50 do S.Put('k' + IntToStr(I), 'v');
  S.Group := RunGroup;
  for I := 1 to 50 do
  begin
    S.Put('d' + IntToStr(I), 'v');
    S.SyncNow;
  end;
  Check(Pos(#1'mark', ReadWhole(Dir + '/A.mvf')) = 0, 'no marks when each write is flushed before the next');
  CheckNum(S.LiveSize, S.SizeOnDisk, 'so all of the log is live');
  S.Free;
  Check(Pos(#1'mark', ReadWhole(Dir + '/A.mvf')) = 0, 'nor at the close');
  FreeAndNil(RunGroup);
end;

procedure TestTornRun(const Dir: string);
const
  SIZES: array[0..3] of LongInt = (20, 300, 480, 5000);
  UNITS: array[0..1] of LongInt = (4096, 512);
var
  How: THow;
  Sz, U, K, I, Step, First: LongInt;
  S: TMvStore;
  R: TRun;
  P, H, What: string;
  At: Int64;
begin
  fpMkdir(Dir, &700);
  RunGroup := TSyncGroup.Create;
  RandSeed := 7;
  for How := Low(THow) to High(THow) do
    for Sz in SIZES do
    begin
      P := Dir + '/' + StringReplace(HowName[How], ' ', '-', []) + IntToStr(Sz);
      S := TMvStore.Create;
      if Sz >= 5000 then K := 12 else K := 70;
      StartRun(S, P + '.mvf', How, K, Sz, R);
      { nothing lost }
      OpensAsPrefix(P + '-c.mvf', R.Bytes, R, How, R.UpTo, HowName[How] + ' ' + IntToStr(Sz) + ', whole');
      for U in UNITS do
      begin
        { one sector or page missing }
        Step := ((R.UpTo - R.From) div U) div 40 + 1;
        K := R.From div U;
        while Int64(K) * U < R.UpTo do
        begin
          What := HowName[How] + ' ' + IntToStr(Sz) + ', a hole of ' + IntToStr(U) + ' at ' + IntToStr(Int64(K) * U);
          At := Int64(K) * U;
          if At < R.From then At := R.From;
          OpensAsPrefix(P + '-c.mvf', Holed(R.Bytes, At, Int64(K + 1) * U, R.From), R, How, At, What);
          K := K + Step;
        end;
        { several missing }
        for I := 1 to 12 do
        begin
          H := R.Bytes;
          First := -1;
          for K := R.From div U to (R.UpTo - 1) div U do
            if Random(3) = 0 then
            begin
              if First < 0 then First := K;
              H := Holed(H, Int64(K) * U, Int64(K + 1) * U, R.From);
            end;
          if First < 0 then Continue;
          At := Int64(First) * U;
          if At < R.From then At := R.From;
          OpensAsPrefix(P + '-c.mvf', H, R, How, At, HowName[How] + ' ' + IntToStr(Sz) + ', holes of ' + IntToStr(U));
        end;
      end;
      { cut short }
      for I := 1 to 12 do
      begin
        At := R.From + Random(R.UpTo - R.From);
        OpensAsPrefix(P + '-c.mvf', Copy(R.Bytes, 1, At), R, How, At, HowName[How] + ' ' + IntToStr(Sz) + ', cut at ' + IntToStr(At));
      end;
      S.Free;
    end;
  FreeAndNil(RunGroup);
end;

{ ---- reads, questions about files and cuts that fail: an error is never taken for "not there" }

type
  TFolder = record                               { a folder's files, kept to be put back }
    Names, Bytes: array of string;
  end;

function KeepFolder(const Dir: string): TFolder;
var
  R: TSearchRec;
  N: LongInt;
begin
  Result.Names := nil;
  Result.Bytes := nil;
  N := 0;
  if FindFirst(Dir + '/*', faAnyFile, R) = 0 then
  repeat
    if (R.Attr and faDirectory) <> 0 then Continue;
    SetLength(Result.Names, N + 1);
    SetLength(Result.Bytes, N + 1);
    Result.Names[N] := R.Name;
    Result.Bytes[N] := ReadWhole(Dir + '/' + R.Name);
    Inc(N);
  until FindNext(R) <> 0;
  FindClose(R);
end;

procedure PutFolder(const Dir: string; const F: TFolder);
var
  I: LongInt;
begin
  RemoveDirAll(Dir);
  fpMkdir(Dir, &700);
  for I := 0 to High(F.Names) do PutBytes(Dir + '/' + F.Names[I], F.Bytes[I]);
end;

{ All a folder holds, as one string: each file's records, dictionary and what its index answers.
  St: the first status that is not MV_OK (or that a record or a file is not there). }
function Holds(E: TEngine; out St: LongInt): string;
var
  Files, Ids, V, F: string;
  I, K, S: LongInt;

  procedure Note_(Got: LongInt);
  begin
    if (St = MV_OK) and (Got <> MV_OK) and (Got <> MV_NOT_FOUND) then St := Got;
  end;

begin
  St := MV_OK;
  Files := '';
  Note_(E.ListFiles(Files));
  Result := Files;
  for I := 1 to DCount(Files, FM) do
  begin
    F := Extract(Files, I);
    Ids := '';
    S := E.SelectIds(F, Ids);
    Note_(S);
    if S <> MV_OK then Continue;
    for K := 1 to DCount(Ids, FM) do
    begin
      Note_(E.Read(1, F, Extract(Ids, K), V));
      Result := Result + #10 + F + ' ' + Extract(Ids, K) + '=' + V;
    end;
    V := '';
    Note_(E.ListFields(F, V));
    Result := Result + #10 + F + ' fields ' + V;
    if F = 'A' then
      for K := 0 to 3 do
      begin
        V := '';
        Note_(E.Find(F, 1, 'c' + IntToStr(K), V));
        Result := Result + #10 + F + ' c' + IntToStr(K) + ': ' + V;
      end;
  end;
end;

type
  TFault = (ftRead, ftStat);

procedure SetFault(Kind: TFault; N: LongInt);
begin
  if Kind = ftRead then FailRead := N else FailStat := N;
end;

function FaultLeft(Kind: TFault): LongInt;
begin
  if Kind = ftRead then Result := FailRead else Result := FailStat;
  FailRead := 0;
  FailStat := 0;
end;

{ Opens the folder Was and reads all of it, with the Nth read (or question about a file) failing,
  for every N there is.  Whatever that open did, opening it again must find all there is. }
procedure Sweep(const Dir: string; const Was: TFolder; Want: LongInt; const What: string);
const
  KINDS: array[TFault] of string = ('read', 'stat');
var
  E: TEngine;
  Right, Got, W: string;
  Kind: TFault;
  N, St, Op, Left, Lost: LongInt;
begin
  PutFolder(Dir, Was);
  E := TEngine.Create;
  Op := E.Open(Dir);
  CheckSt(Op, Want, What + ': open ' + E.LastMsg);
  Right := '';
  if Op = MV_OK then Right := Holds(E, St);
  E.Free;
  for Kind := Low(TFault) to High(TFault) do
  begin
    N := 0;
    Lost := 0;
    repeat
      Inc(N);
      PutFolder(Dir, Was);
      W := What + ', ' + KINDS[Kind] + ' ' + IntToStr(N) + ' failing: ';
      E := TEngine.Create;
      SetFault(Kind, N);
      Op := E.Open(Dir);
      St := Op;
      Got := '';
      if Op = MV_OK then Got := Holds(E, St);
      Left := FaultLeft(Kind);
      if (Op = MV_OK) and (St = MV_OK) then Check(Got = Right, W + 'answers as if nothing had failed');
      E.Free;                                    { (and saves the .mvx of what it could open) }
      E := TEngine.Create;
      Op := E.Open(Dir);
      Got := '';
      if Op = MV_OK then Got := Holds(E, St);
      if (Op <> Want) or (Got <> Right) then
      begin
        Inc(Lost);
        if Lost < 4 then Check(False, W + 'the next open ' + StatusText(Op) + ' has not all there was');
      end;
      E.Free;
    until (Left > 0) or (N > 400);
    Check(N > 3, What + ': there is a ' + KINDS[Kind] + ' to fail');
    Check(N <= 400, What + ': every ' + KINDS[Kind] + ' was made to fail');
    CheckNum(Lost, 0, What + ': opens that lost something');
  end;
end;

procedure TestReadFails(const Dir: string);
var
  E: TEngine;
  Was, Bad: TFolder;
  J, A, B, V, Stamp: string;
  I, K, AtA, AtB: LongInt;
begin
  E := OpenEngine(Dir + '/make');
  E.CreateFile('A');
  E.CreateFile('B');
  E.DefineField('A', 'CODE', 1, '', '', 'the code');
  E.CreateIndex('A', 1, '');
  for I := 1 to 12 do
  begin
    E.Write(1, 'A', IntToStr(I), 'c' + IntToStr(I mod 4), False);
    E.Write(1, 'B', IntToStr(I), Rep('b', 300 * I), False);
  end;
  E.Close;
  { changes after the .mvx: a kill, so the indexes saved are brought up to date at the open }
  A := ReadWhole(Dir + '/make/A.mvx');
  B := ReadWhole(Dir + '/make/B.mvx');
  E.Open(Dir + '/make');
  E.Write(1, 'A', '3', 'c0', False);
  E.Write(1, 'A', '20', 'c1', False);
  E.DeleteRecord(1, 'A', '5');
  E.Write(1, 'B', '2', 'changed', False);
  E.Close;
  PutBytes(Dir + '/make/A.mvx', A);
  PutBytes(Dir + '/make/B.mvx', B);
  Was := KeepFolder(Dir + '/make');
  Sweep(Dir + '/sweep', Was, MV_OK, 'after a kill');
  { a commit over both files of which A's half is stored and B's is not }
  J := '';
  E.Open(Dir + '/make');
  for I := 30 to 32 do
  begin
    E.Write(1, 'A', IntToStr(I), 'c' + IntToStr(I mod 4), False);
    J := J + JPut('A', IntToStr(I), 'c' + IntToStr(I mod 4)) + JPut('B', IntToStr(I), 'of the commit');
  end;
  E.Close;
  PutBytes(Dir + '/make/_journal.mvj', Journal(6, J));
  Was := KeepFolder(Dir + '/make');
  Sweep(Dir + '/sweep', Was, MV_OK, 'in a commit');
  E.Open(Dir + '/sweep');
  CheckSt(E.Read(1, 'B', '32', V), MV_OK, 'the commit is finished');
  E.Close;
  { a journal cut short is no error: removed, and the folder opens }
  PutFolder(Dir + '/torn', Was);
  PutBytes(Dir + '/torn/_journal.mvj', Copy(Journal(6, J), 1, 40));
  CheckIs(Dir + '/torn', 0, 'before it stored anything', 'a journal cut short');
  CheckSt(E.Open(Dir + '/torn'), MV_OK, 'a journal cut short does not keep the folder shut');
  Check(not PathExists(Dir + '/torn/_journal.mvj'), 'and is removed');
  E.Close;
  { the check tells the three apart }
  CheckIs(Dir + '/make', 0, 'the next open finishes it', 'a whole journal');
  DeleteFile(Dir + '/make/_journal.mvj');
  { a damaged entry, flushed, with good ones after it: refused, and never cut }
  Was := KeepFolder(Dir + '/make');
  AtA := -1;
  AtB := -1;
  for I := 0 to High(Was.Names) do
  begin
    if Was.Names[I] = 'A.mvf' then AtA := I;
    if Was.Names[I] = '_catalog.mvf' then AtB := I;
  end;
  for K := 0 to 1 do
  begin
    Bad.Names := Copy(Was.Names);
    Bad.Bytes := Copy(Was.Bytes);
    if K = 0 then I := AtB else I := AtA;
    A := Bad.Bytes[I];
    A[60] := Chr(Ord(A[60]) xor 1);
    Bad.Bytes[I] := A;
    { (A without its .mvx, so that its log is read) }
    if K = 1 then
      for I := 0 to High(Bad.Names) do
        if Bad.Names[I] = 'A.mvx' then Bad.Names[I] := 'A.other';
    for I := 1 to 400 do
    begin
      PutFolder(Dir + '/bad', Bad);
      FailRead := I;
      if E.Open(Dir + '/bad') = MV_OK then E.Read(1, 'A', '1', V);
      E.Close;
      AtB := FailRead;
      FailRead := 0;
      if K = 0 then J := '_catalog.mvf' else J := 'A.mvf';
      if ReadWhole(Dir + '/bad/' + J) <> A then
      begin
        Check(False, 'a damaged ' + J + ' was cut when read ' + IntToStr(I) + ' failed');
        Break;
      end;
      if AtB > 0 then Break;
    end;
    Check((I > 3) and (I < 400), 'every read of a damaged file was made to fail');
  end;
  { the catalog's records: a change to one that cannot be read is refused, and loses nothing }
  PutFolder(Dir + '/cat', Was);
  E.Open(Dir + '/cat');
  E.Read(1, 'A', '1', V);
  FailRead := 1;
  CheckSt(E.DefineField('A', 'OTHER', 2, '', '', ''), MV_IO, 'a field defined when the catalog cannot be read');
  FailRead := 1;
  CheckSt(E.CreateIndex('A', 2, ''), MV_IO, 'an index made then');
  FailRead := 1;
  CheckSt(E.SetLimits('A', 0, 100), MV_IO, 'limits set then');
  E.NextSeq('S', V);
  FailRead := 1;
  CheckSt(E.NextSeq('S', V), MV_IO, 'a sequence asked then');
  CheckSt(E.NextSeq('S', V), MV_OK, 'and after');
  Check(V = '2', 'goes on: ' + V);
  { an index that cannot be built leaves nothing }
  FailRead := 3;
  CheckSt(E.CreateIndex('A', 2, ''), MV_IO, 'an index over a record that cannot be read');
  FailRead := 0;
  CheckSt(E.DeleteIndex('A', 2), MV_NO_INDEX, 'is not there');
  E.ListFields('A', V);
  Check(V = 'CODE', 'the dictionary is as it was: ' + V);
  CheckSt(E.Find('A', 1, 'c1', V), MV_OK, 'and the index');
  { a record that cannot be read is not "no record" }
  FailRead := 1;
  CheckSt(E.WriteIf(1, 'A', '1', 'over it', '0'), MV_IO, 'a write for a new record');
  FailRead := 2;
  Check(E.ReadStamp(1, 'A', '1', V, Stamp) = MV_IO, 'a stamp that cannot be made');
  Check(Stamp <> '0', 'is not the one of no record');
  FailRead := 0;
  CheckSt(E.Read(1, 'A', '1', V), MV_OK, 'the record');
  Check(V = 'c1', 'is as it was');
  E.Free;
end;

{ A flush that fails: what was refused does not come back, whoever's flush it was }
procedure TestRefused(const Dir: string);
var
  E: TEngine;
  S: TMvStore;
  V, M, Big: string;
  T, UpTo: Int64;
  I: LongInt;
  Fd: cint;
  Group: TSyncGroup;
begin
  { session 1's write waits for its flush; session 2's commit over two files flushes the same file
    in place, and that fails }
  E := OpenEngine(Dir + '/two');
  E.CreateFile('A');
  E.CreateFile('B');
  E.Write(1, 'A', '1', 'old', False);
  E.Write(1, 'B', '1', 'old', False);
  E.GroupCommit := True;
  E.Write(1, 'A', '1', 'refused', False);
  T := E.DurableTicket;
  E.BeginTxn(2);
  E.Write(2, 'A', '2', 'new', False);
  E.Write(2, 'B', '2', 'new', False);
  FailFlush := 3;
  CheckSt(E.CommitTxn(2), MV_IO, 'a commit whose third flush, of A, fails');
  CheckNum(FailFlush, 0, 'it was made');
  CheckSt(E.WaitDurable(T, M), MV_IO, 'the write before it is refused too');
  E.Close;
  E.GroupCommit := False;
  CheckSt(E.Open(Dir + '/two'), MV_OK, 'open again');
  E.Read(1, 'A', '1', V);
  Check(V = 'old', 'the refused write does not come back: ' + V);
  CheckSt(E.Read(1, 'A', '2', V), MV_OK, 'the commit is finished from its journal');
  CheckSt(E.Read(1, 'B', '2', V), MV_OK, 'in both files');
  E.Free;
  { one round of flushes over two files of which one fails: everybody who waits is refused, and
    nothing of what they wrote comes back, in the other file either }
  for I := 1 to 2 do
  begin
    E := OpenEngine(Dir + '/round' + IntToStr(I));
    E.CreateFile('A');
    E.CreateFile('B');
    E.Write(1, 'A', '1', 'old', False);
    E.Write(1, 'B', '1', 'old', False);
    E.GroupCommit := True;
    E.BeginTxn(1);
    E.Write(1, 'B', '1', 'refused', False);
    E.Write(1, 'B', '2', 'refused', False);
    CheckSt(E.CommitTxn(1), MV_OK, 'a commit that waits for its flush');
    T := E.DurableTicket;
    E.Write(2, 'A', '1', 'refused', False);
    FailFlush := I;
    CheckSt(E.WaitDurable(T, M), MV_IO, 'its round fails at flush ' + IntToStr(I));
    CheckNum(FailFlush, 0, 'it was made');
    CheckSt(E.WaitDurable(E.DurableTicket, M), MV_IO, 'for the other too');
    E.Close;
    E.GroupCommit := False;
    E.Open(Dir + '/round' + IntToStr(I));
    E.Read(1, 'A', '1', V);
    Check(V = 'old', 'the write to A does not come back: ' + V);
    E.Read(1, 'B', '1', V);
    Check(V = 'old', 'nor the commit to B: ' + V);
    CheckSt(E.Read(1, 'B', '2', V), MV_NOT_FOUND, 'nor its other record');
    E.Free;
  end;
  { the log cut back while the leader's own flush of it ran: that flush proves nothing }
  S := TMvStore.Create;
  S.Open(Dir + '/race.mvf');
  Group := TSyncGroup.Create;
  S.Group := Group;
  S.Put('1', 'waits');
  Check(S.FlushJob(Fd, UpTo), 'the leader takes its job');
  Check(SyncDataFd(Fd, M), 'and its flush succeeds');
  FpClose(Fd);
  FailFlush := 1;
  CheckSt(S.SyncNow, MV_IO, 'after one in place failed');
  Check(S.CutBelow(UpTo), 'so what it flushed is not there');
  S.FlushDone(UpTo);
  Check(S.DurableEnd < UpTo, 'and is not called stored');
  S.Close;
  S.Group := nil;
  S.Open(Dir + '/race.mvf');
  CheckSt(S.Get('1', V), MV_NOT_FOUND, 'as the next open finds');
  S.Free;
  Group.Free;
  { the flush a compaction makes of the writes that wait }
  E := OpenEngine(Dir + '/compact');
  E.CreateFile('A');
  Big := Rep('x', 300000);
  for I := 1 to 3 do E.Write(1, 'A', '1', Big + IntToStr(I), False);
  E.Write(1, 'A', '2', 'old', False);
  E.GroupCommit := True;
  { the next write makes a compaction due: its new file is flushed first, then what waits }
  FailFlush := 2;
  I := 0;
  while (FailFlush = 2) and (I < 5) do
  begin
    Inc(I);
    E.Write(1, 'A', '2', 'refused' + IntToStr(I), False);
    E.Write(1, 'A', '1', Big + 'refused' + IntToStr(I), False);
  end;
  CheckNum(FailFlush, 0, 'a compaction tried to flush what waits');
  CheckSt(E.WaitDurable(E.DurableTicket, M), MV_IO, 'its writes are refused');
  E.Close;
  E.GroupCommit := False;
  CheckSt(E.Open(Dir + '/compact'), MV_OK, 'open after it');
  E.Read(1, 'A', '2', V);
  Check(V = 'old', 'and do not come back: ' + V);
  E.Read(1, 'A', '1', V);
  Check(V = Big + '3', 'nor the other');
  E.Free;
  { writes acknowledged without a flush stay when a later one is refused }
  E := OpenEngine(Dir + '/nosync', False);
  E.CreateFile('A');
  E.Write(1, 'A', '1', 'not flushed', False);
  E.SetFileSync('A', MV_SYNC_ON);
  FailFlush := 1;
  CheckSt(E.Write(1, 'A', '2', 'refused', False), MV_IO, 'a write whose flush fails');
  E.Close;
  E.Open(Dir + '/nosync');
  CheckSt(E.Read(1, 'A', '1', V), MV_OK, 'the one acknowledged before it stays');
  CheckSt(E.Read(1, 'A', '2', V), MV_NOT_FOUND, 'it does not');
  E.Free;
  { the cut fails too: it cannot be promised, and is said }
  S := TMvStore.Create;
  S.Open(Dir + '/cut.mvf');
  S.Put('1', 'old');
  FailFlush := 1;
  FailCut := -1;
  CheckSt(S.Put('1', 'new'), MV_IO, 'a flush and a cut that fail');
  Check(Pos('may be there when it is opened again', S.LastMsg) > 0, 'say so: ' + S.LastMsg);
  CheckSt(S.Put('2', 'x'), MV_IO, 'and nothing more is written');
  S.Close;
  FailCut := 0;
  { a cut the open needs and cannot make: the file stays as it is }
  PutBytes(Dir + '/open.mvf', ReadWhole(Dir + '/cut.mvf') + 'half of an entry');
  V := ReadWhole(Dir + '/open.mvf');
  FailCut := 1;
  CheckSt(S.Open(Dir + '/open.mvf'), MV_IO, 'an open that cannot cut');
  Check(ReadWhole(Dir + '/open.mvf') = V, 'changes nothing');
  CheckSt(S.Open(Dir + '/open.mvf'), MV_OK, 'and then it can');
  Check(Pos('cut short', S.CutNote) > 0, 'and tells what it cut: ' + S.CutNote);
  S.Free;
  { a commit refused because its journal could not be written: the journal is taken away again, or
    the engine stops }
  E := OpenEngine(Dir + '/journal');
  E.CreateFile('A');
  E.CreateFile('B');
  for I := 1 to 3 do
  begin
    E.BeginTxn(1);
    E.Write(1, 'A', IntToStr(I), 'x', False);
    E.Write(1, 'B', IntToStr(I), 'x', False);
    if I = 3 then FailFlush := -1 else FailFlush := I;
    CheckSt(E.CommitTxn(1), MV_IO, 'a commit whose journal cannot be flushed');
    FailFlush := 0;
    Check(not PathExists(Dir + '/journal/_journal.mvj'), 'leaves no journal');
    Check(E.Failed = (I = 3), 'and the engine stops only when the folder cannot be flushed either');
  end;
  E.Close;
  E.Open(Dir + '/journal');
  CheckSt(E.Read(1, 'A', '3', V), MV_NOT_FOUND, 'nothing of it is there');
  E.Free;
end;

{ A folder whose catalog is gone is no empty database, and no data file is ever thrown away }
procedure TestNoCatalog(const Dir: string);
var
  E: TEngine;
  C, A, V, Was: string;
begin
  E := OpenEngine(Dir + '/db');
  E.CreateFile('A');
  E.Write(1, 'A', '1', 'precious', False);
  E.Close;
  C := ReadWhole(Dir + '/db/_catalog.mvf');
  A := ReadWhole(Dir + '/db/A.mvf');
  DeleteFile(Dir + '/db/_catalog.mvf');
  CheckIs(Dir + '/db', 1, 'A.mvf', 'a folder without its catalog');
  Was := FolderBytes(Dir + '/db');
  CheckSt(E.Open(Dir + '/db'), MV_CORRUPT, 'does not open');
  Check(Pos('restore the catalog', E.LastMsg) > 0, 'says why: ' + E.LastMsg);
  Check(FolderBytes(Dir + '/db') = Was, 'and nothing is changed');
  PutBytes(Dir + '/db/_catalog.mvf', '');
  CheckSt(E.Open(Dir + '/db'), MV_CORRUPT, 'nor with an empty one');
  Check(ReadWhole(Dir + '/db/A.mvf') = A, 'A is as it was');
  PutBytes(Dir + '/db/_catalog.mvf', C);
  CheckSt(E.Open(Dir + '/db'), MV_OK, 'with its catalog back it opens');
  CheckSt(E.Read(1, 'A', '1', V), MV_OK, 'and has its record');
  { a data file the catalog does not know }
  PutBytes(Dir + '/db/B.mvf', A);
  PutBytes(Dir + '/db/C.mvf', '');
  Noted := '';
  E.OnNote := @TakeNote;
  CheckSt(E.CreateFile('B'), MV_OK, 'a file made where a data file is');
  Check(ReadWhole(Dir + '/db/B.mvf.kept') = A, 'which is kept');
  Check(Pos('B.mvf.kept', Noted) > 0, 'and told: ' + Noted);
  CheckSt(E.Read(1, 'B', '1', V), MV_NOT_FOUND, 'the new one is empty');
  E.Write(1, 'B', '2', 'x', False);
  CheckSt(E.DeleteFile('B'), MV_OK, 'deleted');
  PutBytes(Dir + '/db/B.mvf', C);
  CheckSt(E.CreateFile('B'), MV_OK, 'and again');
  Check(ReadWhole(Dir + '/db/B.mvf.kept2') = C, 'the second is kept too');
  Check(ReadWhole(Dir + '/db/B.mvf.kept') = A, 'beside the first');
  Noted := '';
  CheckSt(E.CreateFile('C'), MV_OK, 'over an empty one');
  Check(not PathExists(Dir + '/db/C.mvf.kept') and (Noted = ''), 'there is nothing to keep');
  E.Close;
  { a new folder, and one where only the first open was cut short }
  CheckSt(E.Open(Dir + '/new'), MV_OK, 'a new folder opens');
  E.Close;
  fpMkdir(Dir + '/begun', &700);
  PutBytes(Dir + '/begun/_catalog.mvf', '');
  CheckSt(E.Open(Dir + '/begun'), MV_OK, 'and one with an empty catalog and no data');
  E.Free;
end;

{ A backup in which anything could not be read is no backup }
procedure TestBackupFails(const Dir: string);
var
  E: TEngine;
  Plan, Other: TBackupPlan;
  Was: TFolder;
  Right, Got, M: string;
  Kind: TFault;
  I, N, St, Left, S: LongInt;
begin
  E := OpenEngine(Dir + '/db');
  E.CreateFile('A');
  E.CreateFile('B');
  for I := 1 to 20 do E.Write(1, 'A', IntToStr(I), 'c1', False);
  for I := 1 to 20 do E.Write(1, 'B', IntToStr(I), 'b', False);
  Right := Holds(E, St);
  E.Close;
  { B ends in a write cut short, so the copy has to judge it }
  DeleteFile(Dir + '/db/B.mvx');
  M := ReadWhole(Dir + '/db/B.mvf');
  while M[Length(M)] = #0 do SetLength(M, Length(M) - 1);
  PutBytes(Dir + '/db/B.mvf', M + 'MVR1'#1 + Rep('h', 200));
  Was := KeepFolder(Dir + '/db');
  for Kind := Low(TFault) to High(TFault) do
  begin
    N := 0;
    repeat
      Inc(N);
      PutFolder(Dir + '/db', Was);
      E.Open(Dir + '/db');
      SetFault(Kind, N);
      S := E.Backup(Dir + '/bk');
      Left := FaultLeft(Kind);
      E.Close;
      if S = MV_OK then
      begin
        CheckIs(Dir + '/bk', 0, 'every file is as', 'a backup that says it was made');
        E.Open(Dir + '/bk');
        Got := Holds(E, St);
        Check(Got = Right, 'holds everything');
        E.Close;
        RemoveDirAll(Dir + '/bk');
      end
      else
        Check(not PathExists(Dir + '/bk') and not PathExists(Dir + '/bk.partial'), 'one that failed leaves nothing');
      if Left = 0 then CheckSt(S, MV_IO, 'a backup with fault ' + IntToStr(N));
    until (Left > 0) or (N > 200);
    Check((N > 2) and (N < 200), 'each was made to fail');
  end;
  { two backups to one place at once: the second does not touch the first's folder }
  E.Open(Dir + '/db');
  Plan := TBackupPlan.Create;
  Other := TBackupPlan.Create;
  CheckSt(E.BackupBegin(Dir + '/same', Plan), MV_OK, 'a backup begun');
  CheckSt(E.BackupBegin(Dir + '/same', Other), MV_OK, 'and another to the same folder');
  fpMkdir(Dir + '/same.partial', &700);
  PutBytes(Dir + '/same.partial/theirs', 'x');
  M := '';
  CheckSt(BackupCopy(Other, M), MV_FILE_EXISTS, 'the second finds the first''s folder');
  Check(PathExists(Dir + '/same.partial/theirs'), 'and leaves it');
  Plan.Free;
  Other.Free;
  E.Free;
end;

{ ---------------------------------------------------------------- main }

var
  I, N: LongInt;
begin
  Passed := 0;
  Failed := 0;
  Tmp := GetEnvironmentVariable('TMPDIR');
  if Tmp = '' then Tmp := ExcludeTrailingPathDelimiter(GetTempDir(False));
  Tmp := Tmp + '/mvmini-storetest-' + IntToStr(GetProcessID) + '-' + IntToStr(GetTickCount64 mod 1000000);
  if fpMkdir(Tmp, &700) <> 0 then
  begin
    WriteLn('cannot make a temporary folder: ', Tmp);
    Halt(1);
  end;
  try
{$IFDEF UNIX}
    TestFullDisk(Tmp + '/full');
{$ENDIF}
    TestCompactRetry(Tmp + '/retry');
    TestLeftover(Tmp + '/left');
    TestTornRun(Tmp + '/torn');
    TestTornTwice(Tmp + '/twice');
    TestFlushedDamage(Tmp + '/damage');
    TestNoMarks(Tmp + '/none');
    TestFirstWrite(Tmp + '/first');
    TestJournalTorn(Tmp + '/journal');
    TestCheck(Tmp + '/check');
    TestFlushCount(Tmp + '/count');
    fpMkdir(Tmp + '/fail', &700);
    TestFlushFails(Tmp + '/fail');
    fpMkdir(Tmp + '/reads', &700);
    TestReadFails(Tmp + '/reads');
    fpMkdir(Tmp + '/refused', &700);
    TestRefused(Tmp + '/refused');
    fpMkdir(Tmp + '/nocat', &700);
    TestNoCatalog(Tmp + '/nocat');
    fpMkdir(Tmp + '/backups', &700);
    TestBackupFails(Tmp + '/backups');
    fpMkdir(Tmp + '/model', &700);
    RunGroup := TSyncGroup.Create;
    N := StrToIntDef(ParamStr(1), 12);           { (more seeds: storetest 500) }
    for I := 1 to N do TestPowerModel(Tmp + '/model', I, 600);
    FreeAndNil(RunGroup);
  finally
    RemoveDirAll(Tmp);
  end;
  WriteLn('MV Mini storetest: ', Passed, ' passed, ', Failed, ' failed');
  if Failed > 0 then Halt(1);
end.
