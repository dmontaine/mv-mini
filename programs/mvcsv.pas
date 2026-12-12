{ mvcsv -- moves data between CSV files and MV Mini files.

    mvcsv import WHERE FILE CSV [--key N] [--mv C] [--sv C] [--iconv]
        Loads a CSV file (RFC 4180; a UTF-8 BOM is skipped).  The first row names the columns.
          --key N     column N (from 1) is the record id; the others become fields 1, 2, ...
                      in order.  --key 0: ids are made with NextId.  Default 1.
          --mv C      a cell holding C is split into values (default ";")
          --sv C      a value holding C is split into subvalues (default: no split)
          --iconv     cells go through each field's input conversion (dates etc.)
        The file and a dictionary are made if missing.  Fields already defined keep their
        conversions.

    mvcsv export WHERE FILE [--json] [--raw] [--mv C] [--sv C]
        Writes FILE to standard output as CSV (or, with --json, one JSON object per line).
        Columns are the id, then the dictionary's names in field order (F1, F2 ... where there
        is no name).  Values go through the output conversions unless --raw.

    WHERE: a database folder (opened in this program), or a server: HOST:PORT, tls:HOST:PORT
    or unix:/PATH (token from $MVMINI_TOKEN, TLS roots from $MVMINI_TLS_CA).

  Build:  fpc -O2 -Fu.. mvcsv.pas }
program MvCsv;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, {$IFDEF UNIX}BaseUnix, {$ELSE}MvOs, {$ENDIF}MvMini, MvEmbedded, MvArgs;

const
  USAGE = 'mvcsv import WHERE FILE CSV [--key N] [--mv C] [--sv C] [--iconv]'#10 +
          '       mvcsv export WHERE FILE [--json] [--raw] [--mv C] [--sv C]';

{ the C library's file calls and words for errors, as Python's }
{$IFDEF UNIX}
function strerror(Err: LongInt): PChar; cdecl; external 'c';
function c_open(Path: PChar; Flags: LongInt): LongInt; cdecl; external 'c' name 'open';
function c_read(Fd: LongInt; Buf: Pointer; N: PtrUInt): PtrInt; cdecl; external 'c' name 'read';
function c_close(Fd: LongInt): LongInt; cdecl; external 'c' name 'close';
function c_errno: PLongInt; cdecl; external 'c' name '__errno_location';
{$ELSE}
{ the same calls from Windows' C library, the file opened in binary mode (no CR/LF changes), by its
  UTF-16 name (WidePath: any characters, and long paths) }
function strerror(Err: LongInt): PChar; cdecl; external 'msvcrt';
function msvcrt_wopen(Path: PWideChar; Flags: LongInt): LongInt; cdecl; external 'msvcrt' name '_wopen';
function c_read(Fd: LongInt; Buf: Pointer; N: LongWord): LongInt; cdecl; external 'msvcrt' name '_read';
function c_close(Fd: LongInt): LongInt; cdecl; external 'msvcrt' name '_close';
function c_errno: PLongInt; cdecl; external 'msvcrt' name '_errno';

function c_open(Path: PChar; Flags: LongInt): LongInt;
begin
  Result := msvcrt_wopen(PWideChar(WidePath(StrPas(Path))), Flags or $8000);   { _O_BINARY }
end;
const
  ESysEINTR = 4;                                 { as BaseUnix has it }
{$ENDIF}

var
  Db: TMvDatabase;

procedure Fail(const Msg: string);
begin
  WriteLn('mvcsv: ', Msg);
  Halt(1);
end;

{ a failure the program does not expect (the database refusing a dictionary call, say) }
procedure Crash(const Msg: string);
begin
  WriteLn(StdErr, 'mvcsv: ', Msg);
  Halt(1);
end;

function StripSp(const S: string): string;
var
  A, B: LongInt;
begin
  A := 1;
  B := Length(S);
  while (A <= B) and (S[A] = ' ') do Inc(A);
  while (B >= A) and (S[B] = ' ') do Dec(B);
  Result := Copy(S, A, B - A + 1);
end;

{ S split on Sep, every part kept ('' gives one empty part) }
function SplitOn(const S, Sep: string): TStringArray;
var
  P, Q, N: LongInt;
