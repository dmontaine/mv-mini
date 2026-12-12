{ example-client -- MV Mini used like PostgreSQL or MySQL, from Free Pascal: through
  mvmini-server.

    mvmini-server ./served-data &                   (prints where its token is)
    MVMINI_TOKEN=$(cat served-data/server.token) ./example-client [WHERE]

  WHERE defaults to $MVMINI_WHERE, then 127.0.0.1:7171.  A database folder works too: the
  program then opens it itself, with no server. }
program example_client;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, MvMini, MvEmbedded, MvArgs;

var
  Db: TMvDatabase;
  Rec: string;
  St, Qty: LongInt;
begin
  CheckArgs('example-client [WHERE]', 1);
  if OpenWhereEnv(ParamStr(1), Db) <> MV_OK then
  begin
    WriteLn(StdErr, 'connect: ', Db.LastError);
    Halt(1);
  end;
  Db.CreateFile('STOCK');
  { wait up to 2 seconds if another program has the record locked }
  St := Db.ReadU('STOCK', 'WIDGET', Rec, 2000);
  if (St = MV_OK) or (St = MV_NOT_FOUND) then
  begin
    Qty := StrToIntDef(Extract(Rec, 1), 0) + 1;
    St := Db.Write('STOCK', 'WIDGET', Replace(Rec, 1, 0, 0, IntToStr(Qty)));
  end;
  if St = MV_OK then WriteLn('widgets in stock: ', Qty)
  else if St = MV_LOCKED then WriteLn('someone else is updating WIDGET: ', Db.LastError)
  else WriteLn('error: ', Db.LastError);
  Db.Free;
end.
