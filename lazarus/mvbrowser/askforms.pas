{ AskForms -- the browser's questions: one with a button for each answer (Choose), and the one
  where two people changed the same fields of a record (AskConflict).  The windows are made in
  code, like the main one. }
unit AskForms;

{$mode objfpc}{$H+}

interface

uses Classes, SysUtils, Forms, Controls, StdCtrls, ExtCtrls, Grids, MvMini, RecEdit;

{ The number of the answer picked, from 0.  Default is the one Enter picks; Esc and closing the
  window pick the last. }
function Choose(const Title, Text: string; const Answers: array of string; Default: LongInt = 0): LongInt;

{ The fields of Both with what they held when the record was opened, what the other person made of
  them and what this one did.  True: save, with GiveUp the fields where the other's stays. }
function AskConflict(Edit: TRecordEdit; const Theirs: string; const Both: TFieldNumbers; out GiveUp: TFieldNumbers): Boolean;

implementation

const
  mrFirst = 100;

function MakeForm(const Title: string): TForm;
begin
  Result := TForm.CreateNew(nil);
  Result.Caption := Title;
  Result.Position := poOwnerFormCenter;
  Result.PopupParent := Screen.ActiveCustomForm;
  Result.ChildSizing.LeftRightSpacing := 14;
  Result.ChildSizing.TopBottomSpacing := 14;
  Result.ChildSizing.VerticalSpacing := 12;
end;

function MakeText(F: TForm; const Text: string; W: LongInt): TLabel;
begin
  Result := TLabel.Create(F);
  Result.Parent := F;
  Result.Constraints.MinWidth := W;
  Result.Constraints.MaxWidth := W;
  Result.WordWrap := True;
  Result.Caption := Text;
end;

function MakeAnswers(F: TForm; const Answers: array of string; Default: LongInt): TPanel;
var
  I: LongInt;
  B: TButton;
begin
  Result := TPanel.Create(F);
  Result.Parent := F;
  Result.BevelOuter := bvNone;
  Result.AutoSize := True;
  Result.ChildSizing.Layout := cclLeftToRightThenTopToBottom;
  Result.ChildSizing.ControlsPerLine := 99;
  Result.ChildSizing.HorizontalSpacing := 8;
  for I := 0 to High(Answers) do
  begin
    B := TButton.Create(F);
    B.Parent := Result;
    B.AutoSize := True;
    B.Constraints.MinWidth := 90;
    B.Caption := Answers[I];
    B.ModalResult := mrFirst + I;
    B.Default := I = Default;
    B.Cancel := I = High(Answers);
    if I = Default then F.ActiveControl := B;
  end;
end;

function Choose(const Title, Text: string; const Answers: array of string; Default: LongInt): LongInt;
var
  F: TForm;
begin
  F := MakeForm(Title);
  try
    F.BorderStyle := bsDialog;
    F.ChildSizing.Layout := cclTopToBottomThenLeftToRight;
    F.ChildSizing.ControlsPerLine := 99;
    MakeText(F, Text, 460);
    MakeAnswers(F, Answers, Default);
    F.AutoSize := True;
    Result := F.ShowModal - mrFirst;
    if (Result < 0) or (Result > High(Answers)) then Result := High(Answers);
  finally
    F.Free;
  end;
end;

function AskConflict(Edit: TRecordEdit; const Theirs: string; const Both: TFieldNumbers; out GiveUp: TFieldNumbers): Boolean;
var
  F: TForm;
  G: TStringGrid;
  T: TLabel;
  A: TPanel;
  I: LongInt;

  procedure Column(const Caption: string; W: LongInt);
  begin
    with G.Columns.Add do
    begin
      Title.Caption := Caption;
      Width := W;
      ReadOnly := True;
    end;
  end;

begin
  GiveUp := nil;
  F := MakeForm('Two people changed this record');
  try
    F.Width := 820;
    F.Height := 360;
    T := MakeText(F, Edit.AFile + ' ' + Edit.Id + ' was changed by somebody else since you opened it, in the same fields as ' +
                  'you. Untick a field to keep theirs. Nothing is saved until you press Save.', 780);
    T.Align := alTop;
    A := MakeAnswers(F, ['Save', 'Go back'], 1);
    A.Align := alBottom;
    G := TStringGrid.Create(F);
    G.Parent := F;
    G.Align := alClient;
    G.FixedCols := 0;
    G.Options := G.Options + [goEditing, goColSizing] - [goRangeSelect];
    Column('Field', 130);
    Column('When you opened it', 180);
    Column('Theirs', 180);
    Column('Yours', 180);
    Column('Keep yours', 90);
    G.Columns[4].ReadOnly := False;
    G.Columns[4].ButtonStyle := cbsCheckboxColumn;
    G.RowCount := Length(Both) + 1;
    for I := 0 to High(Both) do
    begin
      G.Cells[0, I + 1] := Edit.FieldName(Both[I]);
      G.Cells[1, I + 1] := Edit.Display(Both[I], Extract(Edit.Original, Both[I]));
      G.Cells[2, I + 1] := Edit.Display(Both[I], Extract(Theirs, Both[I]));
      G.Cells[3, I + 1] := Edit.FieldText(Both[I]);
      G.Cells[4, I + 1] := '1';
    end;
    Result := F.ShowModal = mrFirst;
    if Result then
      for I := 0 to High(Both) do
        if G.Cells[4, I + 1] <> '1' then
        begin
          SetLength(GiveUp, Length(GiveUp) + 1);
          GiveUp[High(GiveUp)] := Both[I];
        end;
  finally
    F.Free;
  end;
end;

end.
