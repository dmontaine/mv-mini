{ mvdict -- looks after a file's dictionary: the field names, their numbers, conversions and
  descriptions.

    mvdict WHERE FILE list                         the dictionary, one field a line
    mvdict WHERE FILE define NAME FIELD [OCONV [ICONV [DESCRIPTION]]]
    mvdict WHERE FILE remove NAME
    mvdict WHERE FILE rename OLD NEW
    mvdict WHERE FILE conv NAME OCONV [ICONV]      change a field's conversions
    mvdict WHERE FILE describe NAME TEXT
    mvdict WHERE FILE export                       tab-separated text, to standard output
    mvdict WHERE FILE import PATH [--replace]      define every field PATH lists
    mvdict WHERE FILE copy TOFILE [--replace]      give TOFILE this dictionary
    mvdict WHERE FILE clear                        remove every name (records untouched)
    mvdict WHERE FILE check                        every record against the conversions

    WHERE: a database folder (opened in this program), or a server: HOST:PORT, tls:HOST:PORT
    or unix:/PATH (token from $MVMINI_TOKEN, TLS roots from $MVMINI_TLS_CA).  Exit status: 0 done, 1 failed (or check found problems), 2 usage.

  Build:  fpc -O2 -Fu.. mvdict.pas }
program MvDict;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, {$IFDEF WINDOWS}MvOs, {$ENDIF}MvMini, MvEmbedded, MvArgs;

const
  VERBS = 'list|define|remove|rename|conv|describe|export|import|copy|clear|check';
  HELP_TEXT =
    '  mvdict WHERE FILE list                         the dictionary, one field a line'#10 +
    '  mvdict WHERE FILE define NAME FIELD [OCONV [ICONV [DESCRIPTION]]]'#10 +
    '  mvdict WHERE FILE remove NAME'#10 +
    '  mvdict WHERE FILE rename OLD NEW'#10 +
    '  mvdict WHERE FILE conv NAME OCONV [ICONV]      change a field''s conversions'#10 +
    '  mvdict WHERE FILE describe NAME TEXT'#10 +
    '  mvdict WHERE FILE export                       tab-separated text, to standard output'#10 +
    '  mvdict WHERE FILE import PATH [--replace]      define every field PATH lists'#10 +
    '  mvdict WHERE FILE copy TOFILE [--replace]      give TOFILE this dictionary'#10 +
    '  mvdict WHERE FILE clear                        remove every name (records untouched)'#10 +
    '  mvdict WHERE FILE check                        every record against the conversions'#10 +
    #10 +
    '  WHERE: a database folder, HOST:PORT, tls:HOST:PORT or unix:/PATH (token from'#10 +
    '  $MVMINI_TOKEN, TLS roots from $MVMINI_TLS_CA).'#10 +
    '  Exit status: 0 done, 1 failed (or check found problems), 2 usage.';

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
{$ENDIF}

var
  Db: TMvDatabase;

const
  USAGE_TEXT = 'mvdict WHERE FILE ' + VERBS + ' ...'#10'       (mvdict --help for more)';

procedure Usage;
begin
  BadArgs(USAGE_TEXT, '');
end;

{ how many arguments a verb takes after its name; -1 for a word that is not a verb }
function MaxExtra(const V: string): LongInt;
begin
  case V of
    'list', 'export', 'clear', 'check': Result := 0;
    'remove': Result := 1;
    'rename', 'describe', 'import', 'copy': Result := 2;
    'conv': Result := 3;
    'define': Result := 5;
  else
    Result := -1;
  end;
end;

{ St must be MV_OK; otherwise "mvdict: STATUS: why" and exit status 1 }
procedure Must(St: LongInt);
begin
  if St = MV_OK then Exit;
  WriteLn('mvdict: ', StatusText(St), ': ', Db.LastError);
  Db.Close;
  Halt(1);
end;

{ a failure that is not a database status (the program stops) }
procedure Crash(const Msg: string);
begin
  WriteLn(StdErr, 'mvdict: ', Msg);
  Db.Close;
  Halt(1);
end;

function IsDigits(const S: string): Boolean;
var
  I: LongInt;
begin
  if S = '' then Exit(False);
  for I := 1 to Length(S) do
    if not (S[I] in ['0'..'9']) then Exit(False);
  Result := True;
end;

