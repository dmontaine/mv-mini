{ RecEdit -- what the browser does to a record, with no window: a record taken apart into cells
  to be edited one value at a time, saved without losing anybody's change, deleted, and put back.
  MainForm shows it; tests/browsertest.pas tests it.

  TRecordEdit   a record as fields, their values and subvalues.  Every cell is shown through its
                field's output conversion (or as stored) and what is typed goes through the input
                conversion, so a mark is never typed and a ] or a \ is only a character.
  SaveEdit      under the record's lock: another person's changes to other fields are kept; one
                to the same field, or a record deleted meanwhile, is told and nothing is written.
  DropRecord    deletes a record that is still as it was shown.
  UndoLast      puts back what the last save or delete changed, if nobody changed it since. }
unit RecEdit;

{$mode objfpc}{$H+}

interface

uses SysUtils, Classes, MvMini;

type
  TCell = record
    Was: string;                  { as stored when the record was read }
    Stored: string;               { as it would be stored now }
    Shown: string;                { Was, as shown }
    Text: string;                 { what the person sees, or typed }
    Bad: Boolean;                 { what was typed does not convert: Stored is not it }
    Plain: Boolean;               { Stored does not convert, so it is shown as it is }
    Fixed: Boolean;               { holds line breaks, tabs or other control characters: not for a one-line box }
  end;
  TCells = array of TCell;
  TValues = array of TCells;
  TFieldNumbers = array of LongInt;

  TFieldInfo = record
    Name, Others, OConv, IConv, Description: string;     { Others: its further names, commas between }
    Indexed: Boolean;
  end;

  TRecordEdit = class
  private
    FFields: array of TValues;
    FAsStored: Boolean;
    function MakeCell(F: LongInt; const Stored: string): TCell;
    function Render(F: LongInt; const Stored: string; out Plain: Boolean): string;
    function ShowsAs(F: LongInt; const Text: string): Boolean;
    procedure SetAsStored(Yes: Boolean);
    procedure Grow(F: LongInt);
    procedure SetField(F: LongInt; const Stored: string);
  public
    AFile, Id: string;
    IsNew: Boolean;                                      { not in the file when it was opened }
    Original: string;                                    { as read; '' when IsNew }
    Info: array of TFieldInfo;                           { by field number - 1 }
    { reads Info; when that fails (its status says why) Info stays as it was: without it values
      would be shown, and typed, without their conversions }
    function ReadDictionary(Db: TMvDatabase; const FileName: string): LongInt;
    procedure Load(const FileName, RecId, Rec: string; New: Boolean);
    function FieldCount: LongInt;                        { the record's, or the dictionary's when it has more }
    function ValueCount(F: LongInt): LongInt;            { at least 1 }
    function SubCount(F, V: LongInt): LongInt;           { at least 1 }
    function Cell(F: LongInt; V: LongInt = 1; S: LongInt = 1): TCell;
    function Single(F: LongInt): Boolean;                { one value: it may be edited in the record's own table }
    function FieldText(F: LongInt): string;              { all of it, marks shown as ] and \ }
    function Display(F: LongInt; const Stored: string): string;    { a field of any record, shown the same way }
    function FieldName(F: LongInt): string;              { its name, or 'field 7' }
    procedure SetCell(F, V, S: LongInt; const Text: string);
    procedure AddValue(F, AfterV: LongInt);
    procedure AddSub(F, V, AfterS: LongInt);
    procedure RemoveCell(F, V, S: LongInt);              { a value with its last subvalue }
    function Rec: string;                                { as it would be stored }
    function Edited: Boolean;                            { there is something to save; a new record always }
    function FieldEdited(F: LongInt): Boolean;
    function FirstBad(out F, V, S: LongInt): Boolean;
    { the record is Theirs now: this one's changes go on top of it, or in the fields of
      GiveUp are given up }
    procedure Rebase(const Theirs: string; const GiveUp: TFieldNumbers);
    { the fields as shown, as a record (for Copy and Export) }
    function ShownRecord: string;
    property AsStored: Boolean read FAsStored write SetAsStored;
  end;

  TUndoKind = (ukNone, ukNew, ukChange, ukDelete);
  TUndo = record
    Kind: TUndoKind;
    AFile, Id, Before, After: string;
  end;

  TSaveResult = (srSaved, srConflict, srDeleted, srTaken, srFailed);
  TDropResult = (drDeleted, drChanged, drGone, drFailed);
  TUndoResult = (urDone, urChanged, urFailed);

