{ modeltest -- random work on a database folder, compared with a plain list of what should be there:
  writes, deletes, transactions over one file and two, compactions, indexes made and dropped, with
  closes and kills among them, and every way of flushing (each write, group commit, none).  After
  each round every record is compared, and Find, FindRange, FindPrefix and FindCount against a
  search of the list.

      ./build.sh test          (or bin/modeltest [SEED [ROUNDS]])

  It works in a temporary folder of its own ($TMPDIR, else /tmp), which it removes, and opens no
  ports.  Prints "MV Mini modeltest: N passed, M failed" and exits 1 when M > 0. }
program modeltest;

{$mode objfpc}{$H+}
{$WARN 4046 OFF}   { Generics.Collections' own warning, as in the engine's units }
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ELSE}MvOs,{$ENDIF}
  SysUtils, Classes, Generics.Collections, MvMini, MvStore, MvEngine;

type
  TModel = specialize TDictionary<string, string>;     { file VM id -> record }
  TPairS = specialize TPair<string, string>;

const
  FILES: array[0..1] of string = ('T', 'U');
  IDS = 200;

var
  E: TEngine;
  Dir, Tag: string;
  Model: TModel;
  Passed, Failed: LongInt;

procedure Check(Ok: Boolean; const What: string);
begin
  if Ok then Inc(Passed)
  else
  begin
    Inc(Failed);
    if Failed < 30 then WriteLn('FAIL: ', Tag, ': ', What);
  end;
end;

{ ---- the work }

function AWord: string;
const
  W: array[0..7] of string = ('a', 'ab', 'abc', 'b', 'ba', 'c', 'zz', 'm');
begin
  Result := W[Random(8)] + IntToStr(Random(6));
end;

{ nothing, a value, or several values and subvalues, an empty one among them now and then }
function AField: string;
var
  K, I: LongInt;
begin
  K := Random(10);
  if K < 2 then Exit('');
  Result := AWord;
  if K < 7 then Exit;
  for I := 1 to Random(4) do
    if Random(2) = 0 then Result := Result + VM + AWord else Result := Result + SVM + AWord;
  if Random(5) = 0 then Result := Result + VM;
end;

function ARecord: string;
begin
  Result := 'n' + IntToStr(Random(1000)) + FM + AField + FM + AField;
  if Random(12) = 0 then Result := Result + FM + StringOfChar('x', Random(9000));
end;

