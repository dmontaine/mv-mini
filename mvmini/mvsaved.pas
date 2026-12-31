{ MvSaved -- on Windows, the tokens kept for the servers a person uses, so MVMINI_TOKEN need not be
  set in every new window.  On Linux nothing is kept and nothing is read.

  THE FILE is %APPDATA%\MV Mini\tokens, in the person's own profile, made private as a data
  folder's server.token is.  A line for each server: its address as WHERE names it, a space, its
  token.  A line starting with # says nothing.  A token is only ever given to the address it was
  saved for: 127.0.0.1, localhost and [::1] are the same machine, tls:HOST:PORT and HOST:PORT are
  not the same server.

  WHO WRITES IT.  mvmini-server, for its own address, when it uses the token it made in its data
  folder; and mvtoken.exe, for any other server.  WHO READS IT: whatever takes its token as the
  MV Mini programs do (EnvToken: ConnectEnv, OpenWhereEnv, connect_env in Python and Lua).
  MVMINI_TOKEN, when it is set, comes first. }
unit MvSaved;

{$mode objfpc}{$H+}

interface

{ the token for the server at Where: $MVMINI_TOKEN, else the one saved for it, else '' }
function EnvToken(const Where: string): string;
{ the token saved for Where; '' when there is none }
function SavedToken(const Where: string): string;
{ keeps Token for Where, in place of the one there; an empty Token takes it out.  False with Why
  when the file could not be written. }
function SaveToken(const Where, Token: string; out Why: string): Boolean;
{ the addresses a token is saved for, a line each }
function SavedWheres: string;
{ the file's path; '' when there is none to use }
function SavedTokensFile: string;

implementation

uses SysUtils{$IFDEF WINDOWS}, Windows, MvOs{$ENDIF};

function EnvToken(const Where: string): string;
begin
  Result := SysUtils.GetEnvironmentVariable('MVMINI_TOKEN');
  if Result = '' then Result := SavedToken(Where);
end;

{$IFDEF WINDOWS}

{ the address as the file has it }
function KeyOf(const Where: string): string;
var
  Tls, Host: string;
  C: LongInt;
begin
  Result := LowerCase(Trim(Where));
  Tls := '';
  if Copy(Result, 1, 4) = 'tls:' then
  begin
    Tls := 'tls:';
    Delete(Result, 1, 4);
  end;
  C := Length(Result);
  while (C > 0) and (Result[C] <> ':') do Dec(C);
  if C > 0 then
  begin
    Host := Copy(Result, 1, C - 1);
    if (Host = 'localhost') or (Host = '[::1]') or (Host = '::1') then Host := '127.0.0.1';
    Result := Host + Copy(Result, C, MaxInt);
  end;
  Result := Tls + Result;
end;

{ %APPDATA% as UTF-8, whatever code page the program runs in }
function SavedTokensFile: string;
var
  W: UnicodeString;
  N: DWORD;
begin
  Result := '';
  SetLength(W, 32767);
  N := Windows.GetEnvironmentVariableW('APPDATA', PWideChar(W), Length(W));
  if (N = 0) or (N >= DWORD(Length(W))) then Exit;
  SetLength(W, N);
  Result := UTF8Encode(W + '\MV Mini\tokens');
  SetCodePage(RawByteString(Result), DefaultSystemCodePage, False);     { the bytes stay UTF-8 (U8 in MvOs) }
end;

function ReadTokens: string;
var
  Fd: cint;
  N: TSsize;
  Buf: array[0..4095] of Char;
  P, S: string;
begin
  Result := '';
  P := SavedTokensFile;
  if P = '' then Exit;
  Fd := FpOpen(P, O_RDONLY);
  if Fd < 0 then Exit;
  repeat
    N := FpRead(Fd, @Buf[0], SizeOf(Buf));
    if N > 0 then
    begin
      SetString(S, PChar(@Buf[0]), N);
      Result := Result + S;
    end;
  until N <= 0;
  FpClose(Fd);
end;

{ the next line of S, taken off it; the address and the token in it ('' both for a comment) }
function NextLine(var S: string; out Line, Key, Token: string): Boolean;
var
  P: LongInt;
begin
  Key := '';
  Token := '';
  Line := '';
  Result := S <> '';
  if not Result then Exit;
  P := Pos(#10, S);
  if P = 0 then P := Length(S) + 1;
  Line := TrimRight(Copy(S, 1, P - 1));
  Delete(S, 1, P);
  if (Line = '') or (Line[1] = '#') then Exit;
  P := Pos(' ', Line);
  if P = 0 then Exit;
  Key := KeyOf(Copy(Line, 1, P - 1));
  Token := Trim(Copy(Line, P + 1, MaxInt));
end;

function SavedToken(const Where: string): string;
var
  S, Line, Key, Token, Want: string;
begin
  Result := '';
  Want := KeyOf(Where);
  S := ReadTokens;
  while NextLine(S, Line, Key, Token) do
    if (Key <> '') and (Key = Want) then Exit(Token);
end;

function SavedWheres: string;
var
  S, Line, Key, Token: string;
begin
  Result := '';
  S := ReadTokens;
  while NextLine(S, Line, Key, Token) do
    if Key <> '' then Result := Result + Key + #10;
end;

function SaveToken(const Where, Token: string; out Why: string): Boolean;
var
  S, Line, Key, T, Want, All, P, Tmp: string;
  Fd: cint;
  Ok: Boolean;
begin
  Result := False;
  Why := '';
  P := SavedTokensFile;
  Want := KeyOf(Where);
  if P = '' then Why := 'there is no APPDATA folder'
  else if (Want = '') or (Pos(' ', Want) > 0) or (Pos(#10, Want) > 0) then Why := 'not an address: ' + Where
  else if (Pos(#10, Token) > 0) or (Pos(#13, Token) > 0) then Why := 'a token is one line';
  if Why <> '' then Exit;
  All := '';
  S := ReadTokens;
  while NextLine(S, Line, Key, T) do
    if (Key <> Want) and (Line <> '') then All := All + Line + #13#10;
  if Token <> '' then All := All + Want + ' ' + Token + #13#10;
  { written whole beside it, then put in its place }
  FpMkdir(ExtractFileDir(P), &700);
  Tmp := P + '.' + IntToStr(GetCurrentProcessId) + '.tmp';
  Fd := FpOpen(Tmp, O_WRONLY or O_CREAT or O_TRUNC, &600);
  Ok := Fd >= 0;
  if Ok then
  begin
    if All <> '' then Ok := FpWrite(Fd, PChar(All), Length(All)) = Length(All);
    if FpClose(Fd) <> 0 then Ok := False;
    if Ok then Ok := FpRename(Tmp, P) = 0;
    if not Ok then FpUnlink(Tmp);
  end;
  if not Ok then Why := 'cannot write ' + P;
  Result := Ok;
end;

{$ELSE}

function SavedTokensFile: string;
begin
  Result := '';
end;

function SavedToken(const Where: string): string;
begin
  Result := '';
end;

function SavedWheres: string;
begin
  Result := '';
end;

function SaveToken(const Where, Token: string; out Why: string): Boolean;
begin
  Why := 'tokens are saved on Windows only';
  Result := False;
end;

{$ENDIF}

end.
