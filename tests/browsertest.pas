{ browsertest -- what the Lazarus browser does to records (lazarus/mvbrowser/recedit.pas), without
  its window: values and marks, conversions, two people at one record, deleting, undoing, export.

      ./build.sh test          (or bin/browsertest)

  It works in a temporary folder of its own ($TMPDIR, else /tmp), which it removes.  Prints
  "MV Mini browsertest: N passed, M failed" and exits 1 when M > 0. }
program browsertest;

{$mode objfpc}{$H+}
{$WARN 4046 OFF}   { Generics.Collections' own warning, as in the engine's units }
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  SysUtils, MvMini, MvEmbedded, RecEdit;

function TextOf(const Path: string): string;
var
  F: THandle;
begin
  Result := '';
  F := FileOpen(Path, fmOpenRead);
  if F = THandle(-1) then Exit;
  SetLength(Result, 10000);
  SetLength(Result, FileRead(F, Result[1], 10000));
  FileClose(F);
end;

{$IFDEF UNIX}
var
  St: Stat;
  WasLimit: TRLimit;

{ no file may grow past N bytes, as on a full disk; -1: as before }
procedure LimitFiles(N: Int64);
var
  L: TRLimit;
begin
  if N < 0 then L := WasLimit
  else
  begin
    FpGetRLimit(RLIMIT_FSIZE, @WasLimit);
    FpSignal(SIGXFSZ, SignalHandler(SIG_IGN));
    L := WasLimit;
    L.rlim_cur := N;
  end;
  FpSetRLimit(RLIMIT_FSIZE, @L);
end;
{$ENDIF}

var
  Passed, Failed: LongInt;
  Mine, Other: TMvEmbeddedDb;       { two people }
  E: TRecordEdit;
  Undo: TUndo;
  Others, Both, Only: TFieldNumbers;
  Theirs, Why, S, Tmp: string;
  F, V, I: LongInt;
  Ids, Got, Recs: TStringArray;

procedure Check(Ok: Boolean; const What: string);
begin
  if Ok then Inc(Passed)
  else
  begin
    Inc(Failed);
    WriteLn('FAIL: ', What);
  end;
end;

procedure Same(const Got, Want, What: string);
begin
  Check(Got = Want, What + ': got "' + ShowMarks(Got) + '", want "' + ShowMarks(Want) + '"');
end;

function Stored(const Id: string): string;
begin
  if Other.Read('P', Id, Result) <> MV_OK then Result := '(none)';
end;

procedure Open(const Id: string);
var
  R: string;
begin
  Check(Mine.Read('P', Id, R) = MV_OK, 'read ' + Id);
  E.Load('P', Id, R, False);
end;

procedure RemoveTree(const Dir: string);
var
  R: TSearchRec;
begin
  if FindFirst(Dir + DirectorySeparator + '*', faAnyFile, R) = 0 then
  begin
    repeat
      if (R.Name = '.') or (R.Name = '..') then Continue;
      if (R.Attr and faDirectory) <> 0 then RemoveTree(Dir + DirectorySeparator + R.Name)
      else DeleteFile(Dir + DirectorySeparator + R.Name);
    until FindNext(R) <> 0;
    FindClose(R);
  end;
  RemoveDir(Dir);
end;

const
  REC1 = 'Ann Lee' + FM + 'Paris' + FM + '555-1' + VM + '555-2' + FM + '1000' + FM + '1250';

