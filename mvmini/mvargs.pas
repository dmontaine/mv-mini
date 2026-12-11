{ MvArgs -- the command-line checks the example programs share (the Python and tiko clients have the
  same functions: check_args / CheckArgs in their mvmini modules).

  A program names its usage once, 'hello [WHERE]': the first word is the program's name.  Then

      CheckArgs('hello [WHERE]', 1);                  -h or --help: the usage on stdout, exit 0;
                                                      another word starting with '-': "hello:
                                                      unknown option X" and the usage on stderr,
                                                      exit 2; more than 1 argument: the same
      N := ArgInt('counter [N] [WHERE]', 'N', S, 0, 1000000000);
                                                      S not a whole number in range: "counter: N
                                                      must be a whole number, not S", exit 2

  Programs with options of their own (mvbank, mvcsv, mvdict) use HelpAsked and BadArgs. }
unit MvArgs;

{$mode objfpc}{$H+}

interface

{ -h or --help among the arguments }
function HelpAsked: Boolean;
{ the usage on standard output, exit 0 }
procedure ShowHelp(const Usage: string);
{ 'PROG: Msg' (when Msg is not empty) and the usage on standard error, exit 2 }
procedure BadArgs(const Usage, Msg: string);
{ help, unknown options and too many arguments (see the top) }
procedure CheckArgs(const Usage: string; MaxArgs: LongInt);
{ S as a whole number from Lo to Hi, else BadArgs; What names it in the message }
function ArgInt(const Usage, What, S: string; Lo, Hi: LongInt): LongInt;

implementation

uses SysUtils;

function ProgName(const Usage: string): string;
var
  P: LongInt;
begin
  P := Pos(' ', Usage);
  if P = 0 then Result := Usage else Result := Copy(Usage, 1, P - 1);
end;

function HelpAsked: Boolean;
var
  I: LongInt;
begin
  Result := False;
  for I := 1 to ParamCount do
    if (ParamStr(I) = '-h') or (ParamStr(I) = '--help') then Exit(True);
end;

procedure ShowHelp(const Usage: string);
begin
  WriteLn('usage: ', Usage);
  Halt(0);
end;

procedure BadArgs(const Usage, Msg: string);
begin
  if Msg <> '' then WriteLn(StdErr, ProgName(Usage), ': ', Msg);
  WriteLn(StdErr, 'usage: ', Usage);
  Halt(2);
end;

procedure CheckArgs(const Usage: string; MaxArgs: LongInt);
var
  I: LongInt;
begin
  if HelpAsked then ShowHelp(Usage);
  for I := 1 to ParamCount do
    if Copy(ParamStr(I), 1, 1) = '-' then BadArgs(Usage, 'unknown option ' + ParamStr(I));
  if ParamCount > MaxArgs then BadArgs(Usage, 'too many arguments');
end;

function ArgInt(const Usage, What, S: string; Lo, Hi: LongInt): LongInt;
var
  I: LongInt;
  V: Int64;
  Ok: Boolean;
begin
  Ok := (S <> '') and (Length(S) <= 10);
  for I := 1 to Length(S) do
    if not (S[I] in ['0'..'9']) then Ok := False;
  V := 0;
  if Ok then V := StrToInt64(S);
  if Ok and ((V < Lo) or (V > Hi)) then
    BadArgs(Usage, Format('%s must be a whole number from %d to %d, not %s', [What, Lo, Hi, S]));
  if not Ok then BadArgs(Usage, Format('%s must be a whole number, not %s', [What, S]));
  Result := V;
end;

end.