{ a field number as typed: its value when it is all digits, else 0.  One too large for a
  LongInt gets the server's answer to it, as the Python mvdict does (it sends the digits). }
function FieldArg(const S: string): LongInt;
var
  T: string;
begin
  if not IsDigits(S) then Exit(0);
  T := S;
  while (Length(T) > 1) and (T[1] = '0') do Delete(T, 1, 1);
  if (Length(T) > 10) or ((Length(T) = 10) and (T > '2147483647')) then
  begin
    WriteLn('mvdict: ', StatusText(MV_BAD_ARGUMENT), ': the number ', S, ' is out of range (at most 2147483647)');
    Db.Close;
    Halt(1);
  end;
  Result := StrToInt(T);
end;

{ Python's rstrip(): blanks and the marks off the end }
function RStripAll(const S: string): string;
var
  E: LongInt;
begin
  E := Length(S);
  while (E > 0) and (S[E] in [#9..#13, #28..#32]) do Dec(E);
  Result := Copy(S, 1, E);
end;

{ the whole file, or False with Why (the system's words) }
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
    Why := string(strerror(c_errno^));
    Exit(False);
  end;
  repeat
    N := c_read(Fd, @Buf[0], SizeOf(Buf));
    if (N < 0) and (c_errno^ = 4) then Continue;        { EINTR }
    if N < 0 then
    begin
      Why := string(strerror(c_errno^));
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

{ CRLF and CR line ends as LF, as a text file is read }
function UnixLines(const S: string): string;
begin
  Result := StringReplace(StringReplace(S, #13#10, #10, [rfReplaceAll]), #13, #10, [rfReplaceAll]);
end;

{ the check ImportDictionary makes, but a field number must be digits only: the first line
  that is wrong says so (St and Why), as the other MV Mini clients do }
function CheckImport(const AFile, Text: string; out St: LongInt; out Why: string): Boolean;
var
  Lines: TStringArray;
  Ln, Nm, Num, T, Have: string;
  K, A: LongInt;
begin
  Result := True;
  St := Db.ListFields(AFile, Have);                   { the file must exist }
  if St <> MV_OK then
  begin
    Why := Db.LastError;
    Exit(False);
  end;
  Lines := SplitMarks(Text, #10);
  if (Text <> '') and (Text[Length(Text)] = #10) then SetLength(Lines, Length(Lines) - 1);
  for K := 0 to High(Lines) do
  begin
    Ln := Lines[K];
    if (Ln <> '') and (Ln[Length(Ln)] = #13) then SetLength(Ln, Length(Ln) - 1);
    T := Ln;
    A := 1;
    while (A <= Length(T)) and (T[A] = ' ') do Inc(A);
    if (A > Length(T)) or (T[A] = '#') then Continue;
    Nm := Part(Ln, #9, 1);
    Num := Part(Ln, #9, 2);
    if not IsValidName(Nm) then
    begin
      St := MV_BAD_NAME;
      Why := 'line ' + IntToStr(K + 1) + ': bad field name ''' + Nm + '''';
      Exit(False);
    end;
    if not IsDigits(Num) or (StrToIntDef(Num, MaxInt) < 1) then
    begin
      St := MV_BAD_ARGUMENT;
      Why := 'line ' + IntToStr(K + 1) + ': bad field number ''' + Num + '''';
      Exit(False);
    end;
    if not IsValidConversion(Part(Ln, #9, 3)) then
    begin
      St := MV_BAD_CONVERSION;
      Why := 'line ' + IntToStr(K + 1) + ': unknown conversion ' + Part(Ln, #9, 3);
      Exit(False);
    end;
    if not IsValidConversion(Part(Ln, #9, 4)) then
    begin
      St := MV_BAD_CONVERSION;
      Why := 'line ' + IntToStr(K + 1) + ': unknown conversion ' + Part(Ln, #9, 4);
      Exit(False);
    end;
  end;
end;

{ ImportDictionary, after CheckImport }
procedure Import(const AFile, Text: string; ReplaceAll: Boolean);
var
  St: LongInt;
  Why: string;
begin
  if not CheckImport(AFile, Text, St, Why) then
  begin
    WriteLn('mvdict: ', StatusText(St), ': ', Why);
    Db.Close;
    Halt(1);
  end;
  Must(Db.ImportDictionary(AFile, Text, ReplaceAll));
end;

var
  Where, AFile, Verb, N, F, O, I_, D, Text, Why, After, Page, Id, Rec, Problems, One: string;
  Args: array[0..4] of string;
  K, P, Records, Bad, St, Cnt: LongInt;
  W: string;
begin
  if HelpAsked then
  begin
    WriteLn(HELP_TEXT);
    Halt(0);
  end;
  for K := 1 to 2 do
    if Copy(ParamStr(K), 1, 1) = '-' then BadArgs(USAGE_TEXT, 'unknown option ' + ParamStr(K));
  if ParamCount < 3 then Usage;
  Where := ParamStr(1);
  AFile := ParamStr(2);
  Verb := LowerCase(ParamStr(3));
  Cnt := MaxExtra(Verb);
  if Cnt < 0 then Usage;
  { an argument too many: an option the verb has not got, or just one too many }
  if ParamCount - 3 > Cnt then
  begin
    W := ParamStr(Cnt + 4);
    if Copy(W, 1, 1) = '-' then BadArgs(USAGE_TEXT, 'unknown option ' + W);
    BadArgs(USAGE_TEXT, 'too many arguments');
  end;
  if (Verb = 'import') or (Verb = 'copy') then
  begin
    if Copy(ParamStr(4), 1, 1) = '-' then BadArgs(USAGE_TEXT, 'unknown option ' + ParamStr(4));
    if (ParamStr(5) <> '') and (ParamStr(5) <> '--replace') then
      if Copy(ParamStr(5), 1, 1) = '-' then BadArgs(USAGE_TEXT, 'unknown option ' + ParamStr(5))
      else BadArgs(USAGE_TEXT, 'unexpected argument ' + ParamStr(5));
  end;
  for K := 0 to 4 do Args[K] := ParamStr(K + 4);
  if OpenWhereEnv(Where, Db) <> MV_OK then
  begin
    WriteLn('mvdict: ', Db.LastError);
    Halt(1);
  end;
  if Verb = 'list' then
  begin
    Must(Db.GetDictionary(AFile, N, F, O, I_, D));
    if N = '' then
      WriteLn(AFile, ' has no dictionary')
    else
    begin
      W := '20,-5,8,8,40';
      WriteLn(RStripAll(Columns(Join(['NAME', 'FIELD', 'OUTPUT', 'INPUT', 'DESCRIPTION']), W)));
      for K := 1 to DCount(N, FM) do
        WriteLn(RStripAll(Columns(Join([Part(N, FM, K), IntToStr(StrToIntDef(Part(F, FM, K), 0)),
                                        Part(O, FM, K), Part(I_, FM, K), Part(D, FM, K)]), W)));
    end;
  end
  else if Verb = 'define' then
  begin
    if Args[1] = '' then Usage;
    Must(Db.DefineField(AFile, Args[0], FieldArg(Args[1]), Args[2], Args[3], Args[4]));
    WriteLn('defined ', Args[0], ' as field ', FieldArg(Args[1]), ' of ', AFile);
  end
  else if Verb = 'remove' then
  begin
    Must(Db.RemoveField(AFile, Args[0]));
    WriteLn('removed ', Args[0]);
  end
  else if Verb = 'rename' then
  begin
    if Args[1] = '' then Usage;
    Must(Db.RenameField(AFile, Args[0], Args[1]));
    WriteLn('renamed ', Args[0], ' to ', Args[1]);
  end
  else if Verb = 'conv' then
  begin
    if Args[0] = '' then Usage;
    Must(Db.SetFieldConversions(AFile, Args[0], Args[1], Args[2]));
    O := Args[1];
    if O = '' then O := '(none)';
    I_ := Args[2];
    if I_ = '' then I_ := '(none)';
    WriteLn(Args[0], ': output ', O, ', input ', I_);
  end
  else if Verb = 'describe' then
    Must(Db.SetFieldDescription(AFile, Args[0], Args[1]))
  else if Verb = 'export' then
  begin
    Must(Db.ExportDictionary(AFile, Text));
    Write(Text);
  end
  else if Verb = 'import' then
  begin
    if not ReadFile(Args[0], Text, Why) then
    begin
      WriteLn('mvdict: ', Args[0], ': ', Why);
      Halt(1);
    end;
    if not IsValidUtf8(Text) then Crash(Args[0] + ': not valid UTF-8');
    Import(AFile, UnixLines(Text), Args[1] = '--replace');
    Must(Db.ListFields(AFile, N));
    WriteLn(AFile, ' now names ', DCount(N, FM), ' fields');
  end
  else if Verb = 'copy' then
  begin
    if Args[0] = '' then Usage;
    Must(Db.ExportDictionary(AFile, Text));
    Import(Args[0], Text, Args[1] = '--replace');
    WriteLn('copied the dictionary of ', AFile, ' to ', Args[0]);
  end
  else if Verb = 'clear' then
  begin
    Must(Db.ClearDictionary(AFile));
    WriteLn('cleared the dictionary of ', AFile);
  end
  else if Verb = 'check' then
  begin
    Records := 0;
    Bad := 0;
    After := '';
    repeat
      Must(Db.SelectPage(AFile, After, 500, Page));
      Cnt := DCount(Page, FM);
      for K := 1 to Cnt do
      begin
        Id := Part(Page, FM, K);
        St := Db.Read(AFile, Id, Rec);
        if St = MV_NOT_FOUND then Continue;
        Must(St);
        Inc(Records);
        St := Db.CheckRecord(AFile, Rec, Problems);
        if St <> MV_BAD_CONVERSION then Must(St);
        for P := 1 to DCount(Problems, FM) do
        begin
          One := Part(Problems, FM, P);
          WriteLn(Id, ': ', Part(One, VM, 1), ' value ', Part(One, VM, 2), ' ''', Part(One, VM, 3),
                  ''' does not convert');
          Inc(Bad);
        end;
      end;
      if Cnt > 0 then After := Part(Page, FM, Cnt);
    until Cnt < 500;
    WriteLn(Records, ' records checked, ', Bad, ' problem(s)');
    if Bad > 0 then
    begin
      Db.Close;
      Halt(1);
    end;
  end
  else
    Usage;
  Db.Close;
  Db.Free;
end.
