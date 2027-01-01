{ Checks a database folder without opening it (mvmini-server --check FOLDER): every entry of every
  file is read and its CRC looked at, and nothing is changed.  A folder in use is not checked; a
  backup of it can be.  CheckFolder tells what it finds through Say and answers

      0   every file is whole
      1   something is damaged or missing
      2   it could not be checked: no such folder, in use, or a file that cannot be read
      3   nothing is damaged, but the end of a file was cut short: a crash (the next open cuts
          off what is not whole) or an incomplete copy

  In a backup not opened yet, the files are also compared with its list (BACKUP_LIST). }
unit MvCheck;

{$mode objfpc}{$H+}
{$WARN 4046 OFF}

interface

type
  TCheckSay = procedure(const S: string);

function CheckFolder(const Folder: string; Say: TCheckSay): LongInt;

implementation

uses SysUtils, {$IFDEF UNIX}BaseUnix, Unix{$ELSE}MvOs{$ENDIF}, Classes, MvMini, MvStore, MvEngine;

const
  WHOLE = 0;
  DAMAGED = 1;
  UNCHECKED = 2;
  SHORT = 3;

{ the worse of two answers }
function Worse(A, B: LongInt): LongInt;
const
  RANK: array[0..3] of LongInt = (0, 3, 2, 1);
begin
  if RANK[A] >= RANK[B] then Result := A else Result := B;
end;

{ Reads the file; Ck holds its length and entries.  Keep: its bytes too (the catalog). }
function CheckFile(const Path, Nm: string; Say: TCheckSay; Ck: TLogCheck; Keep: Boolean; var Bytes: string): LongInt;
const
  PIECE = 4 * 1024 * 1024;
var
  FD: cint;
  St: Stat;
  Buf, M: string;
  At, Got, Size: Int64;
  Kind: TBadKind;
begin
  FD := FpOpen(Path, O_RDONLY or O_CLOEXEC);
  if FD < 0 then
  begin
    Say(Nm + ': cannot be read: ' + FsErrText(fpgeterrno));
    Exit(UNCHECKED);
  end;
  try
    FillChar(St, SizeOf(St), 0);
    if FpFStat(FD, St) <> 0 then
    begin
      Say(Nm + ': cannot be read: ' + FsErrText(fpgeterrno));
      Exit(UNCHECKED);
    end;
    Size := St.st_size;
    Buf := '';
    SetLength(Buf, PIECE);
    At := 0;
    while (At < Size) and (Ck.BadAt < 0) do
    begin
      Got := FpPRead(FD, PChar(Buf), PIECE, At);
      if (Got < 0) and (fpgeterrno = ESysEINTR) then Continue;
      if Got <= 0 then
      begin
        { the disk cannot give these bytes back: that is damage }
        Say(Nm + ': DAMAGED: cannot be read at byte ' + IntToStr(At) + ': ' + FsErrText(fpgeterrno));
        Exit(DAMAGED);
      end;
      Ck.Feed(PByte(Buf), Got);
      if Keep then Bytes := Bytes + Copy(Buf, 1, Got);
      At := At + Got;
    end;
    if Ck.Finish then
    begin
      Say(Nm + ': whole, ' + IntToStr(Ck.Entries) + ' entries, ' + IntToStr(Ck.LogEnd) + ' bytes');
      Exit(WHOLE);
    end;
    M := '';
    Kind := bkTorn;
    if Ck.BadAt >= 0 then Kind := KindOfBad(FD, Path, Ck.BadAt, Size, M);
    if Kind = bkUnread then
    begin
      Say(Nm + ': DAMAGED: cannot be read after byte ' + IntToStr(Ck.BadAt) + ': ' + M);
      Exit(DAMAGED);
    end;
    if Kind = bkDamage then
    begin
      Say(Nm + ': DAMAGED at byte ' + IntToStr(Ck.BadAt) + ' of ' + IntToStr(Size) + ', after ' + IntToStr(Ck.Entries) +
          ' whole entries');
      Exit(DAMAGED);
    end;
    Say(Nm + ': not whole at its end: opening it cuts off everything after byte ' + IntToStr(Ck.Keeps) + ' of ' +
        IntToStr(Size));
    Result := SHORT;
  finally
    FpClose(FD);
  end;
end;

{ The files a catalog says have their data, from the bytes of its log up to Till. }
procedure ReadCatalog(const Bytes: string; Till: Int64; Files: TStringList);
var
  P: Int64;
  K, V, I: LongInt;
  Key: string;
begin
  P := 1;
  while P + ENTRY_HEAD <= Till do
  begin
    K := CvL(Bytes, P + 5);
    V := CvL(Bytes, P + 9);
    Key := Copy(Bytes, P + ENTRY_HEAD, K);
    if IsValidName(Key) then
    begin
      I := Files.IndexOf(Key);
      if I >= 0 then Files.Delete(I);
      if Ord(Bytes[P + 4]) = OP_PUT then
        Files.AddObject(Key, TObject(PtrUInt(Ord(Extract(Copy(Bytes, P + ENTRY_HEAD + K, V), 12) = '1'))));
    end;
    P := P + ENTRY_HEAD + K + V;
  end;
end;