begin
  Tmp := GetTempDir + 'mvbrowsertest-' + IntToStr(GetProcessID);
  Mine := TMvEmbeddedDb.Create;
  Other := TMvEmbeddedDb.Create;
  Check(Mine.Open(Tmp, False) = MV_OK, 'open');
  Check(Other.OpenSession(Mine) = MV_OK, 'a second session');
  Mine.CreateFile('P');
  Mine.DefineField('P', 'NAME', 1, '', '', 'Full name');
  Mine.DefineField('P', 'CITY', 2, 'MCU');
  Mine.DefineField('P', 'PHONES', 3);
  Mine.DefineField('P', 'BORN', 4, 'D4/', 'D4/');
  Mine.DefineField('P', 'OWED', 5, 'MD2', '');
  Mine.DefineField('P', 'BIRTHDAY', 4);
  Mine.CreateIndex('P', 3);
  Mine.Write('P', '1', REC1);
  E := TRecordEdit.Create;
  E.ReadDictionary(Mine, 'P');
  Undo := Default(TUndo);

  { the dictionary }
  Check(Length(E.Info) = 5, 'five fields');
  Same(E.Info[0].Description, 'Full name', 'description');
  Same(E.Info[3].Name + '/' + E.Info[3].Others, 'BORN/BIRTHDAY', 'a field of two names');
  Check(E.Info[2].Indexed and not E.Info[0].Indexed, 'indexed');

  { shown, and nothing changed by looking }
  Open('1');
  Same(E.Cell(2).Text, 'PARIS', 'an output conversion');
  Same(E.Cell(5).Text, '12.50', 'MD2');
  Check(not E.Edited, 'opened: not edited');
  Same(E.Rec, REC1, 'opened: the same record');
  Check(E.Single(1) and not E.Single(3), 'one value and two');
  Check(E.ValueCount(3) = 2, 'two phones');
  E.SetCell(2, 1, 1, 'PARIS');
  E.SetCell(1, 1, 1, 'Ann');
  E.SetCell(1, 1, 1, 'Ann Lee');
  Check(not E.Edited, 'typed back: not edited');
  E.AsStored := True;
  Same(E.Cell(4).Text, '1000', 'as stored');
  E.AsStored := False;
  Check(not E.Edited, 'as stored and back: not edited');

  { ] and \ are characters }
  E.SetCell(1, 1, 1, 'C:\new [a]');
  Same(Extract(E.Rec, 1), 'C:\new [a]', 'brackets and backslashes');
  Check(DCount(Extract(E.Rec, 1), VM) = 1, 'and no marks');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srSaved, 'saved');
  Same(Extract(Stored('1'), 1), 'C:\new [a]', 'stored so');
  Check(not E.Edited, 'saved: not edited');
  Check(UndoLast(Mine, Undo, Why) = urDone, 'undone');
  Same(Stored('1'), REC1, 'as it was');
  Check(Undo.Kind = ukNone, 'one undo');

  { conversions of what is typed }
  Open('1');
  E.SetCell(4, 1, 1, '12/31/1967');
  Same(Extract(E.Rec, 4), '0', 'a date typed');
  E.SetCell(4, 1, 1, 'soon');
  Check(E.FirstBad(F, V, I) and (F = 4) and (V = 1) and (I = 1), 'not a date');
  Check(E.Cell(4).Bad and E.Edited, 'and it says so');
  E.SetCell(4, 1, 1, E.Cell(4).Shown);
  Check(not E.FirstBad(F, V, I) and not E.Edited, 'put back');
  E.SetCell(5, 1, 1, '13.50');
  Check(E.Cell(5).Bad, 'MD2 without an input conversion: 13.50 is not taken');
  E.SetCell(5, 1, 1, '12.50');
  E.AsStored := True;
  E.SetCell(5, 1, 1, '1350');
  E.AsStored := False;
  Same(E.Cell(5).Text, '13.50', 'as stored it is');
  E.SetCell(2, 1, 1, 'Bern');
  Same(Extract(E.Rec, 2), 'Bern', 'MCU without an input conversion is taken');
  Mine.Write('P', 'x', 'X' + FM + FM + FM + 'junk');
  Open('x');
  Check(E.Cell(4).Plain and (E.Cell(4).Text = 'junk'), 'a value that does not convert says so');
  Check(not E.Edited, 'and is not changed by it');

  { values, one by one }
  Open('1');
  E.AddValue(3, 1);
  E.SetCell(3, 2, 1, '555-9');
  Same(Extract(E.Rec, 3), '555-1' + VM + '555-9' + VM + '555-2', 'a value added between');
  E.AddSub(3, 2, 1);
  E.SetCell(3, 2, 2, 'home');
  Same(Extract(E.Rec, 3, 2), '555-9' + SVM + 'home', 'a subvalue');
  E.RemoveCell(3, 2, 1);
  Same(Extract(E.Rec, 3, 2), 'home', 'a subvalue removed');
  E.RemoveCell(3, 2, 1);
  Same(E.Rec, REC1, 'a value removed');
  Check(not E.Edited, 'and back where it was');
  E.RemoveCell(1, 1, 1);
  Same(Extract(E.Rec, 1), '', 'the only value emptied');
  E.SetCell(7, 1, 1, 'new');
  Same(Extract(E.Rec, 7), 'new', 'a field past the last');
  Check(E.FieldCount = 7, 'and the record grew');

  { trailing empty fields }
  Mine.Write('P', 't', 'a' + FM + FM + FM);
  Open('t');
  Check(not E.Edited, 'trailing empty fields are no change');
  E.SetCell(1, 1, 1, 'b');
  Same(E.Rec, 'b', 'and are not stored again');

  { a value with a line break is left alone }
  Mine.Write('P', 'n', 'two'#10'lines' + FM + 'x');
  Open('n');
  Check(E.Cell(1).Fixed, 'a line break: not for a one-line box');
  E.SetCell(1, 1, 1, 'gone');
  E.SetCell(2, 1, 1, 'y');
  Same(E.Rec, 'two'#10'lines' + FM + 'y', 'and it stays');

  { somebody else changed another field }
  Open('1');
  E.SetCell(1, 1, 1, 'Ann Low');
  Other.WriteV('P', '1', 2, 'Rome');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srSaved, 'both kept');
  Check((Length(Others) = 1) and (Others[0] = 2), 'and told which');
  Same(Extract(Stored('1'), 1) + '/' + Extract(Stored('1'), 2), 'Ann Low/Rome', 'both are there');
  Check(UndoLast(Mine, Undo, Why) = urDone, 'undone');
  Same(Extract(Stored('1'), 1) + '/' + Extract(Stored('1'), 2), 'Ann Lee/Rome', 'theirs stays');

  { the same field }
  Open('1');
  E.SetCell(1, 1, 1, 'Ann Mine');
  E.SetCell(2, 1, 1, 'Mine');
  Other.WriteV('P', '1', 1, 'Ann Theirs');
  S := Stored('1');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srConflict, 'a clash');
  Check((Length(Others) = 1) and (Others[0] = 1), 'on field 1');
  Same(Stored('1'), S, 'nothing written');
  Same(Theirs, S, 'theirs given');
  Check(Other.Lock('P', '1') = MV_OK, 'and the lock let go');
  Other.Unlock('P', '1');
  E.Rebase(Theirs, [1]);
  Same(Extract(E.Rec, 1) + '/' + Extract(E.Rec, 2), 'Ann Theirs/Mine', 'theirs in field 1, mine in 2');
  Check(E.FieldEdited(2) and not E.FieldEdited(1), 'and only 2 is a change');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srSaved, 'saved');
  Open('1');
  E.SetCell(1, 1, 1, 'Ann Mine');
  Other.WriteV('P', '1', 1, 'Ann Again');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srConflict, 'another clash');
  E.Rebase(Theirs, nil);
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srSaved, 'mine kept');
  Same(Extract(Stored('1'), 1), 'Ann Mine', 'and stored');
  Other.WriteV('P', '1', 1, 'Later');
  Check(UndoLast(Mine, Undo, Why) = urChanged, 'no undo over a later change');
  Same(Extract(Stored('1'), 1), 'Later', 'which stays');
  { both made the same change }
  Open('1');
  E.SetCell(1, 1, 1, 'Both');
  Other.WriteV('P', '1', 1, 'Both');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srSaved, 'the same change is no clash');

  { deleted meanwhile }
  Open('1');
  E.SetCell(1, 1, 1, 'Back');
  Other.DeleteRecord('P', '1');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srDeleted, 'deleted meanwhile');
  Same(Stored('1'), '(none)', 'and not brought back unasked');
  Check(Other.Lock('P', '1') = MV_OK, 'nor locked');
  Other.Unlock('P', '1');
  E.IsNew := True;
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srSaved, 'put back when asked');
  Same(Extract(Stored('1'), 1) + '/' + Extract(Stored('1'), 3), 'Back/555-1' + VM + '555-2', 'whole');

  { new records }
  E.Load('P', '77', '', True);
  Check(E.Edited, 'a new record is there to save');
  E.SetCell(1, 1, 1, 'New');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srSaved, 'a new record');
  Same(Stored('77'), 'New', 'stored');
  Check(UndoLast(Mine, Undo, Why) = urDone, 'undone');
  Same(Stored('77'), '(none)', 'and gone');
  E.Load('P', '78', '', True);
  E.SetCell(1, 1, 1, 'Mine');
  Other.Write('P', '78', 'Theirs');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srTaken, 'its id is taken');
  Same(Stored('78'), 'Theirs', 'and left alone');

  { deleting }
  Open('78');
  Check(DropRecord(Mine, 'P', '78', E.Original, Theirs, Why, Undo) = drDeleted, 'deleted');
  Same(Stored('78'), '(none)', 'gone');
  Check(UndoLast(Mine, Undo, Why) = urDone, 'put back');
  Same(Stored('78'), 'Theirs', 'whole');
  Check(DropRecord(Mine, 'P', '78', E.Original, Theirs, Why, Undo) = drDeleted, 'deleted again');
  Other.Write('P', '78', 'Somebody');
  Check(UndoLast(Mine, Undo, Why) = urChanged, 'not over somebody''s new one');
  Check(DropRecord(Mine, 'P', '78', 'Theirs', Theirs, Why, Undo) = drChanged, 'changed since: not deleted');
  Same(Stored('78'), 'Somebody', 'still there');
  Check(DropRecord(Mine, 'P', 'none', '', Theirs, Why, Undo) = drGone, 'gone already');

  { a lock of somebody else's, in plain words }
  Open('78');
  E.SetCell(1, 1, 1, 'Me');
  Other.Lock('P', '78');
  Check(SaveEdit(Mine, E, Others, Theirs, Why, Undo) = srFailed, 'locked');
  Check((Why <> '') and (Pos('MV_', Why) = 0) and (Pos('Another program', Why) = 1), 'said plainly: ' + Why);
  Other.Unlock('P', '78');
  Check(E.Edited, 'the change is still there');
  for I := 1 to 28 do Check((Plain(I, '') <> '') and (Pos('MV_', Plain(I, '')) = 0), 'words for status ' + IntToStr(I));

  { merging }
  MergeRecords('a' + FM + 'b' + FM + 'c', 'a' + FM + 'B', 'A' + FM + 'b' + FM + 'c' + FM + 'd', S, Both, Only);
  Same(S, 'A' + FM + 'B' + FM + FM + 'd', 'merged');
  Check((Length(Both) = 0) and (Length(Only) = 2) and (Only[0] = 1) and (Only[1] = 4), 'no clash, two of theirs');

  { for other programs }
  S := ExportCsv(E, ['1', '2'], ['a,b' + FM + 'x' + VM + 'y', 'Zoë' + FM + FM + FM + FM + FM + 'six']);
  Same(S, 'ID,NAME,CITY,PHONES,BORN,OWED,F6' + LineEnding + '1,"a,b",x;y,,,,' + LineEnding + '2,Zoë,,,,,six' + LineEnding, 'CSV');
  Same(ExportJson(E, ['1'], ['a' + FM + 'x' + VM + 'y']), '{"_id":"1","NAME":"a","CITY":["x","y"]}' + LineEnding, 'JSON of one');
  Same(ExportJson(E, ['1', '2'], ['a', 'b']), '[' + LineEnding + '  {"_id":"1","NAME":"a"},' + LineEnding +
       '  {"_id":"2","NAME":"b"}' + LineEnding + ']' + LineEnding, 'JSON of two');
  Same(ConvertRecord(E, REC1), 'Ann Lee' + FM + 'PARIS' + FM + '555-1' + VM + '555-2' + FM + '09/26/1970' + FM + '12.50', 'converted');

  { a dictionary that cannot be read leaves the last one in place }
  Check(E.ReadDictionary(Mine, 'NONE') <> MV_OK, 'no dictionary of a file that is not there');
  Check((Length(E.Info) = 5) and (E.Info[4].OConv = 'MD2') and E.Info[2].Indexed, 'and the conversions stay');
  E.Load('P', '1', REC1, False);
  E.SetCell(1, 1, 1, 'Ann'#9'Lee');
  Check(E.Cell(1).Bad and not E.Cell(1).Fixed, 'a tab typed is refused');
  E.SetCell(1, 1, 1, 'Ann');
  Same(Extract(E.Rec, 1), 'Ann', 'and can be typed over');

  Mine.CreateFile('BIG');
  SetLength(Ids, 450);
  for I := 0 to 449 do
  begin
    Ids[I] := IntToStr(I);
    if (I mod 100) <> 7 then Mine.Write('BIG', Ids[I], 'rec ' + Ids[I]);
  end;
  Mine.Write('BIG', '8', '');
  Check(ReadRecords(Mine, 'BIG', Ids, Got, Recs, Why), 'read 450 ids');
  Check((Length(Got) = 445) and (Length(Recs) = 445), 'five are not there');
  F := 0;
  for I := 0 to High(Got) do
    if (Recs[I] <> 'rec ' + Got[I]) and (Got[I] <> '8') then Inc(F);
  Check(F = 0, 'each with its own record');
  Check(not ReadRecords(Mine, 'NONE', Ids, Got, Recs, Why) and (Why <> ''), 'no such file: ' + Why);
  Check(WriteText(Tmp + DirectorySeparator + 'out.txt', 'Zoë', Why), 'a file written');
  Check(not WriteText(Tmp + DirectorySeparator + 'none' + DirectorySeparator + 'out.txt', 'x', Why) and (Why <> ''), 'or why not');
  Check(WriteText(Tmp + DirectorySeparator + 'out.txt', 'second', Why), 'over the first');
  Check(TextOf(Tmp + DirectorySeparator + 'out.txt') = 'second', 'which it replaces');
  Check(not FileExists(Tmp + DirectorySeparator + 'out.txt.part1'), 'leaving nothing else');
{$IFDEF UNIX}
  { a write that fails keeps what was there }
  FpChmod(Tmp + '/out.txt', &600);
  LimitFiles(1000);
  Check(not WriteText(Tmp + '/out.txt', StringOfChar('x', 5000), Why) and (Why <> ''), 'a full disk: ' + Why);
  LimitFiles(-1);
  Check(TextOf(Tmp + '/out.txt') = 'second', 'keeps the export that was there');
  Check(not FileExists(Tmp + '/out.txt.part1'), 'and no part of the new one');
  fpSymLink('out.txt', PChar(Tmp + '/link.txt'));
  Check(WriteText(Tmp + '/link.txt', 'third', Why), 'through a link');
  Check((TextOf(Tmp + '/out.txt') = 'third') and (fpReadLink(Tmp + '/link.txt') = 'out.txt'), 'to the file it points at');
  FpStat(Tmp + '/out.txt', St);
  Check((St.st_mode and &777) = &600, 'whose readers stay the same');
  { a folder nothing can be made in, with a file that can be written }
  if FpGetEUid <> 0 then
  begin
    fpMkdir(Tmp + '/shut', &700);
    WriteText(Tmp + '/shut/out.txt', 'a long first text', Why);
    FpChmod(Tmp + '/shut', &500);
    Check(WriteText(Tmp + '/shut/out.txt', 'short', Why), 'is written over: ' + Why);
    Check(TextOf(Tmp + '/shut/out.txt') = 'short', 'with the new text alone');
    FpChmod(Tmp + '/shut', &700);
  end;
{$ENDIF}

  E.Free;
  Other.Free;
  Mine.Free;
  RemoveTree(Tmp);
  WriteLn('MV Mini browsertest: ', Passed, ' passed, ', Failed, ' failed');
  if Failed > 0 then Halt(1);
end.
