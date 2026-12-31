{ The browser's window.  The controls are made in FormCreate, in code, so the example reads
  top to bottom without the form designer; mainform.lfm holds only the form itself.

  Connect      WHERE (HOST:PORT, tls:HOST:PORT or unix:/PATH; default $MVMINI_WHERE) and the
               token (default $MVMINI_TOKEN, on Windows else the one saved for that server; TLS roots from $MVMINI_TLS_CA)
  Files        every file; pick one to list its ids, 500 at a time (More for the next 500)
  Record       one row per field: its number, its dictionary name, and its value through the
               dictionary's output conversion.  Marks show as ] (values) and \ (subvalues).
               Edit values, then Save: the record is locked (ReadU), each changed value goes
               through its field's input conversion, and Write stores it and unlocks it.  The
               empty last row adds a field.
  New, Delete  a record: New asks for an id (empty: the file's next id).

    mvbrowser [WHERE [FILE [ID]]]      connects at once, and opens that file and record }
unit MainForm;

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, StdCtrls, ExtCtrls, Grids, Dialogs, MvMini, MvSaved;

type
  TBrowserForm = class(TForm)
    procedure FormCreate(Sender: TObject);
    procedure FormDestroy(Sender: TObject);
  private
    Db: TMvDatabase;
    WhereEdit, TokenEdit: TEdit;
    ConnectButton, MoreButton, SaveButton, NewButton, DeleteButton, ReloadButton: TButton;
    FileList, IdList: TListBox;
    Grid: TStringGrid;
    StatusLabel: TLabel;
    CurFile, CurId, LastId: string;
    GivenFor, GivenToken: string;           { the token put in the box by itself, and the address it is for }
    Shown: TStringArray;                    { each row's value as first shown }
    DictNames, DictConvIn, DictConvOut: TStringArray;   { by field number - 1 }
    procedure ConnectClick(Sender: TObject);
    procedure FileClick(Sender: TObject);
    procedure IdClick(Sender: TObject);
    procedure MoreClick(Sender: TObject);
    procedure SaveClick(Sender: TObject);
    procedure NewClick(Sender: TObject);
    procedure DeleteClick(Sender: TObject);
    procedure ReloadClick(Sender: TObject);
    procedure Say(const Msg: string);
    function Problem(St: LongInt): Boolean;
    procedure LoadDictionary;
    procedure LoadIds(More: Boolean);
    procedure ShowRecord;
    procedure StartUp(Data: PtrInt);
    function Pick(List: TListBox; const Item: string): Boolean;
  end;

var
  BrowserForm: TBrowserForm;

implementation

{$R *.lfm}

function MakeButton(Owner: TWinControl; const Caption: string; Handler: TNotifyEvent): TButton;
begin
  Result := TButton.Create(Owner);
  Result.Parent := Owner;
  Result.Caption := Caption;
  Result.AutoSize := True;
  Result.BorderSpacing.Around := 4;
  Result.OnClick := Handler;
end;

{ marks shown as ] and \, and back }
function Unshow(const S: string): string;
var
  I: LongInt;
begin
  Result := S;
  for I := 1 to Length(Result) do
    case Result[I] of
      ']': Result[I] := VM;
      '\': Result[I] := SVM;
    end;
end;

procedure TBrowserForm.FormCreate(Sender: TObject);
var
  TopBar, ButtonBar, FilePanel, Middle: TPanel;
  L: TLabel;
begin
  Db := TMvDatabase.Create;

  TopBar := TPanel.Create(Self);
  TopBar.Parent := Self;
  TopBar.Align := alTop;
  TopBar.AutoSize := True;
  TopBar.BevelOuter := bvNone;
  { the controls of a row, left to right in the order they are made }
  TopBar.ChildSizing.Layout := cclLeftToRightThenTopToBottom;
  TopBar.ChildSizing.ControlsPerLine := 99;
  L := TLabel.Create(Self); L.Parent := TopBar; L.Caption := 'Server';
  L.BorderSpacing.Around := 4;
  WhereEdit := TEdit.Create(Self);
  WhereEdit.Parent := TopBar; WhereEdit.Constraints.MinWidth := 240;
  WhereEdit.BorderSpacing.Around := 4;
  WhereEdit.Text := GetEnvironmentVariable('MVMINI_WHERE');
  if WhereEdit.Text = '' then WhereEdit.Text := '127.0.0.1:7171';
  L := TLabel.Create(Self); L.Parent := TopBar; L.Caption := 'Token';
  L.BorderSpacing.Around := 4;
  TokenEdit := TEdit.Create(Self);
  TokenEdit.Parent := TopBar; TokenEdit.Constraints.MinWidth := 240;
  TokenEdit.BorderSpacing.Around := 4;
  TokenEdit.PasswordChar := '*';
  GivenFor := WhereEdit.Text;
  GivenToken := EnvToken(GivenFor);
  TokenEdit.Text := GivenToken;
  ConnectButton := MakeButton(TopBar, 'Connect', @ConnectClick);

  StatusLabel := TLabel.Create(Self);
  StatusLabel.Parent := Self;
  StatusLabel.Align := alBottom;
  StatusLabel.BorderSpacing.Around := 4;
  StatusLabel.Caption := 'Not connected.';

  ButtonBar := TPanel.Create(Self);
  ButtonBar.Parent := Self;
  ButtonBar.Align := alBottom;
  ButtonBar.AutoSize := True;
  ButtonBar.BevelOuter := bvNone;
  ButtonBar.ChildSizing.Layout := cclLeftToRightThenTopToBottom;
  ButtonBar.ChildSizing.ControlsPerLine := 99;
  ReloadButton := MakeButton(ButtonBar, 'Reload', @ReloadClick);
  SaveButton := MakeButton(ButtonBar, 'Save', @SaveClick);
  NewButton := MakeButton(ButtonBar, 'New', @NewClick);
  DeleteButton := MakeButton(ButtonBar, 'Delete', @DeleteClick);

  FilePanel := TPanel.Create(Self);
  FilePanel.Parent := Self; FilePanel.Align := alLeft; FilePanel.Width := 180; FilePanel.BevelOuter := bvNone;
  L := TLabel.Create(Self); L.Parent := FilePanel; L.Align := alTop; L.Caption := 'Files';
  L.BorderSpacing.Around := 4;
  FileList := TListBox.Create(Self);
  FileList.Parent := FilePanel; FileList.Align := alClient; FileList.BorderSpacing.Around := 4;
  FileList.OnClick := @FileClick;

  Middle := TPanel.Create(Self);
  Middle.Parent := Self; Middle.Align := alLeft; Middle.Width := 200; Middle.Left := 200;
  Middle.BevelOuter := bvNone;
  L := TLabel.Create(Self); L.Parent := Middle; L.Align := alTop; L.Caption := 'Records';
  L.BorderSpacing.Around := 4;
  MoreButton := TButton.Create(Self);
  MoreButton.Parent := Middle; MoreButton.Align := alBottom; MoreButton.Caption := 'More';
  MoreButton.BorderSpacing.Around := 4; MoreButton.OnClick := @MoreClick;
  IdList := TListBox.Create(Self);
  IdList.Parent := Middle; IdList.Align := alClient; IdList.BorderSpacing.Around := 4;
  IdList.OnClick := @IdClick;

  Grid := TStringGrid.Create(Self);
  Grid.Parent := Self;
  Grid.Align := alClient;
  Grid.BorderSpacing.Around := 4;
  Grid.FixedCols := 0;
  Grid.RowCount := 1;
  Grid.Options := Grid.Options + [goEditing, goColSizing] - [goRangeSelect];
  with Grid.Columns.Add do begin Title.Caption := 'Field'; Width := 50; ReadOnly := True; SizePriority := 0; end;
  with Grid.Columns.Add do begin Title.Caption := 'Name'; Width := 140; ReadOnly := True; SizePriority := 0; end;
  with Grid.Columns.Add do begin Title.Caption := 'Value'; Width := 400; end;
  Grid.AutoFillColumns := True;

  if ParamStr(1) <> '' then
  begin
    WhereEdit.Text := ParamStr(1);
    Application.QueueAsyncCall(@StartUp, 0);     { once the window is up }
  end;
end;

function TBrowserForm.Pick(List: TListBox; const Item: string): Boolean;
begin
  List.ItemIndex := List.Items.IndexOf(Item);
  Result := List.ItemIndex >= 0;
  if Result then List.OnClick(List);
end;

procedure TBrowserForm.StartUp(Data: PtrInt);
begin
  ConnectClick(nil);
  if Db.IsOpen and (ParamStr(2) <> '') then
    if Pick(FileList, ParamStr(2)) and (ParamStr(3) <> '') then Pick(IdList, ParamStr(3));
end;

procedure TBrowserForm.FormDestroy(Sender: TObject);
begin
  Db.Free;
end;

procedure TBrowserForm.Say(const Msg: string);
begin
  StatusLabel.Caption := Msg;
end;

{ True (and the reason shown) when St is a failure }
function TBrowserForm.Problem(St: LongInt): Boolean;
begin
  Result := St <> MV_OK;
  if Result then Say(StatusName(St) + ': ' + Db.LastError);
end;

procedure TBrowserForm.ConnectClick(Sender: TObject);
var
  Names: string;
  I: LongInt;
begin
  Db.Close;
  FileList.Clear;
  IdList.Clear;
  Grid.RowCount := 1;
  { another address, the token still the one put in for the last: its own, never the last one's }
  if (TokenEdit.Text = '') or ((TokenEdit.Text = GivenToken) and (WhereEdit.Text <> GivenFor)) then
  begin
    GivenFor := WhereEdit.Text;
    GivenToken := EnvToken(GivenFor);
    TokenEdit.Text := GivenToken;
  end;
  if Problem(Db.ConnectTo(WhereEdit.Text, TokenEdit.Text, GetEnvironmentVariable('MVMINI_TLS_CA'))) then Exit;
  if Problem(Db.ListFiles(Names)) then Exit;
  for I := 1 to DCount(Names, FM) do FileList.Items.Add(Part(Names, FM, I));
  Say('Connected to mvmini-server ' + Db.ServerVersion + ' at ' + WhereEdit.Text + ': ' +
      IntToStr(FileList.Count) + ' files.');
end;

procedure TBrowserForm.LoadDictionary;
var
  Names, Fields, OConvs, IConvs, Descs: string;
  K, F: LongInt;
begin
  DictNames := nil; DictConvIn := nil; DictConvOut := nil;
  if Db.GetDictionary(CurFile, Names, Fields, OConvs, IConvs, Descs) <> MV_OK then Exit;
  for K := 1 to DCount(Names, FM) do
  begin
    F := StrToIntDef(Part(Fields, FM, K), 0);
    if F < 1 then Continue;
    if F > Length(DictNames) then
    begin
      SetLength(DictNames, F); SetLength(DictConvIn, F); SetLength(DictConvOut, F);
    end;
    if DictNames[F - 1] = '' then           { the first name a field has }
    begin
      DictNames[F - 1] := Part(Names, FM, K);
      DictConvOut[F - 1] := Part(OConvs, FM, K);
      DictConvIn[F - 1] := Part(IConvs, FM, K);
    end;
  end;
end;

procedure TBrowserForm.LoadIds(More: Boolean);
var
  Ids: string;
  I, N: LongInt;
begin
  if not More then
  begin
    IdList.Clear;
    LastId := '';
  end;
  if Problem(Db.SelectPage(CurFile, LastId, 500, Ids)) then Exit;
  N := DCount(Ids, FM);
  for I := 1 to N do IdList.Items.Add(Part(Ids, FM, I));
  if N > 0 then LastId := Part(Ids, FM, N);
  MoreButton.Enabled := N = 500;
  if Db.Count(CurFile, N) = MV_OK then
    Say(CurFile + ': ' + IntToStr(N) + ' records, ' + IntToStr(IdList.Count) + ' listed.');
end;

procedure TBrowserForm.FileClick(Sender: TObject);
begin
  if FileList.ItemIndex < 0 then Exit;
  CurFile := FileList.Items[FileList.ItemIndex];
  CurId := '';
  Grid.RowCount := 1;
  LoadDictionary;
  LoadIds(False);
end;

procedure TBrowserForm.MoreClick(Sender: TObject);
begin
  if CurFile <> '' then LoadIds(True);
end;

procedure TBrowserForm.ShowRecord;
var
  Rec, V, Out_: string;
  N, F: LongInt;
begin
  Grid.RowCount := 1;
  if Problem(Db.Read(CurFile, CurId, Rec)) then Exit;
  N := DCount(Rec, FM);
  if Length(DictNames) > N then N := Length(DictNames);   { every named field, empty or not }
  Grid.RowCount := N + 2;                                    { and an empty row to add one }
  SetLength(Shown, N + 2);
  for F := 1 to N + 1 do
  begin
    V := Extract(Rec, F);
    Grid.Cells[0, F] := IntToStr(F);
    Grid.Cells[1, F] := '';
    if F <= Length(DictNames) then
    begin
      Grid.Cells[1, F] := DictNames[F - 1];
      if OConv(V, DictConvOut[F - 1], Out_) = MV_OK then V := Out_;
    end;
    Grid.Cells[2, F] := ShowMarks(V);
    Shown[F] := Grid.Cells[2, F];
  end;
  Say(CurFile + ' ' + CurId + ': ' + IntToStr(DCount(Rec, FM)) + ' fields.');
end;

procedure TBrowserForm.IdClick(Sender: TObject);
begin
  if IdList.ItemIndex < 0 then Exit;
  CurId := IdList.Items[IdList.ItemIndex];
  ShowRecord;
end;

procedure TBrowserForm.ReloadClick(Sender: TObject);
begin
  if (CurFile <> '') and (CurId <> '') then ShowRecord;
end;

procedure TBrowserForm.SaveClick(Sender: TObject);
var
  Rec, V, Internal, Conv: string;
  St, F, NChanged: LongInt;
begin
  if (CurFile = '') or (CurId = '') then Exit;
  { lock it, and start from the record as it is now }
  St := Db.ReadU(CurFile, CurId, Rec, 2000);
  if (St <> MV_OK) and (St <> MV_NOT_FOUND) then
  begin
    Problem(St);
    Exit;
  end;
  NChanged := 0;
  for F := 1 to Grid.RowCount - 1 do
  begin
    if Grid.Cells[2, F] = Shown[F] then Continue;
    V := Unshow(Grid.Cells[2, F]);
    Conv := '';
    if F <= Length(DictConvIn) then Conv := DictConvIn[F - 1];
    if IConv(V, Conv, Internal) <> MV_OK then
    begin
      Db.Unlock(CurFile, CurId);
      Say('Field ' + IntToStr(F) + ': "' + Grid.Cells[2, F] + '" does not convert with ' + Conv + '. Nothing saved.');
      Exit;
    end;
    Rec := Replace(Rec, F, 0, 0, Internal);
    Inc(NChanged);
  end;
  while Copy(Rec, Length(Rec), 1) = FM do Rec := Copy(Rec, 1, Length(Rec) - 1);
  if Problem(Db.Write(CurFile, CurId, Rec)) then             { Write releases the lock }
  begin
    Db.Unlock(CurFile, CurId);
    Exit;
  end;
  ShowRecord;
  Say('Saved ' + CurId + ': ' + IntToStr(NChanged) + ' field(s) changed.');
end;

procedure TBrowserForm.NewClick(Sender: TObject);
var
  Id: string;
begin
  if CurFile = '' then Exit;
  Id := '';
  if not InputQuery('New record in ' + CurFile, 'Id (empty: the next number)', Id) then Exit;
  if Id = '' then
    if Problem(Db.NextId(CurFile, Id)) then Exit;
  if Db.Exists(CurFile, Id) = MV_OK then
  begin
    Say(CurFile + ' has a record ' + Id + ' already.');
    Exit;
  end;
  if Problem(Db.Write(CurFile, Id, '')) then Exit;
  IdList.Items.Add(Id);
  IdList.ItemIndex := IdList.Count - 1;
  CurId := Id;
  ShowRecord;
end;

procedure TBrowserForm.DeleteClick(Sender: TObject);
begin
  if (CurFile = '') or (CurId = '') then Exit;
  if MessageDlg('Delete record ' + CurId + ' of ' + CurFile + '?', mtConfirmation, [mbYes, mbNo], 0) <> mrYes then Exit;
  if Problem(Db.DeleteRecord(CurFile, CurId)) then Exit;
  if IdList.ItemIndex >= 0 then IdList.Items.Delete(IdList.ItemIndex);
  Say('Deleted ' + CurId + '.');
  CurId := '';
  Grid.RowCount := 1;
end;

end.
