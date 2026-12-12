{ dump -- prints every record of a file, field by field, marks shown as ] and \.

    dump WHERE FILE       WHERE: a database folder (opened in this program), or a server:
                          HOST:PORT, tls:HOST:PORT or unix:/PATH (token from $MVMINI_TOKEN,
                          TLS roots from $MVMINI_TLS_CA)

  With a dictionary, each field is labelled with its name and shown through its output
  conversion. }
program dump;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, MvMini, MvEmbedded, MvArgs;

var
  Db: TMvDatabase;
  AFile, Ids, Chunk, Missing, Names, Fields, OConvs, IConvs, Descs, Shown, Lbl, Cv, Id: string;
  Labels, Convs, Recs: TStringArray;
  N, Total, Page, I, F, K, Fn, P: LongInt;

procedure Fail;
begin
  WriteLn(StdErr, Db.LastError);
  Halt(1);
end;

begin
  CheckArgs('dump WHERE FILE', 2);
  if ParamCount < 2 then BadArgs('dump WHERE FILE', '');
  AFile := ParamStr(2);
  if OpenWhereEnv(ParamStr(1), Db) <> MV_OK then Fail;
  { field number -> its name and output conversion (the last name given wins) }
  if Db.GetDictionary(AFile, Names, Fields, OConvs, IConvs, Descs) <> MV_OK then Fail;
  Labels := nil;
  Convs := nil;
  for K := 1 to DCount(Names, FM) do
  begin
    Fn := StrToIntDef(Part(Fields, FM, K), 0);
    if Fn < 1 then Continue;
    if Fn > Length(Labels) then
    begin
      SetLength(Labels, Fn);
      SetLength(Convs, Fn);
    end;
    Labels[Fn - 1] := Part(Names, FM, K);
    Convs[Fn - 1] := Part(OConvs, FM, K);
  end;
  if Db.SelectAll(AFile, Ids) <> MV_OK then Fail;
  Total := DCount(Ids, FM);
  N := 0;
  Page := 0;
  while Page < Total do                     { a hundred records a round trip }
  begin
    Chunk := '';
    for I := Page + 1 to Page + 100 do
      if I <= Total then
      begin
        if Chunk <> '' then Chunk := Chunk + FM;
        Chunk := Chunk + Part(Ids, FM, I);
      end;
    if not (Db.ReadMany(AFile, Chunk, Recs, Missing) in [MV_OK, MV_NOT_FOUND]) then Fail;
    for I := 0 to High(Recs) do
    begin
      Id := Part(Chunk, FM, I + 1);
      if Locate(Id, Missing, 0, 0, P) then Continue;
      Inc(N);
      WriteLn('--- ', Id);
      for F := 1 to DCount(Recs[I], FM) do
      begin
        Lbl := ''; Cv := '';
        if F <= Length(Labels) then
        begin
          Lbl := Labels[F - 1];
          Cv := Convs[F - 1];
        end;
        if OConv(Part(Recs[I], FM, F), Cv, Shown) <> MV_OK then Shown := Part(Recs[I], FM, F);
        WriteLn(Format('%3d %s %s', [F, PadText(Lbl, 12), ShowMarks(Shown)]));
      end;
    end;
    Inc(Page, 100);
  end;
  if Total = 1 then WriteLn(Total, ' record in ', AFile)
  else WriteLn(Total, ' records in ', AFile);
  Db.Free;
end.
