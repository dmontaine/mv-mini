{ Tests for the client (unit MvMini), against the real mvmini-server (bin/mvmini-server, or
  $MVMINI_SERVER).  build.sh builds and runs them:

      ./build.sh test

  The TLS tests need openssl to make a throwaway certificate, and are skipped without it. }
program test_mvmini;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, {$IFDEF UNIX}BaseUnix, Unix, {$ELSE}Classes, Process, {$ENDIF}Sockets, MvMini;

const
  TOKEN = 'pascal-test-token-0123456789';

var
  Passed, Failed: LongInt;
  Tmp, Server: string;
  Pids: array of string;
{$IFDEF WINDOWS}
  Procs: array of TProcess;                      { the servers Start began, stopped by StopAll }
{$ENDIF}

procedure Check(Ok: Boolean; const What: string);
begin
  if Ok then Inc(Passed)
  else
  begin
    Inc(Failed);
    WriteLn('FAIL: ', What);
  end;
end;

procedure Eq(const Got, Want, What: string);
begin
  Check(Got = Want, What + ': got [' + ShowMarks(Got) + '], want [' + ShowMarks(Want) + ']');
end;

procedure EqN(Got, Want: Int64; const What: string);
begin
  Check(Got = Want, What + ': got ' + IntToStr(Got) + ', want ' + IntToStr(Want));
end;

{$IFDEF UNIX}
function Sh(const Cmd: string): Boolean;
begin
  Result := fpSystem(Cmd) = 0;
end;
{$ELSE}
{ Windows: a program and its arguments, run to its end; True when it exits 0 }
function Run(const Exe: string; const Args: array of string): Boolean;
var
  P: TProcess;
  A: string;
begin
  P := TProcess.Create(nil);
  try
    P.Executable := Exe;
    for A in Args do P.Parameters.Add(A);
    P.Options := [poWaitOnExit, poNoConsole];
    try
      P.Execute;
      Result := P.ExitStatus = 0;
    except
      Result := False;                           { no such program }
    end;
  finally
    P.Free;
  end;
end;

{ a program on the PATH, or '' }
function OnPath(const Exe: string): string;
begin
  Result := ExeSearch(Exe, GetEnvironmentVariable('PATH'));
end;
{$ENDIF}

function FreePort: LongInt;
var
  S: LongInt;
  A: TInetSockAddr;
  L: TSockLen;
begin
  S := fpSocket(AF_INET, SOCK_STREAM, 0);
  FillChar(A, SizeOf(A), 0);
  A.sin_family := AF_INET;
  A.sin_addr := StrToNetAddr('127.0.0.1');
  fpBind(S, @A, SizeOf(A));
  L := SizeOf(A);
  fpGetSockName(S, @A, @L);
  Result := ntohs(A.sin_port);
  CloseSocket(S);
end;

const
{$IFDEF WINDOWS}
  EXE = '.exe';
{$ELSE}
  EXE = '';
{$ENDIF}

function FindServer: string;
var
  Here: string;
  I: LongInt;
const
  Up: array[0..2] of string = ('', '../bin/', 'bin/');
begin
  Result := GetEnvironmentVariable('MVMINI_SERVER');
  if Result <> '' then Exit;
  Here := ExtractFilePath(ExpandFileName(ParamStr(0)));
  for I := 0 to High(Up) do
    if FileExists(Here + Up[I] + 'mvmini-server' + EXE) then Exit(ExpandFileName(Here + Up[I] + 'mvmini-server' + EXE));
  Result := 'mvmini-server' + EXE;
end;

function PortOpen(Port: LongInt): Boolean;
var
  S: LongInt;
  A: TInetSockAddr;
begin
  S := fpSocket(AF_INET, SOCK_STREAM, 0);
  FillChar(A, SizeOf(A), 0);
  A.sin_family := AF_INET;
  A.sin_port := htons(Port);
  A.sin_addr := StrToNetAddr('127.0.0.1');
  Result := fpConnect(S, @A, SizeOf(A)) = 0;
  CloseSocket(S);
end;

