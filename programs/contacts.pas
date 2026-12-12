{ contacts -- a dictionary, named fields with conversions, an index on a multivalued field,
  and an update under a lock (the embedded example, on any WHERE).

    contacts [WHERE]        default $MVMINI_WHERE or 127.0.0.1:7171

  WHERE is a server (HOST:PORT, tls:HOST:PORT or unix:/PATH) or a database folder. }
program contacts;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, MvMini, MvEmbedded, MvArgs;

var
  Db: TMvDatabase;
  Id, Rec, Born, Ids: string;

{ a call whose 'already there' answer is fine (the second run) }
procedure Quietly(St: LongInt);
begin
  if (St <> MV_OK) and (St <> MV_FILE_EXISTS) and (St <> MV_INDEX_EXISTS) then
  begin
    WriteLn(StdErr, Db.LastError);
    Halt(1);
  end;
end;

begin
  CheckArgs('contacts [WHERE]', 1);
  if OpenWhereEnv(ParamStr(1), Db) <> MV_OK then
  begin
    WriteLn(StdErr, 'connect: ', Db.LastError);
    Halt(1);
  end;

  { a file, a dictionary (optional), an index on a multivalued field }
  Quietly(Db.CreateFile('CONTACTS'));
  Quietly(Db.DefineField('CONTACTS', 'NAME', 1, '', '', 'Full name'));
  Quietly(Db.DefineField('CONTACTS', 'CITY', 2, 'MCU'));
  Quietly(Db.DefineField('CONTACTS', 'PHONES', 3, '', '', 'Phone numbers, multivalued'));
  Quietly(Db.DefineField('CONTACTS', 'BORN', 4, 'D4/', 'D4/'));
  Quietly(Db.CreateIndex('CONTACTS', 3));

  Quietly(Db.NextId('CONTACTS', Id));
  Quietly(Db.Write('CONTACTS', Id, 'Zoë Müller' + FM + 'Zürich' + FM + '555-0101' + VM + '555-0102'));
  Quietly(Db.WriteNamed('CONTACTS', Id, 'BORN', '12/10/1815'));

  { read it back, by number and by name }
  Quietly(Db.Read('CONTACTS', Id, Rec));
  WriteLn('record ', Id, ': ', Extract(Rec, 1), ', phones: ', DCount(Extract(Rec, 3), VM));
  Quietly(Db.ReadNamed('CONTACTS', Id, 'BORN', Born));
  WriteLn('born: ', Born, '  (stored as day ', Extract(Rec, 4), ')');

  { find by any one of the values of a multivalued field }
  Quietly(Db.Find('CONTACTS', 3, '555-0102', Ids));
  WriteLn('555-0102 belongs to: ', Join(SplitMarks(Ids, FM), ', '));

  { update under a lock }
  Quietly(Db.ReadU('CONTACTS', Id, Rec));
  Quietly(Db.Write('CONTACTS', Id, Replace(Rec, 3, -1, 0, '555-0103')));   { Write releases the lock }
  Db.Free;
end.
