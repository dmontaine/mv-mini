{ counter -- adds 1 to a shared counter N times through mvmini-server, under a record lock.
  Run several at once, written in any of the client languages: no increment is lost, because
  each one locks the record first.

    counter [N] [WHERE]      defaults 100 and $MVMINI_WHERE or 127.0.0.1:7171

  WHERE is a server (HOST:PORT, tls:HOST:PORT or unix:/PATH) or a database folder; a folder
  is opened by this program alone, so to share the counter, run them against a server. }
program counter;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, MvMini, MvEmbedded, MvArgs;

const
  USAGE = 'counter [N] [WHERE]';

var
  Db: TMvDatabase;
  N, I, Last, St: LongInt;
  Rec: string;
begin
  CheckArgs(USAGE, 2);
  N := 100;
  if ParamCount >= 1 then N := ArgInt(USAGE, 'N', ParamStr(1), 0, 1000000000);
  if OpenWhereEnv(ParamStr(2), Db) <> MV_OK then
  begin
    WriteLn(StdErr, 'connect: ', Db.LastError);
    Halt(1);
  end;
  Db.CreateFile('COUNTERS');
  Last := 0;
  for I := 1 to N do
  begin
    St := Db.ReadU('COUNTERS', 'HITS', Rec, 5000);            { wait up to 5 s for the lock }
    if (St <> MV_OK) and (St <> MV_NOT_FOUND) then             { not found: the first, locked }
    begin
      WriteLn(StdErr, 'counter: ', Db.LastError);
      Halt(1);
    end;
    Last := StrToIntDef(Extract(Rec, 1), 0) + 1;
    if Db.Write('COUNTERS', 'HITS', IntToStr(Last)) <> MV_OK then    { releases the lock }
    begin
      WriteLn(StdErr, 'counter: ', Db.LastError);
      Halt(1);
    end;
  end;
  WriteLn('added ', N, '; the counter is now ', Last);
  Db.Free;
end.
