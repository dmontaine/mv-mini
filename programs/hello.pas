{ hello -- the smallest MV Mini program: open a database, write records, read them back.

    hello [WHERE]        default $MVMINI_WHERE, else ./hello-data

  WHERE is a database folder (opened in this program) or a server: HOST:PORT, tls:HOST:PORT
  or unix:/PATH (token from $MVMINI_TOKEN, TLS roots from $MVMINI_TLS_CA). }
program hello;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, MvMini, MvEmbedded, MvArgs;

var
  Db: TMvDatabase;
  Where, Ids, Rec: string;
  I: LongInt;
begin
  CheckArgs('hello [WHERE]', 1);
  Where := DefaultWhere(ParamStr(1), './hello-data');
  if OpenWhereEnv(Where, Db) <> MV_OK then
  begin
    WriteLn(StdErr, 'cannot open ', Where, ': ', Db.LastError);
    Halt(1);
  end;
  Db.CreateFile('GREETINGS');               { MV_FILE_EXISTS after the first run: fine }

  { a record: field 1 a language, field 2 its greetings (multivalued) }
  Db.Write('GREETINGS', 'fr', 'French' + FM + 'Bonjour' + VM + 'Salut' + VM + 'Coucou');
  Db.Write('GREETINGS', 'ja', 'Japanese' + FM + 'こんにちは');
  Db.Write('GREETINGS', 'de', 'German' + FM + 'Grüß Gott' + VM + 'Hallo');

  Db.SelectAll('GREETINGS', Ids);
  for I := 1 to DCount(Ids, FM) do
    if Db.Read('GREETINGS', Part(Ids, FM, I), Rec) = MV_OK then
      WriteLn(Extract(Rec, 1), ': ', Join(SplitMarks(Extract(Rec, 2), VM), ', '));
  Db.Free;
end.
