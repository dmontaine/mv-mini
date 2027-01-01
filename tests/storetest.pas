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
