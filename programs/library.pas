{ library -- a small library catalog with loans, on MV Mini, in Free Pascal.

      library FOLDER          the database folder, opened in this program (single user)
      library WHERE           a server: HOST:PORT, tls:HOST:PORT or unix:/PATH
                              (token from $MVMINI_TOKEN, TLS roots from $MVMINI_TLS_CA)

  The clients in other languages have the same program (Python's library.py, tiko's library)
  with the same data: run several against one mvmini-server and they share the catalog and
  respect each other's locks.

  It reads commands, one per line, from the keyboard or from a script piped into it:

      addbook TITLE | AUTHOR; AUTHOR ... | YEAR | ISBN | COPIES
      addmember NAME | EMAIL
      books                      members
      show BOOK-ID               member MEMBER-ID
      author NAME                isbn ISBN            (index lookups)
      lend BOOK-ID MEMBER-ID [DAYS]                   (default 14 days)
      return BOOK-ID MEMBER-ID
      overdue [MM/DD/YYYY]       (default today)
      help                       quit

  FILES
    BOOKS    1 title  2 authors (mv)  3 year  4 ISBN  5 copies  6 borrowers (mv)
             7 due dates (mv, with 6)  8 authors in upper case (mv, indexed)
    MEMBERS  1 name  2 email  3 books on loan (mv)

  Build:  fpc -O2 -Fu.. library.pas }
program LibraryApp;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, Character, {$IFDEF UNIX}BaseUnix, TermIO, {$ENDIF}MvMini, MvEmbedded, MvArgs;

const
  USAGE = 'library FOLDER | HOST:PORT | tls:HOST:PORT | unix:/PATH';

type
  { a command that failed: the main loop says so, as "  ! COMMAND: why" }
  EMv = class(Exception)
  public
    Status: LongInt;
    constructor CreateSt(St: LongInt; const Why: string);
  end;

var
  Db: TMvDatabase;

constructor EMv.CreateSt(St: LongInt; const Why: string);
begin
  inherited Create(Why);
  Status := St;
end;

{ ---------------------------------------------------------------- helpers }

