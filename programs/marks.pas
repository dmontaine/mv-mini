{ marks -- the dynamic-array functions, one line each, with the marks shown as ^ ] \
  (no server needed: these run in the program)

    marks            -h or --help prints this usage }
program marks;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, MvMini, MvArgs;

var
  Rec: string;
  P: LongInt;

procedure Show(const LabelText, Value: string);
begin
  WriteLn(PadText(LabelText, 34), ShowMarks(Value));
end;

begin
  CheckArgs('marks', 0);
  Rec := 'Ada' + FM + 'London' + VM + 'Paris' + FM + '555-1' + SVM + 'home' + VM + '555-2' + SVM + 'work';
  Show('the record', Rec);
  Show('extract(rec, 2)', Extract(Rec, 2));
  Show('extract(rec, 2, 2)', Extract(Rec, 2, 2));
  Show('extract(rec, 3, 2, 1)', Extract(Rec, 3, 2, 1));
  Show('replace(rec, 1, 0, 0, "Grace")', Replace(Rec, 1, 0, 0, 'Grace'));
  Show('replace(rec, 2, -1, 0, "Rome")', Replace(Rec, 2, -1, 0, 'Rome'));
  Show('replace(rec, 5, 0, 0, "x")', Replace(Rec, 5, 0, 0, 'x'));
  Show('insert(rec, 2, 1, 0, "Oslo")', MvInsert(Rec, 2, 1, 0, 'Oslo'));
  Show('remove(rec, 2, 1)', Remove(Rec, 2, 1));
  Show('remove(rec, 3, 1, 2)', Remove(Rec, 3, 1, 2));
  Show('dcount(field 2, VM)', IntToStr(DCount(Extract(Rec, 2), VM)));
  if Locate('Paris', Rec, 2, 0, P) then
    Show('locate("Paris", rec, 2)', 'value ' + IntToStr(P));
  if not Locate('Rome', Rec, 2, 0, P) then
    Show('locate("Rome", rec, 2)', 'not there; would go at ' + IntToStr(P));
end.
