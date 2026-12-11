{ extutil -- small helpers the example extensions share, which the client unit keeps private. }
unit ExtUtil;

{$mode objfpc}{$H+}

interface

{ numbers read as the protocol defines them (MvProto's, the server's one parser of numbers):
  after spaces, &H.. &O.. &B..; else white space, a sign and digits; 0 for none; "12ab" is 12.
  ValInt keeps the low 32 bits. }
function ValInt(const S: string): LongInt;
function ValLng(const S: string): Int64;
{ trimmed of spaces only (not tabs or line ends) }
function TrimSpaces(const S: string): string;

implementation

uses MvProto;

function ValInt(const S: string): LongInt;
begin
  Result := MvProto.ValInt(S);
end;

function ValLng(const S: string): Int64;
begin
  Result := MvProto.ValLng(S);
end;

function TrimSpaces(const S: string): string;
var
  A, B: LongInt;
begin
  A := 1;
  B := Length(S);
  while (A <= B) and (S[A] = ' ') do Inc(A);
  while (B >= A) and (S[B] = ' ') do Dec(B);
  Result := Copy(S, A, B - A + 1);
end;

end.