begin
  Result := nil;
  N := 0;
  P := 1;
  repeat
    Q := Pos(Sep, S, P);
    SetLength(Result, N + 1);
    if Q = 0 then
    begin
      Result[N] := Copy(S, P, MaxInt);
      Break;
    end;
    Result[N] := Copy(S, P, Q - P);
    Inc(N);
    P := Q + Length(Sep);
  until False;
end;

{ a CSV column's title as a field name: letters, digits, _ . - (others become _), a letter
  first, upper case, at most 64 characters }
function FieldName(const Col: string; N: LongInt): string;
var
  T: string;
  I: LongInt;
  C: Char;
begin
  T := StripSp(Col);
  Result := '';
  for I := 1 to Length(T) do
  begin
    C := T[I];
    if C in ['0'..'9', 'A'..'Z', 'a'..'z', '_', '.', '-'] then
      Result := Result + C
    else if (Ord(C) and $C0) <> $80 then         { one _ for each character, not each byte }
      Result := Result + '_';
  end;
  if Result = '' then Result := 'F' + IntToStr(N);
  if not (UpCase(Result[1]) in ['A'..'Z']) then Result := 'F' + Result;
  Result := UpperCase(Copy(Result, 1, 64));
end;

function CellToField(const Cell, Mv, Sv: string): string;
var
  Vals, Subs: TStringArray;
  I, K: LongInt;
  V: string;
begin
  if Cell = '' then Exit('');
  if Mv <> '' then
  begin
    Vals := SplitOn(Cell, Mv);
    for I := 0 to High(Vals) do Vals[I] := StripSp(Vals[I]);
  end
  else
  begin
    Vals := nil;
    SetLength(Vals, 1);
    Vals[0] := Cell;
  end;
  if Sv <> '' then
    for I := 0 to High(Vals) do
    begin
      Subs := SplitOn(Vals[I], Sv);
      V := '';
      for K := 0 to High(Subs) do
      begin
        if K > 0 then V := V + SVM;
        V := V + StripSp(Subs[K]);
      end;
      Vals[I] := V;
    end;
  Result := Join(Vals, VM);
end;

function FieldToCell(const F, Mv, Sv: string): string;
var
  M, S: string;
begin
  M := Mv;
  if M = '' then M := ';';
  S := Sv;
  if S = '' then S := '|';
  Result := StringReplace(StringReplace(F, VM, M, [rfReplaceAll]), SVM, S, [rfReplaceAll]);
end;

