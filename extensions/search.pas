{ search -- an example MV Mini extension: finds records by text anywhere in some fields,
  without an index, on the server -- so the records never cross the network.

    SEARCH.CONTAINS   args: file FM text FM fields (commas between; "" every field)
                            FM most ids to return (0 or "": all)
                      result: the ids, FM between them, in SelectAll's order
    SEARCH.COUNT      the same args; result: how many records match

  The text is matched in any case (ASCII letters) against every value and subvalue.  The
  status is MV_OK, with an empty result when nothing matches. }
unit Search;

{$mode objfpc}{$H+}

interface

uses SysUtils, MvMini, MvExt, ExtUtil;

function Contains(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
function CountMatches(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
procedure Register;

implementation

function Matches(const Rec, Want, Fields: string): Boolean;
var
  I, F: LongInt;
begin
  if Fields = '' then Exit(Pos(Want, UpperCase(Rec)) > 0);
  for I := 1 to DCount(Fields, ',') do
  begin
    F := ValInt(Part(Fields, ',', I));
    if (F > 0) and (Pos(Want, UpperCase(Extract(Rec, F))) > 0) then Exit(True);
  end;
  Result := False;
end;

function Scan(Db: TMvDatabase; const Args: string; var Ids: string; var Found: LongInt; var Msg: string): LongInt;
var
  AFile, Want, Fields, After, Page, Missing: string;
  Most, St, I: LongInt;
  Recs: TStringArray;
begin
  AFile := Extract(Args, 1);
  Want := UpperCase(Extract(Args, 2));
  Fields := Extract(Args, 3);
  Most := ValInt(Extract(Args, 4));
  Ids := '';
  Found := 0;
  if (AFile = '') or (Want = '') then
  begin
    Msg := 'SEARCH takes a file and some text';
    Exit(MV_BAD_ARGUMENT);
  end;
  After := '';
  repeat
    St := Db.SelectPage(AFile, After, 500, Page);
    if St <> MV_OK then
    begin
      Msg := Db.LastError;
      Exit(St);
    end;
    if Page = '' then Break;
    St := Db.ReadMany(AFile, Page, Recs, Missing);
    if (St <> MV_OK) and (St <> MV_NOT_FOUND) then
    begin
      Msg := Db.LastError;
      Exit(St);
    end;
    for I := 0 to High(Recs) do
      if Matches(Recs[I], Want, Fields) then
      begin
        Inc(Found);
        if Found > 1 then Ids := Ids + FM;
        Ids := Ids + Part(Page, FM, I + 1);
        if (Most > 0) and (Found >= Most) then Exit(MV_OK);
      end;
    After := Part(Page, FM, DCount(Page, FM));
  until False;
  Result := MV_OK;
end;

function Contains(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
var
  N: LongInt;
begin
  Result := Scan(Db, Args, Result_, N, Msg);
end;

function CountMatches(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
var
  N: LongInt;
  Ids: string;
begin
  Result := Scan(Db, Args, Ids, N, Msg);
  Result_ := IntToStr(N);
end;

procedure Register;
begin
  RegisterExtension('SEARCH.CONTAINS', @Contains);
  RegisterExtension('SEARCH.COUNT', @CountMatches);
end;

end.