{ srSaved: Others are the fields somebody else changed meanwhile, kept.  srConflict: Theirs is the
  record now and Others the fields both changed.  srDeleted: it is not there any more.  srTaken: a
  new record's id is somebody's by now, Theirs.  srFailed: Why says why, in plain words. }
function SaveEdit(Db: TMvDatabase; Edit: TRecordEdit; out Others: TFieldNumbers; out Theirs, Why: string;
                  var Undo: TUndo): TSaveResult;
{ drChanged: somebody changed it since it was read (Theirs), and it is not deleted. }
function DropRecord(Db: TMvDatabase; const AFile, Id, AsRead: string; out Theirs, Why: string; var Undo: TUndo): TDropResult;
{ urDone: undone, and Undo is empty.  urChanged: somebody changed the record since. }
function UndoLast(Db: TMvDatabase; var Undo: TUndo; out Why: string): TUndoResult;

{ Orig as two people changed it: Merged has both's changes, and Mine's in the fields of Both, those
  they changed differently.  OnlyTheirs: the fields only the other changed. }
procedure MergeRecords(const Orig, Mine, Theirs: string; out Merged: string; out Both, OnlyTheirs: TFieldNumbers);

{ A status in words for a person: what happened, and what to do. }
function Plain(St: LongInt; const Detail: string): string;

{ Records as text for other programs.  Recs: as they are to be written (converted or not). }
function ExportCsv(Edit: TRecordEdit; const Ids, Recs: array of string): string;
function ExportJson(Edit: TRecordEdit; const Ids, Recs: array of string): string;
{ The records of Ids, 200 a round trip; Got: the ids of those that are there.  False: Why not. }
function ReadRecords(Db: TMvDatabase; const AFile: string; const Ids: TStringArray; out Got, Recs: TStringArray;
                     out Why: string): Boolean;
