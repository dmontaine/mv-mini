{ custom-server -- mvmini-server with extension modules built in.

      custom-server FOLDER [PORT]          token from $MVMINI_TOKEN; loopback only
      custom-server FOLDER unix:/PATH      a Unix socket instead

  Each extension module registers its commands; then Serve runs the service as usual.
  Clients call them with Db.CallExtension('ORDERS.POST', Args, Result_). }
program custom_server;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads, cmem,{$ENDIF}      { cmem: see mvmini_server.pas }
  SysUtils, MvMini, MvServe, ExtUtil, Orders, Accounts, Search, BookKeys;

var
  Host, Token, ErrMsg: string;
  Port, St: LongInt;
begin
  if ParamStr(1) = '' then
  begin
    WriteLn('usage: custom-server FOLDER [PORT]');
    Halt(2);
  end;
  Orders.Register;
  Accounts.Register;
  Search.Register;
  BookKeys.Register;
  { (more modules: Theirs.Register ...) }

  Host := '127.0.0.1';
  Port := 7171;
  if LowerCase(Copy(ParamStr(2), 1, 5)) = 'unix:' then
    Host := ParamStr(2)
  else if ParamStr(2) <> '' then
    Port := ValInt(ParamStr(2));
  Token := TrimSpaces(GetEnvironmentVariable('MVMINI_TOKEN'));      { trimmed of spaces only }
  if (Token = '') and (Copy(Host, 1, 5) <> 'unix:') then
  begin
    WriteLn('custom-server: set MVMINI_TOKEN (TCP needs a token), or serve on unix:PATH');
    Halt(1);
  end;
  ErrMsg := '';
  ServeGroupCommit := True;                { synced writes of many sessions share their flushes }
  St := Serve(ParamStr(1), Host, Port, Token, True, ErrMsg);
  if St <> MV_OK then
  begin
    WriteLn('custom-server: ', StatusText(St), ': ', ErrMsg);
    Halt(1);
  end;
end.
