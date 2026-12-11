{ bookkeys -- an example write hook, for the library program's BOOKS file.

    * a book must have a title (field 1): a write without one is refused (MV_REFUSED)
    * field 8 is kept as the authors (field 2) in upper case, so an index on field 8 finds
      an author in any case -- the program no longer has to fill it in itself

  A hook runs inside the engine on every write of its file, from every session.  So the rule
  holds whoever writes: a client cannot forget it.  A hook must be quick and must not call a
  database. }
unit BookKeys;

{$mode objfpc}{$H+}

interface

uses SysUtils, MvMini, MvEngine, ExtUtil;

function BeforeBook(const AFile, Id, OldRec: string; var NewRec: string; Deleting: Boolean;
                    var Msg: string): LongInt;
procedure Register;

implementation

function BeforeBook(const AFile, Id, OldRec: string; var NewRec: string; Deleting: Boolean;
                    var Msg: string): LongInt;
begin
  if Deleting then Exit(MV_OK);
  if TrimSpaces(Extract(NewRec, 1)) = '' then
  begin
    Msg := 'book ' + Id + ' has no title';
    Exit(MV_REFUSED);
  end;
  NewRec := Replace(NewRec, 8, 0, 0, UpperCase(Extract(NewRec, 2)));
  Result := MV_OK;
end;

procedure Register;
begin
  RegisterHook('BOOKS', @BeforeBook, nil);
end;

end.
