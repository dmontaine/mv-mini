{ The browser's window.  The controls are made in FormCreate, in code, so the example reads
  top to bottom without the form designer; mainform.lfm holds only the form itself.  What is done
  to a record (values, conversions, saving, undoing) is in recedit.pas, the questions in
  askforms.pas.

  Connect      WHERE (HOST:PORT, tls:HOST:PORT or unix:/PATH; default $MVMINI_WHERE) and the
               token (default $MVMINI_TOKEN, on Windows else the one saved for that server; TLS roots from $MVMINI_TLS_CA)
  Files        every file; pick one to list its ids, 500 at a time (More for the next 500)
  Find         a record by its id, or the records with a value in an indexed field: the whole
               value, or how it begins.  All records goes back to the list.
  Record       one row per field: its number, its dictionary name, its value through the
               dictionary's output conversion, and a note (changed, 3 values, not converted ...).
               The empty last row adds a field.  A field with one value is edited there.
  Values       the values of the field picked, one on a line, 2.1 being the first subvalue of
               value 2; edited here, and added and removed.  Above them, what the dictionary says.
  As stored    shows, and takes, every value as the file holds it, without conversions.
  Save         under the record's lock.  Another person's changes to other fields are kept; when
               both changed the same field it asks.  Unsaved changes are never dropped unasked.
  Undo         puts back what the last save or delete changed.
  New, Delete  a record: New asks for an id (empty: the file's next id); it is in the file once saved.
  Copy         the record as shown, a line per field, to the clipboard.
  Export       the record, the ones listed or the whole file, as CSV or JSON.

  Keys: Ctrl+S save, F5 reload, Ctrl+N new, Ctrl+G go to an id.

    mvbrowser [WHERE [FILE [ID]]]      connects at once, and opens that file and record }
unit MainForm;

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, StdCtrls, ExtCtrls, Grids, Dialogs, Clipbrd, LCLType, MvMini, MvSaved,
  RecEdit, AskForms;

type
  TBrowserForm = class(TForm)
    procedure FormCreate(Sender: TObject);
    procedure FormDestroy(Sender: TObject);
    procedure FormCloseQuery(Sender: TObject; var CanClose: Boolean);
    procedure FormKeyDown(Sender: TObject; var Key: Word; Shift: TShiftState);
  private
    Db: TMvDatabase;
    Edit: TRecordEdit;                      { the record in the window; its Id is '' when there is none }
    Undo: TUndo;                            { what Undo puts back }
    WhereEdit, TokenEdit, FindEdit: TEdit;
    FindBy, FindHow: TComboBox;
    ConnectButton, FindButton, AllButton, MoreButton, SaveButton, NewButton, DeleteButton, ReloadButton,
      UndoButton, CopyButton, ExportButton, AddButton, AddSubButton, RemoveButton: TButton;
    StoredBox: TCheckBox;
    FileList, IdList: TListBox;
    Grid, ValueGrid: TStringGrid;
    StatusLabel, RecordsLabel, FieldLabel: TLabel;
    CurWhere, CurFile, LastId: string;
    GivenFor, GivenToken: string;           { the token put in the box by itself, and the address it is for }
    Found: TStringArray;                    { the ids a search found, when the list shows those }
    FoundAt: LongInt;                       { how many of them are listed }
    Finding: Boolean;
    Extra: TStringList;                     { ids listed out of their place, not to be listed again by More }
    FindFields: TFieldNumbers;              { the field of each line of FindBy after the first }
    ValueAt: array of record V, S: LongInt; end;      { which value each row of ValueGrid is }
    Filling: Boolean;                       { the grids are being filled, not typed in }
    procedure MakeRecordSide;
    procedure ConnectClick(Sender: TObject);
    procedure FileClick(Sender: TObject);
    procedure IdClick(Sender: TObject);
    procedure MoreClick(Sender: TObject);
    procedure SaveClick(Sender: TObject);
    procedure NewClick(Sender: TObject);
    procedure DeleteClick(Sender: TObject);
    procedure ReloadClick(Sender: TObject);
    procedure UndoClick(Sender: TObject);
    procedure CopyClick(Sender: TObject);
    procedure ExportClick(Sender: TObject);
    procedure FindClick(Sender: TObject);
    procedure AllClick(Sender: TObject);
    procedure FindKeyPress(Sender: TObject; var Key: Char);
    procedure FindByChange(Sender: TObject);
    procedure StoredChange(Sender: TObject);
    procedure AddClick(Sender: TObject);
    procedure AddSubClick(Sender: TObject);
    procedure RemoveClick(Sender: TObject);
    procedure GridSelectCell(Sender: TObject; ACol, ARow: LongInt; var CanSelect: Boolean);
    procedure GridTyped(Sender: TObject; ACol, ARow: LongInt; const Value: string);
    procedure ValueSelectCell(Sender: TObject; ACol, ARow: LongInt; var CanSelect: Boolean);
    procedure ValueTyped(Sender: TObject; ACol, ARow: LongInt; const Value: string);
    procedure Say(const Msg: string);
    function Problem(St: LongInt): Boolean;
    procedure StartUp(Data: PtrInt);
    function LoadDictionary(const AFile: string): Boolean;
    procedure ListFrom(const Id: string);
    procedure ListMore;
    procedure ShowListed;
    procedure Forget(const Id: string);
    procedure ClearRecord;
    procedure OpenRecord(const Id: string);
    procedure GoToId(const Id: string);
    function OpenFile(const AFile: string): Boolean;
    procedure ShowRecord;
    procedure ShowRow(F: LongInt);
    procedure ShowField(F: LongInt);
    procedure ShowValues(F, V, S: LongInt);
    procedure Buttons;
    function CurField: LongInt;
    procedure CurValue(out V, S: LongInt);
    function Leave: Boolean;
    function SaveRecord: Boolean;
    function AskId(const Title: string; out Id: string): Boolean;
  end;

var
  BrowserForm: TBrowserForm;

implementation

{$R *.lfm}

const
  PAGE = 500;

function MakeButton(Owner: TWinControl; const Name, Caption: string; Handler: TNotifyEvent): TButton;
begin
  Result := TButton.Create(BrowserForm);
  Result.Parent := Owner;
  Result.Name := Name;
  Result.Caption := Caption;
  Result.AutoSize := True;
  Result.BorderSpacing.Around := 4;
  Result.OnClick := Handler;
end;

{ a panel whose controls stand in a row, left to right in the order they are made }
function MakeBar(Owner: TWinControl; Align: TAlign): TPanel;
begin
  Result := TPanel.Create(Owner);
  Result.Parent := Owner;
  Result.Align := Align;
  Result.AutoSize := True;
  Result.BevelOuter := bvNone;
  Result.ChildSizing.Layout := cclLeftToRightThenTopToBottom;
  Result.ChildSizing.ControlsPerLine := 99;
end;

function MakeLabel(Owner: TWinControl; const Caption: string; Align: TAlign = alNone): TLabel;
begin
  Result := TLabel.Create(Owner);
  Result.Parent := Owner;
  Result.Align := Align;
  Result.Caption := Caption;
  Result.BorderSpacing.Around := 4;
end;

{ where S stands in List, or -1.  TStrings.IndexOf takes abc and ABC for one; a database does not. }
function Place(List: TStrings; const S: string): LongInt;
begin
  for Result := 0 to List.Count - 1 do
    if List[Result] = S then Exit;
  Result := -1;
end;

function Many(N: LongInt; const What: string): string;
begin
  Result := IntToStr(N) + ' ' + What;
  if N <> 1 then Result := Result + 's';
end;

procedure TBrowserForm.FormCreate(Sender: TObject);
var
  Bar, Panel: TPanel;
begin
  BrowserForm := Self;
  Db := TMvDatabase.Create;
  Edit := TRecordEdit.Create;
  Extra := TStringList.Create;

  Bar := MakeBar(Self, alTop);
  MakeLabel(Bar, 'Server');
  WhereEdit := TEdit.Create(Self);
  WhereEdit.Parent := Bar; WhereEdit.Constraints.MinWidth := 240;
  WhereEdit.BorderSpacing.Around := 4;
  WhereEdit.Text := GetEnvironmentVariable('MVMINI_WHERE');
  if WhereEdit.Text = '' then WhereEdit.Text := '127.0.0.1:7171';
  MakeLabel(Bar, 'Token');
  TokenEdit := TEdit.Create(Self);
  TokenEdit.Parent := Bar; TokenEdit.Constraints.MinWidth := 240;
  TokenEdit.BorderSpacing.Around := 4;
  TokenEdit.PasswordChar := '*';
  GivenFor := WhereEdit.Text;
  GivenToken := EnvToken(GivenFor);
  TokenEdit.Text := GivenToken;
  ConnectButton := MakeButton(Bar, 'ConnectButton', 'Connect', @ConnectClick);

  StatusLabel := MakeLabel(Self, 'Not connected.', alBottom);
  StatusLabel.WordWrap := True;

  Panel := TPanel.Create(Self);
  Panel.Parent := Self; Panel.Align := alLeft; Panel.Width := 170; Panel.BevelOuter := bvNone;
  MakeLabel(Panel, 'Files', alTop);
  FileList := TListBox.Create(Self);
  FileList.Parent := Panel; FileList.Align := alClient; FileList.BorderSpacing.Around := 4;
  FileList.OnClick := @FileClick;

  Panel := TPanel.Create(Self);
  Panel.Parent := Self; Panel.Align := alLeft; Panel.Width := 230; Panel.Left := 200;
  Panel.BevelOuter := bvNone;
  { what stands at the top is made from the bottom up: each alTop goes above the one before }
  RecordsLabel := MakeLabel(Panel, 'Records', alTop);
  Bar := MakeBar(Panel, alTop);
  FindButton := MakeButton(Bar, 'FindButton', 'Find', @FindClick);
  AllButton := MakeButton(Bar, 'AllButton', 'All records', @AllClick);
  FindEdit := TEdit.Create(Self);
  FindEdit.Parent := Panel; FindEdit.Align := alTop; FindEdit.BorderSpacing.Around := 4;
  FindEdit.OnKeyPress := @FindKeyPress;
  FindHow := TComboBox.Create(Self);
  FindHow.Parent := Panel; FindHow.Align := alTop; FindHow.BorderSpacing.Around := 4;
  FindHow.Style := csDropDownList;
  FindHow.Items.Add('is'); FindHow.Items.Add('begins with');
  FindHow.ItemIndex := 0;
  FindBy := TComboBox.Create(Self);
  FindBy.Parent := Panel; FindBy.Align := alTop; FindBy.BorderSpacing.Around := 4;
  FindBy.Style := csDropDownList;
  FindBy.Items.Add('Id');
  FindBy.ItemIndex := 0;
  FindBy.OnChange := @FindByChange;
  MakeLabel(Panel, 'Find a record whose', alTop);
  MoreButton := MakeButton(Panel, 'MoreButton', 'More', @MoreClick);
  MoreButton.Align := alBottom;
  IdList := TListBox.Create(Self);
  IdList.Parent := Panel; IdList.Align := alClient; IdList.BorderSpacing.Around := 4;
  IdList.OnClick := @IdClick;

  MakeRecordSide;
  FindByChange(nil);
  Buttons;

  if ParamStr(1) <> '' then
  begin
    WhereEdit.Text := ParamStr(1);
    Application.QueueAsyncCall(@StartUp, 0);     { once the window is up }
  end;
end;

{ the record: its fields, the values of the one picked, and the buttons }
procedure TBrowserForm.MakeRecordSide;
var
  Side, Values, Bar, Main: TPanel;

  procedure Column(G: TStringGrid; const Caption: string; W: LongInt; Typed: Boolean);
  begin
    with G.Columns.Add do
    begin
      Title.Caption := Caption;
      Width := W;
      ReadOnly := not Typed;
      if not Typed then SizePriority := 0;
    end;
  end;

  function MakeGrid(Owner: TWinControl): TStringGrid;
  begin
    Result := TStringGrid.Create(Self);
    Result.Parent := Owner;
    Result.Align := alClient;
    Result.BorderSpacing.Around := 4;
    Result.FixedCols := 0;
    Result.RowCount := 1;
    Result.Options := Result.Options + [goEditing, goColSizing] - [goRangeSelect];
  end;

begin
  Side := TPanel.Create(Self);
  Side.Parent := Self; Side.Align := alClient; Side.BevelOuter := bvNone;

  Main := MakeBar(Side, alBottom);
  SaveButton := MakeButton(Main, 'SaveButton', 'Save', @SaveClick);
  UndoButton := MakeButton(Main, 'UndoButton', 'Undo', @UndoClick);
  ReloadButton := MakeButton(Main, 'ReloadButton', 'Reload', @ReloadClick);
  NewButton := MakeButton(Main, 'NewButton', 'New', @NewClick);
  NewButton.BorderSpacing.Left := 24;
  DeleteButton := MakeButton(Main, 'DeleteButton', 'Delete', @DeleteClick);
  CopyButton := MakeButton(Main, 'CopyButton', 'Copy', @CopyClick);
  CopyButton.BorderSpacing.Left := 24;
  ExportButton := MakeButton(Main, 'ExportButton', 'Export ...', @ExportClick);

  Values := TPanel.Create(Self);
  Values.Parent := Side; Values.Align := alBottom; Values.Height := 250; Values.BevelOuter := bvNone;
  Main.Top := Values.Top + Values.Height + 1;    { the buttons under it }
  FieldLabel := MakeLabel(Values, '', alTop);
  FieldLabel.WordWrap := True;
  Bar := MakeBar(Values, alBottom);
  AddButton := MakeButton(Bar, 'AddButton', 'Add a value', @AddClick);
  AddSubButton := MakeButton(Bar, 'AddSubButton', 'Add a subvalue', @AddSubClick);
  RemoveButton := MakeButton(Bar, 'RemoveButton', 'Remove', @RemoveClick);
  StoredBox := TCheckBox.Create(Self);
  StoredBox.Parent := Bar;
  StoredBox.Name := 'StoredBox';
  StoredBox.Caption := 'Show every value as stored';
  StoredBox.BorderSpacing.Around := 4; StoredBox.BorderSpacing.Left := 24;
  StoredBox.OnChange := @StoredChange;
  ValueGrid := MakeGrid(Values);
  Column(ValueGrid, 'Value', 60, False);
  Column(ValueGrid, 'Text', 400, True);
  Column(ValueGrid, 'Note', 150, False);
  ValueGrid.AutoFillColumns := True;             { after the columns: the text takes what the others leave }
  ValueGrid.OnSelectCell := @ValueSelectCell;
  ValueGrid.OnSetEditText := @ValueTyped;

  Grid := MakeGrid(Side);
  Column(Grid, 'Field', 50, False);
  Column(Grid, 'Name', 140, False);
  Column(Grid, 'Value', 300, True);
  Column(Grid, 'Note', 150, False);
  Grid.AutoFillColumns := True;
  Grid.OnSelectCell := @GridSelectCell;
  Grid.OnSetEditText := @GridTyped;
end;

procedure TBrowserForm.StartUp(Data: PtrInt);
begin
  ConnectClick(nil);
  if not Db.IsOpen or (ParamStr(2) = '') then Exit;
  if Place(FileList.Items, ParamStr(2)) < 0 then
    Say('This database has no file ' + ParamStr(2) + '.')
  else if OpenFile(ParamStr(2)) and (ParamStr(3) <> '') then
    GoToId(ParamStr(3));
end;

procedure TBrowserForm.FormDestroy(Sender: TObject);
begin
  Extra.Free;
  Edit.Free;
  Db.Free;
end;

procedure TBrowserForm.FormCloseQuery(Sender: TObject; var CanClose: Boolean);
begin
  CanClose := Leave;
end;

procedure TBrowserForm.FormKeyDown(Sender: TObject; var Key: Word; Shift: TShiftState);
begin
  if (Key = VK_F5) and (Shift = []) then ReloadClick(nil)
  else if (Key = VK_S) and (Shift = [ssCtrl]) then SaveClick(nil)
  else if (Key = VK_N) and (Shift = [ssCtrl]) then NewClick(nil)
  else if (Key = VK_G) and (Shift = [ssCtrl]) then
  begin
    FindBy.ItemIndex := 0;
    FindByChange(nil);
    if FindEdit.CanFocus then FindEdit.SetFocus;
    FindEdit.SelectAll;
  end
  else
    Exit;
  Key := 0;
end;

procedure TBrowserForm.Say(const Msg: string);
begin
  if Msg = '' then StatusLabel.Caption := ' ' else StatusLabel.Caption := Msg;      { never empty: the line keeps its height }
end;

{ True (and the reason shown) when St is a failure }
function TBrowserForm.Problem(St: LongInt): Boolean;
begin
  Result := St <> MV_OK;
  if Result then Say(Plain(St, Db.LastError));
end;

{ what can be pressed now }
procedure TBrowserForm.Buttons;
var
  Rec: Boolean;
begin
  Rec := Edit.Id <> '';
  SaveButton.Enabled := Rec;
  ReloadButton.Enabled := Rec or (CurFile <> '');
  DeleteButton.Enabled := Rec;
  CopyButton.Enabled := Rec;
  NewButton.Enabled := CurFile <> '';
  ExportButton.Enabled := CurFile <> '';
  FindButton.Enabled := CurFile <> '';
  AllButton.Enabled := CurFile <> '';
  AddButton.Enabled := Rec;
  AddSubButton.Enabled := Rec;
  RemoveButton.Enabled := Rec;
  UndoButton.Enabled := Undo.Kind <> ukNone;
  case Undo.Kind of
    ukNone: UndoButton.Caption := 'Undo';
    ukDelete: UndoButton.Caption := 'Undo delete';
  else
    UndoButton.Caption := 'Undo save';
  end;
end;

{ ------------------------------------------------------------------ the database and its files }

procedure TBrowserForm.ConnectClick(Sender: TObject);
var
  Names, File_: string;
  I: LongInt;
  Same: Boolean;
begin
  { the same server again, after it went away: the record in the window stays as it is }
  Same := (WhereEdit.Text = CurWhere) and (CurFile <> '');
  if not Same then
    if not Leave then Exit;
  { another address, the token still the one put in for the last: its own, never the last one's }
  if (TokenEdit.Text = '') or ((TokenEdit.Text = GivenToken) and (WhereEdit.Text <> GivenFor)) then
  begin
    GivenFor := WhereEdit.Text;
    GivenToken := EnvToken(GivenFor);
    TokenEdit.Text := GivenToken;
  end;
  Db.Close;
  File_ := CurFile;
  if not Same then
  begin
    ClearRecord;
    CurFile := '';
    CurWhere := '';
    Undo := Default(TUndo);
    FileList.Clear;
    IdList.Clear;
    MoreButton.Enabled := False;
    RecordsLabel.Caption := 'Records';
  end;
  Buttons;
  if Problem(Db.ConnectTo(WhereEdit.Text, TokenEdit.Text, GetEnvironmentVariable('MVMINI_TLS_CA'))) then Exit;
  CurWhere := WhereEdit.Text;
  if Problem(Db.ListFiles(Names)) then Exit;
  FileList.Clear;
  for I := 1 to DCount(Names, FM) do FileList.Items.Add(Part(Names, FM, I));
  if Same then
  begin
    FileList.ItemIndex := Place(FileList.Items, File_);
    if not LoadDictionary(CurFile) then Exit;
    ShowRecord;
  end;
  Say('Connected to mvmini-server ' + Db.ServerVersion + ' at ' + WhereEdit.Text + ': ' +
      Many(FileList.Count, 'file') + '.');
end;

procedure TBrowserForm.FileClick(Sender: TObject);
begin
  if FileList.ItemIndex < 0 then Exit;
  if FileList.Items[FileList.ItemIndex] = CurFile then Exit;
  if not OpenFile(FileList.Items[FileList.ItemIndex]) then
    FileList.ItemIndex := Place(FileList.Items, CurFile);
end;

{ AFile's dictionary, and the fields that can be searched.  False, and the reason shown, when it
  cannot be read: nothing is to be shown or typed without its conversions. }
function TBrowserForm.LoadDictionary(const AFile: string): Boolean;
var
  F, At: LongInt;
begin
  Result := not Problem(Edit.ReadDictionary(Db, AFile));
  if not Result then Exit;
  At := FindBy.ItemIndex;
  FindBy.Items.Clear;
  FindBy.Items.Add('Id');
  FindFields := nil;
  for F := 1 to Length(Edit.Info) do
    if Edit.Info[F - 1].Indexed then
    begin
      FindBy.Items.Add(Edit.FieldName(F));
      SetLength(FindFields, Length(FindFields) + 1);
      FindFields[High(FindFields)] := F;
    end;
  if At >= FindBy.Items.Count then At := 0;
  FindBy.ItemIndex := At;
  FindByChange(nil);
end;

function TBrowserForm.OpenFile(const AFile: string): Boolean;
begin
  Result := False;
  if not Leave then Exit;
  if not LoadDictionary(AFile) then Exit;
  Result := True;
  ClearRecord;
  CurFile := AFile;
  FileList.ItemIndex := Place(FileList.Items, AFile);
  FindBy.ItemIndex := 0;
  FindByChange(nil);
  FindEdit.Text := '';
  ListFrom('');
  Buttons;
end;

{ ------------------------------------------------------------------ the list of records }

{ the ids from Id on ('': from the start) }
procedure TBrowserForm.ListFrom(const Id: string);
begin
  Finding := False;
  Found := nil;
  Extra.Clear;
  IdList.Clear;
  LastId := Id;
  if Id <> '' then IdList.Items.Add(Id);
  ListMore;
end;

procedure TBrowserForm.ListMore;
var
  Ids: TStringArray;
  Page_: string;
  I, N: LongInt;
begin
  if Finding then
  begin
    N := FoundAt + PAGE;
    if N > Length(Found) then N := Length(Found);
    IdList.Items.BeginUpdate;
    for I := FoundAt to N - 1 do
      if Place(Extra, Found[I]) < 0 then IdList.Items.Add(Found[I]);
    IdList.Items.EndUpdate;
    FoundAt := N;
    MoreButton.Enabled := FoundAt < Length(Found);
  end
  else
  begin
    MoreButton.Enabled := False;
    if Problem(Db.SelectPage(CurFile, LastId, PAGE, Page_)) then Exit;
    Ids := SplitMarks(Page_, FM);
    IdList.Items.BeginUpdate;
    for I := 0 to High(Ids) do
      if Place(Extra, Ids[I]) < 0 then IdList.Items.Add(Ids[I]);
    IdList.Items.EndUpdate;
    if Length(Ids) > 0 then LastId := Ids[High(Ids)];
    MoreButton.Enabled := Length(Ids) = PAGE;
  end;
  if Edit.Id <> '' then IdList.ItemIndex := Place(IdList.Items, Edit.Id);
  ShowListed;
end;

procedure TBrowserForm.ShowListed;
var
  N: LongInt;
begin
  if Finding then
  begin
    RecordsLabel.Caption := 'Found ' + IntToStr(Length(Found));
    if FoundAt < Length(Found) then RecordsLabel.Caption := RecordsLabel.Caption + ', the first ' + IntToStr(FoundAt) + ' listed';
  end
  else if Db.Count(CurFile, N) = MV_OK then
  begin
    RecordsLabel.Caption := Many(N, 'record') + ', ' + IntToStr(IdList.Count) + ' listed';
    Say(CurFile + ': ' + Many(N, 'record') + '.');
  end;
end;

procedure TBrowserForm.MoreClick(Sender: TObject);
begin
  if CurFile <> '' then ListMore;
end;

procedure TBrowserForm.AllClick(Sender: TObject);
begin
  if CurFile <> '' then ListFrom('');
end;

{ Id is not in the file any more }
procedure TBrowserForm.Forget(const Id: string);
var
  I: LongInt;
begin
  I := Place(IdList.Items, Id);
  if I >= 0 then IdList.Items.Delete(I);
  I := Place(Extra, Id);
  if I >= 0 then Extra.Delete(I);
  for I := 0 to High(Found) do
    if Found[I] = Id then
    begin
      Delete(Found, I, 1);
      if I < FoundAt then Dec(FoundAt);
      Break;
    end;
end;

procedure TBrowserForm.IdClick(Sender: TObject);
var
  Id: string;
begin
  if IdList.ItemIndex < 0 then Exit;
  Id := IdList.Items[IdList.ItemIndex];
  if Id = Edit.Id then Exit;
  if Leave then OpenRecord(Id);
  IdList.ItemIndex := Place(IdList.Items, Edit.Id);
end;

procedure TBrowserForm.FindByChange(Sender: TObject);
begin
  FindHow.Enabled := FindBy.ItemIndex > 0;       { an id is looked for whole }
  if not FindHow.Enabled then FindHow.ItemIndex := 0;
end;

procedure TBrowserForm.FindKeyPress(Sender: TObject; var Key: Char);
begin
  if Key <> #13 then Exit;
  Key := #0;
  FindClick(nil);
end;

{ opens record Id, listing from there when it is not in the list }
procedure TBrowserForm.GoToId(const Id: string);
var
  St: LongInt;
begin
  St := Db.Exists(CurFile, Id);
  if St = MV_NOT_FOUND then
  begin
    Say(CurFile + ' has no record ' + Id + '.');
    Exit;
  end;
  if Problem(St) then Exit;
  if Id <> Edit.Id then
    if not Leave then Exit;
  if Place(IdList.Items, Id) < 0 then ListFrom(Id);
  if Id <> Edit.Id then OpenRecord(Id);
  IdList.ItemIndex := Place(IdList.Items, Edit.Id);
end;

procedure TBrowserForm.FindClick(Sender: TObject);
var
  F, St: LongInt;
  Wanted, What, Code, Ids: string;
begin
  if CurFile = '' then Exit;
  Wanted := FindEdit.Text;
  if Wanted = '' then
  begin
    Say('Type what to look for first.');
    Exit;
  end;
  if FindBy.ItemIndex <= 0 then
  begin
    GoToId(Wanted);
    Exit;
  end;
  F := FindFields[FindBy.ItemIndex - 1];
  Code := '';
  if not Edit.AsStored then Code := Edit.Info[F - 1].IConv;
  if FindHow.ItemIndex = 1 then
  begin
    if Code <> '' then
    begin
      Say(Edit.FieldName(F) + ' is stored in another form than it is shown (' + Code + '), so only a whole value can be looked for.');
      Exit;
    end;
    St := Db.FindPrefix(CurFile, F, Wanted, Ids);
    if St = MV_BAD_ARGUMENT then
    begin
      Say('The index of ' + Edit.FieldName(F) + ' is by number, so only a whole value can be looked for.');
      Exit;
    end;
  end
  else
  begin
    if IConv(Wanted, Code, What) <> MV_OK then
    begin
      Say('"' + Wanted + '" is not a value ' + Edit.FieldName(F) + ' can have (its input conversion is ' + Code + ').');
      Exit;
    end;
    St := Db.Find(CurFile, F, What, Ids);
  end;
  if St = MV_NOT_FOUND then
  begin
    Say('No record has a ' + Edit.FieldName(F) + ' that ' + FindHow.Text + ' "' + Wanted + '".');
    Exit;
  end;
  if Problem(St) then Exit;
  Finding := True;
  Found := SplitMarks(Ids, FM);
  FoundAt := 0;
  Extra.Clear;
  IdList.Clear;
  ListMore;
  Say(Many(Length(Found), 'record') + ' with a ' + Edit.FieldName(F) + ' that ' + FindHow.Text + ' "' + Wanted + '".');
  if (Length(Found) = 1) and (Found[0] <> Edit.Id) then
    if Leave then
    begin
      OpenRecord(Found[0]);
      IdList.ItemIndex := Place(IdList.Items, Edit.Id);
    end;
end;

{ ------------------------------------------------------------------ the record in the window }

procedure TBrowserForm.ClearRecord;
begin
  Edit.Load(CurFile, '', '', False);
  ShowRecord;
end;

procedure TBrowserForm.OpenRecord(const Id: string);
var
  Rec: string;
  St: LongInt;
begin
  St := Db.Read(CurFile, Id, Rec);
  if St = MV_NOT_FOUND then
  begin
    ClearRecord;
    Forget(Id);
    Say(CurFile + ' has no record ' + Id + ' any more.');
    Exit;
  end;
  if Problem(St) then
  begin
    ClearRecord;
    Exit;
  end;
  Edit.Load(CurFile, Id, Rec, False);
  ShowRecord;
  Say(CurFile + ' ' + Id + ': ' + Many(DCount(Rec, FM), 'field') + '.');
end;

{ fills the grids from Edit }
procedure TBrowserForm.ShowRecord;
var
  F, At: LongInt;
begin
  At := Grid.Row;
  Grid.EditorMode := False;
  ValueGrid.EditorMode := False;
  Filling := True;
  if Edit.Id = '' then
    Grid.RowCount := 1
  else
  begin
    Grid.RowCount := Edit.FieldCount + 2;        { and an empty row to add one }
    for F := 1 to Grid.RowCount - 1 do ShowRow(F);
    if (At < 1) or (At >= Grid.RowCount) then At := 1;
    Grid.Row := At;
  end;
  Filling := False;
  if CurField > 0 then Grid.Columns[2].ReadOnly := not Edit.Single(CurField) or Edit.Cell(CurField).Fixed;
  ShowField(CurField);
  Buttons;
end;

function CellNote(Edit: TRecordEdit; const C: TCell): string;
begin
  if C.Bad then Result := 'cannot be stored'
  else if C.Fixed then Result := 'has breaks or tabs'
  else if C.Stored <> C.Was then Result := 'changed'
  else if C.Plain then Result := 'not converted'
  else Result := '';
end;

{ one field's row: its value and its note }
procedure TBrowserForm.ShowRow(F: LongInt);
var
  Note: string;
  V, S: LongInt;
  Bad, Plain_: Boolean;
begin
  Grid.Cells[0, F] := IntToStr(F);
  Grid.Cells[1, F] := '';
  if F <= Length(Edit.Info) then Grid.Cells[1, F] := Edit.Info[F - 1].Name;
  if Grid.Cells[2, F] <> Edit.FieldText(F) then Grid.Cells[2, F] := Edit.FieldText(F);
  Bad := False;
  Plain_ := False;
  for V := 1 to Edit.ValueCount(F) do
    for S := 1 to Edit.SubCount(F, V) do
    begin
      Bad := Bad or Edit.Cell(F, V, S).Bad;
      Plain_ := Plain_ or Edit.Cell(F, V, S).Plain;
    end;
  Note := '';
  if not Edit.Single(F) then Note := Many(Edit.ValueCount(F), 'value');
  if Bad then Note := 'cannot be stored'
  else if Edit.FieldEdited(F) then Note := 'changed'
  else if Edit.Single(F) then Note := CellNote(Edit, Edit.Cell(F))
  else if Plain_ then Note := Note + ', not converted';
  Grid.Cells[3, F] := Note;
end;

function TBrowserForm.CurField: LongInt;
begin
  if (Edit.Id = '') or (Grid.RowCount < 2) then Result := 0 else Result := Grid.Row;
end;

procedure TBrowserForm.CurValue(out V, S: LongInt);
begin
  V := 1;
  S := 1;
  if (ValueGrid.Row >= 1) and (ValueGrid.Row <= Length(ValueAt)) then
  begin
    V := ValueAt[ValueGrid.Row - 1].V;
    S := ValueAt[ValueGrid.Row - 1].S;
  end;
end;

{ what the dictionary says of field F, and its values }
procedure TBrowserForm.ShowField(F: LongInt);
var
  T, O, I: string;
begin
  if F < 1 then
  begin
    if CurFile = '' then T := '' else T := 'Pick a record, or press New.';
    FieldLabel.Caption := T;
    ShowValues(0, 1, 1);
    Exit;
  end;
  if F > Edit.FieldCount then
    T := 'Field ' + IntToStr(F) + ': type a value to add it to the record.'
  else if (F > Length(Edit.Info)) or (Edit.Info[F - 1].Name = '') then
    T := 'Field ' + IntToStr(F) + ' has no name in the dictionary.'
  else
  begin
    T := Edit.Info[F - 1].Name;
    if Edit.Info[F - 1].Others <> '' then T := T + ' (also ' + Edit.Info[F - 1].Others + ')';
    if Edit.Info[F - 1].Description <> '' then T := T + ': ' + Edit.Info[F - 1].Description;
    if T[Length(T)] <> '.' then T := T + '.';
    O := Edit.Info[F - 1].OConv;
    I := Edit.Info[F - 1].IConv;
    if Edit.AsStored then
    begin
      if O + I <> '' then T := T + '  Shown and typed as stored, without its conversions.';
    end
    else if (O <> '') and (O = I) then T := T + '  Shown and typed through ' + O + '.'
    else
    begin
      if O <> '' then T := T + '  Shown through ' + O + '.';
      if I <> '' then T := T + '  Typed through ' + I + '.'
      else if O <> '' then T := T + '  What you type is stored as it is.';
    end;
  end;
  if (F <= Length(Edit.Info)) and Edit.Info[F - 1].Indexed then T := T + '  Indexed.';
  FieldLabel.Caption := T;
  ShowValues(F, 1, 1);
end;

{ the values of field F, one on a line, with value V, S picked }
procedure TBrowserForm.ShowValues(F, V, S: LongInt);
var
  I, J, N: LongInt;
begin
  ValueGrid.EditorMode := False;
  Filling := True;
  ValueAt := nil;
  ValueGrid.RowCount := 1;
  if F > 0 then
  begin
    N := 0;
    for I := 1 to Edit.ValueCount(F) do N := N + Edit.SubCount(F, I);
    SetLength(ValueAt, N);
    ValueGrid.RowCount := N + 1;
    N := 0;
    for I := 1 to Edit.ValueCount(F) do
      for J := 1 to Edit.SubCount(F, I) do
      begin
        ValueAt[N].V := I;
        ValueAt[N].S := J;
        Inc(N);
        ValueGrid.Cells[0, N] := IntToStr(I);
        if Edit.SubCount(F, I) > 1 then ValueGrid.Cells[0, N] := IntToStr(I) + '.' + IntToStr(J);
        ValueGrid.Cells[1, N] := Edit.Cell(F, I, J).Text;
        ValueGrid.Cells[2, N] := CellNote(Edit, Edit.Cell(F, I, J));
        if (I = V) and (J = S) then ValueGrid.Row := N;
      end;
    CurValue(I, J);
    ValueGrid.Columns[1].ReadOnly := Edit.Cell(F, I, J).Fixed;
  end;
  Filling := False;
end;

procedure TBrowserForm.GridSelectCell(Sender: TObject; ACol, ARow: LongInt; var CanSelect: Boolean);
begin
  if Filling or (Edit.Id = '') or (ARow < 1) then Exit;
  { several values are edited one by one, below }
  Grid.Columns[2].ReadOnly := not Edit.Single(ARow) or Edit.Cell(ARow).Fixed;
  if ARow <> Grid.Row then ShowField(ARow);
end;

procedure TBrowserForm.ValueSelectCell(Sender: TObject; ACol, ARow: LongInt; var CanSelect: Boolean);
begin
  if Filling or (ARow < 1) or (ARow > Length(ValueAt)) then Exit;
  ValueGrid.Columns[1].ReadOnly := Edit.Cell(CurField, ValueAt[ARow - 1].V, ValueAt[ARow - 1].S).Fixed;
end;

{ why a value typed cannot be stored }
function WhyBad(Edit: TRecordEdit; F: LongInt; const Text: string): string;
var
  C: Char;
  Code: string;
begin
  Code := '';
  if F <= Length(Edit.Info) then Code := Edit.Info[F - 1].IConv;
  for C in Text do
    if C < ' ' then Exit('A value cannot hold tabs, line breaks or other control characters.');
  if (Code <> '') and not Edit.AsStored then
    Result := '"' + Text + '" is not a value ' + Edit.FieldName(F) + ' can have (its input conversion is ' + Code + ').'
  else if (F <= Length(Edit.Info)) and (Edit.Info[F - 1].OConv <> '') then
    Result := Edit.FieldName(F) + ' has no input conversion, so "' + Text + '" would not be stored as it is shown (' +
              Edit.Info[F - 1].OConv + '). Tick "Show every value as stored" to type it as the file holds it.'
  else
    Result := '"' + Text + '" cannot be stored in ' + Edit.FieldName(F) + '. Type it again.';
end;

procedure TBrowserForm.GridTyped(Sender: TObject; ACol, ARow: LongInt; const Value: string);
begin
  if Filling or (ACol <> 2) or (Edit.Id = '') or (ARow < 1) or not Edit.Single(ARow) then Exit;
  Edit.SetCell(ARow, 1, 1, Value);
  Filling := True;
  Grid.Cells[3, ARow] := '';
  if Edit.FieldEdited(ARow) then Grid.Cells[3, ARow] := CellNote(Edit, Edit.Cell(ARow));
  while Grid.RowCount < Edit.FieldCount + 2 do
  begin
    Grid.RowCount := Grid.RowCount + 1;
    ShowRow(Grid.RowCount - 1);
  end;
  if ValueGrid.RowCount > 1 then
  begin
    ValueGrid.Cells[1, 1] := Value;
    ValueGrid.Cells[2, 1] := Grid.Cells[3, ARow];
  end;
  Filling := False;
  if Edit.Cell(ARow).Bad then Say(WhyBad(Edit, ARow, Value)) else Say('');
end;

procedure TBrowserForm.ValueTyped(Sender: TObject; ACol, ARow: LongInt; const Value: string);
var
  F: LongInt;
begin
  F := CurField;
  if Filling or (ACol <> 1) or (F < 1) or (ARow < 1) or (ARow > Length(ValueAt)) then Exit;
  Edit.SetCell(F, ValueAt[ARow - 1].V, ValueAt[ARow - 1].S, Value);
  Filling := True;
  ValueGrid.Cells[2, ARow] := CellNote(Edit, Edit.Cell(F, ValueAt[ARow - 1].V, ValueAt[ARow - 1].S));
  while Grid.RowCount < Edit.FieldCount + 2 do
  begin
    Grid.RowCount := Grid.RowCount + 1;
    ShowRow(Grid.RowCount - 1);
  end;
  ShowRow(F);
  Filling := False;
  if Edit.Cell(F, ValueAt[ARow - 1].V, ValueAt[ARow - 1].S).Bad then Say(WhyBad(Edit, F, Value)) else Say('');
end;

procedure TBrowserForm.AddClick(Sender: TObject);
var
  F, V, S: LongInt;
begin
  F := CurField;
  if F < 1 then Exit;
  CurValue(V, S);
  Edit.AddValue(F, V);
  ShowRecord;
  ShowValues(F, V + 1, 1);
  if ValueGrid.CanFocus then ValueGrid.SetFocus;
end;

procedure TBrowserForm.AddSubClick(Sender: TObject);
var
  F, V, S: LongInt;
begin
  F := CurField;
  if F < 1 then Exit;
  CurValue(V, S);
  Edit.AddSub(F, V, S);
  ShowRecord;
  ShowValues(F, V, S + 1);
  if ValueGrid.CanFocus then ValueGrid.SetFocus;
end;

procedure TBrowserForm.RemoveClick(Sender: TObject);
var
  F, V, S: LongInt;
begin
  F := CurField;
  if F < 1 then Exit;
  CurValue(V, S);
  Edit.RemoveCell(F, V, S);
  ShowRecord;
  if V > Edit.ValueCount(F) then V := Edit.ValueCount(F);
  if S > Edit.SubCount(F, V) then S := Edit.SubCount(F, V);
  ShowValues(F, V, S);
end;

procedure TBrowserForm.StoredChange(Sender: TObject);
var
  F, V, S: LongInt;
begin
  if StoredBox.Checked = Edit.AsStored then Exit;
  if Edit.FirstBad(F, V, S) then
  begin
    StoredBox.Checked := Edit.AsStored;
    Say(WhyBad(Edit, F, Edit.Cell(F, V, S).Text) + ' Mend that first.');
    Exit;
  end;
  Edit.AsStored := StoredBox.Checked;
  ShowRecord;
end;

{ ------------------------------------------------------------------ saving, undoing, deleting }

{ True when the record in the window may go: nothing is unsaved, or it was saved now, or the
  person gave it up }
function TBrowserForm.Leave: Boolean;
begin
  if (Edit.Id = '') or not Edit.Edited then Exit(True);
  case Choose('Changes not saved', 'Your changes to ' + Edit.AFile + ' ' + Edit.Id + ' are not saved.',
              ['Save them', 'Give them up', 'Go back'], 0) of
    0: Result := SaveRecord;
    1: Result := True;
  else
    Result := False;
  end;
  { given up: nothing asks about them again }
  if Result and Edit.Edited then ClearRecord;
end;

function TBrowserForm.SaveRecord: Boolean;
var
  F, V, S: LongInt;
  Others, GiveUp: TFieldNumbers;
  Theirs, Why, Id, Note: string;
  WasNew, New0: Boolean;
  Id0: string;

  { the record in the window as it was before the questions }
  procedure NotSaved(const Msg: string);
  begin
    Edit.Id := Id0;
    Edit.IsNew := New0;
    ShowRecord;
    Say('Not saved. ' + Msg);
  end;

begin
  Result := False;
  if Edit.Id = '' then Exit;
  if Edit.FirstBad(F, V, S) then
  begin
    Grid.Row := F;
    ShowValues(F, V, S);
    Say('Not saved. ' + WhyBad(Edit, F, Edit.Cell(F, V, S).Text));
    Exit;
  end;
  if not Edit.Edited then
  begin
    Say('Nothing was changed.');
    Exit(True);
  end;
  Id0 := Edit.Id;
  New0 := Edit.IsNew;
  repeat
    WasNew := Edit.IsNew;
    case SaveEdit(Db, Edit, Others, Theirs, Why, Undo) of
      srSaved:
        begin
          if WasNew and (Place(IdList.Items, Edit.Id) < 0) then
          begin
            IdList.Items.Add(Edit.Id);
            Extra.Add(Edit.Id);
          end;
          ShowRecord;
          IdList.ItemIndex := Place(IdList.Items, Edit.Id);
          Note := '';
          for F in Others do
          begin
            if Note <> '' then Note := Note + ', ';
            Note := Note + Edit.FieldName(F);
          end;
          if Note <> '' then Note := ' Somebody else had changed ' + Note + ' meanwhile; that is kept.';
          Say('Saved ' + Edit.AFile + ' ' + Edit.Id + '.' + Note);
          Exit(True);
        end;
      srConflict:
        begin
          if not AskConflict(Edit, Theirs, Others, GiveUp) then
          begin
            NotSaved('Your changes are still here.');
            Exit;
          end;
          Edit.Rebase(Theirs, GiveUp);
          New0 := False;
        end;
      srDeleted:
        begin
          if Choose('The record was deleted', Edit.AFile + ' ' + Edit.Id + ' was deleted by somebody else since you ' +
                    'opened it. Saving puts it back, with your changes.', ['Put it back', 'Go back'], 1) <> 0 then
          begin
            NotSaved(Edit.AFile + ' has no record ' + Edit.Id + ' any more.');
            Exit;
          end;
          Edit.IsNew := True;
        end;
      srTaken:
        begin
          if (Choose('The id is taken', Edit.AFile + ' has a record ' + Edit.Id + ' by now, made by somebody else. ' +
                     'It is left as it is.', ['Save under another id', 'Go back'], 0) <> 0) or
             not AskId('Save under another id', Id) then
          begin
            NotSaved(Edit.AFile + ' has another record ' + Edit.Id + '.');
            Exit;
          end;
          Edit.Id := Id;
        end;
      srFailed:
        begin
          NotSaved(Why);
          Exit;
        end;
    end;
  until False;
end;

procedure TBrowserForm.SaveClick(Sender: TObject);
begin
  SaveRecord;
end;

procedure TBrowserForm.ReloadClick(Sender: TObject);
var
  Id: string;
begin
  if CurFile = '' then Exit;
  Id := Edit.Id;
  if Id = '' then
  begin
    ListFrom('');
    Exit;
  end;
  if Edit.IsNew then
  begin
    Say(Edit.AFile + ' ' + Id + ' is new and not saved yet, so there is nothing to reload.');
    Exit;
  end;
  if not LoadDictionary(CurFile) then Exit;       { before asking: nothing is given up for a server that is away }
  if Leave then OpenRecord(Id) else ShowRecord;
end;

{ an id nobody uses: typed, or the file's next }
function TBrowserForm.AskId(const Title: string; out Id: string): Boolean;
var
  St: LongInt;
begin
  Result := False;
  Id := '';
  if not InputQuery(Title, 'Id (empty: the next number)', Id) then Exit;
  if Id = '' then
    if Problem(Db.NextId(CurFile, Id)) then Exit;
  if not IsValidId(Id) then
  begin
    Say(Plain(MV_BAD_NAME, ''));
    Exit;
  end;
  St := Db.Exists(CurFile, Id);
  if St = MV_OK then
  begin
    Say(CurFile + ' has a record ' + Id + ' already.');
    Exit;
  end;
  if St <> MV_NOT_FOUND then
  begin
    Problem(St);
    Exit;
  end;
  Result := True;
end;

procedure TBrowserForm.NewClick(Sender: TObject);
var
  Id: string;
begin
  if CurFile = '' then Exit;
  if not Leave then Exit;
  if not AskId('New record in ' + CurFile, Id) then
  begin
    if Edit.Id = '' then ShowRecord;
    Exit;
  end;
  Edit.Load(CurFile, Id, '', True);
  IdList.ItemIndex := -1;
  ShowRecord;
  Say(CurFile + ' ' + Id + ' is new. It is in the file once you press Save.');
end;

procedure TBrowserForm.DeleteClick(Sender: TObject);
var
  Theirs, Why, Id: string;
begin
  if (CurFile = '') or (Edit.Id = '') then Exit;
  Id := Edit.Id;
  if Choose('Delete a record', 'Delete record ' + Id + ' of ' + CurFile + '?', ['Delete', 'Keep it'], 1) <> 0 then Exit;
  if Edit.IsNew then
  begin
    ClearRecord;
    Say('The new record ' + Id + ' was not in the file yet; it is gone from the window.');
    Exit;
  end;
  case DropRecord(Db, CurFile, Id, Edit.Original, Theirs, Why, Undo) of
    drDeleted:
      begin
        Forget(Id);
        ClearRecord;
        ShowListed;
        Say('Deleted ' + CurFile + ' ' + Id + '. Undo puts it back.');
      end;
    drChanged:
      Say('Not deleted. Somebody else changed ' + Id + ' since you opened it: Reload shows it as it is now.');
    drGone:
      begin
        Forget(Id);
        ClearRecord;
        Say(CurFile + ' ' + Id + ' was deleted by somebody else already.');
      end;
    drFailed:
      Say('Not deleted. ' + Why);
  end;
end;

procedure TBrowserForm.UndoClick(Sender: TObject);
var
  Was: TUndo;
  Why: string;
begin
  if Undo.Kind = ukNone then Exit;
  Was := Undo;
  if not Leave then Exit;
  if (Undo.Kind <> Was.Kind) or (Undo.Id <> Was.Id) or (Undo.AFile <> Was.AFile) or (Undo.After <> Was.After) then
  begin
    { Leave saved something, and that is the last change now }
    Say('Your changes were saved. Undo now takes those back.');
    Exit;
  end;
  case UndoLast(Db, Undo, Why) of
    urChanged:
      Say('Not undone. Somebody else changed ' + Was.AFile + ' ' + Was.Id + ' since.');
    urFailed:
      Say('Not undone. ' + Why);
    urDone:
      begin
        if Was.AFile <> CurFile then
          if not OpenFile(Was.AFile) then
          begin
            Say('Undone in ' + Was.AFile + ', which cannot be shown now. ' + StatusLabel.Caption);
            Buttons;
            Exit;
          end;
        if Was.Kind = ukNew then
        begin
          Forget(Was.Id);
          if Edit.Id = Was.Id then ClearRecord;
          ShowListed;
          Say('Undone: ' + Was.AFile + ' ' + Was.Id + ' was new, and is not in the file any more.');
        end
        else
        begin
          if Place(IdList.Items, Was.Id) < 0 then
          begin
            IdList.Items.Add(Was.Id);
            Extra.Add(Was.Id);
          end;
          OpenRecord(Was.Id);
          IdList.ItemIndex := Place(IdList.Items, Was.Id);
          if Was.Kind = ukDelete then ShowListed;
          Say('Undone: ' + Was.AFile + ' ' + Was.Id + ' is as it was before.');
        end;
      end;
  end;
  Buttons;
end;

{ ------------------------------------------------------------------ for other programs }

procedure TBrowserForm.CopyClick(Sender: TObject);
var
  T: string;
  F: LongInt;
begin
  if Edit.Id = '' then Exit;
  T := 'Id' + #9 + Edit.Id + LineEnding;
  for F := 1 to Edit.FieldCount do
    T := T + Edit.FieldName(F) + #9 + StringReplace(Edit.FieldText(F), #9, ' ', [rfReplaceAll]) + LineEnding;
  Clipboard.AsText := T;
  Say('Copied ' + Edit.AFile + ' ' + Edit.Id + ' as it is shown: a line per field, the name and the value.');
end;

procedure TBrowserForm.ExportClick(Sender: TObject);
var
  Ids, Got, Recs: TStringArray;
  All, Content, Note, Ext, Why: string;
  I, N: LongInt;
  Answers: array of string;
  D: TSaveDialog;
begin
  if CurFile = '' then Exit;
  if Problem(Db.Count(CurFile, N)) then Exit;
  Answers := nil;
  if Edit.Id <> '' then Insert('This record', Answers, 0);
  if (IdList.Count > 0) and (IdList.Count <> N) then Insert('The ' + IntToStr(IdList.Count) + ' listed', Answers, Length(Answers));
  Insert('The whole file (' + IntToStr(N) + ')', Answers, Length(Answers));
  Insert('Cancel', Answers, Length(Answers));
  Note := 'through the dictionary''s conversions, as shown.';
  if Edit.AsStored then Note := 'as stored.';
  I := Choose('Export from ' + CurFile, 'Which records? Their values are written ' + Note, Answers, 0);
  if I = High(Answers) then Exit;
  case Choose('Export from ' + CurFile, 'In which form?', ['CSV, for a spreadsheet', 'JSON', 'Cancel'], 0) of
    0: Ext := 'csv';
    1: Ext := 'json';
  else
    Exit;
  end;
  Note := '';
  if Answers[I] = 'This record' then
  begin
    Ids := [Edit.Id];
    Recs := [Edit.ShownRecord];
    if Edit.Edited then Note := ' It holds your changes, which are not saved in the database.';
  end
  else
  begin
    if I = High(Answers) - 1 then
    begin
      if Problem(Db.SelectAll(CurFile, All)) then Exit;
      Ids := SplitMarks(All, FM);
    end
    else
      Ids := IdList.Items.ToStringArray;
    Screen.Cursor := crHourGlass;
    try
      if not ReadRecords(Db, CurFile, Ids, Got, Recs, Why) then
      begin
        Say('Not exported. ' + Why);
        Exit;
      end;
      Ids := Got;
      for I := 0 to High(Recs) do Recs[I] := ConvertRecord(Edit, Recs[I]);
    finally
      Screen.Cursor := crDefault;
    end;
  end;
  D := TSaveDialog.Create(nil);
  try
    D.Title := 'Export from ' + CurFile;
    D.Filter := UpperCase(Ext) + ' (*.' + Ext + ')|*.' + Ext;
    D.DefaultExt := Ext;
    D.FileName := LowerCase(CurFile) + '.' + Ext;
    D.Options := D.Options + [ofOverwritePrompt];
    if not D.Execute then Exit;
    if Ext = 'json' then
      Content := ExportJson(Edit, Ids, Recs)
    else
      Content := #$EF#$BB#$BF + ExportCsv(Edit, Ids, Recs);        { the mark that tells a spreadsheet it is UTF-8 }
    if WriteText(D.FileName, Content, Why) then
      Say('Wrote ' + Many(Length(Ids), 'record') + ' to ' + D.FileName + '.' + Note)
    else
      Say('Not written. ' + Why);
  finally
    D.Free;
  end;
end;

end.
