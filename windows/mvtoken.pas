{ mvtoken -- the tokens saved for the servers you use (Windows; see mvmini/mvsaved.pas).

    mvtoken list                 the addresses a token is saved for (never the tokens)
    mvtoken save WHERE FILE      saves the token in FILE (its first line) for the server at WHERE,
                                 HOST:PORT or tls:HOST:PORT; FILE may be a server's data folder,
                                 whose server.token is then read
    mvtoken forget WHERE         takes it out

  A server started on this computer with a token of its own making is saved by itself.  Exit
  status: 0 done, 1 failed, 2 usage. }
program mvtoken;

{$mode objfpc}{$H+}
{$IFDEF WINDOWS}{$R ../mvmini/mvmini-utf8.rc}{$ENDIF}

uses SysUtils, MvArgs, MvOs, MvSaved;

const
  USAGE_TEXT = 'mvtoken list | save HOST:PORT FILE | forget HOST:PORT';

procedure Die(const S: string);
begin
  WriteLn(StdErr, 'mvtoken: ', S);
  Halt(1);
end;

{ the first line of the file at Path }
function TokenIn(Path: string): string;
var
  Fd: cint;
  N: TSsize;
  Buf: array[0..1023] of Char;
  P: LongInt;
begin
  if IsFolder(Path) then Path := ExcludeTrailingPathDelimiter(Path) + '\server.token';
  Fd := FpOpen(Path, O_RDONLY);
  if Fd < 0 then Die('cannot read ' + Path);
  N := FpRead(Fd, @Buf[0], SizeOf(Buf));
  FpClose(Fd);
  if N <= 0 then Die('no token in ' + Path);
  SetString(Result, PChar(@Buf[0]), N);
  P := Pos(#10, Result);
  if P > 0 then SetLength(Result, P - 1);
  { PowerShell's own files may begin with a mark }
  if Copy(Result, 1, 3) = #$EF#$BB#$BF then Delete(Result, 1, 3);
  Result := Trim(Result);
  if (Result = '') or (Pos(#0, Result) > 0) then Die('no token in ' + Path);
end;

var
  Cmd, Where, Why: string;
begin
  if HelpAsked then ShowHelp(USAGE_TEXT);
  Cmd := ParamStr(1);
  Where := ParamStr(2);
  if (Cmd = 'list') and (ParamCount = 1) then
  begin
    if SavedWheres = '' then WriteLn('no tokens are saved') else Write(SavedWheres);
    Halt(0);
  end;
  if not (((Cmd = 'save') and (ParamCount = 3)) or ((Cmd = 'forget') and (ParamCount = 2))) then BadArgs(USAGE_TEXT, '');
  if Pos(':', Where) = 0 then BadArgs(USAGE_TEXT, 'expected HOST:PORT or tls:HOST:PORT, not ' + Where);
  if Cmd = 'save' then
  begin
    if not SaveToken(Where, TokenIn(ParamStr(3)), Why) then Die(Why);
    WriteLn('saved for ', Where);
  end
  else
  begin
    if SavedToken(Where) = '' then Die('no token is saved for ' + Where);
    if not SaveToken(Where, '', Why) then Die(Why);
    WriteLn('forgotten: ', Where);
  end;
end.