{ starts a server on a free port (or a Unix socket); its WHERE }
function Start(const Name, Extra: string; UnixSock: Boolean = False): string;
var
  Tok, Args, PidF: string;
  F: TextFile;
  I: LongInt;
  Db: TMvDatabase;
{$IFDEF WINDOWS}
  P: TProcess;
  A: string;
{$ENDIF}
begin
  Tok := Tmp + '/' + Name + '.token';
  AssignFile(F, Tok);
  Rewrite(F);
  Write(F, TOKEN);
  CloseFile(F);
{$IFDEF UNIX}
  fpChmod(Tok, &600);
{$ENDIF}                                         { Windows: Tmp is in the user's own temp folder }
  if UnixSock then
  begin
    Result := 'unix:' + Tmp + '/' + Name + '.sock';
    Args := '--host ' + Result;
  end
  else
  begin
    I := FreePort;
    Result := '127.0.0.1:' + IntToStr(I);
    Args := '--port ' + IntToStr(I) + ' --token-file ' + Tok;
  end;
  PidF := Tmp + '/' + Name + '.pid';
{$IFDEF WINDOWS}
  P := TProcess.Create(nil);
  P.Executable := Server;
  P.Parameters.Add(Tmp + '/' + Name);
  for A in (Args + ' ' + Extra).Split([' '], TStringSplitOptions.ExcludeEmpty) do P.Parameters.Add(A);
  P.Options := [poNoConsole, poUsePipes, poStderrToOutPut];  { it says little: the pipe never fills }
  P.Execute;
  SetLength(Procs, Length(Procs) + 1);
  Procs[High(Procs)] := P;
{$ELSE}
  Sh(Format('%s %s/%s %s %s > %s/%s.log 2>&1 & echo $! > %s', [Server, Tmp, Name, Args, Extra, Tmp, Name, PidF]));
  SetLength(Pids, Length(Pids) + 1);
  Pids[High(Pids)] := PidF;
{$ENDIF}
  { wait until it answers (a wrong token is an answer too) }
  Db := TMvDatabase.Create;
  for I := 1 to 100 do
  begin
    if Pos('--tls-cert', Extra) > 0 then
    begin
      if PortOpen(StrToInt(Copy(Result, Pos(':', Result) + 1, 10))) then Break;
    end
    else if Db.ConnectTo(Result, TOKEN, '', 300) = MV_OK then
    begin
      Db.Close;
      Break;
    end;
    Sleep(50);
  end;
  Db.Free;
end;

{$IFDEF WINDOWS}
procedure RemoveTree(const Dir: string);
var
  R: TSearchRec;
begin
  if FindFirst(Dir + '\*', faAnyFile, R) = 0 then
  begin
    repeat
      if (R.Name = '.') or (R.Name = '..') then Continue;
      if (R.Attr and faDirectory) <> 0 then RemoveTree(Dir + '\' + R.Name)
      else DeleteFile(Dir + '\' + R.Name);
    until FindNext(R) <> 0;
    FindClose(R);
  end;
  RemoveDir(Dir);
end;

procedure StopAll;
var
  I: LongInt;
begin
  for I := 0 to High(Procs) do
  begin
    Procs[I].Terminate(0);
    Procs[I].WaitOnExit;
    Procs[I].Free;
  end;
  Procs := nil;
  Sleep(300);
  RemoveTree(Tmp);
end;
{$ELSE}
procedure StopAll;
var
  I: LongInt;
begin
  for I := 0 to High(Pids) do Sh('kill $(cat ' + Pids[I] + ') 2>/dev/null');
  Sleep(300);
  Sh('rm -rf "' + Tmp + '"');
end;
{$ENDIF}

function KeepCity1(const Id, Rec: string; Ctx: Pointer): Boolean;
begin
  Result := Extract(Rec, 2) = 'City1';
end;

procedure Tests;
var
  Db, Db2, Td, Ud: TMvDatabase;
  Where, R, Rec1, Stamp, Ids, Missing, Text, Big, Info, Crt, Key, Tw, Uw, Id1, Id2, Ch: string;
  Rows, Recs, Fl: TStringArray;
  N, I, St, Ps: LongInt;
  Many, ManyIds: array of string;
  Rr: TMvRecord;
  Sl: TSelectList;
begin
  { ---------------------------------------------------------------- no server needed }
  Eq(ShowMarks(Replace('a', 2, -1, 0, 'x')), 'a^x', 'Replace -1');
  OConv('21530', 'D4/', R); Eq(R, '12/11/2026', 'OConv D4/');
  IConv('1,234.567', 'MD2', R); Eq(R, '123457', 'IConv MD2');
  OConv('1234567', 'MD2,$', R); Eq(R, '$12,345.67', 'OConv MD2,$');
  IConv('999999999999999999', 'MD0', R); Eq(R, '999999999999999999', '18 digits kept exactly');
  OConv('99999999999999999', 'MTS', R); Eq(R, '09:46:39', 'a long time mod 86400');
  EqN(OConv('9999999999999999999', 'D', R), MV_BAD_CONVERSION, 'a 19-digit day is refused');
  OConv('Zürich', 'MCU', R); Eq(R, 'ZüRICH', 'MCU on ASCII only');
  Eq(PadText('日本語', 2), '日本', 'PadText counts characters');
  Eq(Columns('ab' + FM + '7', '4,-3'), 'ab     7', 'Columns');
  Check(ParseCsv(#$EF#$BB#$BF'a,"b,""c"""'#13#10'"x'#10'y",'#10, Rows), 'ParseCsv');
  EqN(Length(Rows), 2, 'ParseCsv rows');
  Eq(Rows[0], 'a' + IM + 'b,"c"', 'ParseCsv quoted cell');
  Eq(Rows[1], 'x'#10'y' + IM, 'ParseCsv a newline in a cell, an empty last cell');
  Check(not ParseCsv('"open', Rows), 'ParseCsv: an unclosed quote');
  Eq(CsvLine('a' + FM + 'b,c' + FM + 'say "hi"'), 'a,"b,c","say ""hi"""', 'CsvLine');
  Eq(RecordToJson('7', 'Ann' + FM + FM + '1' + VM + '2' + SVM + '3', 'NAME'),
     '{"_id":"7","NAME":"Ann","3":["1",["2","3"]]}', 'RecordToJson');
  Eq(JsonString('a"b\'#10#1), '"a\"b\\\n\u0001"', 'JsonString');
  Check(IsValidName('CUSTOMERS') and not IsValidName('9X') and not IsValidName('a b'), 'IsValidName');
  Check(IsValidUtf8('Zoë') and not IsValidUtf8(#$C3), 'IsValidUtf8');
  Check(IsValidConversion('D4/') and not IsValidConversion('Q'), 'IsValidConversion');
  Rr := MvRecord('x');
  Rr.Append(2, 'A'); Rr.Append(2, 'B'); Rr.SetSV(3, 1, 2, 's');
  Eq(ShowMarks(Rr.Text), 'x^A]B^\s', 'TMvRecord');
  EqN(Rr.Values(2), 2, 'TMvRecord.Values');
  EqN(Rr.Find(2, 'B'), 2, 'TMvRecord.Find');
  R := 'x';
  AssocAppend(R, '2,3', 'A' + FM + 'B');
  AssocAppend(R, '2,3', 'C' + FM + 'D');
  Eq(ShowMarks(R), 'x^A]C^B]D', 'AssocAppend');
  EqN(AssocFind(R, 2, 'C'), 2, 'AssocFind');
  AssocRemove(R, '2,3', 1);
  Eq(ShowMarks(R), 'x^C^D', 'AssocRemove');
  Check(Locate('b', 'a' + FM + 'b', 0, 0, Ps) and (Ps = 2), 'Locate');
  Eq(StatusName(MV_LOCKED), 'MV_LOCKED', 'StatusName');
  Eq(StatusText(MV_NOT_FOUND), 'not found', 'StatusText');
  Eq(StatusText(MV_USER + 3), 'extension status 1003', 'StatusText of an extension status');

  { ---------------------------------------------------------------- TCP }
  Where := Start('db', '');
  Db := TMvDatabase.Create;
  Db2 := TMvDatabase.Create;
  EqN(Db.ConnectTo(Where, TOKEN), MV_OK, 'ConnectTo ' + Db.LastError);
  Eq(Db.ServerVersion, '0.3.0.1', 'ServerVersion');
  EqN(Db.CreateFile('C'), MV_OK, 'CreateFile');
  EqN(Db.CreateFile('C'), MV_FILE_EXISTS, 'CreateFile twice');
  EqN(Db.Write('C', '1', 'Ann Lee' + FM + 'Paris' + VM + 'Lyon'), MV_OK, 'Write');
  Db.Read('C', '1', R);
  Eq(R, 'Ann Lee' + FM + 'Paris' + VM + 'Lyon', 'Read');
  EqN(Db.Read('C', 'nope', R), MV_NOT_FOUND, 'Read a missing record');
  Check(Pos('no record', Db.LastError) > 0, 'LastError says so: ' + Db.LastError);
  EqN(Db.LastStatus, MV_NOT_FOUND, 'LastStatus');
  EqN(Db.Exists('C', '1'), MV_OK, 'Exists');
  EqN(Db.Exists('C', '2'), MV_NOT_FOUND, 'Exists not');
  Db.ReadV('C', '1', 2, R);
  Eq(R, 'Paris' + VM + 'Lyon', 'ReadV');
  EqN(Db.WriteV('C', '1', 3, 'x'), MV_OK, 'WriteV');
  Db.Write('C', 'u', 'Zoë 日本');
  Db.Read('C', 'u', R);
  Eq(R, 'Zoë 日本', 'UTF-8');
  Big := '';
  for I := 1 to 200000 do Big := Big + '0123456789';
  EqN(Db.Write('C', 'big', Big), MV_OK, 'Write 2 MB');
  Db.Read('C', 'big', R);
  Check(R = Big, 'Read 2 MB');
  SetLength(Many, 1200);
  SetLength(ManyIds, 1200);
  for I := 0 to 1199 do
  begin
    ManyIds[I] := 'M' + IntToStr(I + 1);
    Many[I] := 'rec ' + IntToStr(I + 1);
  end;
  EqN(Db.WriteMany('C', Join(ManyIds), Many), MV_OK, 'WriteMany');
  St := Db.ReadMany('C', 'M1' + FM + 'missing' + FM + 'M1200', Recs, Missing);
  Check((Length(Recs) = 3) and (Recs[0] = 'rec 1') and (Recs[2] = 'rec 1200') and (Missing = 'missing'),
        'ReadMany, with the missing ids');
  Db.Count('C', N);
  EqN(N, 1203, 'Count');
  Db.SelectAll('C', Ids);
  EqN(DCount(Ids, FM), 1203, 'SelectAll');
  Db.SelectPage('C', '', 500, Ids);
  EqN(DCount(Ids, FM), 500, 'SelectPage');
  Sl.SelectAll(Db, 'C');
  N := 0;
  while Sl.ReadNext(R) do Inc(N);
  EqN(N, 1203, 'TSelectList');
  Db.NextId('C', Id1);
  Db.NextId('C', Id2);
  EqN(StrToInt(Id2), StrToInt(Id1) + 1, 'NextId');
  EqN(Db.DeleteRecord('C', 'big'), MV_OK, 'DeleteRecord');
  Db.ReadArray('C', '1', Fl);
  EqN(Length(Fl), 3, 'ReadArray');
  EqN(Db.WriteArray('C', 'arr', ['a', 'b']), MV_OK, 'WriteArray');
  Db.Read('C', 'arr', R);
  Eq(R, 'a' + FM + 'b', 'WriteArray stored');

  { locks between sessions }
  EqN(Db2.ConnectTo(Where, TOKEN), MV_OK, 'a second session');
  EqN(Db.ReadU('C', '1', R), MV_OK, 'ReadU');
  EqN(Db2.ReadU('C', '1', R, 200), MV_LOCKED, 'ReadU waits, then MV_LOCKED');
  EqN(Db.Write('C', '1', 'new'), MV_OK, 'Write releases the lock');
  EqN(Db2.ReadU('C', '1', R, 1000), MV_OK, 'ReadU after the release');
  Eq(R, 'new', 'and reads it');
  EqN(Db2.Unlock('C', '1'), MV_OK, 'Unlock');
  EqN(Db.ReadU('C', 'fresh', R), MV_NOT_FOUND, 'ReadU of a new record: MV_NOT_FOUND, locked');
  EqN(Db2.ReadU('C', 'fresh', R, 50), MV_LOCKED, 'and it is locked');
  EqN(Db.Write('C', 'fresh', 'made'), MV_OK, 'Write it');
  EqN(Db.LockShared('C', '1'), MV_OK, 'LockShared');
  EqN(Db2.LockShared('C', '1'), MV_OK, 'two shared locks');
  EqN(Db.UnlockAll, MV_OK, 'UnlockAll');
  EqN(Db2.UnlockAll, MV_OK, 'UnlockAll 2');

  { stamps }
  Db.ReadStamp('C', '1', Rec1, Stamp);
  Db2.Write('C', '1', 'changed');
  EqN(Db.WriteIf('C', '1', Rec1 + '!', Stamp), MV_CHANGED, 'WriteIf after a change');

  { transactions }
  EqN(Db.BeginTransaction, MV_OK, 'BeginTransaction');
  Check(Db.InTransaction, 'InTransaction');
  Db.Write('C', 'T1', 'a');
  Db.Write('C', 'T2', 'b');
  EqN(Db2.Exists('C', 'T2'), MV_NOT_FOUND, 'not seen before Commit');
  EqN(Db.Commit, MV_OK, 'Commit');
  EqN(Db2.Exists('C', 'T2'), MV_OK, 'seen after');
  Db.BeginTransaction;
  Db.Write('C', 'T3', 'c');
  EqN(Db.Rollback, MV_OK, 'Rollback');
  EqN(Db.Exists('C', 'T3'), MV_NOT_FOUND, 'rolled back');
  Check(not Db.InTransaction, 'no transaction left open');

  { indexes and the dictionary }
  Db.CreateFile('P');
  for I := 1 to 30 do
    Db.Write('P', IntToStr(I), 'Name ' + IntToStr(I) + FM + 'City' + IntToStr(I mod 3) + FM + IntToStr(18000 + I));
  EqN(Db.CreateIndex('P', 2), MV_OK, 'CreateIndex');
  EqN(Db.CreateIndex('P', 3, 'N'), MV_OK, 'CreateIndex N');
  Db.Find('P', 2, 'City1', Ids);
  EqN(DCount(Ids, FM), 10, 'Find');
  EqN(Db.Find('P', 2, 'Nowhere', Ids), MV_NOT_FOUND, 'Find nothing');
  Db.FindRange('P', 3, '18005', '18009', Ids);
  EqN(DCount(Ids, FM), 5, 'FindRange');
  Db.FindPrefix('P', 2, 'City', Ids);
  EqN(DCount(Ids, FM), 30, 'FindPrefix');
  EqN(Db.CountFind('P', 2, 'City1', N), MV_OK, 'CountFind');
  EqN(N, 10, 'CountFind''s count');
  Db.CountRange('P', 3, '18005', '18009', N);
  EqN(N, 5, 'CountRange');
  Db.CountPrefix('P', 2, 'City', N);
  EqN(N, 30, 'CountPrefix');
  EqN(Db.CountFind('P', 2, 'Nowhere', N), MV_OK, 'CountFind of nothing: MV_OK');
  EqN(N, 0, 'and 0');
  EqN(Db.CountFind('P', 1, 'x', N), MV_NO_INDEX, 'CountFind with no index');
  Db.IndexConversion('P', 3, R);
  Eq(R, 'N', 'IndexConversion');
  Db.SelectAll('P', Ids);
  EqN(SortIds(Db, 'P', Ids, 3, True, True), MV_OK, 'SortIds');
  Eq(Part(Ids, FM, 1), '30', 'SortIds numeric, descending');
  FilterIds(Db, 'P', Ids, @KeepCity1);
  EqN(DCount(Ids, FM), 10, 'FilterIds');
  EqN(Db.DefineField('P', 'NAME', 1, '', '', 'the name'), MV_OK, 'DefineField');
  EqN(Db.DefineField('P', 'BORN', 3, 'D4/', 'D4/'), MV_OK, 'DefineField BORN');
  Db.ReadNamed('P', '5', 'BORN', R);
  Eq(R, '04/17/2017', 'ReadNamed through the conversion');
  EqN(Db.WriteNamed('P', '5', 'BORN', '12/11/2026'), MV_OK, 'WriteNamed');
  Db.ReadV('P', '5', 3, R);
  Eq(R, '21530', 'stored converted');
  EqN(Db.WriteNamed('P', '5', 'BORN', '13/45/2026'), MV_BAD_CONVERSION, 'WriteNamed refuses a bad date');
  Db.CacheDictionary(True);
  Db.FindNamed('P', 'born', '12/11/2026', Ids);
  Eq(Ids, '5', 'FindNamed (cached dictionary, any case)');
  Db.CacheDictionary(False);
  EqN(Db.FieldNo('P', 'NAME'), 1, 'FieldNo');
  EqN(Db.ExportDictionary('P', Text), MV_OK, 'ExportDictionary');
  Db.CreateFile('P2');
  EqN(Db.ImportDictionary('P2', Text), MV_OK, 'ImportDictionary');
  Db.ExportDictionary('P2', R);
  Eq(R, Text, 'the copy is the same');
  EqN(Db.ImportDictionary('P2', 'OK'#9'1'#10'bad!'#9'2'#10), MV_BAD_NAME, 'ImportDictionary: a bad line');
  Check(Pos('line 2', Db.LastError) > 0, 'names the line');
  Db.ListFields('P2', R);
  EqN(DCount(R, FM), 2, 'and changes nothing');
  EqN(Db.RenameField('P2', 'NAME', 'FULLNAME'), MV_OK, 'RenameField');
  EqN(Db.FieldNo('P2', 'FULLNAME'), 1, 'renamed');
  EqN(Db.CheckRecord('P', 'x' + FM + FM + 'bad' + VM + '21530', R), MV_BAD_CONVERSION, 'CheckRecord');
  EqN(DCount(R, FM), 1, 'one problem');

  { watching }
  EqN(Db2.Watch('C'), MV_OK, 'Watch');
  Db.Write('C', 'W', 'w');
  EqN(Db2.WaitChange(2000, Ch), MV_OK, 'WaitChange');
  Eq(Ch, 'C' + VM + 'W' + VM + 'W', 'the change');
  Db2.WaitChange(100, Ch);
  Eq(Ch, '', 'nothing more');

  EqN(Db.CallExtension('NO.SUCH', 'x', R), MV_NO_EXTENSION, 'an unknown extension');
  EqN(Db.Stats(Info), MV_OK, 'Stats');
  Check(Pos(FM, Info) > 0, 'Stats gives a record');
  EqN(Db.Ping, MV_OK, 'Ping');

  { reconnect, a wrong token, closed }
  EqN(Db.Reconnect, MV_OK, 'Reconnect');
  Db.Read('C', 'T1', R);
  Eq(R, 'a', 'after Reconnect');
  Td := TMvDatabase.Create;
  EqN(Td.ConnectTo(Where, 'wrong'), MV_DENIED, 'a wrong token');
  EqN(Td.ConnectTo('127.0.0.1:1', TOKEN), MV_NETWORK, 'nothing listening');
  EqN(Td.ConnectTo('nonsense'), MV_BAD_ARGUMENT, 'a bad WHERE');
  EqN(Td.ConnectTo('localhost:' + Copy(Where, Pos(':', Where) + 1, 10), TOKEN), MV_OK, 'a host name: localhost');
  Td.Free;
  Db.Close;
  EqN(Db.Read('C', '1', R), MV_NOT_OPEN, 'closed');
  Db2.Close;
  Db.Free;
  Db2.Free;

  { ---------------------------------------------------------------- a Unix socket }
{$IFDEF WINDOWS}
  { none on Windows: refused, and says so }
  Uw := 'unix:' + Tmp + '/udb.sock';
  Ud := TMvDatabase.Create;
  EqN(Ud.ConnectTo(Uw), MV_NETWORK, 'a Unix socket is refused on Windows');
  Check(Pos('not available on Windows', Ud.LastError) > 0, 'and says why: ' + Ud.LastError);
  Ud.Free;
{$ELSE}
  Uw := Start('udb', '', True);
  Ud := TMvDatabase.Create;
  EqN(Ud.ConnectTo(Uw), MV_OK, 'a Unix socket, no token: ' + Ud.LastError);
  Ud.CreateFile('U');
  Ud.Write('U', '1', 'u');
  Ud.Read('U', '1', R);
  Eq(R, 'u', 'Unix socket: write and read');
  Ud.Free;
{$ENDIF}

  { ---------------------------------------------------------------- TLS }
{$IFDEF WINDOWS}
  { openssl.exe to make the certificate, and OpenSSL's DLLs beside the server to serve it }
  if (OnPath('openssl.exe') <> '') and FileExists(ExtractFilePath(Server) + 'libssl-3-x64.dll') then
  begin
    Crt := Tmp + '/srv.crt';
    Key := Tmp + '/srv.key';
    Run(OnPath('openssl.exe'), ['req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
        '-keyout', Key, '-out', Crt, '-days', '2', '-subj', '/CN=pascal-test',
        '-addext', 'subjectAltName=IP:127.0.0.1,DNS:localhost']);
{$ELSE}
  if Sh('command -v openssl >/dev/null 2>&1') then
  begin
    Crt := Tmp + '/srv.crt';
    Key := Tmp + '/srv.key';
    Sh(Format('openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout %s -out %s ' +
              '-days 2 -subj /CN=pascal-test -addext subjectAltName=IP:127.0.0.1,DNS:localhost >/dev/null 2>&1 ' +
              '&& chmod 600 %s', [Key, Crt, Key]));
{$ENDIF}
    Tw := Start('tdb', '--tls-cert ' + Crt + ' --tls-key ' + Key);
    Td := TMvDatabase.Create;
    EqN(Td.ConnectTo('tls:' + Tw, TOKEN, Crt), MV_OK, 'TLS: ' + Td.LastError);
    Td.CreateFile('T');
    Td.Write('T', '1', 'secret');
    Td.Read('T', '1', R);
    Eq(R, 'secret', 'TLS: write and read');
    EqN(Td.Reconnect, MV_OK, 'TLS: Reconnect');
    Td.Read('T', '1', R);
    Eq(R, 'secret', 'TLS: after Reconnect');
    Td.Free;
    Td := TMvDatabase.Create;
    EqN(Td.ConnectTo('tls:localhost:' + Copy(Tw, Pos(':', Tw) + 1, 10), TOKEN, Crt), MV_OK, 'TLS by the name localhost');
    Td.Free;
    Td := TMvDatabase.Create;
    EqN(Td.ConnectTo('tls:' + Tw, TOKEN), MV_NETWORK, 'TLS: an untrusted certificate is refused');
    Td.Free;
    Td := TMvDatabase.Create;
    Td.UseTls(Crt, 'db.example.com');
    EqN(Td.ConnectTo(Tw, TOKEN), MV_NETWORK, 'TLS: the wrong name is refused');
    Check(Pos('not trusted', Td.LastError) > 0, 'and says why: ' + Td.LastError);
    Td.Free;
    Td := TMvDatabase.Create;
    Check(Td.ConnectTo(Tw, TOKEN, '', 3000) <> MV_OK, 'no TLS to a TLS server: refused');
    Td.Free;
  end
  else
    WriteLn('(TLS tests skipped: no openssl' {$IFDEF WINDOWS} + '.exe, or no OpenSSL DLLs beside the server' {$ENDIF} + ')');
end;

begin
  Server := FindServer;
  Tmp := GetTempDir(False) + 'mvmini-pascal-test-' + IntToStr({$IFDEF UNIX}fpGetPid{$ELSE}GetProcessID{$ENDIF});
  ForceDirectories(Tmp);
  try
    Tests;
  except
    on E: Exception do
    begin
      WriteLn('ERROR: ', E.ClassName, ': ', E.Message);
      Inc(Failed);
    end;
  end;
  StopAll;
  WriteLn(Format('Free Pascal %s: %d passed, %d failed', [{$I %FPCVERSION%}, Passed, Failed]));
  if Failed > 0 then Halt(1);
end.
