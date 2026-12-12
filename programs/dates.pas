{ dates -- the conversion codes, both ways.  Internal dates are days since 31 Dec 1967,
  times are seconds since midnight, decimals are scaled integers.  (No server needed.)

    dates            -h or --help prints this usage }
program dates;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, MvMini, MvArgs;

var
  TodayText: string;

procedure Conv(Outward: Boolean; const Value, Code: string);
var
  R, Name: string;
  St: LongInt;
begin
  if Outward then
  begin
    St := OConv(Value, Code, R);
    Name := 'OConv';
  end
  else
  begin
    St := IConv(Value, Code, R);
    Name := 'IConv';
  end;
  if St = MV_OK then R := ShowMarks(R) else R := '(' + StatusText(St) + ')';
  WriteLn(Name, '( ', PadText('"' + ShowMarks(Value) + '"', 16), ', ', PadText('"' + Code + '"', 7), ' ) = ', R);
end;

procedure Out_(const Value, Code: string);
begin
  Conv(True, Value, Code);
end;

procedure In_(const Value, Code: string);
begin
  Conv(False, Value, Code);
end;

begin
  CheckArgs('dates', 0);
  TodayText := IntToStr(Today);
  WriteLn('today is day ', TodayText);
  WriteLn;
  Out_(TodayText, 'D');
  Out_(TodayText, 'D4/');
  Out_(TodayText, 'D4/E');
  Out_(TodayText, 'D2-');
  Out_(TodayText, 'DISO');
  Out_('0', 'D');
  In_('1969-07-20', 'DISO');
  In_('07/20/69', 'D2/');
  In_('20 JUL 1969', 'D');
  In_('02/30/2026', 'D4/');
  WriteLn;
  Out_('45296', 'MT');
  Out_('45296', 'MTS');
  In_('12:34:56', 'MT');
  WriteLn;
  Out_('1234567', 'MD2');
  Out_('1234567', 'MD2,');
  Out_('-5', 'MD2');
  In_('1,234.567', 'MD2');
  WriteLn;
  Out_('ada LOVELACE', 'MCT');
  Out_('Ada', 'MCU');
  Out_('100' + VM + '250', 'MD2');
end.
