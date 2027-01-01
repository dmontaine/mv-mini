{ MvServe -- the service: mvmini-server, and any program's own in-process server.

  Serve owns a database folder and answers clients over TCP (IPv4 or IPv6) or a Unix socket,
  one thread per connection, every connection a session of its own.  mvmini_server.pas is a
  few lines around it; a program of your own can call it as well (after RegisterExtension).

  HOST is an address to listen on (127.0.0.1, 0.0.0.0, ::1 ...) or 'unix:/path/to/socket' for
  a Unix socket: faster on one machine, and it admits users by who they are (see PeerAllowed).

  SECURITY.  Every client sends a token in its HELLO, compared in constant time.  TCP always
  needs one, loopback included, and off loopback every token must be at least 16 bytes.
  TOKENS is one token, or a table of named ones, a line each, 'NAME TOKEN' or 'NAME TOKEN admin'
  (the text then holds a line feed; blank lines and lines from # are skipped).  Admin tokens may
  do what IsAdminCommand lists; when no token is marked admin, every token may.  TLS: given a
  certificate chain and its private key (PEM files), every TCP connection shakes hands first,
  before its HELLO and within the same 10 seconds.

  LIMITS.  Before its token is accepted a client may send one frame of at most 64 KB, within
  10 seconds, and at most MAX_PREAUTH connections may be waiting to do so; at most MAX_CONNS
  connections are served at once, and the rest are closed as soon as they arrive.  TCP
  keepalive probes after 60 s of silence, so a vanished client's session ends in about 90 s.

  STOPPING.  SIGTERM, SIGINT, SIGHUP or SIGQUIT (or StopServe) stop it cleanly: no new work is taken,
  and the folder is closed. }
unit MvServe;

{$mode objfpc}{$H+}

interface

uses SysUtils, MvMini, MvEngine;

const
  MAX_CONNS = 512;
  MAX_PREAUTH = 16;                  { connections that have not yet given a token }
  MIN_REMOTE_TOKEN = 16;             { bytes, for a token used off loopback }
  HELLO_WAIT_MS = 10000;             { for the TLS handshake and the HELLO together }
  IN_BUF_START = 4096;               { a connection's input buffer, to begin with (headers) }
  FRAME_FIRST_READ = 64 * 1024;      { a frame's body: the buffer grows to this, or the frame's
                                       size if smaller, then doubles as the bytes come }
  ACCEPT_PAUSE_MS = 100;             { after an accept that failed (out of file descriptors) }
  CONN_STACK = 8 * 1024 * 1024;      { each connection thread's stack }
  TLS_MIN_STACK = 256 * 1024;

type
  { The tokens a service accepts: name, token, may it do admin commands. }
  TTokenTable = class
  public
    Names, Tokens: TStringArray;
    Admin: array of Boolean;
    AnyMarked: Boolean;              { some tokens are admin and the rest are not }
    function Parse(const Tk, AdminToken: string; var ErrMsg: string): Boolean;
    function Match(const Given: string; var Idx: LongInt): Boolean;
  end;

{ Serves Folder until the process is told to stop (SIGTERM, SIGINT, SIGHUP, SIGQUIT, or StopServe).
  MV_OK after a clean stop, or a status (with ErrMsg) when it could not start.  Control, when
  given, is a cell shared with the program (MvEmbedded.TMvService serves from a thread of its
  own this way): Serve sets it from 0 to 1 once it is listening, and stops -- this Serve alone
  -- when the program sets it to 2. }
function Serve(const Folder: string; const Host: string; Port: LongInt; const Token: string;
               SyncWrites: Boolean; var ErrMsg: string; const AdminToken: string = '';
               const BackupRoot: string = ''; const AllowPeers: string = '';
               const TlsCert: string = ''; const TlsKey: string = ''; Control: PLongInt = nil): LongInt;
var
  { GROUP COMMIT (see mvengine.pas) for the engines Serve opens: set it before Serve }
  ServeGroupCommit: Boolean = False;
  { with it, ms: answers do not wait for the flush, which is begun within this time (A FLUSH
    WITHIN N MS in mvengine.pas: a power cut can lose the last moment's acknowledged writes); 0:
    they wait }
  ServeFlushWithin: LongInt = 0;

{ Stops every Serve running in this process, as Ctrl-C does. }
procedure StopServe;
{ A new random token: 32 hex digits (128 bits) from the system's secure random source; '' when
  there is none. }
function NewToken: string;
{ True when a and b are the same, taking the same time wherever they differ. }
function SameToken(const A, B: string): Boolean;
{ The calling thread's stack size in bytes, or -1 when the system does not say. }
function ThreadStack: Int64;
{ '' when this thread may use TLS; else why not. }
function TlsStackProblem: string;
{ One line on standard output, whole, from any thread. }
procedure Say(const S: string);

implementation

{$IFDEF UNIX}
uses BaseUnix, Unix, UnixType, Sockets, Classes, MvProto, MvTlsServer, MvExt;

{ ---------------------------------------------------------------- the C library }

type
  TUcred = record
    Pid: cint32;
    Uid: cuint32;
    Gid: cuint32;
  end;
  PPasswd = ^TPasswd;
  TPasswd = record
    pw_name: PChar;
    pw_passwd: PChar;
    pw_uid: cuint32;
    pw_gid: cuint32;
  end;

function c_accept4(Fd: cint; Addr: Pointer; AddrLen: Pointer; Flags: cint): cint; cdecl; external 'c' name 'accept4';
function c_errno_location: pcint; cdecl; external 'c' name '__errno_location';   { the C library's errno, not FPC's }
function c_inet_pton(Af: cint; Src: PChar; Dst: Pointer): cint; cdecl; external 'c' name 'inet_pton';
function c_inet_ntop(Af: cint; Src: Pointer; Dst: PChar; Size: cuint32): PChar; cdecl; external 'c' name 'inet_ntop';
function c_getpwuid(Uid: cuint32): PPasswd; cdecl; external 'c' name 'getpwuid';
function c_getgrouplist(User: PChar; Gid: cuint32; Groups: Pointer; NGroups: pcint): cint; cdecl; external 'c' name 'getgrouplist';
function c_pthread_self: PtrUInt; cdecl; external 'c' name 'pthread_self';
function c_pthread_detach(T: PtrUInt): cint; cdecl; external 'c' name 'pthread_detach';
function c_pthread_getattr_np(T: PtrUInt; Attr: Pointer): cint; cdecl; external 'c' name 'pthread_getattr_np';
function c_pthread_attr_getstacksize(Attr: Pointer; Size: PSizeUInt): cint; cdecl; external 'c' name 'pthread_attr_getstacksize';
function c_pthread_attr_destroy(Attr: Pointer): cint; cdecl; external 'c' name 'pthread_attr_destroy';

const
  SOCK_CLOEXEC_ = &2000000;
  MSG_NOSIGNAL_ = $4000;
  SO_PEERCRED_ = 17;
  TCP_NODELAY_ = 1;
  TCP_KEEPIDLE_ = 4;
  TCP_KEEPINTVL_ = 5;
  TCP_KEEPCNT_ = 6;
  IPV6_V6ONLY_ = 26;
  SUN_PATH_MAX = 108;

{$ELSE}
uses MvOs, ctypes, Sockets, Classes, MvProto, MvTlsServer, MvExt;

{ ---------------------------------------------------------------- Win32 and Winsock }

{ Windows: the names the Linux code below uses, for sockets.  In this unit every descriptor is a
  socket, so fpClose is closesocket and fpgeterrno is the thread's Winsock error (as Linux's
  errno number, from MvOs).  Sockets are made not inheritable.  Declared here rather than taken
  from the Windows and WinSock2 units, whose names would hide Sockets' own. }
type
  TPollFd = record
    fd: PtrUInt;                                 { a SOCKET }
    events: SmallInt;
    revents: SmallInt;
  end;
  PPollFd = ^TPollFd;

const
  POLLIN = $0300;                                { POLLRDNORM or POLLRDBAND }
  HANDLE_FLAG_INHERIT = 1;
  FIONBIO_ = LongInt($8004667E);
  BCRYPT_USE_SYSTEM_PREFERRED_RNG = 2;
  CTRL_C_EVENT_ = 0;
  CTRL_BREAK_EVENT_ = 1;
  CTRL_CLOSE_EVENT_ = 2;
  CTRL_LOGOFF_EVENT_ = 5;
  CTRL_SHUTDOWN_EVENT_ = 6;

function WSAPoll(Fds: PPollFd; N: LongWord; Timeout: LongInt): LongInt; stdcall; external 'ws2_32';
function w_accept(S: PtrUInt; Addr: Pointer; AddrLen: Pointer): PtrUInt; stdcall; external 'ws2_32' name 'accept';
function w_closesocket(S: PtrUInt): LongInt; stdcall; external 'ws2_32' name 'closesocket';
function w_ioctlsocket(S: PtrUInt; Cmd: LongInt; var Arg: LongWord): LongInt; stdcall; external 'ws2_32' name 'ioctlsocket';
function c_inet_pton(Af: LongInt; Src: PChar; Dst: Pointer): LongInt; stdcall; external 'ws2_32' name 'inet_pton';
function c_inet_ntop(Af: LongInt; Src: Pointer; Dst: PChar; Size: PtrUInt): PChar; stdcall; external 'ws2_32' name 'inet_ntop';
function SetHandleInformation(H: PtrUInt; Mask, Flags: LongWord): LongBool; stdcall; external 'kernel32';
procedure GetCurrentThreadStackLimits(Low, High: PPtrUInt); stdcall; external 'kernel32';
function SetConsoleCtrlHandler(Handler: Pointer; Add: LongBool): LongBool; stdcall; external 'kernel32';
function BCryptGenRandom(Alg: Pointer; Buf: PByte; N: LongWord; Flags: LongWord): LongInt; stdcall; external 'bcrypt';

const
  SOCK_CLOEXEC_ = 0;                             { see NoInherit }
  MSG_NOSIGNAL_ = 0;                             { Windows raises no SIGPIPE }
  TCP_NODELAY_ = 1;
  TCP_KEEPIDLE_ = 3;                             { TCP_KEEPALIVE: the idle time, seconds }
  TCP_KEEPINTVL_ = 17;
  TCP_KEEPCNT_ = 16;
  IPV6_V6ONLY_ = 27;
  IPPROTO_IPV6 = 41;
  SUN_PATH_MAX = 108;
  UNIX_ON_WINDOWS = 'unix: sockets are not available on Windows: serve on TCP (127.0.0.1 and a port) with a token';

threadvar
  AcceptErr: cint;

function fpgeterrno: LongInt;
begin
  Result := SockErrno;
end;

function fpClose(Fd: cint): cint;
begin
  Result := w_closesocket(PtrUInt(Fd));
end;

function CancelIoEx(H: PtrUInt; Ov: Pointer): LongBool; stdcall; external 'kernel32';

{ shutdown, then the I/O pending on the socket cancelled: on Windows shutdown alone does not wake
  a thread blocked in recv (tried: it stays blocked), which the stop and ShutSlowHellos count on }
function fpShutdown(Fd: cint; How: cint): cint;
begin
  Result := Sockets.fpShutdown(Fd, How);
  CancelIoEx(PtrUInt(Fd), nil);
end;

function fpPoll(Fds: PPollFd; N: LongWord; Timeout: LongInt): LongInt;
begin
  Result := WSAPoll(Fds, N, Timeout);
end;

procedure NoInherit(Fd: cint);
begin
  SetHandleInformation(PtrUInt(Fd), HANDLE_FLAG_INHERIT, 0);
end;

function c_accept4(Fd: cint; Addr: Pointer; AddrLen: Pointer; Flags: cint): cint;
var
  S: PtrUInt;
begin
  S := w_accept(PtrUInt(Fd), Addr, AddrLen);
  if S = PtrUInt(not PtrUInt(0)) then
  begin
    AcceptErr := SockErrno;
    Exit(-1);
  end;
  NoInherit(cint(S));
  Result := cint(S);
end;

function c_errno_location: pcint;
begin
  Result := @AcceptErr;
end;

{$ENDIF}

{ ---------------------------------------------------------------- small things }

var
  SayLock: TRTLCriticalSection;
  StopGen: LongInt = 0;                  { StopServe adds one; each Serve stops when it changes }
  Interrupted: LongInt = 0;              { a stopping signal came }

procedure Say(const S: string);
begin
  EnterCriticalSection(SayLock);
  try
    WriteLn(S);
    Flush(Output);
  finally
    LeaveCriticalSection(SayLock);
  end;
end;

{ TEngine.OnNote }
procedure NoteCut(const S: string);
begin
  Say('mvmini-server: ' + S);
end;

procedure StopServe;
begin
  InterLockedIncrement(StopGen);
end;

{$IFDEF UNIX}
procedure OnStopSignal(Sig: cint); cdecl;
begin
  Interrupted := 1;
end;

procedure CatchInterrupt;
var
  Act: SigActionRec;
begin
  FillChar(Act, SizeOf(Act), 0);
  Act.sa_handler := SigActionHandler(@OnStopSignal);
  Act.sa_flags := SA_RESTART;                { a system call it interrupts goes on }
  fpSigAction(SIGINT, @Act, nil);
  fpSigAction(SIGTERM, @Act, nil);
  fpSigAction(SIGHUP, @Act, nil);
  fpSigAction(SIGQUIT, @Act, nil);           { a clean stop too, never a dump mid-write }
end;
{$ELSE}
var
  ServesLeft: LongInt = 0;               { Serves still running: a closing console waits for them }

{ Ctrl+C, Ctrl+Break, closing the console window, logging off and shutting down ask for a clean
  stop, as SIGINT and SIGTERM do on Linux.  For the last three Windows ends the process when the
  handler returns, so it waits (up to about 4.5 s, inside Windows' 5 s) for Serve to close. }
function OnConsoleCtrl(CtrlType: LongWord): LongBool; stdcall;
var
  Until_: QWord;
begin
  Interrupted := 1;
  if (CtrlType = CTRL_CLOSE_EVENT_) or (CtrlType = CTRL_LOGOFF_EVENT_) or (CtrlType = CTRL_SHUTDOWN_EVENT_) then
  begin
    Until_ := GetTickCount64 + 4500;
    while (ServesLeft > 0) and (GetTickCount64 < Until_) do Sleep(50);
  end;
  Result := True;
end;

procedure CatchInterrupt;
begin
  SetConsoleCtrlHandler(@OnConsoleCtrl, True);
end;
{$ENDIF}

function NewToken: string;
var
  Fd: cint;
  B: array[0..15] of Byte;
  Got, K: LongInt;
  I: LongInt;
begin
  Result := '';
{$IFDEF UNIX}
  Fd := fpOpen('/dev/urandom', O_RDONLY or &2000000);
  if Fd < 0 then Exit;
  Got := 0;
  while Got < 16 do
  begin
    K := fpRead(Fd, B[Got], 16 - Got);
    if (K < 0) and (fpgeterrno = ESysEINTR) then Continue;
    if K <= 0 then Break;
    Inc(Got, K);
  end;
  fpClose(Fd);
  if Got < 16 then Exit;
{$ELSE}
  { the system's own generator, with no weaker fallback: none at all if it fails }
  Fd := 0; K := 0; Got := 0;
  if BCryptGenRandom(nil, @B[0], 16, BCRYPT_USE_SYSTEM_PREFERRED_RNG) <> 0 then Exit;
{$ENDIF}
  for I := 0 to 15 do Result := Result + LowerCase(IntToHex(B[I], 2));
end;

function SameToken(const A, B: string): Boolean;
var
  Diff, N, I, Ca, Cb: LongInt;
begin
  Diff := Length(A) xor Length(B);
  if Length(A) > Length(B) then N := Length(A) else N := Length(B);
  for I := 1 to N do
  begin
    if I <= Length(A) then Ca := Ord(A[I]) else Ca := 0;
    if I <= Length(B) then Cb := Ord(B[I]) else Cb := 0;
    Diff := Diff or (Ca xor Cb);
  end;
  Result := Diff = 0;
end;

{$IFDEF UNIX}
function ThreadStack: Int64;
var
  Attr: array[0..15] of QWord;             { pthread_attr_t is 56 bytes on Linux x86-64 }
  Sz: SizeUInt;
  R: cint;
begin
  if c_pthread_getattr_np(c_pthread_self, @Attr[0]) <> 0 then Exit(-1);
  Sz := 0;
  R := c_pthread_attr_getstacksize(@Attr[0], @Sz);
  c_pthread_attr_destroy(@Attr[0]);
  if R <> 0 then Exit(-1);
  Result := Int64(Sz);
end;
{$ELSE}
function ThreadStack: Int64;
var
  Lo, Hi: PtrUInt;
begin
  Lo := 0; Hi := 0;
  GetCurrentThreadStackLimits(@Lo, @Hi);
  if Hi <= Lo then Exit(-1);
  Result := Int64(Hi - Lo);
end;
{$ENDIF}

function TlsStackProblem: string;
var
  Sz: Int64;
begin
  Sz := ThreadStack;
  if (Sz < 0) or (Sz >= TLS_MIN_STACK) then Exit('');
  Result := 'TLS needs a thread with at least ' + IntToStr(TLS_MIN_STACK div 1024) + ' KB of stack, and this one has ' +
            IntToStr(Sz div 1024) + ' KB: start it with BeginThread( @proc, param, id, 1024 * 1024 )';
end;

{ the words for a network errno (fixed English, whatever the locale) }
function NetWords(Err: LongInt): string;
begin
  case Err of
    ESysECONNREFUSED: Result := 'connection refused';
    ESysECONNRESET, ESysECONNABORTED: Result := 'connection reset by peer';
    ESysETIMEDOUT, ESysEAGAIN: Result := 'timed out';
    ESysEADDRINUSE: Result := 'address already in use';
    ESysEADDRNOTAVAIL: Result := 'address not available';
    ESysENETUNREACH, ESysENETDOWN: Result := 'network unreachable';
    ESysEHOSTUNREACH: Result := 'host unreachable';
    ESysEACCES, ESysEPERM: Result := 'access denied';
    ESysEMSGSIZE: Result := 'message too long';
    ESysENOTCONN, ESysEPIPE: Result := 'socket not connected';
    ESysEAFNOSUPPORT: Result := 'invalid address';
    ESysENOENT: Result := 'no such socket file';
    ESysENAMETOOLONG: Result := 'socket path too long';
  else
    Result := 'operating system call failed';
  end;
end;

{ a network error's text: OP 'SUBJECT': WHAT (os error N) }
function NetMessage(const Op, Subj, What: string; OsCode: LongInt): string;
begin
  Result := Op;
  if Subj <> '' then Result := Result + ' ''' + Subj + '''';
  Result := Result + ': ' + What;
  if OsCode <> 0 then Result := Result + ' (os error ' + IntToStr(OsCode) + ')';
end;

function SetIntOpt(Fd, Level, Opt, V: cint): cint;
begin
  Result := fpSetSockOpt(Fd, Level, Opt, @V, SizeOf(V));
end;

{$IFDEF UNIX}
procedure SetRecvTimeout(Fd: cint; Ms: LongInt);
var
  Tv: TTimeVal;
begin
  Tv.tv_sec := Ms div 1000;
  Tv.tv_usec := (Ms mod 1000) * 1000;
  fpSetSockOpt(Fd, SOL_SOCKET, SO_RCVTIMEO, @Tv, SizeOf(Tv));
end;
{$ELSE}
{ Windows takes milliseconds, as a DWORD (0: none) }
procedure SetRecvTimeout(Fd: cint; Ms: LongInt);
var
  T: LongWord;
begin
  T := Ms;
  fpSetSockOpt(Fd, SOL_SOCKET, SO_RCVTIMEO, @T, SizeOf(T));
end;
{$ENDIF}

{ Keepalive that notices a dead peer in about 90 s, not the system's default of over 2 hours. }
procedure TuneKeepAlive(Fd: cint);
begin
  SetIntOpt(Fd, SOL_SOCKET, SO_KEEPALIVE, 1);
  SetIntOpt(Fd, IPPROTO_TCP, TCP_KEEPIDLE_, 60);
  SetIntOpt(Fd, IPPROTO_TCP, TCP_KEEPINTVL_, 10);
  SetIntOpt(Fd, IPPROTO_TCP, TCP_KEEPCNT_, 3);
end;

function IsLoopback(const Host: string): Boolean;
var
  H: string;
begin
  H := LowerCase(Host);
  Result := (H = '127.0.0.1') or (H = 'localhost') or (H = '::1') or (H = '[::1]');
end;

{ An address as text: 1.2.3.4:5 or [::1]:5 }
function AddrText(const Sa: TSockAddr; Len: TSockLen): string;
var
  Buf: array[0..63] of Char;
begin
  Result := '?';
  if Sa.sa_family = AF_INET then
  begin
    if c_inet_ntop(AF_INET, @PInetSockAddr(@Sa)^.sin_addr, @Buf[0], SizeOf(Buf)) <> nil then
      Result := StrPas(@Buf[0]) + ':' + IntToStr(ntohs(PInetSockAddr(@Sa)^.sin_port));
  end
  else if Sa.sa_family = AF_INET6 then
  begin
    if c_inet_ntop(AF_INET6, @PInetSockAddr6(@Sa)^.sin6_addr, @Buf[0], SizeOf(Buf)) <> nil then
      Result := '[' + StrPas(@Buf[0]) + ']:' + IntToStr(ntohs(PInetSockAddr6(@Sa)^.sin6_port));
  end;
end;

{ ---------------------------------------------------------------- tokens }

function TTokenTable.Parse(const Tk, AdminToken: string; var ErrMsg: string): Boolean;
var
  AnyAdmin: Boolean;
  Rest, Ln, Cur, Ch: string;
  W: array[0..3] of string;
  Nl, LineNo, Nw, I, J, N: LongInt;

  procedure Add(const Nm, T: string; Adm: Boolean);
  begin
    N := Length(Names);
    SetLength(Names, N + 1);
    SetLength(Tokens, N + 1);
    SetLength(Admin, N + 1);
    Names[N] := Nm;
    Tokens[N] := T;
    Admin[N] := Adm;
  end;

begin
  if Pos(#10, Tk) = 0 then
  begin
    { one token (as before 0.3), and perhaps an admin one }
    AnyAdmin := Length(AdminToken) > 0;
    AnyMarked := AnyAdmin;
    if Length(Tk) > 0 then Add('', Tk, not AnyAdmin);
    if AnyAdmin then Add('admin', AdminToken, True);
    Exit(True);
  end;
  if Length(AdminToken) > 0 then
  begin
    ErrMsg := 'a token table marks its admin tokens itself: give no separate admin token';
    Exit(False);
  end;
  Rest := Tk + #10;
  LineNo := 0;
  AnyAdmin := False;
  while Length(Rest) > 0 do
  begin
    Nl := Pos(#10, Rest);
    Ln := Copy(Rest, 1, Nl - 1);            { trimmed of CR, spaces and tabs at both ends }
    while (Ln <> '') and (Ln[1] in [#13, ' ', #9]) do Delete(Ln, 1, 1);
    while (Ln <> '') and (Ln[Length(Ln)] in [#13, ' ', #9]) do Delete(Ln, Length(Ln), 1);
    Rest := Copy(Rest, Nl + 1, MaxInt);
    Inc(LineNo);
    if (Length(Ln) = 0) or (Ln[1] = '#') then Continue;
    { words separated by blanks }
    Nw := 0;
    Cur := '';
    for I := 1 to Length(Ln) + 1 do
    begin
      if I <= Length(Ln) then Ch := Ln[I] else Ch := ' ';
      if (Ch = ' ') or (Ch = #9) then
      begin
        if Length(Cur) > 0 then
        begin
          if Nw < 4 then W[Nw] := Cur;
          Inc(Nw);
          Cur := '';
        end;
      end
      else
        Cur := Cur + Ch;
    end;
    if (Nw < 2) or (Nw > 3) or ((Nw = 3) and (LowerCase(W[2]) <> 'admin')) then
    begin
      ErrMsg := 'token line ' + IntToStr(LineNo) + ': write NAME TOKEN, or NAME TOKEN admin';
      Exit(False);
    end;
    for J := 0 to High(Names) do
      if Names[J] = W[0] then
      begin
        ErrMsg := 'token line ' + IntToStr(LineNo) + ': the name ' + W[0] + ' is used twice';
        Exit(False);
      end;
    Add(W[0], W[1], Nw = 3);
    if Nw = 3 then AnyAdmin := True;
  end;
  AnyMarked := AnyAdmin;
  if not AnyAdmin then
    for J := 0 to High(Admin) do Admin[J] := True;
  Result := True;
end;

{ Compares the given token with every one, always all of them, so the time taken does not say
  which matched or how far. }
function TTokenTable.Match(const Given: string; var Idx: LongInt): Boolean;
var
  J: LongInt;
begin
  Idx := -1;
  for J := 0 to High(Tokens) do
    if SameToken(Given, Tokens[J]) and (Idx < 0) then Idx := J;
  Result := Idx >= 0;
end;

{ ---------------------------------------------------------------- Unix socket access }

{ The socket is made 0660, and each connection's user is asked of the kernel (SO_PEERCRED): the
  server's own user, root, and the users and groups in Allow ('uid:N' and 'gid:N', commas
  between) may use it; anyone else is refused at the HELLO.  Called from the accept loop only
  (getpwuid is not thread-safe). }
{$IFDEF WINDOWS}
{ no Unix sockets on Windows (Serve refuses unix:), so no one is admitted this way }
function PeerAllowed(Fd: cint; const Allow: string; var Who: string): Boolean;
begin
  Who := 'unix ?';
  Result := False;
end;
{$ELSE}
function PeerAllowed(Fd: cint; const Allow: string; var Who: string): Boolean;
var
  Cred: TUcred;
  N: TSockLen;
  A: string;
  Groups: array[0..255] of cuint32;
  Ng, I: cint;
  Pw: PPasswd;
begin
  Who := 'unix ?';
  N := SizeOf(Cred);
  if fpGetSockOpt(Fd, SOL_SOCKET, SO_PEERCRED_, @Cred, @N) <> 0 then Exit(False);
  Who := 'unix uid ' + IntToStr(Cred.Uid) + ' pid ' + IntToStr(Cred.Pid);
  if (Cred.Uid = 0) or (Cred.Uid = fpGetEUid) then Exit(True);
  if Length(Allow) = 0 then Exit(False);
  A := ',' + Allow + ',';
  if Pos(',uid:' + IntToStr(Cred.Uid) + ',', A) > 0 then Exit(True);
  if Pos(',gid:', A) = 0 then Exit(False);
  { the user's groups: primary (from the connection) and supplementary (from the group file) }
  FillChar(Groups, SizeOf(Groups), 0);
  Ng := 0;
  Pw := c_getpwuid(Cred.Uid);
  if Pw <> nil then
  begin
    Ng := 256;
    if c_getgrouplist(Pw^.pw_name, Pw^.pw_gid, @Groups[0], @Ng) < 0 then Ng := 256;
  end;
  if Pos(',gid:' + IntToStr(Cred.Gid) + ',', A) > 0 then Exit(True);
  for I := 0 to Ng - 1 do
    if Pos(',gid:' + IntToStr(Groups[I]) + ',', A) > 0 then Exit(True);
  Result := False;
end;
{$ENDIF}

{ ---------------------------------------------------------------- a connection }

type
  TConn = class
  public
    Fd: cint;
    IsTcp: Boolean;
    TlsSrv: TMvTlsServer;            { Serve's, when it serves TLS; else nil }
    Tls: TMvTlsConn;                 { this connection's TLS, once its handshake is done }
    E: TEngine;
    Sid: LongInt;
    Tokens: TTokenTable;             { Serve's, shared by all its connections }
    Conns: TFPList;                  { Serve's table of live connections, under E.Mutex }
    AnyAdminToken: Boolean;          { some token is marked admin: the others are not }
    PreAuth: Boolean;                { counted in E.PreAuth until its HELLO is done }
    BackupRoot: string;
    Admin: Boolean;
    PeerOk: Boolean;                 { a Unix socket's user is allowed (TCP: always) }
    PeerWho: string;                 { a Unix socket's user and process, for the audit }
    InBuf: array of Byte;            { what has come in and is not yet used: InBuf[InPos..InEnd-1] }
    InPos, InEnd: LongInt;
    Out_: TFrameOut;
    HelloBy: Int64;                  { when the HELLO must be done (GetTickCount64): the accept loop
                                       shuts the connection then; 0 once it has (or it is done) }
    Counted: Boolean;                { a session: counted in E.Sessions }
    function RawRecv(P: Pointer; N: LongInt): LongInt;
    function SendAll(P: PByte; N: LongInt): Boolean;
    function Need(N: LongInt): Boolean;
    function RecvFrame(var Parts: TStringArray; MaxBytes: LongInt): Boolean;
    function SendParts(const Parts: array of string): Boolean;
  end;

function TConn.RawRecv(P: Pointer; N: LongInt): LongInt;
begin
  if Tls <> nil then Exit(Tls.Recv(P, N));
  repeat
    Result := fpRecv(Fd, P, N, 0);
  until (Result >= 0) or (fpgeterrno <> ESysEINTR);
end;

function TConn.SendAll(P: PByte; N: LongInt): Boolean;
var
  K: LongInt;
begin
  while N > 0 do
  begin
    if Tls <> nil then
      K := Tls.Send(P, N)
    else
    begin
      K := fpSend(Fd, P, N, MSG_NOSIGNAL_);
      if (K < 0) and (fpgeterrno = ESysEINTR) then Continue;
    end;
    if K <= 0 then Exit(False);
    Inc(P, K);
    Dec(N, K);
  end;
  Result := True;
end;

{ at least N bytes in the buffer, reading as much as comes at once.  The buffer grows as the
  bytes arrive, doubling up to N, so a header claiming a large frame costs nothing until the
  frame comes.  (EOutOfMemory, when it cannot grow, ends the connection: see ConnThread.) }
function TConn.Need(N: LongInt): Boolean;
var
  K: LongInt;
  Cap: Int64;
begin
  if InEnd - InPos >= N then Exit(True);
  if InPos > 0 then
  begin
    if InEnd > InPos then Move(InBuf[InPos], InBuf[0], InEnd - InPos);
    Dec(InEnd, InPos);
    InPos := 0;
  end;
  while InEnd < N do
  begin
    if InEnd >= Length(InBuf) then
    begin
      Cap := 2 * Int64(Length(InBuf));
      if N > 4 then
      begin
        if Cap < FRAME_FIRST_READ then Cap := FRAME_FIRST_READ;  { a frame's body: 64 KB, then doubling }
      end
      else if Cap < IN_BUF_START then Cap := IN_BUF_START;     { a header }
      if Cap > N then Cap := N;
      if Cap < InEnd + 1 then Cap := InEnd + 1;
      SetLength(InBuf, Cap);
    end;
    K := RawRecv(@InBuf[InEnd], Length(InBuf) - InEnd);
    if K <= 0 then Exit(False);
    Inc(InEnd, K);
  end;
  Result := True;
end;

function TConn.RecvFrame(var Parts: TStringArray; MaxBytes: LongInt): Boolean;
var
  Total: LongInt;
begin
  if not Need(4) then Exit(False);
  Total := LongInt(LongWord(InBuf[InPos]) or (LongWord(InBuf[InPos + 1]) shl 8) or
                   (LongWord(InBuf[InPos + 2]) shl 16) or (LongWord(InBuf[InPos + 3]) shl 24));
  if (Total < 4) or (Total > MaxBytes) then Exit(False);
  if not Need(4 + Total) then Exit(False);
  Result := DecodeBody(@InBuf[InPos + 4], Total, Parts);
  Inc(InPos, 4 + Total);
  if InPos = InEnd then
  begin
    InPos := 0;
    InEnd := 0;
    if Length(InBuf) > 64 * 1024 then SetLength(InBuf, IN_BUF_START);  { after a large request }
  end;
end;

function TConn.SendParts(const Parts: array of string): Boolean;
var
  I: LongInt;
begin
  Out_.Start;
  for I := 0 to High(Parts) do Out_.Add(Parts[I]);
  Out_.Finish;
  Result := SendAll(@Out_.Buf[0], Out_.Len);
end;

{ Reads (and drops) what has arrived and not been read, so closing the socket ends the
  connection plainly instead of resetting it (a TLS handshake reads all that has come, and
  leaves it so too). }
procedure DrainInput(Fd: cint);
var
  Buf: array[0..4095] of Byte;
  K, N: LongInt;
{$IFDEF WINDOWS}
  NB: LongWord;
{$ENDIF}
begin
  N := 0;
{$IFDEF WINDOWS}
  { no MSG_DONTWAIT: the socket is made non-blocking for the while }
  NB := 1;
  w_ioctlsocket(PtrUInt(Fd), FIONBIO_, NB);
  repeat
    K := fpRecv(Fd, @Buf[0], SizeOf(Buf), 0);
    Inc(N);
  until (K <= 0) or (N >= 64);
  NB := 0;
  w_ioctlsocket(PtrUInt(Fd), FIONBIO_, NB);
{$ELSE}
  repeat
    K := fpRecv(Fd, @Buf[0], SizeOf(Buf), MSG_DONTWAIT);
    Inc(N);
  until (K <= 0) or (N >= 64);
{$ENDIF}
end;

{ the session: the handshake, the HELLO, then every command until the connection ends }
procedure ServeConn(C: TConn);
var
  Req, Res: TStringArray;
  Msg, Why, W: string;
  Ok, Known, TokenOk: Boolean;
  Theirs, Tix, St, I: LongInt;
  Size: Int64;
  Sa: TSockAddr;
  SaLen: TSockLen;
begin
  Req := nil;
  Res := nil;
  Msg := '';
  { the TLS handshake and the HELLO: small, and soon -- each read within HELLO_WAIT_MS, and
    the whole of it by C.HelloBy (the accept loop shuts the connection then: ShutSlowHellos) --
    or the connection is dropped before any session exists }
  SetRecvTimeout(C.Fd, HELLO_WAIT_MS);
  Ok := True;
  if C.TlsSrv <> nil then
  begin
    C.Tls := TMvTlsConn.Create;
    Why := C.Tls.Accept(C.TlsSrv, C.Fd);
    if Why <> '' then
    begin
      if C.Tls.Started then DrainInput(C.Fd);   { what the handshake left unread: a close, not a reset }
      Say('mvmini-server: session ' + IntToStr(C.Sid) + ' refused: TLS: ' + Why);
      FreeAndNil(C.Tls);
      Ok := False;
    end;
  end;
  if Ok then Ok := C.RecvFrame(Req, HELLO_FRAME);
  SetRecvTimeout(C.Fd, 0);
  if Ok and not C.PeerOk then
  begin
    C.SendParts([IntToStr(MV_DENIED), 'this database''s socket does not admit ' + Copy(C.PeerWho, 6, MaxInt) +
                 ' (the server''s --allow-uid / --allow-gid)']);
    Say('mvmini-server: session ' + IntToStr(C.Sid) + ' refused: ' + C.PeerWho + ' is not allowed');
    Ok := False;
  end;
  { the client's protocol: "pN VERSION" from 0.2.1 on; 0.2.0 sent its VERSION alone (protocol 1) }
  Theirs := 1;
  if Ok and (Length(Req) = 3) and (Copy(Req[2], 1, 1) = 'p') then Theirs := ValInt(Copy(Req[2], 2, MaxInt));
  Known := (Theirs >= SERVER_MIN_PROTOCOL) and (Theirs <= SERVER_PROTOCOL);
  { which token: an admin one may do everything; the others everything but IsAdminCommand }
  TokenOk := False;
  Tix := -1;
  C.Admin := False;
  if Ok and (Length(Req) = 3) then
  begin
    if Length(C.Tokens.Tokens) = 0 then
    begin
      TokenOk := True;                    { a Unix socket served without tokens }
      C.Admin := True;
    end
    else if C.Tokens.Match(Req[1], Tix) then
    begin
      TokenOk := True;
      C.Admin := C.Tokens.Admin[Tix];
    end;
  end;

  if Ok and (Length(Req) = 3) and (ValInt(Req[0]) = CMD_HELLO) and TokenOk and not Known then
  begin
    C.SendParts([IntToStr(MV_VERSION), 'mvmini-server ' + VERSION + ' speaks protocols ' + IntToStr(SERVER_MIN_PROTOCOL) +
                 ' to ' + IntToStr(SERVER_PROTOCOL) + '; the client speaks ' + IntToStr(Theirs),
                 VERSION, IntToStr(SERVER_PROTOCOL)]);
    Ok := False;
  end
  else if Ok and (Length(Req) = 3) and (ValInt(Req[0]) = CMD_HELLO) and TokenOk then
  begin
    { who this session is, for the audit trail }
    W := C.PeerWho;
    if C.IsTcp then
    begin
      W := 'tcp ?';
      SaLen := SizeOf(Sa);
      FillChar(Sa, SizeOf(Sa), 0);
      if fpGetPeerName(C.Fd, @Sa, @SaLen) = 0 then W := 'tcp ' + AddrText(Sa, SaLen);
      if C.Tls <> nil then W := 'tls' + Copy(W, 4, MaxInt);
    end;
    if (Tix >= 0) and (Length(C.Tokens.Names[Tix]) > 0) and (C.Tokens.Names[Tix] <> 'admin') then
      W := W + ' app ' + C.Tokens.Names[Tix];
    if Tix >= 0 then
      if C.Admin then
      begin
        if C.AnyAdminToken then W := W + ' admin';
      end
      else
        W := W + ' data';
    EnterCriticalSection(C.E.Mutex);
    try
      Inc(C.E.Sessions);
      C.Counted := True;
      C.E.SetWho(C.Sid, W);
      Dec(C.E.PreAuth);                   { in: no longer waiting to give a token }
      C.PreAuth := False;
    finally
      LeaveCriticalSection(C.E.Mutex);
    end;
    Ok := C.SendParts([IntToStr(MV_OK), '', VERSION, IntToStr(SERVER_PROTOCOL)]);
    while Ok and C.RecvFrame(Req, MAX_FRAME) do
    begin
      if (Length(Req) > 0) and (ValInt(Req[0]) = CMD_HELLO) then
      begin
        Res := nil;
        St := MV_PROTOCOL;
        Msg := 'HELLO twice';
      end
      else
        St := Dispatch(C.E, C.Sid, Req, Res, Msg, C.Admin, C.BackupRoot);
      Size := 4 + 4 + Length(IntToStr(St)) + 4 + Length(Msg);
      for I := 0 to High(Res) do Inc(Size, 4 + Length(Res[I]));
      if Size > MAX_FRAME then
        { the client could not take it: say so, and keep the connection }
        Ok := C.SendParts([IntToStr(MV_TOO_LARGE), 'the answer is larger than the service sends at once (300 MB): ask for less, ' +
                           'a page at a time (SelectPage, fewer ids in ReadMany)'])
      else
      begin
        C.Out_.Start;
        C.Out_.Add(IntToStr(St));
        C.Out_.Add(Msg);
        for I := 0 to High(Res) do C.Out_.Add(Res[I]);
        C.Out_.Finish;
        Ok := C.SendAll(@C.Out_.Buf[0], C.Out_.Len);
        C.Out_.Trim;
      end;
      Res := nil;
    end;
  end
  else if Ok then
  begin
    Sleep(1000);                          { a wrong token costs the guesser a second }
    C.SendParts([IntToStr(MV_DENIED), 'the token was not accepted']);
    Say('mvmini-server: session ' + IntToStr(C.Sid) + ' refused: bad token');
  end;
end;

{ An error that ends one connection, as a line on standard output. }
procedure SayEnded(C: TConn; Ex: TObject);
var
  M: string;
begin
  try
    if Ex is EOutOfMemory then
      M := 'out of memory'
    else
    begin
      M := Ex.ClassName;
      if (Ex is Exception) and (Exception(Ex).Message <> '') then M := M + ': ' + Exception(Ex).Message;
    end;
    Say('mvmini-server: session ' + IntToStr(C.Sid) + ' closed: ' + M);
  except
    { not even that: the connection still ends below }
  end;
end;

{ the session's thread.  No exception gets out of it: one that ends the session's work (out of
  memory for a request, an error in the server's code) is told in one line, and the session
  ends as when its client goes -- its locks, transaction and watches go with it -- while every
  other session goes on. }
function ConnThread(P: Pointer): PtrInt;
var
  C: TConn;
begin
  Result := 0;
  C := TConn(P);
  try
    ServeConn(C);
  except
    on Ex: TObject do SayEnded(C, Ex);
  end;
  { the session is over: its locks, transaction and watches go with it }
  try
    EnterCriticalSection(C.E.Mutex);
    try
      try
        if C.Counted then
          C.E.EndSession(C.Sid)
        else
          C.E.UnlockAll(C.Sid);
      finally
        Dec(C.E.LiveConns);
        if C.PreAuth then Dec(C.E.PreAuth);
        C.Conns.Remove(C);
        WakeWaiters(C.E);                   { its locks are free: those waiting for them look again }
      end;
    finally
      LeaveCriticalSection(C.E.Mutex);
    end;
  except
    on Ex: TObject do SayEnded(C, Ex);
  end;
  try
    if C.Counted and Assigned(LuaSessionEnd) then LuaSessionEnd(C.E, C.Sid);   { its Lua state, if any }
  except
    on Ex: TObject do SayEnded(C, Ex);
  end;
  try
    if C.Tls <> nil then
    begin
      C.Tls.Shutdown;                       { close_notify; the TCP connection is closed below }
      FreeAndNil(C.Tls);
    end;
  except
    C.Tls := nil;
  end;
  fpClose(C.Fd);
  try
    C.Free;
  except
  end;
end;

{ The HELLO's deadline (see LIMITS) is one for the whole of it: the read timeout bounds each
  read, and this, called from the accept loop at least every half second, shuts any connection
  still to give its token after HELLO_WAIT_MS from its accept, so a client that sends a byte
  every few seconds is cut off too.  Its thread's read then fails, and the connection is
  closed as any refused one.  Nothing is sent to the client. }
procedure ShutSlowHellos(E: TEngine; Conns: TFPList);
var
  J: LongInt;
  C: TConn;
  Now_: Int64;
begin
  Now_ := Int64(GetTickCount64);
  EnterCriticalSection(E.Mutex);
  try
    if E.PreAuth > 0 then
      for J := 0 to Conns.Count - 1 do
      begin
        C := TConn(Conns[J]);
        if C.PreAuth and (C.HelloBy > 0) and (Now_ > C.HelloBy) then
        begin
          C.HelloBy := 0;                   { once }
          Say('mvmini-server: session ' + IntToStr(C.Sid) + ' refused: no HELLO within ' +
              IntToStr(HELLO_WAIT_MS div 1000) + ' seconds');
          fpShutdown(C.Fd, SHUT_RDWR);
        end;
      end;
  finally
    LeaveCriticalSection(E.Mutex);
  end;
end;

{ ---------------------------------------------------------------- listening }

function ListenTcp(const Host: string; Port: LongInt; out Fd: cint; var ErrMsg: string): LongInt;
var
  H, S, Inner, Subj: string;
  A4: TInetSockAddr;
  A6: TInetSockAddr6;
  V6: Boolean;
  Sa: Pointer;
  SaLen: TSockLen;
  Close_, Err: LongInt;
begin
  Fd := -1;
  H := Host;
  if LowerCase(H) = 'localhost' then H := '127.0.0.1';
  if (Pos(':', H) > 0) and (Copy(H, 1, 1) <> '[') then H := '[' + H + ']';
  S := H + ':' + IntToStr(Port);
  FillChar(A4, SizeOf(A4), 0);
  FillChar(A6, SizeOf(A6), 0);
  V6 := Copy(H, 1, 1) = '[';
  if V6 then
  begin
    Close_ := Pos(']', H);
    Inner := Copy(H, 2, Close_ - 2);
    if (Close_ <> Length(H)) or (Inner = '') or (c_inet_pton(AF_INET6, PChar(Inner), @A6.sin6_addr) <> 1) then
    begin
      ErrMsg := 'ParseSocketAddress ''' + S + ''': invalid address';
      Exit(MV_BAD_ARGUMENT);
    end;
    A6.sin6_family := AF_INET6;
    A6.sin6_port := htons(Port);
    Sa := @A6;
    SaLen := SizeOf(A6);
  end
  else
  begin
    if (H = '') or (c_inet_pton(AF_INET, PChar(H), @A4.sin_addr) <> 1) then
    begin
      ErrMsg := 'ParseSocketAddress ''' + S + ''': invalid address';
      Exit(MV_BAD_ARGUMENT);
    end;
    A4.sin_family := AF_INET;
    A4.sin_port := htons(Port);
    Sa := @A4;
    SaLen := SizeOf(A4);
  end;
  Subj := AddrText(PSockAddr(Sa)^, SaLen);
  if V6 then Fd := fpSocket(AF_INET6, SOCK_STREAM or SOCK_CLOEXEC_, 0)
  else Fd := fpSocket(AF_INET, SOCK_STREAM or SOCK_CLOEXEC_, 0);
  if Fd < 0 then
  begin
    Err := fpgeterrno;
    ErrMsg := NetMessage('Bind', Subj, NetWords(Err), Err);
    Exit(MV_NETWORK);
  end;
{$IFDEF WINDOWS}
  { SO_REUSEADDR would let another program take the port here: SO_EXCLUSIVEADDRUSE (and
    Windows already lets a port be bound again at once after a server stops) }
  NoInherit(Fd);
  SetIntOpt(Fd, SOL_SOCKET, LongInt(not LongWord($0004)), 1);
{$ELSE}
  SetIntOpt(Fd, SOL_SOCKET, SO_REUSEADDR, 1);
{$ENDIF}
  if V6 then SetIntOpt(Fd, IPPROTO_IPV6, IPV6_V6ONLY_, 0);
  if (fpBind(Fd, Sa, SaLen) <> 0) or (fpListen(Fd, 128) <> 0) then
  begin
    Err := fpgeterrno;
    fpClose(Fd);
    Fd := -1;
    ErrMsg := NetMessage('Bind', Subj, NetWords(Err), Err);
    Exit(MV_NETWORK);
  end;
  Result := MV_OK;
end;

{ 1 when Path is a socket file, 0 when it is something else, -1 when there is nothing there }
{$IFDEF WINDOWS}
function IsSocketFile(const Path: string): LongInt;
begin
  Result := -1;
end;

function ListenUnix(const Path: string; out Fd: cint; var ErrMsg: string): LongInt;
begin
  Fd := -1;
  ErrMsg := UNIX_ON_WINDOWS;
  Result := MV_BAD_ARGUMENT;
end;
{$ELSE}
function IsSocketFile(const Path: string): LongInt;
var
  St: Stat;
begin
  if fpLStat(Path, St) <> 0 then Exit(-1);
  if fpS_ISSOCK(St.st_mode) then Result := 1 else Result := 0;
end;

function ListenUnix(const Path: string; out Fd: cint; var ErrMsg: string): LongInt;
var
  Sa: sockaddr_un;
  SaLen: TSockLen;
  Probe: cint;
  Err: LongInt;

  function Fail(E_: LongInt): LongInt;
  begin
    if E_ = ESysEAFNOSUPPORT then ErrMsg := NetMessage('Bind', Path, 'not supported on this system', E_)
    else ErrMsg := NetMessage('Bind', Path, NetWords(E_), E_);
    Result := MV_NETWORK;
  end;

begin
  Fd := -1;
  if (Length(Path) = 0) or (Pos(#0, Path) > 0) then
  begin
    ErrMsg := NetMessage('Bind', Path, 'invalid address', 0);
    Exit(MV_NETWORK);
  end;
  if Length(Path) >= SUN_PATH_MAX then
  begin
    ErrMsg := NetMessage('Bind', Path, 'socket path too long', 0);
    Exit(MV_NETWORK);
  end;
  FillChar(Sa, SizeOf(Sa), 0);
  Sa.sun_family := AF_UNIX;
  Move(Path[1], Sa.sun_path[0], Length(Path));
  SaLen := 2 + Length(Path) + 1;
  Fd := fpSocket(AF_UNIX, SOCK_STREAM or SOCK_CLOEXEC_, 0);
  if Fd < 0 then Exit(Fail(fpgeterrno));
  { a socket file left by a server that died is replaced; one in use by a running server is not }
  if IsSocketFile(Path) = 1 then
  begin
    Probe := fpSocket(AF_UNIX, SOCK_STREAM or SOCK_CLOEXEC_, 0);
    if Probe >= 0 then
    begin
      if (fpConnect(Probe, @Sa, SaLen) <> 0) and (fpgeterrno = ESysECONNREFUSED) then fpUnlink(Path);
      fpClose(Probe);
    end;
  end;
  if fpBind(Fd, @Sa, SaLen) <> 0 then
  begin
    Err := fpgeterrno;
    fpClose(Fd);
    Fd := -1;
    Exit(Fail(Err));
  end;
  if fpListen(Fd, 128) <> 0 then
  begin
    Err := fpgeterrno;
    fpClose(Fd);
    Fd := -1;
    fpUnlink(Path);
    Exit(Fail(Err));
  end;
  Result := MV_OK;
end;
{$ENDIF}

{ ---------------------------------------------------------------- Serve }

type
  { flushes what is written, every Every ms, until it is stopped (ServeFlushWithin) }
  TFlusher = class(TThread)
  public
    E: TEngine;
    Every: LongInt;
    Wake: PRTLEvent;
    constructor Create(AE: TEngine; AEvery: LongInt);
    destructor Destroy; override;
    procedure Execute; override;
    procedure Finish;                              { stops it and waits until it has }
  end;

constructor TFlusher.Create(AE: TEngine; AEvery: LongInt);
begin
  E := AE;
  Every := AEvery;
  Wake := RTLEventCreate;
  inherited Create(False);
end;

destructor TFlusher.Destroy;
begin
  inherited Destroy;
  RTLEventDestroy(Wake);
end;

procedure TFlusher.Execute;
var
  M: string;
  T, Now_: QWord;
begin
  T := GetTickCount64;
  while not Terminated do
  begin
    { from the start of the last flush, so a slow one does not add to the time }
    Now_ := GetTickCount64;
    if Now_ < T + Every then RTLEventWaitFor(Wake, T + Every - Now_);
    if Terminated then Exit;
    T := GetTickCount64;
    M := '';
    if E.FlushAll(M) <> MV_OK then
    begin
      Say('mvmini-server: ' + M + '; writes answered in the last ' + IntToStr(Every) + ' ms may be lost');
      Exit;                                        { (the engine has stopped) }
    end;
  end;
end;

procedure TFlusher.Finish;
begin
  Terminate;
  RTLEventSetEvent(Wake);
  WaitFor;
end;

function Serve(const Folder: string; const Host: string; Port: LongInt; const Token: string;
               SyncWrites: Boolean; var ErrMsg: string; const AdminToken: string;
               const BackupRoot: string; const AllowPeers: string;
               const TlsCert: string; const TlsKey: string; Control: PLongInt): LongInt;
var
  UnixSock, UseTls, AnyAdmin, Full, Waiting: Boolean;
  TlsSrv: TMvTlsServer;
  TokTable: TTokenTable;
  E: TEngine;
  St, J, NextSid, MyGen, Left_: LongInt;
  LFd, Fd: cint;
  Where, Path: string;
  Conns: TFPList;
  C: TConn;
  Pfd: TPollFd;
  Tid: TThreadID;
  GiveUp: QWord;
  Err: LongInt;
  Starved: Boolean;
  Flusher: TFlusher;
begin
  Flusher := nil;
  UnixSock := LowerCase(Copy(Host, 1, 5)) = 'unix:';
{$IFDEF WINDOWS}
  if UnixSock then
  begin
    ErrMsg := UNIX_ON_WINDOWS;
    Exit(MV_BAD_ARGUMENT);
  end;
{$ENDIF}
  { TLS: a certificate chain and its private key, PEM files, or neither }
  TlsSrv := nil;
  UseTls := (Length(TlsCert) > 0) or (Length(TlsKey) > 0);
  if UseTls then
  begin
    if (Length(TlsCert) = 0) or (Length(TlsKey) = 0) then
    begin
      ErrMsg := 'TLS needs both a certificate and its key';
      Exit(MV_BAD_ARGUMENT);
    end;
    if UnixSock then
    begin
      ErrMsg := 'TLS is for TCP; a Unix socket never leaves the machine';
      Exit(MV_BAD_ARGUMENT);
    end;
    ErrMsg := TlsStackProblem;
    if Length(ErrMsg) > 0 then Exit(MV_BAD_ARGUMENT);
    TlsSrv := TMvTlsServer.Create;
    ErrMsg := TlsSrv.Configure(TlsCert, TlsKey);
    if ErrMsg <> '' then
    begin
      ErrMsg := 'TLS: ' + ErrMsg;
      TlsSrv.Free;
      Exit(MV_BAD_ARGUMENT);
    end;
  end;
  TokTable := TTokenTable.Create;
  try
    if not TokTable.Parse(Token, AdminToken, ErrMsg) then Exit(MV_BAD_ARGUMENT);
    AnyAdmin := TokTable.AnyMarked;
    if (Length(TokTable.Tokens) = 0) and not UnixSock then
    begin
      { loopback too: any user of the machine can reach it.  A Unix socket is checked by user. }
      ErrMsg := 'a token is required on TCP, loopback included (NewToken( ) makes one); ' +
                'a Unix socket needs none, as it admits only allowed users';
      Exit(MV_DENIED);
    end;
    if (not UnixSock) and not IsLoopback(Host) then
      for J := 0 to High(TokTable.Tokens) do
        if Length(TokTable.Tokens[J]) < MIN_REMOTE_TOKEN then
        begin
          ErrMsg := 'off loopback every token must be at least ' + IntToStr(MIN_REMOTE_TOKEN) + ' bytes';
          if Length(TokTable.Names[J]) > 0 then ErrMsg := ErrMsg + ' (' + TokTable.Names[J] + '''s is not)';
          ErrMsg := ErrMsg + '; NewToken( ) makes a good one';
          Exit(MV_DENIED);
        end;
    if (not UnixSock) and ((Port < 1) or (Port > 65535)) then
    begin
      ErrMsg := 'bad port ' + IntToStr(Port);
      Exit(MV_BAD_ARGUMENT);
    end;
    E := TEngine.Create;
    E.SyncWrites := SyncWrites;
    E.GroupCommit := ServeGroupCommit;
    if ServeGroupCommit and SyncWrites then E.FlushWithin := ServeFlushWithin;
    E.OnNote := @NoteCut;
    St := E.Open(Folder);
    if St <> MV_OK then
    begin
      ErrMsg := E.LastMsg;
      E.Free;
      Exit(St);
    end;

    if UnixSock then
    begin
      Path := Copy(Host, 6, MaxInt);
      St := ListenUnix(Path, LFd, ErrMsg);
      if (St = MV_OK) and (fpChmod(Path, &660) <> 0) then
      begin
        ErrMsg := 'cannot set the socket ' + Path + ' to mode 0660';
        fpClose(LFd);
        if IsSocketFile(Path) = 1 then fpUnlink(Path);
        St := MV_NETWORK;
      end;
      Where := 'unix:' + Path;
    end
    else
    begin
      St := ListenTcp(Host, Port, LFd, ErrMsg);
      Where := Host;
      if LowerCase(Where) = 'localhost' then Where := '127.0.0.1';
      if (Pos(':', Where) > 0) and (Copy(Where, 1, 1) <> '[') then Where := '[' + Where + ']';
      Where := Where + ':' + IntToStr(Port);
    end;
    if St <> MV_OK then
    begin
      E.Close;
      E.Free;
      Exit(St);
    end;
    CatchInterrupt;
{$IFDEF WINDOWS}
    InterLockedIncrement(ServesLeft);
{$ENDIF}
    if UseTls then Say('mvmini-server ' + VERSION + ': serving ' + Folder + ' on ' + Where + ' with TLS')
    else Say('mvmini-server ' + VERSION + ': serving ' + Folder + ' on ' + Where);
    if (not UnixSock) and not IsLoopback(Host) then
    begin
      if not UseTls then
        Say('mvmini-server: warning: ' + Where + ' is reachable from other machines, and the service ' +
            'has no encryption: tokens and data cross the network as they are.  Use TLS ' +
            '(--tls-cert and --tls-key), an SSH tunnel or a VPN.');
      if not AnyAdmin then Say('mvmini-server: note: no admin token, so every client may back up, delete files and change the audit');
      if Length(BackupRoot) = 0 then Say('mvmini-server: note: no backup folder, so a client''s Backup may write anywhere this server can');
    end;
    if E.FlushWithin > 0 then
    begin
      Say('mvmini-server: note: answers do not wait for the disk (--flush-within ' + IntToStr(E.FlushWithin) +
          '): a power cut can lose the last moment''s acknowledged writes');
      Flusher := TFlusher.Create(E, E.FlushWithin);
    end;
    if Control <> nil then InterLockedCompareExchange(Control^, 1, 0);

    Conns := TFPList.Create;
    NextSid := 1;
    Starved := False;
    MyGen := StopGen;
    while (Interrupted = 0) and (StopGen = MyGen) and ((Control = nil) or (Control^ <> 2)) do
    begin
      ShutSlowHellos(E, Conns);           { at least every half second }
      Pfd.fd := LFd;
      Pfd.events := POLLIN;
      Pfd.revents := 0;
      if fpPoll(@Pfd, 1, 500) <= 0 then Continue;
      Fd := c_accept4(LFd, nil, nil, SOCK_CLOEXEC_);
      if Fd < 0 then
      begin
        Err := c_errno_location^;
        if (Err <> ESysEINTR) and (Err <> ESysEAGAIN) and (Err <> ESysEWOULDBLOCK) then
        begin
          { out of file descriptors (EMFILE, ENFILE) or memory: the connection waits in the
            backlog, and accept would fail at once, again and again -- so pause, and say so
            once until an accept works again }
          if not Starved then
            Say('mvmini-server: cannot accept a connection: ' + NetMessage('Accept', '', NetWords(Err), Err) +
                '; trying again every ' + IntToStr(ACCEPT_PAUSE_MS) + ' ms');
          Starved := True;
          Sleep(ACCEPT_PAUSE_MS);
        end;
        Continue;
      end;
      if Starved then Say('mvmini-server: accepting connections again');
      Starved := False;
      C := TConn.Create;
      C.Fd := Fd;
      C.IsTcp := not UnixSock;
      if UnixSock then
        C.PeerOk := PeerAllowed(Fd, AllowPeers, C.PeerWho)
      else
      begin
        C.PeerOk := True;
        SetIntOpt(Fd, IPPROTO_TCP, TCP_NODELAY_, 1);
        TuneKeepAlive(Fd);
      end;
      Inc(NextSid);
      C.E := E;
      C.Sid := NextSid;
      C.Conns := Conns;
      C.HelloBy := Int64(GetTickCount64) + HELLO_WAIT_MS;
      EnterCriticalSection(E.Mutex);
      Full := E.LiveConns >= MAX_CONNS;
      Waiting := E.PreAuth >= MAX_PREAUTH;
      if not Full and not Waiting then
      begin
        Inc(E.LiveConns);
        Inc(E.PreAuth);
        C.PreAuth := True;
        Conns.Add(C);
      end;
      LeaveCriticalSection(E.Mutex);
      if Full or Waiting then
      begin
        if Full then Say('mvmini-server: a connection refused: ' + IntToStr(MAX_CONNS) + ' are open')
        else Say('mvmini-server: a connection refused: ' + IntToStr(MAX_PREAUTH) + ' are still to give their token');
        fpClose(Fd);
        C.Free;
        Continue;
      end;
      C.TlsSrv := TlsSrv;
      C.Tokens := TokTable;
      C.AnyAdminToken := AnyAdmin;
      C.BackupRoot := BackupRoot;                 { its input buffer comes with its first bytes }
      Tid := TThreadID(0);
      if BeginThread(@ConnThread, Pointer(C), Tid, CONN_STACK) <> TThreadID(0) then
      begin
{$IFDEF UNIX}
        c_pthread_detach(PtrUInt(Tid));
{$ELSE}
        CloseThread(Tid);                       { the thread runs on; only its handle goes }
{$ENDIF}
        Continue;
      end;
      EnterCriticalSection(E.Mutex);
      Dec(E.LiveConns);
      if C.PreAuth then Dec(E.PreAuth);
      Conns.Remove(C);
      LeaveCriticalSection(E.Mutex);
      fpClose(Fd);
      C.Free;
    end;
    fpClose(LFd);
    if UnixSock then fpUnlink(Path);
    Say('mvmini-server: stopping');
    { every command from now on is refused; connections are shut, so sessions waiting for a
      request end at once, and those running a command end when it does }
    EnterCriticalSection(E.Mutex);
    if not E.Failed then
    begin
      E.Failed := True;
      E.FailMsg := 'the service is stopping';
    end;
    for J := 0 to Conns.Count - 1 do fpShutdown(TConn(Conns[J]).Fd, SHUT_RDWR);
    WakeWaiters(E);                       { those waiting for a lock see the stop now }
    LeaveCriticalSection(E.Mutex);
    if Flusher <> nil then Flusher.Finish;         { E.Close makes the last flush }
    FreeAndNil(Flusher);
    GiveUp := GetTickCount64 + 30000;
    repeat
      EnterCriticalSection(E.Mutex);
      Left_ := E.LiveConns;
      if (Left_ = 0) or (GetTickCount64 > GiveUp) then Break;     { still holding the mutex }
      LeaveCriticalSection(E.Mutex);
      Sleep(20);
    until False;
    E.Close;
{$IFDEF WINDOWS}
    InterLockedDecrement(ServesLeft);
{$ENDIF}
    ErrMsg := '';
    if E.LiveConns > 0 then
    begin
      { an extension command still running after 30 s: its thread would use a freed engine,
        so the engine is kept, locked, and those threads wait on it until the process ends }
      ErrMsg := IntToStr(E.LiveConns) + ' connection(s) still busy after 30 s; their engine was left locked';
      Exit(MV_OK);
    end;
    LeaveCriticalSection(E.Mutex);
    ForgetEngine(E);
    E.Free;
    Conns.Free;
    TlsSrv.Free;
    TlsSrv := nil;
    Result := MV_OK;
  finally
    { the table is shared with connection threads that may outlive a 30 s stop: kept then }
    if (Result <> MV_OK) or (ErrMsg = '') then TokTable.Free;
    if (Result <> MV_OK) and (TlsSrv <> nil) then TlsSrv.Free;
  end;
end;

{ Out of memory is an exception (EOutOfMemory), as with Free Pascal's own heap: the programs
  use cmem (libc's malloc, which hands memory back across threads), whose GetMem returns nil
  when malloc fails -- and SetLength would then write through nil.  So a failed allocation
  raises, and ends only the connection that asked for it (see ConnThread). }
var
  LibcMM: TMemoryManager;

{ as the heap does: SysUtils' ErrorProc raises its EOutOfMemory, made in advance }
procedure OutOfMem;
begin
  if ErrorProc <> nil then ErrorProc(203, get_caller_addr(get_frame), get_caller_frame(get_frame));
  RunError(203);
end;

function OomGetMem(Size: PtrUInt): Pointer;
begin
  Result := LibcMM.GetMem(Size);
  if (Result = nil) and (Size > 0) then OutOfMem;
end;

function OomAllocMem(Size: PtrUInt): Pointer;
begin
  Result := LibcMM.AllocMem(Size);
  if (Result = nil) and (Size > 0) then OutOfMem;
end;

function OomReAllocMem(var P: Pointer; Size: PtrUInt): Pointer;
begin
  Result := LibcMM.ReAllocMem(P, Size);
  if (Result = nil) and (Size > 0) then OutOfMem;
end;

procedure RaiseOnOutOfMemory;
var
  M: TMemoryManager;
begin
  GetMemoryManager(LibcMM);
  M := LibcMM;
  M.GetMem := @OomGetMem;
  M.AllocMem := @OomAllocMem;
  M.ReAllocMem := @OomReAllocMem;
  SetMemoryManager(M);
end;

initialization
  RaiseOnOutOfMemory;
  InitCriticalSection(SayLock);
finalization
  DoneCriticalSection(SayLock);
end.