function WriteText(const FileName, Text: string; out Why: string): Boolean;
{ Rec with every value through its field's output conversion; one that does not convert stays. }
function ConvertRecord(Edit: TRecordEdit; const Rec: string): string;

implementation

uses {$IFDEF UNIX}BaseUnix{$ELSE}MvOs{$ENDIF}, MvStore;

function TrimFields(const Rec: string): string;          { trailing empty fields are not stored }
begin
  Result := Rec;
  while (Result <> '') and (Result[Length(Result)] = FM) do SetLength(Result, Length(Result) - 1);
end;

function HasControl(const S: string): Boolean;
var
  C: Char;
begin
  for C in S do
    if C < ' ' then Exit(True);
  Result := False;
end;

{ ------------------------------------------------------------------ TRecordEdit }

function TRecordEdit.ReadDictionary(Db: TMvDatabase; const FileName: string): LongInt;
var
  Names, Fields, OConvs, IConvs, Descs, Ix: string;
  Got: array of TFieldInfo;
  K, F: LongInt;
begin
  Result := Db.GetDictionary(FileName, Names, Fields, OConvs, IConvs, Descs);
  if Result <> MV_OK then Exit;
  Result := Db.ListIndexes(FileName, Ix);
  if Result <> MV_OK then Exit;
  Got := nil;
  for K := 1 to DCount(Names, FM) do
  begin
    F := StrToIntDef(Part(Fields, FM, K), 0);
    if F < 1 then Continue;
    if F > Length(Got) then SetLength(Got, F);
    if Got[F - 1].Name = '' then                      { the first name a field has }
    begin
      Got[F - 1].Name := Part(Names, FM, K);
      Got[F - 1].OConv := Part(OConvs, FM, K);
      Got[F - 1].IConv := Part(IConvs, FM, K);
      Got[F - 1].Description := Part(Descs, FM, K);
    end
    else
    begin
      if Got[F - 1].Others <> '' then Got[F - 1].Others := Got[F - 1].Others + ', ';
      Got[F - 1].Others := Got[F - 1].Others + Part(Names, FM, K);
    end;
  end;
  for K := 1 to DCount(Ix, FM) do
  begin
    F := StrToIntDef(Part(Ix, FM, K), 0);
    if F < 1 then Continue;
    if F > Length(Got) then SetLength(Got, F);
    Got[F - 1].Indexed := True;
  end;
  SetLength(Info, Length(Got));
  for F := 0 to High(Got) do Info[F] := Got[F];
end;

function TRecordEdit.Render(F: LongInt; const Stored: string; out Plain: Boolean): string;
begin
  Plain := False;
  Result := Stored;
  if FAsStored or (Stored = '') or (F > Length(Info)) or (Info[F - 1].OConv = '') then Exit;
  if OConv(Stored, Info[F - 1].OConv, Result) <> MV_OK then
  begin
    Result := Stored;
    Plain := True;
  end;
end;

function TRecordEdit.MakeCell(F: LongInt; const Stored: string): TCell;
begin
  Result.Was := Stored;
  Result.Stored := Stored;
  Result.Shown := Render(F, Stored, Result.Plain);
  Result.Text := Result.Shown;
  Result.Bad := False;
  Result.Fixed := HasControl(Result.Text) or HasControl(Stored);
end;

procedure TRecordEdit.Grow(F: LongInt);
var
  Had, I: LongInt;
begin
  Had := Length(FFields);
  if F <= Had then Exit;
  SetLength(FFields, F);
  for I := Had to F - 1 do
  begin
    SetLength(FFields[I], 1, 1);
    FFields[I][0][0] := MakeCell(I + 1, '');
  end;
end;

procedure TRecordEdit.SetField(F: LongInt; const Stored: string);
var
  V, S, NV, NS: LongInt;
  Val: string;
begin
  Grow(F);
  NV := DCount(Stored, VM);
  if NV < 1 then NV := 1;
  FFields[F - 1] := nil;
  SetLength(FFields[F - 1], NV);
  for V := 1 to NV do
  begin
    Val := Part(Stored, VM, V);
    NS := DCount(Val, SVM);
    if NS < 1 then NS := 1;
    SetLength(FFields[F - 1][V - 1], NS);
    for S := 1 to NS do FFields[F - 1][V - 1][S - 1] := MakeCell(F, Part(Val, SVM, S));
  end;
end;

procedure TRecordEdit.Load(const FileName, RecId, Rec: string; New: Boolean);
var
  F: LongInt;
begin
  AFile := FileName;
  Id := RecId;
  Original := Rec;
  IsNew := New;
  FFields := nil;
  for F := 1 to DCount(Rec, FM) do SetField(F, Part(Rec, FM, F));
  Grow(Length(Info));                                    { every named field, empty or not }
end;

function TRecordEdit.FieldCount: LongInt;
begin
  Result := Length(FFields);
end;

function TRecordEdit.ValueCount(F: LongInt): LongInt;
begin
  if (F < 1) or (F > Length(FFields)) then Exit(1);
  Result := Length(FFields[F - 1]);
end;

function TRecordEdit.SubCount(F, V: LongInt): LongInt;
begin
  if (F < 1) or (F > Length(FFields)) or (V < 1) or (V > Length(FFields[F - 1])) then Exit(1);
  Result := Length(FFields[F - 1][V - 1]);
end;

function TRecordEdit.Cell(F, V, S: LongInt): TCell;
begin
  if (F < 1) or (F > Length(FFields)) or (V < 1) or (V > ValueCount(F)) or (S < 1) or (S > SubCount(F, V)) then
    Exit(MakeCell(F, ''));
  Result := FFields[F - 1][V - 1][S - 1];
end;

function TRecordEdit.Single(F: LongInt): Boolean;
begin
  Result := (ValueCount(F) = 1) and (SubCount(F, 1) = 1);
end;

function TRecordEdit.FieldText(F: LongInt): string;
var
  V, S: LongInt;
begin
  Result := '';
  for V := 1 to ValueCount(F) do
  begin
    if V > 1 then Result := Result + ' ' + ShowMarks(VM) + ' ';
    for S := 1 to SubCount(F, V) do
    begin
      if S > 1 then Result := Result + ' ' + ShowMarks(SVM) + ' ';
      Result := Result + StringReplace(StringReplace(Cell(F, V, S).Text, TM, ' ', [rfReplaceAll]), #10, ' ', [rfReplaceAll]);
    end;
  end;
end;

function TRecordEdit.Display(F: LongInt; const Stored: string): string;
var
  T: TRecordEdit;
begin
  T := TRecordEdit.Create;
  T.Info := Info;
  T.FAsStored := FAsStored;
  T.SetField(F, Stored);
  Result := T.FieldText(F);
  T.Free;
end;

function TRecordEdit.FieldName(F: LongInt): string;
begin
  Result := '';
  if (F >= 1) and (F <= Length(Info)) then Result := Info[F - 1].Name;
  if Result = '' then Result := 'field ' + IntToStr(F);
end;

{ a field with an output conversion and no input conversion stores what is typed as it is.  That is
  right for MCU (a city in capitals) and wrong for MD2 (13.50 would be stored in place of 1350):
  taken only when it would then show as it was typed, but for capitals. }
function TRecordEdit.ShowsAs(F: LongInt; const Text: string): Boolean;
var
  Out_, A, B: string;
begin
  if FAsStored or (Text = '') or (F > Length(Info)) or (Info[F - 1].OConv = '') then Exit(True);
  if OConv(Text, Info[F - 1].OConv, Out_) <> MV_OK then Exit(False);
  Result := (OConv(Text, 'MCU', A) = MV_OK) and (OConv(Out_, 'MCU', B) = MV_OK) and (A = B);
end;

procedure TRecordEdit.SetCell(F, V, S: LongInt; const Text: string);
var
  C: TCell;
  Code, Internal: string;
begin
  Grow(F);
  if (V > ValueCount(F)) or (S > SubCount(F, V)) then Exit;
  C := FFields[F - 1][V - 1][S - 1];
  if C.Fixed or (C.Text = Text) then Exit;
  C.Text := Text;
  C.Plain := False;
  C.Bad := False;
  Code := '';
  if (not FAsStored) and (F <= Length(Info)) then Code := Info[F - 1].IConv;
  if Text = C.Shown then
  begin
    { typed back as it was: a conversion need not lead back to what is stored }
    C.Stored := C.Was;
    Render(F, C.Was, C.Plain);
  end
  else if HasControl(Text) then
    C.Bad := True
  else if (Code = '') and not ShowsAs(F, Text) then
    C.Bad := True
  else if IConv(Text, Code, Internal) = MV_OK then
    C.Stored := Internal
  else
    C.Bad := True;
  FFields[F - 1][V - 1][S - 1] := C;
end;

procedure TRecordEdit.AddValue(F, AfterV: LongInt);
var
  I: LongInt;
begin
  Grow(F);
  if AfterV > ValueCount(F) then AfterV := ValueCount(F);
  SetLength(FFields[F - 1], Length(FFields[F - 1]) + 1);
  for I := High(FFields[F - 1]) downto AfterV + 1 do FFields[F - 1][I] := FFields[F - 1][I - 1];
  FFields[F - 1][AfterV] := nil;
  SetLength(FFields[F - 1][AfterV], 1);
  FFields[F - 1][AfterV][0] := MakeCell(F, '');
end;

procedure TRecordEdit.AddSub(F, V, AfterS: LongInt);
var
  I: LongInt;
  Cells: TCells;
begin
  Grow(F);
  if (V < 1) or (V > ValueCount(F)) then Exit;
  if AfterS > SubCount(F, V) then AfterS := SubCount(F, V);
  Cells := Copy(FFields[F - 1][V - 1]);
  SetLength(Cells, Length(Cells) + 1);
  for I := High(Cells) downto AfterS + 1 do Cells[I] := Cells[I - 1];
  Cells[AfterS] := MakeCell(F, '');
  FFields[F - 1][V - 1] := Cells;
end;

procedure TRecordEdit.RemoveCell(F, V, S: LongInt);
var
  I: LongInt;
  Cells: TCells;
begin
  if (F < 1) or (F > Length(FFields)) or (V < 1) or (V > ValueCount(F)) or (S < 1) or (S > SubCount(F, V)) then Exit;
  if SubCount(F, V) > 1 then
  begin
    Cells := Copy(FFields[F - 1][V - 1]);
    for I := S - 1 to High(Cells) - 1 do Cells[I] := Cells[I + 1];
    SetLength(Cells, Length(Cells) - 1);
    FFields[F - 1][V - 1] := Cells;
  end
  else if ValueCount(F) > 1 then
  begin
    for I := V - 1 to High(FFields[F - 1]) - 1 do FFields[F - 1][I] := FFields[F - 1][I + 1];
    SetLength(FFields[F - 1], Length(FFields[F - 1]) - 1);
  end
  else
    FFields[F - 1][0][0] := MakeCell(F, '');
end;

procedure TRecordEdit.SetAsStored(Yes: Boolean);
var
  F, V, S: LongInt;
  C: TCell;
  P: Boolean;
begin
  if Yes = FAsStored then Exit;
  FAsStored := Yes;
  for F := 1 to Length(FFields) do
    for V := 1 to ValueCount(F) do
      for S := 1 to SubCount(F, V) do
      begin
        C := FFields[F - 1][V - 1][S - 1];
        C.Shown := Render(F, C.Was, P);
        if not C.Bad then C.Text := Render(F, C.Stored, C.Plain);
        FFields[F - 1][V - 1][S - 1] := C;
      end;
end;

function StoredField(const Values: TValues): string;
var
  V, S: LongInt;
begin
  Result := '';
  for V := 0 to High(Values) do
  begin
    if V > 0 then Result := Result + VM;
    for S := 0 to High(Values[V]) do
    begin
      if S > 0 then Result := Result + SVM;
      Result := Result + Values[V][S].Stored;
    end;
  end;
end;

function TRecordEdit.Rec: string;
var
  F, N: LongInt;
begin
  Result := '';
  N := DCount(Original, FM);
  for F := 1 to Length(FFields) do
  begin
    if F > 1 then Result := Result + FM;
    Result := Result + StoredField(FFields[F - 1]);
  end;
  { as it was, to the last empty field, when nothing was changed }
  if (Length(FFields) >= N) and (TrimFields(Result) = TrimFields(Original)) then Result := Original
  else Result := TrimFields(Result);
end;

function TRecordEdit.FieldEdited(F: LongInt): Boolean;
var
  V, S: LongInt;
begin
  if (F < 1) or (F > Length(FFields)) then Exit(False);
  for V := 1 to ValueCount(F) do
    for S := 1 to SubCount(F, V) do
      if FFields[F - 1][V - 1][S - 1].Bad then Exit(True);
  Result := StoredField(FFields[F - 1]) <> Extract(Original, F);
end;

function TRecordEdit.FirstBad(out F, V, S: LongInt): Boolean;
var
  I, J, K: LongInt;
begin
  Result := False;
  F := 0; V := 0; S := 0;
  for I := 1 to Length(FFields) do
    for J := 1 to ValueCount(I) do
      for K := 1 to SubCount(I, J) do
        if FFields[I - 1][J - 1][K - 1].Bad then
        begin
          F := I; V := J; S := K;
          Exit(True);
        end;
end;

function TRecordEdit.Edited: Boolean;
var
  F, V, S: LongInt;
begin
  Result := IsNew or FirstBad(F, V, S) or (Rec <> Original);
end;

procedure TRecordEdit.Rebase(const Theirs: string; const GiveUp: TFieldNumbers);
var
  Mine, Merged, Before: string;
  Both, Only: TFieldNumbers;
  F, G, N: LongInt;
begin
  Mine := Rec;
  Before := Original;
  MergeRecords(Before, Mine, Theirs, Merged, Both, Only);
  for G in GiveUp do Merged := Replace(Merged, G, 0, 0, Extract(Theirs, G));
  Load(AFile, Id, Theirs, False);
  N := DCount(Merged, FM);
  if Length(FFields) > N then N := Length(FFields);
  for F := 1 to N do
    if Extract(Merged, F) <> Extract(Theirs, F) then SetField(F, Extract(Merged, F));
end;

function TRecordEdit.ShownRecord: string;
var
  F, V, S: LongInt;
begin
  Result := '';
  for F := 1 to Length(FFields) do
  begin
    if F > 1 then Result := Result + FM;
    for V := 1 to ValueCount(F) do
    begin
      if V > 1 then Result := Result + VM;
      for S := 1 to SubCount(F, V) do
      begin
        if S > 1 then Result := Result + SVM;
        Result := Result + FFields[F - 1][V - 1][S - 1].Text;
      end;
    end;
  end;
  Result := TrimFields(Result);
end;

{ ------------------------------------------------------------------ saving }

procedure Add(var List: TFieldNumbers; F: LongInt);
begin
  SetLength(List, Length(List) + 1);
  List[High(List)] := F;
end;

procedure MergeRecords(const Orig, Mine, Theirs: string; out Merged: string; out Both, OnlyTheirs: TFieldNumbers);
var
  F, N: LongInt;
  O, M, T: string;
begin
  Both := nil;
  OnlyTheirs := nil;
  Merged := Theirs;
  N := DCount(Orig, FM);
  if DCount(Mine, FM) > N then N := DCount(Mine, FM);
  if DCount(Theirs, FM) > N then N := DCount(Theirs, FM);
  for F := 1 to N do
  begin
    O := Extract(Orig, F);
    M := Extract(Mine, F);
    T := Extract(Theirs, F);
    if M = T then Continue;
    if M = O then
      Add(OnlyTheirs, F)
    else
    begin
      if T <> O then Add(Both, F);
      Merged := Replace(Merged, F, 0, 0, M);
    end;
  end;
  if Merged <> Theirs then Merged := TrimFields(Merged);
end;

const
  LOCK_WAIT = 2000;

function SaveEdit(Db: TMvDatabase; Edit: TRecordEdit; out Others: TFieldNumbers; out Theirs, Why: string;
                  var Undo: TUndo): TSaveResult;
var
  St: LongInt;
  There: Boolean;
  Merged: string;
  Both: TFieldNumbers;
begin
  Others := nil;
  Both := nil;
  Why := '';
  St := Db.ReadU(Edit.AFile, Edit.Id, Theirs, LOCK_WAIT);
  if (St <> MV_OK) and (St <> MV_NOT_FOUND) then
  begin
    Why := Plain(St, Db.LastError);
    Db.Unlock(Edit.AFile, Edit.Id);                      { a read may fail with the lock taken }
    Exit(srFailed);
  end;
  There := St = MV_OK;
  Result := srSaved;
  if There and Edit.IsNew then
  begin
    { the same record written already, its answer lost on the way: saved }
    if Theirs <> Edit.Rec then Result := srTaken;
  end
  else if (not There) and (not Edit.IsNew) then
    Result := srDeleted;
  if There then
    MergeRecords(Edit.Original, Edit.Rec, Theirs, Merged, Both, Others)
  else
    Merged := Edit.Rec;
  if (Result = srSaved) and (Length(Both) > 0) then
  begin
    Result := srConflict;
    Others := Both;
  end;
  if Result <> srSaved then
  begin
    Db.Unlock(Edit.AFile, Edit.Id);
    Exit;
  end;
  if There and (Merged = Theirs) then
    Db.Unlock(Edit.AFile, Edit.Id)                       { nothing left to write }
  else
  begin
    if Db.Write(Edit.AFile, Edit.Id, Merged) <> MV_OK then      { Write lets go of the lock }
    begin
      Why := Plain(Db.LastStatus, Db.LastError);         { before Unlock, which has an answer of its own }
      Db.Unlock(Edit.AFile, Edit.Id);
      Exit(srFailed);
    end;
    if There then Undo.Kind := ukChange else Undo.Kind := ukNew;
    Undo.AFile := Edit.AFile;
    Undo.Id := Edit.Id;
    Undo.Before := Theirs;
    Undo.After := Merged;
    if not There then Undo.Before := '';
  end;
  Edit.Load(Edit.AFile, Edit.Id, Merged, False);
end;

function DropRecord(Db: TMvDatabase; const AFile, Id, AsRead: string; out Theirs, Why: string; var Undo: TUndo): TDropResult;
var
  St: LongInt;
begin
  Why := '';
  St := Db.ReadU(AFile, Id, Theirs, LOCK_WAIT);
  if (St <> MV_OK) and (St <> MV_NOT_FOUND) then
  begin
    Why := Plain(St, Db.LastError);
    Db.Unlock(AFile, Id);
    Exit(drFailed);
  end;
  if St = MV_NOT_FOUND then
    Result := drGone
  else if Theirs <> AsRead then
    Result := drChanged
  else
  begin
    if Db.DeleteRecord(AFile, Id) = MV_OK then           { lets go of the lock too }
    begin
      Undo.Kind := ukDelete;
      Undo.AFile := AFile;
      Undo.Id := Id;
      Undo.Before := Theirs;
      Undo.After := '';
      Exit(drDeleted);
    end;
    Why := Plain(Db.LastStatus, Db.LastError);
    Db.Unlock(AFile, Id);
    Exit(drFailed);
  end;
  Db.Unlock(AFile, Id);
end;

function UndoLast(Db: TMvDatabase; var Undo: TUndo; out Why: string): TUndoResult;
var
  St: LongInt;
  Now_: string;
begin
  Why := '';
  if Undo.Kind = ukNone then Exit(urDone);
  St := Db.ReadU(Undo.AFile, Undo.Id, Now_, LOCK_WAIT);
  if (St <> MV_OK) and (St <> MV_NOT_FOUND) then
  begin
    Why := Plain(St, Db.LastError);
    Db.Unlock(Undo.AFile, Undo.Id);
    Exit(urFailed);
  end;
  if ((St = MV_OK) = (Undo.Kind = ukDelete)) or ((St = MV_OK) and (Now_ <> Undo.After)) then
  begin
    Db.Unlock(Undo.AFile, Undo.Id);
    Exit(urChanged);
  end;
  if Undo.Kind = ukNew then
    St := Db.DeleteRecord(Undo.AFile, Undo.Id)
  else
    St := Db.Write(Undo.AFile, Undo.Id, Undo.Before);
  if St <> MV_OK then
  begin
    Why := Plain(St, Db.LastError);
    Db.Unlock(Undo.AFile, Undo.Id);
    Exit(urFailed);
  end;
  Undo := Default(TUndo);
  Result := urDone;
end;

{ ------------------------------------------------------------------ words }

function Plain(St: LongInt; const Detail: string): string;
begin
  case St of
    MV_OK: Result := '';
    MV_NOT_FOUND: Result := 'Nothing was found.';
    MV_LOCKED: Result := 'Another program is working on it at the moment. Try again shortly.';
    MV_NO_FILE: Result := 'The database does not have this file any more. Press Connect to see its files.';
    MV_BAD_NAME: Result := 'An id is 1 to 255 bytes of text, without control characters.';
    MV_BAD_UTF8: Result := 'The text is not valid UTF-8, so the database does not take it.';
    MV_NOT_OPEN: Result := 'There is no connection. Press Connect.';
    MV_IN_USE: Result := 'Another program has the database open.';
    MV_IO: Result := 'The server could not read or write its disk (' + Detail + ').';
    MV_CORRUPT: Result := 'The file is damaged. Whoever runs the server can check it with mvmini-server --check.';
    MV_PROTOCOL: Result := 'What answers there does not speak as an MV Mini server does (' + Detail + ').';
    MV_NETWORK: Result := 'The server cannot be reached (' + Detail + '). Check that it runs, and press Connect.';
    MV_DENIED: Result := 'The server did not allow it. Check the token (' + Detail + ').';
    MV_TOO_LARGE: Result := 'That is more than the database takes at once.';
    MV_FULL: Result := 'The file is full: it has a limit (' + Detail + ').';
    MV_REFUSED: Result := 'The server''s own rules refused it: ' + Detail;
    MV_VERSION: Result := 'The server and this program are of versions that do not fit together (' + Detail + ').';
  else
    Result := Detail;
    if Result = '' then Result := StatusText(St);
    if Result <> '' then Result := UpperCase(Copy(Result, 1, 1)) + Copy(Result, 2, MaxInt);
  end;
end;

{ ------------------------------------------------------------------ for other programs }

function ConvertRecord(Edit: TRecordEdit; const Rec: string): string;
var
  F, V, S: LongInt;
  Fld, Val, OneF, OneV: string;
  P: Boolean;
begin
  if Edit.AsStored then Exit(Rec);
  Result := '';
  for F := 1 to DCount(Rec, FM) do
  begin
    Fld := Part(Rec, FM, F);
    OneF := '';
    for V := 1 to DCount(Fld, VM) do
    begin
      Val := Part(Fld, VM, V);
      OneV := '';
      for S := 1 to DCount(Val, SVM) do
      begin
        if S > 1 then OneV := OneV + SVM;
        OneV := OneV + Edit.Render(F, Part(Val, SVM, S), P);
      end;
      if V > 1 then OneF := OneF + VM;
      OneF := OneF + OneV;
    end;
    if F > 1 then Result := Result + FM;
    Result := Result + OneF;
  end;
end;

function Labels(Edit: TRecordEdit; const Recs: array of string): TStringArray;
var
  R: string;
  F, N: LongInt;
begin
  N := Length(Edit.Info);
  for R in Recs do
    if DCount(R, FM) > N then N := DCount(R, FM);
  Result := nil;
  SetLength(Result, N);
  for F := 1 to N do
  begin
    if F <= Length(Edit.Info) then Result[F - 1] := Edit.Info[F - 1].Name;
    if Result[F - 1] = '' then Result[F - 1] := 'F' + IntToStr(F);
  end;
end;

{ As mvcsv writes it: the id, then the fields by name; ; between values. }
function ExportCsv(Edit: TRecordEdit; const Ids, Recs: array of string): string;
var
  Names: TStringArray;
  I, F: LongInt;
  V: string;
begin
  Names := Labels(Edit, Recs);
  Result := CsvCell('ID');
  for F := 0 to High(Names) do Result := Result + ',' + CsvCell(Names[F]);
  Result := Result + LineEnding;
  for I := 0 to High(Ids) do
  begin
    Result := Result + CsvCell(Ids[I]);
    for F := 1 to Length(Names) do
    begin
      V := Extract(Recs[I], F);
      V := StringReplace(StringReplace(StringReplace(V, VM, ';', [rfReplaceAll]), SVM, '\', [rfReplaceAll]), TM, ' ', [rfReplaceAll]);
      Result := Result + ',' + CsvCell(V);
    end;
    Result := Result + LineEnding;
  end;
end;

function ReadRecords(Db: TMvDatabase; const AFile: string; const Ids: TStringArray; out Got, Recs: TStringArray;
                     out Why: string): Boolean;
var
  At, I, N, K, St: LongInt;
  Missing: string;
  Some_, Read_, Gone: TStringArray;
begin
  Why := '';
  Got := nil;
  Recs := nil;
  SetLength(Got, Length(Ids));
  SetLength(Recs, Length(Ids));
  N := 0;
  At := 0;
  while At < Length(Ids) do
  begin
    Some_ := Copy(Ids, At, 200);
    St := Db.ReadMany(AFile, Join(Some_, FM), Read_, Missing);
    if (St <> MV_OK) and (St <> MV_NOT_FOUND) then
    begin
      Why := Plain(St, Db.LastError);
      Exit(False);
    end;
    Gone := SplitMarks(Missing, FM);
    K := 0;                                              { the missing ones come in the order asked for }
    for I := 0 to High(Some_) do
      if (K < Length(Gone)) and (Gone[K] = Some_[I]) then
        Inc(K)
      else
      begin
        Got[N] := Some_[I];
        if I < Length(Read_) then Recs[N] := Read_[I];
        Inc(N);
      end;
    At := At + Length(Some_);
  end;
  SetLength(Got, N);
  SetLength(Recs, N);
  Result := True;
end;

procedure PutText(const Path, Text: string; Mode: Word);
var
  F: TFileStream;
begin
  F := TFileStream.Create(Path, Mode);
  try
    if Text <> '' then F.WriteBuffer(Text[1], Length(Text));
    if Mode <> fmCreate then F.Size := Length(Text);
    if not FileFlush(F.Handle) then raise EWriteError.Create('the file could not be written to the disk');
  finally
    F.Free;
  end;
end;

{ Written whole beside FileName first, then given its name: when it fails, the file that was there
  (an earlier export) is still there.  Only where nothing can be made beside it is it written over. }
function WriteText(const FileName, Text: string; out Why: string): Boolean;
var
  Name_, Part_: string;
  N: LongInt;
  H: THandle;
{$IFDEF UNIX}
  St: Stat;
  To_: string;
{$ENDIF}
begin
  Why := '';
  Name_ := FileName;
{$IFDEF UNIX}
  { a link stays a link: the file it points at is the one replaced }
  N := 0;
  while N < 10 do
  begin
    To_ := fpReadLink(Name_);
    if To_ = '' then Break;
    if To_[1] <> '/' then To_ := ExtractFilePath(Name_) + To_;
    Name_ := To_;
    Inc(N);
  end;
{$ENDIF}
  N := 0;
  repeat
    Inc(N);
    Part_ := Name_ + '.part' + IntToStr(N);
  until not PathExists(Part_);
  Result := False;
  try
    if FileExists(Name_) then
    begin
      H := FileCreate(Part_);
      if H = THandle(-1) then
      begin
        PutText(Name_, Text, fmOpenReadWrite);
        Exit(True);
      end;
      FileClose(H);
    end;
    PutText(Part_, Text, fmCreate);
{$IFDEF UNIX}
    { who may read it stays as it was }
    if FpStat(Name_, St) = 0 then FpChmod(Part_, St.st_mode and &777);
{$ENDIF}
    Result := RenamePath(Part_, Name_);
    if not Result then Why := FileName + ': ' + FsErrText(fpgeterrno);
  except
    on Ex: Exception do Why := Ex.Message;
  end;
  if not Result and PathExists(Part_) then DeleteFile(Part_);
end;

function ExportJson(Edit: TRecordEdit; const Ids, Recs: array of string): string;
var
  Names: string;
  I: LongInt;
begin
  Names := string.Join(FM, Labels(Edit, Recs));
  if Length(Ids) = 1 then Exit(RecordToJson(Ids[0], Recs[0], Names) + LineEnding);
  Result := '[';
  for I := 0 to High(Ids) do
  begin
    if I > 0 then Result := Result + ',';
    Result := Result + LineEnding + '  ' + RecordToJson(Ids[I], Recs[I], Names);
  end;
  Result := Result + LineEnding + ']' + LineEnding;
end;

end.
