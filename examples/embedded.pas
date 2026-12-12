{ embedded -- MV Mini used like SQLite: this program owns the database folder, and no server
  runs.  It makes ./example-data the first time, and adds a contact every time.

      ./embedded }
program embedded;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, MvMini, MvEmbedded, MvArgs;

var
  Db: TMvEmbeddedDb;
  Id, Rec, Born, Ids, Shown: string;
  I: LongInt;
begin
  CheckArgs('embedded', 0);
  Db := TMvEmbeddedDb.Create;
  if Db.Open('./example-data') <> MV_OK then
  begin
    WriteLn('open: ', Db.LastError);
    Halt(1);
  end;

  { a file, a dictionary (optional), an index on a multivalued field }
  Db.CreateFile('CONTACTS');                       { MV_FILE_EXISTS the second time: fine }
  Db.DefineField('CONTACTS', 'NAME', 1, '', '', 'Full name');
  Db.DefineField('CONTACTS', 'CITY', 2, 'MCU');
  Db.DefineField('CONTACTS', 'PHONES', 3, '', '', 'Phone numbers, multivalued');
  Db.DefineField('CONTACTS', 'BORN', 4, 'D4/', 'D4/');
  Db.CreateIndex('CONTACTS', 3);

  Db.NextId('CONTACTS', Id);
  Db.Write('CONTACTS', Id, 'Zoë Müller' + FM + 'Zürich' + FM + '555-0101' + VM + '555-0102');
  Db.WriteNamed('CONTACTS', Id, 'BORN', '12/10/1815');

  { read it back, by number and by name }
  Db.Read('CONTACTS', Id, Rec);
  WriteLn('record ', Id, ': ', Extract(Rec, 1), ', phones: ', DCount(Extract(Rec, 3), VM));
  Db.ReadNamed('CONTACTS', Id, 'BORN', Born);
  WriteLn('born: ', Born, '  (stored as day ', Extract(Rec, 4), ')');

  { find by any one of the values of a multivalued field }
  if Db.Find('CONTACTS', 3, '555-0102', Ids) = MV_OK then
  begin
    { a list is a dynamic array, FM between the ids }
    Shown := '';
    for I := 1 to DCount(Ids, FM) do
    begin
      if I > 1 then Shown := Shown + ', ';
      Shown := Shown + Part(Ids, FM, I);
    end;
    WriteLn('555-0102 belongs to: ', Shown);
  end;

  { update under a lock }
  if Db.ReadU('CONTACTS', Id, Rec) = MV_OK then
  begin
    Rec := Replace(Rec, 3, -1, 0, '555-0103');      { append a phone number }
    Db.Write('CONTACTS', Id, Rec);                  { Write releases the lock }
  end;

  Db.Close;
  Db.Free;
end.