{ the whole file, or False with Why (the system's words, lower case) }
function ReadFile(const Path: string; out Text, Why: string): Boolean;
var
  Fd: LongInt;
  N: PtrInt;
  Buf: array[0..65535] of Char;
  S: string;
begin
  Text := '';
  Why := '';
  Fd := c_open(PChar(Path), 0);                  { O_RDONLY }
  if Fd < 0 then
  begin
    Why := LowerCase(string(strerror(c_errno^)));
    Exit(False);
  end;
  repeat
    N := c_read(Fd, @Buf[0], SizeOf(Buf));
    if (N < 0) and (c_errno^ = ESysEINTR) then Continue;
    if N < 0 then
    begin
      Why := LowerCase(string(strerror(c_errno^)));
      c_close(Fd);
      Exit(False);
    end;
    if N > 0 then
    begin
      SetString(S, PChar(@Buf[0]), N);
      Text := Text + S;
    end;
  until N = 0;
  c_close(Fd);
  Result := True;
end;

type
  TRows = array of TStringArray;

{ CSV text as rows of cells -- as MvMini's ParseCsv, but each row an array, so a cell may hold
  any character (ParseCsv puts IM between a row's cells, which splits a cell holding IM).
  False on a quote that is never closed. }
function ParseRows(const Text: string; out Rows: TRows): Boolean;
var
  Cell: string;
  Row: TStringArray;
  InQ, Any: Boolean;
  N, I: LongInt;
  C: Char;

  procedure AddCell;
  begin
    SetLength(Row, Length(Row) + 1);
    Row[High(Row)] := Cell;
    Cell := '';
  end;

  procedure AddRow;
  begin
    AddCell;
    SetLength(Rows, Length(Rows) + 1);
    Rows[High(Rows)] := Row;
    Row := nil;
  end;

begin
  Rows := nil;
  Row := nil;
  Cell := '';
  InQ := False;
  Any := False;
  N := Length(Text);
  I := 1;
  if Copy(Text, 1, 3) = #$EF#$BB#$BF then I := 4;           { a UTF-8 BOM }
  while I <= N do
  begin
    C := Text[I];
    if InQ then
    begin
      if C = '"' then
      begin
        if (I < N) and (Text[I + 1] = '"') then
        begin
          Cell := Cell + '"';
          Inc(I);
        end
        else
          InQ := False;
      end
      else
        Cell := Cell + C;
    end
    else
      case C of
        '"': begin InQ := True; Any := True; end;
        ',': begin AddCell; Any := True; end;
        #13: ;
        #10:
          begin
            if Any or (Cell <> '') then AddRow;
            Row := nil;
            Cell := '';
            Any := False;
          end;
      else
        Cell := Cell + C;
        Any := True;
      end;
    Inc(I);
  end;
  if InQ then Exit(False);
  if Any or (Cell <> '') then AddRow;
  Result := True;
end;

{ ---------------------------------------------------------------- import }

procedure DoImport(const AFile, Path: string; Key: Int64; const KeyText, Mv, Sv: string; UseIConv: Boolean);
var
  Text, Why, Name, O, IC, D, Id, Rec, Fld, Conv: string;
  Rows: TRows;
  Header, Row: TStringArray;
  IConvs: array of string;
  NCol, C, F, R, FN, St, Written, Skipped: LongInt;
  Bad: Boolean;
  Line: string;
begin
  if not ReadFile(Path, Text, Why) then Fail('cannot read ' + Path + ': ' + Why);
  if not IsValidUtf8(Text) or not ParseRows(Text, Rows) then
    Fail(Path + ': a quoted cell is never closed');
  if Length(Rows) = 0 then Fail(Path + ' is empty');
  Header := Rows[0];
  NCol := Length(Header);
  if (Key < 0) or (Key > NCol) then
    Fail('--key ' + KeyText + ': the file has ' + IntToStr(NCol) + ' columns');
  St := Db.CreateFile(AFile);
  if (St <> MV_OK) and (St <> MV_FILE_EXISTS) then Fail(Db.LastError);
  { the dictionary: column c -> field f; existing definitions are kept }
  IConvs := nil;
  SetLength(IConvs, NCol + 1);
  F := 0;
  for C := 1 to NCol do
  begin
    if C = Key then Continue;
    Inc(F);
    Name := FieldName(Header[C - 1], F);
    St := Db.GetField(AFile, Name, FN, O, IC, D);
    if St = MV_OK then
      IConvs[F] := IC
    else if St = MV_NOT_FOUND then
    begin
      if Db.DefineField(AFile, Name, F, '', '', 'from CSV column ' + IntToStr(C)) <> MV_OK then
        Crash(Db.LastError);
    end
    else
      Crash(Db.LastError);
  end;
  Written := 0;
  Skipped := 0;
  for R := 2 to Length(Rows) do
  begin
    Row := Copy(Rows[R - 1]);
    if Length(Row) < NCol then SetLength(Row, NCol);       { new cells are '' }
    if Key > 0 then
      Id := StripSp(Row[Key - 1])
    else if Db.NextId(AFile, Id) <> MV_OK then
      Crash(Db.LastError);
    Rec := '';
    F := 0;
    Bad := False;
    for C := 1 to NCol do
    begin
      if C = Key then Continue;
      Inc(F);
      Fld := CellToField(Row[C - 1], Mv, Sv);
      if UseIConv and (IConvs[F] <> '') then
      begin
        if IConv(Fld, IConvs[F], Conv) <> MV_OK then
        begin
          WriteLn('  row ', R, ': column ', C, ' ''', Fld, ''' does not convert; row skipped');
          Bad := True;
          Break;
        end;
        Fld := Conv;
      end;
      Rec := Replace(Rec, F, 0, 0, Fld);
    end;
    if Bad then
    begin
      Inc(Skipped);
      Continue;
    end;
    while (Rec <> '') and (Rec[Length(Rec)] = FM) do SetLength(Rec, Length(Rec) - 1);   { trailing empty fields are not stored }
    if Db.Write(AFile, Id, Rec) = MV_OK then
      Inc(Written)
    else
    begin
      WriteLn('  row ', R, ' (id ''', Id, '''): ', Db.LastError);
      Inc(Skipped);
    end;
  end;
  Line := 'mvcsv: ' + IntToStr(Written) + ' record';
  if Written <> 1 then Line := Line + 's';
  Line := Line + ' written to ' + AFile;
  if Skipped > 0 then Line := Line + ', ' + IntToStr(Skipped) + ' skipped';
  WriteLn(Line);
end;

{ ---------------------------------------------------------------- export }

procedure DoExport(const AFile: string; Json, Raw: Boolean; const Mv, Sv: string);
var
  N, Fs, Os, Is_, Ds, Ids, Chunk, Missing, Rec, V, Shown, Line: string;
  Names, Nums, Convs, IdList, Labels, FConvs, Recs, Got, MissList: TStringArray;
  Has, Present: array of Boolean;
  Order: array of LongInt;
  I, J, K, T, F, MaxF, St, Start, Cnt: LongInt;
begin
  if Db.GetDictionary(AFile, N, Fs, Os, Is_, Ds) <> MV_OK then Crash(Db.LastError);
  Names := SplitMarks(N, FM);
  Nums := SplitOn(Fs, FM);
  Convs := SplitOn(Os, FM);
  { the names in order; the first name of a field is its label }
  Order := nil;
  SetLength(Order, Length(Names));
  for I := 0 to High(Order) do Order[I] := I;
  for I := 1 to High(Order) do
  begin
    T := Order[I];
    J := I - 1;
    while (J >= 0) and (CompareStr(Names[Order[J]], Names[T]) > 0) do
    begin
      Order[J + 1] := Order[J];
      Dec(J);
    end;
    Order[J + 1] := T;
  end;
  Labels := nil;
  FConvs := nil;
  Has := nil;
  MaxF := 0;
  for K := 0 to High(Order) do
  begin
    I := Order[K];
    if I < Length(Nums) then F := StrToIntDef(Nums[I], 0) else F := 0;
    if F < 0 then Continue;
    if F >= Length(Labels) then
    begin
      SetLength(Labels, F + 1);
      SetLength(FConvs, F + 1);
      SetLength(Has, F + 1);
    end;
    if not Has[F] then
    begin
      Has[F] := True;
      Labels[F] := Names[I];
      if I < Length(Convs) then FConvs[F] := Convs[I];
    end;
    if F > MaxF then MaxF := F;
  end;
  if Db.SelectAll(AFile, Ids) <> MV_OK then Fail(Db.LastError);
  IdList := SplitMarks(Ids, FM);
  Recs := nil;
  Present := nil;
  SetLength(Recs, Length(IdList));
  SetLength(Present, Length(IdList));
  Start := 0;
  while Start < Length(IdList) do                     { 200 records a round trip }
  begin
    Cnt := Length(IdList) - Start;
    if Cnt > 200 then Cnt := 200;
    Chunk := '';
    for I := Start to Start + Cnt - 1 do
    begin
      if I > Start then Chunk := Chunk + FM;
      Chunk := Chunk + IdList[I];
    end;
    St := Db.ReadMany(AFile, Chunk, Got, Missing);
    if (St <> MV_OK) and (St <> MV_NOT_FOUND) then Crash(Db.LastError);
    MissList := SplitMarks(Missing, FM);
    for I := 0 to Cnt - 1 do
    begin
      Present[Start + I] := True;
      for J := 0 to High(MissList) do
        if MissList[J] = IdList[Start + I] then Present[Start + I] := False;
      if Present[Start + I] then
      begin
        if I < Length(Got) then Recs[Start + I] := Got[I] else Recs[Start + I] := '';
        if DCount(Recs[Start + I], FM) > MaxF then MaxF := DCount(Recs[Start + I], FM);
      end;
    end;
    Inc(Start, Cnt);
  end;
  if MaxF >= Length(Labels) then
  begin
    I := Length(Labels);
    SetLength(Labels, MaxF + 1);
    SetLength(FConvs, MaxF + 1);
    SetLength(Has, MaxF + 1);
    for F := I to MaxF do Has[F] := False;
  end;
  for F := 1 to MaxF do
    if not Has[F] then Labels[F] := 'F' + IntToStr(F);
  if not Json then
  begin
    Line := 'ID';
    for F := 1 to MaxF do Line := Line + ',' + CsvCell(Labels[F]);
    WriteLn(Line);
  end;
  for I := 0 to High(IdList) do
  begin
    if not Present[I] then Continue;
    Rec := Recs[I];
    if Json then Line := '{"id":' + JsonString(IdList[I]) else Line := CsvCell(IdList[I]);
    for F := 1 to MaxF do
    begin
      V := Extract(Rec, F);
      Shown := V;
      if not Raw and (FConvs[F] <> '') then
        if OConv(V, FConvs[F], Shown) <> MV_OK then Shown := V;
      if Json then
        Line := Line + ',' + JsonString(Labels[F]) + ':' + JsonField(Shown)
      else
        Line := Line + ',' + CsvCell(FieldToCell(Shown, Mv, Sv));
    end;
    if Json then Line := Line + '}';
    WriteLn(Line);
  end;
end;

{ ---------------------------------------------------------------- main }

var
  Verb, Where, AFile, Path, O, Mv, Sv, KeyText: string;
  Rest: array of string;
  I: LongInt;
  Key: Int64;
  Json, Raw, UseIConv: Boolean;
begin
  if HelpAsked then ShowHelp(USAGE);
  if (ParamCount >= 1) and (Copy(ParamStr(1), 1, 1) = '-') then BadArgs(USAGE, 'unknown option ' + ParamStr(1));
  if (ParamCount < 3) or ((ParamStr(1) <> 'import') and (ParamStr(1) <> 'export')) then BadArgs(USAGE, '');
  Verb := ParamStr(1);
  Where := ParamStr(2);
  AFile := ParamStr(3);
  Rest := nil;
  for I := 2 to ParamCount do
    if (Copy(ParamStr(I), 1, 1) = '-') and ((I <= 3) or ((I = 4) and (Verb = 'import'))) then
      BadArgs(USAGE, 'unknown option ' + ParamStr(I));
  for I := 4 to ParamCount do
  begin
    SetLength(Rest, Length(Rest) + 1);
    Rest[High(Rest)] := ParamStr(I);
  end;
  Path := '';
  if Verb = 'import' then
  begin
    if Length(Rest) = 0 then BadArgs(USAGE, '');
    Path := Rest[0];
    Delete(Rest, 0, 1);
  end;
  Key := 1;
  Mv := ';';
  Sv := '';
  Json := False;
  Raw := False;
  UseIConv := False;
  I := 0;
  while I < Length(Rest) do
  begin
    O := Rest[I];
    if (O = '--key') or (O = '--mv') or (O = '--sv') then
    begin
      Inc(I);
      if I >= Length(Rest) then BadArgs(USAGE, O + ' needs a value');
      if O = '--key' then
        Key := ArgInt(USAGE, O, Rest[I], 0, 1000000000)
      else if O = '--mv' then
        Mv := Rest[I]
      else
        Sv := Rest[I];
    end
    else if (O = '--json') and (Verb = 'export') then
      Json := True
    else if (O = '--raw') and (Verb = 'export') then
      Raw := True
    else if (O = '--iconv') and (Verb = 'import') then
      UseIConv := True
    else
      BadArgs(USAGE, 'unknown option ' + O);
    Inc(I);
  end;
  if OpenWhereEnv(Where, Db) <> MV_OK then Fail(Db.LastError);
  if Verb = 'import' then
    DoImport(AFile, Path, Key, IntToStr(Key), Mv, Sv, UseIConv)
  else
    DoExport(AFile, Json, Raw, Mv, Sv);
  Db.Close;
  Db.Free;
end.