{ St must be MV_OK; otherwise the command stops with the database's reason }
procedure Check(St: LongInt);
begin
  if St <> MV_OK then raise EMv.CreateSt(St, Db.LastError);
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

{ part I (from 0) of a split, '' past the end }
function At(const A: TStringArray; I: LongInt): string;
begin
  if I < Length(A) then Result := A[I] else Result := '';
end;

{ whole-string integers: blanks around, a sign, digits (single _ between them); False if not }
function ParseInt(const S: string; out N: Int64): Boolean;
var
  A, B, I: LongInt;
  Neg, Digit: Boolean;
begin
  N := 0;
  A := 1;
  B := Length(S);
  while (A <= B) and (S[A] in [#9..#13, #28..#32]) do Inc(A);
  while (B >= A) and (S[B] in [#9..#13, #28..#32]) do Dec(B);
  Neg := False;
  if (A <= B) and (S[A] in ['+', '-']) then
  begin
    Neg := S[A] = '-';
    Inc(A);
  end;
  if A > B then Exit(False);
  Digit := False;
  for I := A to B do
    if S[I] in ['0'..'9'] then
    begin
      N := N * 10 + Ord(S[I]) - 48;
      Digit := True;
    end
    else if (S[I] = '_') and Digit and (I < B) then
      Digit := False
    else
      Exit(False);
  if not Digit then Exit(False);
  if Neg then N := -N;
  Result := True;
end;

function Num(const S: string): Int64;
begin
  if not ParseInt(StripSp(S), Result) then Result := 0;
end;

{ lower case for every letter, not only A-Z (an e-mail address keeps one form) }
function LowerText(const S: string): string;
var
  U, L: UnicodeString;
  I: LongInt;
  Before, After: Boolean;
begin
  U := UTF8Decode(S);
  L := '';
  for I := 1 to Length(U) do
    if U[I] = #$0130 then
      L := L + 'i' + #$0307                       { capital I with a dot: i and the dot }
    else if U[I] = #$03A3 then
    begin                                         { sigma: final at the end of a word }
      Before := (I > 1) and IsLetter(U[I - 1]);
      After := (I < Length(U)) and IsLetter(U[I + 1]);
      if Before and not After then L := L + #$03C2 else L := L + #$03C3;
    end
    else
      L := L + ToLower(U[I]);
  Result := UTF8Encode(L);
end;

function Upper(const S: string): string;
begin
  Result := UpperCase(S);          { a-z only, as the bookkeys hook and the other clients' library
                                     programs change it: the index keys match }
end;

function ShowDate(Day: Int64): string;
var
  S: string;
begin
  S := IntToStr(Day);
  if OConv(S, 'D4/', Result) <> MV_OK then
    raise EMv.CreateSt(MV_BAD_CONVERSION, '''' + S + ''' does not convert with D4/');
end;

{ the text before the first space; Rest gets what follows it }
function Word(const S: string; out Rest: string): string;
var
  T: string;
  P: LongInt;
begin
  T := StripSp(S);
  P := Pos(' ', T);
  if P = 0 then
  begin
    Result := T;
    Rest := '';
  end
  else
  begin
    Result := Copy(T, 1, P - 1);
    Rest := StripSp(Copy(T, P + 1, MaxInt));
  end;
end;

{ the ids with Key in field F (an index lookup): '' when there are none }
function FindIds(const AFile: string; F: LongInt; const Key: string): string;
var
  St: LongInt;
begin
  St := Db.Find(AFile, F, Key, Result);
  if St = MV_NOT_FOUND then Exit('');
  Check(St);
end;

{ the record, or False when there is none }
function GetRec(const AFile, Id: string; out Rec: string): Boolean;
var
  St: LongInt;
begin
  St := Db.Read(AFile, Id, Rec);
  if St = MV_NOT_FOUND then
  begin
    Rec := '';
    Exit(False);
  end;
  Check(St);
  Result := True;
end;

procedure Problem(const What, Why: string);
begin
  WriteLn('  ! ', What, ': ', Why);
end;

procedure Setup;
var
  Ix: string;
begin
  Db.CreateFile('BOOKS');
  Db.CreateFile('MEMBERS');
  Check(Db.ListIndexes('BOOKS', Ix));
  if Ix = '' then
  begin
    Check(Db.CreateIndex('BOOKS', 4));
    Check(Db.CreateIndex('BOOKS', 8));
    Check(Db.CreateIndex('MEMBERS', 2));
    Check(Db.DefineField('BOOKS', 'TITLE', 1, '', '', 'Title'));
    Check(Db.DefineField('BOOKS', 'AUTHORS', 2, '', '', 'Authors, one value each'));
    Check(Db.DefineField('BOOKS', 'YEAR', 3));
    Check(Db.DefineField('BOOKS', 'ISBN', 4));
    Check(Db.DefineField('BOOKS', 'COPIES', 5));
    Check(Db.DefineField('BOOKS', 'BORROWERS', 6, '', '', 'Member ids, associated with DUE'));
    Check(Db.DefineField('BOOKS', 'DUE', 7, 'D4/', 'D4/', 'Due dates, associated with BORROWERS'));
    Check(Db.DefineField('BOOKS', 'AUTHOR.KEYS', 8, '', '', 'Authors in upper case, for the index'));
    Check(Db.DefineField('MEMBERS', 'NAME', 1));
    Check(Db.DefineField('MEMBERS', 'EMAIL', 2));
    Check(Db.DefineField('MEMBERS', 'LOANS', 3, '', '', 'Book ids on loan'));
  end;
end;

function Available(const Book: string): Int64;
begin
  Result := Num(Extract(Book, 5)) - DCount(Extract(Book, 6), VM);
end;

procedure PrintBookLine(const Id, Book: string);
var
  Authors, Shown: string;
  V: LongInt;
begin
  Authors := Extract(Book, 2);
  Shown := '';
  for V := 1 to DCount(Authors, VM) do
  begin
    if V > 1 then Shown := Shown + ', ';
    Shown := Shown + Part(Authors, VM, V);
  end;
  WriteLn('  ', PadText(Id, 4), PadText(Extract(Book, 1), 34), ' ', PadText(Shown, 28), ' ',
          Extract(Book, 3), '  ', Available(Book), '/', Extract(Book, 5), ' in');
end;

{ ---------------------------------------------------------------- commands }

procedure AddBook(const Args: string);
var
  P, List: TStringArray;
  Title, AuthorList, Year, Isbn, Ids, Authors, Keys, A, Id: string;
  Copies: Int64;
  I: LongInt;
begin
  if Pos('|', Args) = 0 then
  begin
    WriteLn('  usage: addbook TITLE | AUTHOR; AUTHOR | YEAR | ISBN | COPIES');
    Exit;
  end;
  P := SplitOn(Args, '|');
  for I := 0 to High(P) do P[I] := StripSp(P[I]);
  Title := At(P, 0);
  AuthorList := At(P, 1);
  Year := At(P, 2);
  Isbn := At(P, 3);
  Copies := Num(At(P, 4));
  if Copies < 1 then Copies := 1;
  if Title = '' then
  begin
    WriteLn('  a book needs a title');
    Exit;
  end;
  if Isbn <> '' then
  begin
    Ids := FindIds('BOOKS', 4, Isbn);
    if Ids <> '' then
    begin
      WriteLn('  ISBN ', Isbn, ' is book ', Ids, ' already');
      Exit;
    end;
  end;
  Authors := '';
  Keys := '';
  List := SplitOn(AuthorList, ';');
  for I := 0 to High(List) do
  begin
    A := StripSp(List[I]);
    if A <> '' then
    begin
      Authors := Replace(Authors, 1, -1, 0, A);
      Keys := Replace(Keys, 1, -1, 0, Upper(A));
    end;
  end;
  if (Db.NextId('BOOKS', Id) <> MV_OK) or
     (Db.Write('BOOKS', Id, Join([Title, Authors, Year, Isbn, IntToStr(Copies), '', '', Keys])) <> MV_OK) then
  begin
    Problem('write', Db.LastError);
    Exit;
  end;
  WriteLn('  book ', Id, ' added');
end;

procedure AddMember(const Args: string);
var
  P: TStringArray;
  Name, Email, Ids, Id: string;
  I: LongInt;
begin
  P := SplitOn(Args, '|');
  for I := 0 to High(P) do P[I] := StripSp(P[I]);
  Name := At(P, 0);
  Email := LowerText(At(P, 1));
  if (Name = '') or (Pos('@', Email) = 0) then
  begin
    WriteLn('  usage: addmember NAME | EMAIL');
    Exit;
  end;
  Ids := FindIds('MEMBERS', 2, Email);
  if Ids <> '' then
  begin
    WriteLn('  ', Email, ' is member ', Ids, ' already');
    Exit;
  end;
  if (Db.NextId('MEMBERS', Id) <> MV_OK) or (Db.Write('MEMBERS', Id, Name + FM + Email) <> MV_OK) then
  begin
    Problem('write', Db.LastError);
    Exit;
  end;
  WriteLn('  member ', Id, ' added');
end;

procedure ListBooks(const Ids: string);
var
  I: LongInt;
  Id, Book: string;
begin
  for I := 1 to DCount(Ids, FM) do
  begin
    Id := Part(Ids, FM, I);
    if GetRec('BOOKS', Id, Book) then PrintBookLine(Id, Book);
  end;
end;

procedure Books;
var
  Ids: string;
begin
  Check(Db.SelectAll('BOOKS', Ids));
  if Ids = '' then WriteLn('  no books yet');
  ListBooks(Ids);
end;

procedure Members;
var
  Ids, Id, Rec: string;
  I: LongInt;
begin
  Check(Db.SelectAll('MEMBERS', Ids));
  if Ids = '' then WriteLn('  no members yet');
  for I := 1 to DCount(Ids, FM) do
  begin
    Id := Part(Ids, FM, I);
    if GetRec('MEMBERS', Id, Rec) then
      WriteLn('  ', PadText(Id, 4), PadText(Extract(Rec, 1), 24), ' ', PadText(Extract(Rec, 2), 26),
              ' ', DCount(Extract(Rec, 3), VM), ' on loan');
  end;
end;

procedure ShowBook(const Id: string);
var
  Book, Mid, Member, Due: string;
  I: LongInt;
begin
  if Db.Read('BOOKS', Id, Book) <> MV_OK then
  begin
    Problem('book ' + Id, Db.LastError);
    Exit;
  end;
  PrintBookLine(Id, Book);
  WriteLn('      ISBN ', Extract(Book, 4));
  for I := 1 to DCount(Extract(Book, 6), VM) do
  begin
    Mid := Extract(Book, 6, I);
    GetRec('MEMBERS', Mid, Member);
    if OConv(Extract(Book, 7, I), 'D4/', Due) <> MV_OK then           { the DUE field's conversion }
      raise EMv.CreateSt(MV_BAD_CONVERSION, '''' + Extract(Book, 7, I) + ''' does not convert with D4/');
    WriteLn('      lent to ', Extract(Member, 1), ' (', Mid, '), due ', Due);
  end;
end;

procedure ShowMember(const Id: string);
var
  Rec, Loans, Bid, Book: string;
  I: LongInt;
begin
  if Db.Read('MEMBERS', Id, Rec) <> MV_OK then
  begin
    Problem('member ' + Id, Db.LastError);
    Exit;
  end;
  WriteLn('  ', Extract(Rec, 1), ' <', Extract(Rec, 2), '>');
  Loans := Extract(Rec, 3);
  for I := 1 to DCount(Loans, VM) do
  begin
    Bid := Part(Loans, VM, I);
    GetRec('BOOKS', Bid, Book);
    WriteLn('      has book ', Bid, ': ', Extract(Book, 1));
  end;
end;

procedure FindBy(F: LongInt; const Key, Nothing: string);
var
  Ids: string;
begin
  Ids := FindIds('BOOKS', F, Key);
  if Ids = '' then WriteLn(Nothing);
  ListBooks(Ids);
end;

{ Locks the book, then the member (always in that order: no deadlock).  On any failure both
  are unlocked again. }
function LockBoth(const Bid, Mid: string; out Book, Member: string): Boolean;
var
  St: LongInt;
  Why: string;
begin
  Member := '';
  St := Db.ReadU('BOOKS', Bid, Book, 3000);
  if St <> MV_OK then
  begin
    Why := Db.LastError;                  { before Unlock, which clears LastError }
    if St = MV_NOT_FOUND then Check(Db.Unlock('BOOKS', Bid));
    Problem('book ' + Bid, Why);
    Exit(False);
  end;
  St := Db.ReadU('MEMBERS', Mid, Member, 3000);
  if St <> MV_OK then
  begin
    Why := Db.LastError;
    if St = MV_NOT_FOUND then Check(Db.Unlock('MEMBERS', Mid));
    Problem('member ' + Mid, Why);
    Check(Db.Unlock('BOOKS', Bid));
    Exit(False);
  end;
  Result := True;
end;

procedure UnlockBoth(const Bid, Mid: string);
begin
  Check(Db.Unlock('MEMBERS', Mid));
  Check(Db.Unlock('BOOKS', Bid));
end;

procedure Lend(const Args: string);
var
  Bid, Mid, Rest, Tmp, Book, Member: string;
  Days, Due: Int64;
  P: LongInt;
begin
  Bid := Word(Args, Rest);
  Tmp := Rest;
  Mid := Word(Tmp, Rest);
  if Rest <> '' then Days := Num(Rest) else Days := 14;
  if Mid = '' then
  begin
    WriteLn('  usage: lend BOOK-ID MEMBER-ID [DAYS]');
    Exit;
  end;
  if not LockBoth(Bid, Mid, Book, Member) then Exit;
  if Available(Book) < 1 then
  begin
    WriteLn('  every copy of book ', Bid, ' is out');
    UnlockBoth(Bid, Mid);
    Exit;
  end;
  if Locate(Bid, Member, 3, 0, P) then
  begin
    WriteLn('  member ', Mid, ' has book ', Bid, ' already');
    UnlockBoth(Bid, Mid);
    Exit;
  end;
  Due := Today + Days;
  Book := Replace(Book, 6, -1, 0, Mid);               { borrower and due date are appended }
  Book := Replace(Book, 7, -1, 0, IntToStr(Due));     { together: value n goes with value n }
  Member := Replace(Member, 3, -1, 0, Bid);
  if Db.Write('BOOKS', Bid, Book) <> MV_OK then
  begin
    Problem('write book', Db.LastError);
    UnlockBoth(Bid, Mid);
    Exit;
  end;
  if Db.Write('MEMBERS', Mid, Member) <> MV_OK then
  begin
    Problem('write member', Db.LastError);
    Exit;
  end;
  WriteLn('  book ', Bid, ' lent to member ', Mid, ', due ', ShowDate(Due));
end;

procedure ReturnBook(const Args: string);
var
  Bid, Mid, Rest, Tmp, Book, Member, Late_: string;
  P, Q: LongInt;
  Due, Late: Int64;
begin
  Bid := Word(Args, Rest);
  Tmp := Rest;
  Mid := Word(Tmp, Rest);
  if Mid = '' then
  begin
    WriteLn('  usage: return BOOK-ID MEMBER-ID');
    Exit;
  end;
  if not LockBoth(Bid, Mid, Book, Member) then Exit;
  if not Locate(Mid, Book, 6, 0, P) then
  begin
    WriteLn('  member ', Mid, ' does not have book ', Bid);
    UnlockBoth(Bid, Mid);
    Exit;
  end;
  Due := Num(Extract(Book, 7, P));
  Book := Remove(Remove(Book, 6, P), 7, P);           { the associated values go together }
  if Locate(Bid, Member, 3, 0, Q) then Member := Remove(Member, 3, Q);
  if Db.Write('BOOKS', Bid, Book) <> MV_OK then
  begin
    Problem('write book', Db.LastError);
    UnlockBoth(Bid, Mid);
    Exit;
  end;
  if Db.Write('MEMBERS', Mid, Member) <> MV_OK then
  begin
    Problem('write member', Db.LastError);
    Exit;
  end;
  Late := Today - Due;
  Late_ := '';
  if Late > 0 then
  begin
    Late_ := ', ' + IntToStr(Late) + ' day';
    if Late <> 1 then Late_ := Late_ + 's';
    Late_ := Late_ + ' late';
  end;
  WriteLn('  book ', Bid, ' returned', Late_);
end;

procedure Overdue(const Args: string);
var
  AsOf, Due: Int64;
  D, Ids, Bid, Book, Member: string;
  Found, I, V: LongInt;
begin
  AsOf := Today;
  if StripSp(Args) <> '' then
  begin
    if IConv(StripSp(Args), 'D4/', D) <> MV_OK then
    begin
      WriteLn('  not a date: ', Args);
      Exit;
    end;
    AsOf := Num(D);
  end;
  Found := 0;
  Check(Db.SelectAll('BOOKS', Ids));
  for I := 1 to DCount(Ids, FM) do
  begin
    Bid := Part(Ids, FM, I);
    if not GetRec('BOOKS', Bid, Book) then Continue;
    for V := 1 to DCount(Extract(Book, 6), VM) do
    begin
      Due := Num(Extract(Book, 7, V));
      if Due < AsOf then
      begin
        GetRec('MEMBERS', Extract(Book, 6, V), Member);
        WriteLn('  ', PadText(Extract(Book, 1), 34), ' ', PadText(Extract(Member, 1), 20),
                ' due ', ShowDate(Due), ', ', AsOf - Due, ' days late');
        Inc(Found);
      end;
    end;
  end;
  if Found = 0 then WriteLn('  nothing overdue on ', ShowDate(AsOf));
end;

procedure Help;
begin
  WriteLn('  addbook TITLE | AUTHOR; AUTHOR | YEAR | ISBN | COPIES     addmember NAME | EMAIL');
  WriteLn('  books    members    show BOOK-ID    member MEMBER-ID    author NAME    isbn ISBN');
  WriteLn('  lend BOOK-ID MEMBER-ID [DAYS]    return BOOK-ID MEMBER-ID    overdue [MM/DD/YYYY]    quit');
end;

{ ---------------------------------------------------------------- reading commands }

var
  InBuf: string;
  InEof: Boolean;

{$IFDEF WINDOWS}
{ Windows: a console is read as UTF-16 (ReadConsoleW) and made UTF-8, which works for every
  character whatever the console's code page; a pipe or a file is read as its bytes }
function GetStdHandle(N: LongInt): PtrUInt; stdcall; external 'kernel32';
function GetConsoleMode(H: PtrUInt; var M: LongWord): LongBool; stdcall; external 'kernel32';
function ReadConsoleW(H: PtrUInt; Buf: PWideChar; N: LongWord; var Got: LongWord; Ctl: Pointer): LongBool;
  stdcall; external 'kernel32';

function StdIn_: PtrUInt;
begin
  Result := GetStdHandle(-10);                   { STD_INPUT_HANDLE }
end;

function IsATTY(Fd: LongInt): LongInt;
var
  M: LongWord;
begin
  M := 0;
  if GetConsoleMode(StdIn_, M) then Result := 1 else Result := 0;
end;

{ some of standard input as UTF-8: >0 bytes, 0 at the end, <0 on a failure }
function ReadStdIn(var Chunk; Size: LongInt): LongInt;
var
  W: array[0..8191] of WideChar;
  Got: LongWord;
  U: UnicodeString;
  S: string;
begin
  if IsATTY(0) = 1 then
  begin
    Got := 0;
    if not ReadConsoleW(StdIn_, @W[0], Length(W), Got, nil) then Exit(-1);
    if Got = 0 then Exit(0);
    SetString(U, PWideChar(@W[0]), Got);
    if U[1] = #26 then Exit(0);                  { Ctrl+Z, Enter: the end, as Ctrl+D on Linux }
    S := UTF8Encode(U);
    if Length(S) > Size then SetLength(S, Size); { never: 8192 UTF-16 units fit in 64 KB }
    Move(S[1], Chunk, Length(S));
    Result := Length(S);
  end
  else
    Result := FileRead(THandle(StdIn_), Chunk, Size);
end;
{$ENDIF}

{ the next line of standard input, its line break kept; False at the end }
function ReadLine(out Ln: string): Boolean;
var
  Chunk: array[0..65535] of Char;
  N, P: LongInt;
  S: string;
begin
  repeat
    P := Pos(#10, InBuf);
    if P > 0 then
    begin
      Ln := Copy(InBuf, 1, P);
      Delete(InBuf, 1, P);
{$IFDEF WINDOWS}
      { CR LF from a console or a Windows file: the line as on Linux }
      if (Length(Ln) >= 2) and (Ln[Length(Ln) - 1] = #13) then Delete(Ln, Length(Ln) - 1, 1);
{$ENDIF}
      Exit(True);
    end;
    if InEof then Break;
{$IFDEF WINDOWS}
    N := ReadStdIn(Chunk, SizeOf(Chunk));
{$ELSE}
    repeat
      N := fpRead(0, Chunk, SizeOf(Chunk));
    until (N >= 0) or (fpgeterrno <> ESysEINTR);
{$ENDIF}
    if N <= 0 then
      InEof := True
    else
    begin
      SetString(S, PChar(@Chunk[0]), N);
      InBuf := InBuf + S;
    end;
  until False;
  Ln := InBuf;
  InBuf := '';
  Result := Ln <> '';
end;

{ ---------------------------------------------------------------- main }

var
  Piped: Boolean;
  Ln, Cmd, Rest, Dummy: string;
  E: LongInt;
begin
  CheckArgs(USAGE, 1);
  if ParamCount < 1 then BadArgs(USAGE, '');
  if OpenWhereEnv(ParamStr(1), Db) <> MV_OK then
  begin
    WriteLn(StdErr, 'library: ', Db.LastError);
    Halt(1);
  end;
  try
    Setup;
  except
    on X: EMv do
    begin
      WriteLn(StdErr, 'library: ', X.Message);
      Halt(1);
    end;
  end;
  Piped := IsATTY(0) <> 1;
  WriteLn('MV Mini library -- ''help'' for the commands');
  repeat
    Write('library> ');
    Flush(Output);
    if not ReadLine(Ln) then
    begin
      WriteLn;
      Break;
    end;
    E := Length(Ln);
    while (E > 0) and (Ln[E] in [#10, #13]) do Dec(E);
    SetLength(Ln, E);
    if Piped then WriteLn(Ln);       { echo a script's lines, so its output reads like a session }
    Cmd := LowerText(Word(Ln, Rest));
    if Cmd = '' then Continue;
    if (Cmd = 'quit') or (Cmd = 'exit') then Break;
    try
      if Cmd = 'addbook' then AddBook(Rest)
      else if Cmd = 'addmember' then AddMember(Rest)
      else if Cmd = 'books' then Books
      else if Cmd = 'members' then Members
      else if Cmd = 'show' then ShowBook(Word(Rest, Dummy))
      else if Cmd = 'member' then ShowMember(Word(Rest, Dummy))
      else if Cmd = 'author' then FindBy(8, Upper(StripSp(Rest)), '  nothing by ' + Rest)
      else if Cmd = 'isbn' then FindBy(4, StripSp(Rest), '  no book has ISBN ' + Rest)
      else if Cmd = 'lend' then Lend(Rest)
      else if Cmd = 'return' then ReturnBook(Rest)
      else if Cmd = 'overdue' then Overdue(Rest)
      else if (Cmd = 'help') or (Cmd = '?') then Help
      else WriteLn('  unknown command ''', Cmd, ''' -- try help');
    except
      on X: EMv do Problem(Cmd, X.Message);
    end;
  until False;
  Db.Close;
  Db.Free;
end.