{ A backup's list against what was found in Found (NAME.mvf BYTES ENTRIES a line). }
function CheckList(const Path: string; Found: TStringList; Say: TCheckSay): LongInt;
var
  L: TStringList;
  I, Sp: LongInt;
begin
  Result := WHOLE;
  L := TStringList.Create;
  try
    try
      L.LoadFromFile(Path);
    except
      Say(BACKUP_LIST + ': cannot be read');
      Exit(UNCHECKED);
    end;
    if (L.Count < 2) or (L[0] <> BACKUP_HEAD) or (L[L.Count - 1] <> 'end') then
    begin
      Say(BACKUP_LIST + ': DAMAGED: not a whole list');
      Exit(DAMAGED);
    end;
    for I := 1 to L.Count - 2 do
      if Found.IndexOf(L[I]) < 0 then
      begin
        Sp := Pos(' ', L[I]);
        Say(Copy(L[I], 1, Sp - 1) + ': DAMAGED: not as it was backed up (bytes and entries then:' + Copy(L[I], Sp, MaxInt) + ')');
        Result := DAMAGED;
      end;
    if Result = WHOLE then Say('every file is as ' + BACKUP_LIST + ' says');
  finally
    L.Free;
  end;
end;

function CheckFolder(const Folder: string; Say: TCheckSay): LongInt;
var
  Lock: cint;
  Ck: TLogCheck;
  Files, Found, Names: TStringList;
  Bytes, None, Nm, M: string;
  Es: TJournalEntries;
  I, St: LongInt;
  R: TSearchRec;
  CatalogOk: Boolean;
begin
  if not IsDirPath(Folder) then
  begin
    Say('no folder ' + Folder);
    Exit(UNCHECKED);
  end;
  Lock := -1;
  if PathExists(Folder + '/mvmini.lock') then
  begin
    Lock := FpOpen(Folder + '/mvmini.lock', O_RDONLY or O_CLOEXEC);
    if Lock < 0 then
    begin
      Say('cannot read ' + Folder + '/mvmini.lock: ' + FsErrText(fpgeterrno));
      Exit(UNCHECKED);
    end;
    if FpFlock(Lock, LOCK_EX or LOCK_NB) <> 0 then
    begin
      FpClose(Lock);
      Say(Folder + ' is open in another program (or the service): stop it first, or check a backup');
      Exit(UNCHECKED);
    end;
  end;
  Files := TStringList.Create;
  Found := TStringList.Create;
  Names := TStringList.Create;
  Files.CaseSensitive := True;
  Found.CaseSensitive := True;
  Names.CaseSensitive := True;
  Bytes := '';
  None := '';
  try
    if not IsFilePath(Folder + '/_catalog.mvf') then
    begin
      if DataWithoutCatalog(Folder, Nm, M) and (Nm <> '') then
      begin
        Say('_catalog.mvf: DAMAGED: it is missing, and the folder holds ' + Nm + ': restore it from a backup');
        Exit(DAMAGED);
      end;
      Say(Folder + ' has no _catalog.mvf: not a database folder, or its catalog is missing');
      Exit(UNCHECKED);
    end;
    Ck := TLogCheck.Create;
    Result := CheckFile(Folder + '/_catalog.mvf', '_catalog', Say, Ck, True, Bytes);
    CatalogOk := (Result = WHOLE) or (Result = SHORT);
    if CatalogOk then ReadCatalog(Bytes, Ck.Keeps, Files);
    Found.Add('_catalog.mvf ' + IntToStr(Ck.LogEnd) + ' ' + IntToStr(Ck.Entries));
    Ck.Free;
    if FindFirst(Folder + '/*.mvf', faAnyFile, R) = 0 then
    repeat
      Nm := Copy(R.Name, 1, Length(R.Name) - 4);
      if IsValidName(Nm) then Names.Add(Nm);
    until FindNext(R) <> 0;
    FindClose(R);
    Names.Sort;
    for Nm in Names do
    begin
      if CatalogOk and (Files.IndexOf(Nm) < 0) then
      begin
        Say(Nm + '.mvf: not in the catalog (left by a deleted file): not checked');
        Continue;
      end;
      Ck := TLogCheck.Create;
      St := CheckFile(Folder + '/' + Nm + '.mvf', Nm, Say, Ck, False, None);
      Found.Add(Nm + '.mvf ' + IntToStr(Ck.LogEnd) + ' ' + IntToStr(Ck.Entries));
      Ck.Free;
      Result := Worse(Result, St);
    end;
    for I := 0 to Files.Count - 1 do
      if (Names.IndexOf(Files[I]) < 0) and (PtrUInt(Files.Objects[I]) = 1) then
      begin
        Say(Files[I] + ': DAMAGED: ' + Files[I] + '.mvf is missing');
        Result := DAMAGED;
      end;
    if (Lock < 0) and IsFilePath(Folder + '/' + BACKUP_LIST) then
      Result := Worse(Result, CheckList(Folder + '/' + BACKUP_LIST, Found, Say));
    M := '';
    case ReadJournal(Folder, Bytes, Es, M) of
      jkWhole: Say('a commit was cut short: the next open finishes it (' + JOURNAL_NAME + ')');
      jkBad: Say('a commit was cut short before it stored anything: the next open takes what is left of it away (' +
                 JOURNAL_NAME + ')');
      jkUnread:
        begin
          Say(JOURNAL_NAME + ': DAMAGED: a commit was cut short, and what would finish it cannot be read: ' + M);
          Result := DAMAGED;
        end;
    end;
  finally
    Files.Free;
    Found.Free;
    Names.Free;
    if Lock >= 0 then FpClose(Lock);
  end;
end;

end.