{ N writes and deletes; into M what they make (#0: deleted) }
procedure Some(N: LongInt; OneFile: Boolean; M: TModel);
var
  I: LongInt;
  F, Id, Rec: string;
begin
  F := FILES[Random(2)];
  for I := 1 to N do
  begin
    if not OneFile then F := FILES[Random(2)];
    Id := IntToStr(Random(IDS));
    if Random(5) = 0 then
    begin
      if E.DeleteRecord(1, F, Id) = MV_OK then M.AddOrSetValue(F + VM + Id, #0);
    end
    else
    begin
      Rec := ARecord;
      Check(E.Write(1, F, Id, Rec, False) = MV_OK, 'a write: ' + E.LastMsg);
      M.AddOrSetValue(F + VM + Id, Rec);
    end;
  end;
end;

procedure TakeOver(M: TModel);
var
  P: TPairS;
begin
  for P in M do
    if P.Value = #0 then Model.Remove(P.Key) else Model.AddOrSetValue(P.Key, P.Value);
end;

procedure Work;
var
  M: TModel;
  I: LongInt;
begin
  M := TModel.Create;
  Some(Random(60), False, M);
  TakeOver(M);
  for I := 1 to Random(4) do
  begin
    M.Clear;
    Check(E.BeginTxn(1) = MV_OK, 'begin');
    Some(1 + Random(12), Random(2) = 0, M);
    if Random(3) = 0 then
      Check(E.RollbackTxn(1) = MV_OK, 'rollback')
    else
    begin
      Check(E.CommitTxn(1) = MV_OK, 'commit: ' + E.LastMsg);
      TakeOver(M);
    end;
  end;
  M.Free;
  case Random(12) of
    0: Check(E.CompactFile('T') = MV_OK, 'compact');
    1: begin
         E.DeleteIndex('T', 3);
         Check(E.CreateIndex('T', 3, '') = MV_OK, 'an index made again');
       end;
  end;
end;

{ ---- the comparison }

{ the ids of F whose field Fld holds a value that Kind, A and B ask for, by looking at all }
function Search(const F: string; Fld: LongInt; Kind: Char; const A, B: string): string;
var
  P: TPairS;
  V, Values: string;
  Hit: Boolean;
  L: TStringList;
begin
  L := TStringList.Create;
  for P in Model do
  begin
    if Copy(P.Key, 1, 2) <> F + VM then Continue;
    Hit := False;
    Values := StringReplace(Extract(P.Value, Fld), SVM, VM, [rfReplaceAll]);
    for V in Values.Split([VM]) do
      if V <> '' then
        case Kind of
          'V': Hit := Hit or (V = A);
          'P': Hit := Hit or (Copy(V, 1, Length(A)) = A);
          'R': Hit := Hit or (((A = '') or (CompareStr(V, A) >= 0)) and ((B = '') or (CompareStr(V, B) <= 0)));
        end;
    if Hit then L.Add(Copy(P.Key, 3, MaxInt));
  end;
  L.Sort;
  Result := L.CommaText;
  L.Free;
end;

procedure CompareFind(const F: string; Fld: LongInt; Kind: Char; const A, B: string);
var
  R, Want, What: string;
  N, St: LongInt;
  L: TStringList;
begin
  R := '';
  case Kind of
    'V': St := E.Find(F, Fld, A, R);
    'R': St := E.FindRange(F, Fld, A, B, R);
  else St := E.FindPrefix(F, Fld, A, R);
  end;
  What := Format('%s %s field %d [%s..%s]', [F, Kind, Fld, A, B]);
  if St = MV_NOT_FOUND then R := '' else Check(St = MV_OK, What + ': ' + E.LastMsg);
  L := TStringList.Create;
  if R <> '' then L.AddStrings(R.Split([FM]));
  L.Sort;
  Want := Search(F, Fld, Kind, A, B);
  Check(L.CommaText = Want, What + ' lists ' + L.CommaText + ', want ' + Want);
  N := -1;
  St := E.FindCount(F, Fld, Kind, A, B, N);
  Check((St = MV_OK) and (N = L.Count), What + ' counts ' + IntToStr(N) + ', want ' + IntToStr(L.Count));
  L.Free;
end;

procedure CompareAll(const When: string);
var
  F, Rec, Want, A, B: string;
  I, N, Has: LongInt;
begin
  Tag := Tag + ' ' + When;
  for F in FILES do
  begin
    Has := 0;
    for I := 0 to IDS - 1 do
    begin
      if not Model.TryGetValue(F + VM + IntToStr(I), Want) then Want := #0 else Inc(Has);
      if E.Read(1, F, IntToStr(I), Rec) <> MV_OK then Rec := #0;
      if Rec <> Want then Check(False, 'record ' + IntToStr(I) + ' of ' + F);
    end;
    E.CountRecords(F, N);
    Check(N = Has, F + ' holds ' + IntToStr(N) + ' records, want ' + IntToStr(Has));
  end;
  for I := 1 to 8 do
  begin
    F := FILES[Random(2)];
    CompareFind(F, 2 + Random(2), 'V', AWord, '');
    A := AWord;
    B := AWord;
    if Random(6) = 0 then A := '';
    if Random(6) = 0 then B := '';
    if (B <> '') and (CompareStr(A, B) > 0) then CompareFind(F, 2 + Random(2), 'R', B, A)
    else CompareFind(F, 2 + Random(2), 'R', A, B);
    CompareFind(F, 2 + Random(2), 'P', Copy(AWord, 1, Random(4)), '');
  end;
end;

{ ---- opening, closing and kills }

procedure OpenIt;
begin
  E := TEngine.Create;
  E.SyncWrites := Random(3) > 0;
  E.GroupCommit := Random(2) = 0;
  if E.Open(Dir) <> MV_OK then
  begin
    WriteLn('FAIL: ', Tag, ': open: ', E.LastMsg);
    Halt(1);
  end;
end;

{ the folder's files as they are now, in Dest (what a kill would leave) }
procedure CopyFolder(const Dest: string);
var
  R: TSearchRec;
  A, B: TFileStream;
begin
  fpMkdir(Dest, &700);
  if FindFirst(Dir + '/*.mv?', faAnyFile, R) = 0 then
  repeat
    A := TFileStream.Create(Dir + '/' + R.Name, fmOpenRead or fmShareDenyNone);
    B := TFileStream.Create(Dest + '/' + R.Name, fmCreate);
    B.CopyFrom(A, 0);
    A.Free;
    B.Free;
  until FindNext(R) <> 0;
  FindClose(R);
end;

procedure RunModel(const Base: string; Seed, Rounds: LongInt);
var
  Round, Gen: LongInt;
  F, Next: string;
begin
  RandSeed := Seed;
  Tag := 'seed ' + IntToStr(Seed);
  Model := TModel.Create;
  Gen := 0;
  Dir := Base + '/0';
  OpenIt;
  for F in FILES do
  begin
    Check(E.CreateFile(F) = MV_OK, 'create');
    Check((E.CreateIndex(F, 2, '') = MV_OK) and (E.CreateIndex(F, 3, '') = MV_OK), 'index');
  end;
  for Round := 1 to Rounds do
  begin
    Tag := 'seed ' + IntToStr(Seed) + ' round ' + IntToStr(Round);
    Work;
    CompareAll('live');
    case Random(4) of
      0: begin
           Inc(Gen);
           Next := Base + '/' + IntToStr(Gen);
           CopyFolder(Next);
           E.Free;
           RemoveDirAll(Dir);
           Dir := Next;
           OpenIt;
           CompareAll('after a kill');
         end;
      1, 2: begin
           E.Free;
           OpenIt;
           CompareAll('after a close');
         end;
    end;
  end;
  E.Free;
  RemoveDirAll(Dir);
  Model.Free;
end;

{ the longest ids and values an index takes, and a field of many values }
procedure Extremes(const Base: string);
const
  LENS: array[0..5] of LongInt = (100, 240, 250, 300, 1000, 70000);
var
  L, N, I: LongInt;
  R, S, Id: string;
begin
  Tag := 'extremes';
  Dir := Base + '/x';
  OpenIt;
  E.CreateFile('T');
  E.CreateIndex('T', 2, '');
  for L in LENS do
    Check(E.Write(1, 'T', 'L' + IntToStr(L), 'x' + FM + StringOfChar('v', L), False) = MV_OK, 'a value of ' + IntToStr(L));
  Id := StringOfChar('i', 255);
  Check(E.Write(1, 'T', Id, 'x' + FM + StringOfChar('w', 250), False) = MV_OK, 'an id of 255 bytes');
  S := '';
  for I := 20000 downto 1 do S := S + 'value' + IntToStr(I) + VM;
  Check(E.Write(1, 'T', 'M', 'x' + FM + S, False) = MV_OK, 'a field of 20,000 values');
  for I := 1 to 2 do
  begin
    for L in LENS do
      Check((E.Find('T', 2, StringOfChar('v', L), R) = MV_OK) and (R = 'L' + IntToStr(L)), 'find ' + IntToStr(L) + ' bytes');
    Check((E.Find('T', 2, StringOfChar('w', 250), R) = MV_OK) and (R = Id), 'find the long id');
    E.FindCount('T', 2, 'P', 'v', '', N);
    Check(N = 7, 'count a prefix: ' + IntToStr(N));
    E.FindCount('T', 2, 'P', 'value', '', N);
    Check(N = 1, 'a record of many values counts once: ' + IntToStr(N));
    E.Free;
    OpenIt;
  end;
  for L in LENS do Check(E.DeleteRecord(1, 'T', 'L' + IntToStr(L)) = MV_OK, 'delete');
  E.FindCount('T', 2, 'P', '', '', N);
  Check(N = 2, 'what is left: ' + IntToStr(N));
  E.Free;
end;

var
  Base: string;
  Seed, Rounds, I: LongInt;
begin
  Seed := StrToIntDef(ParamStr(1), 0);
  Rounds := StrToIntDef(ParamStr(2), 60);
  Base := GetEnvironmentVariable('TMPDIR');
  if Base = '' then Base := ExcludeTrailingPathDelimiter(GetTempDir(False));
  Base := Base + '/mvmini-modeltest-' + IntToStr(GetProcessID) + '-' + IntToStr(GetTickCount64 mod 1000000);
  if fpMkdir(Base, &700) <> 0 then
  begin
    WriteLn('cannot make a temporary folder: ', Base);
    Halt(1);
  end;
  try
    if Seed > 0 then RunModel(Base, Seed, Rounds)
    else
      for I := 1 to 5 do RunModel(Base, I, Rounds);
    Extremes(Base);
  finally
    RemoveDirAll(Base);
  end;
  WriteLn('MV Mini modeltest: ', Passed, ' passed, ', Failed, ' failed');
  if Failed > 0 then Halt(1);
end.
