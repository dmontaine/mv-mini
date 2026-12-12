{ MvTlsServer -- the server side of TLS for mvmini-server, on the system's
  OpenSSL 3 (libssl.so.3 / libcrypto.so.3) loaded with DynLibs the first time it is needed:
  FPC 3.2.2's own openssl unit looks for OpenSSL 1.x only (the client's MvTls does the same).

  TMvTlsServer holds the certificate chain and its private key (PEM files, the key in PKCS#8)
  in one SSL_CTX, shared by every connection; TMvTlsConn is one connection's TLS over its
  socket.  Errors read "STEP ['FILE']: what failed (OpenSSL's reason) (os error HEX)", e.g.
  "Accept: handshake failed (...)": the lines the server prints.  Loading is done once, under a lock. }
unit MvTlsServer;

{$mode objfpc}{$H+}

interface

type
  TMvTlsServer = class
  private
    FCtx: Pointer;
    FDeferred: string;              { what OpenSSL said of the identity: told at each handshake }
  public
    destructor Destroy; override;
    { The identity to serve.  '' when the files are readable PEM, else why not.  A
      certificate or key OpenSSL then refuses (a key that is not the certificate's, say) is
      not refused here: every handshake fails, saying why. }
    function Configure(const CertPath, KeyPath: string): string;
  end;

  TMvTlsConn = class
  private
    FSsl: Pointer;
  public
    Started: Boolean;               { the handshake began: it may have left bytes unread }
    destructor Destroy; override;
    { The handshake over the accepted socket Fd, within the socket's receive timeout.  '' when
      it worked, else why not. }
    function Accept(Srv: TMvTlsServer; Fd: LongInt): string;
    function Send(Buf: Pointer; N: LongInt): LongInt;    { bytes written, or <= 0 }
    function Recv(Buf: Pointer; N: LongInt): LongInt;    { bytes read, 0 at the end, < 0 on an error }
    procedure Shutdown;                                  { close_notify }
  end;

{ '' when OpenSSL 3 is there, else why it is not. }
function TlsServerAvailable: string;

implementation

uses SysUtils, {$IFDEF UNIX}BaseUnix{$ELSE}MvOs{$ENDIF}, DynLibs;

{$IFDEF UNIX}
{ a socket's errno: Linux keeps it with every other error }
function SockErrno: LongInt; inline;
begin
  Result := fpgeterrno;
end;

procedure ClearSockErrno; inline;
begin
  fpseterrno(0);
end;
{$ENDIF}

type
  TFnP = function: Pointer; cdecl;
  TFnInit = function(Opts: QWord; Settings: Pointer): LongInt; cdecl;
  TFnPP = function(P: Pointer): Pointer; cdecl;
  TFnIP = function(P: Pointer): LongInt; cdecl;
  TFnVP = procedure(P: Pointer); cdecl;
  TFnCtrl = function(P: Pointer; Cmd: LongInt; Larg: PtrInt; Parg: Pointer): PtrInt; cdecl;
  TFnOpts = function(Ctx: Pointer; Op: QWord): QWord; cdecl;
  TFnFile = function(Ctx: Pointer; F: PChar): LongInt; cdecl;
  TFnFileT = function(Ctx: Pointer; F: PChar; Typ: LongInt): LongInt; cdecl;
  TFnSetFd = function(Ssl: Pointer; Fd: LongInt): LongInt; cdecl;
  TFnIO = function(Ssl: Pointer; Buf: Pointer; N: LongInt): LongInt; cdecl;
  TFnGetErr = function(Ssl: Pointer; Ret: LongInt): LongInt; cdecl;
  TFnErrGet = function: QWord; cdecl;
  TFnErrClear = procedure; cdecl;
  TFnErrStr = procedure(E: QWord; Buf: PChar; Len: PtrUInt); cdecl;

var
  LoadLock: TRTLCriticalSection;
  Loaded: Boolean = False;
  LoadProblem: string = '';
  hSsl, hCrypto: TLibHandle;
  OPENSSL_init_ssl: TFnInit;
  TLS_server_method: TFnP;
  SSL_CTX_new: TFnPP;
  SSL_CTX_free: TFnVP;
  SSL_CTX_ctrl: TFnCtrl;
  SSL_CTX_set_options: TFnOpts;
  SSL_CTX_use_certificate_chain_file: TFnFile;
  SSL_CTX_use_PrivateKey_file: TFnFileT;
  SSL_CTX_check_private_key: TFnIP;
  SSL_new: TFnPP;
  SSL_free: TFnVP;
  SSL_set_fd: TFnSetFd;
  SSL_accept: TFnIP;
  SSL_read: TFnIO;
  SSL_write: TFnIO;
  SSL_get_error: TFnGetErr;
  SSL_shutdown: TFnIP;
  ERR_get_error: TFnErrGet;
  ERR_clear_error: TFnErrClear;
  ERR_error_string_n: TFnErrStr;

const
  SSL_CTRL_SET_MIN_PROTO_VERSION = 123;
  TLS1_2_VERSION = $0303;
  SSL_OP_IGNORE_UNEXPECTED_EOF = QWord(1) shl 7;
  SSL_FILETYPE_PEM = 1;
  SSL_ERROR_SSL = 1;
  SSL_ERROR_WANT_READ = 2;
  SSL_ERROR_WANT_WRITE = 3;
  SSL_ERROR_SYSCALL = 5;
  SSL_ERROR_ZERO_RETURN = 6;

function LoadLibraries: Boolean;
  function Sym(H: TLibHandle; const Name: string): Pointer;
  begin
    Result := GetProcedureAddress(H, Name);
    if Result = nil then LoadProblem := 'OpenSSL lacks ' + Name;
  end;
begin
  if Loaded then Exit(LoadProblem = '');
  Loaded := True;
{$IFDEF WINDOWS}
  { OpenSSL 3's DLLs from the program's own folder, by full path: never the search path }
  hCrypto := TLibHandle(LoadOwnDll('libcrypto-3-x64.dll'));
  hSsl := TLibHandle(LoadOwnDll('libssl-3-x64.dll'));
  if (hSsl = NilHandle) or (hCrypto = NilHandle) then
  begin
    LoadProblem := 'TLS needs OpenSSL 3: libssl-3-x64.dll and libcrypto-3-x64.dll in ' + OwnFolder;
    Exit(False);
  end;
{$ELSE}
  hCrypto := LoadLibrary('libcrypto.so.3');
  hSsl := LoadLibrary('libssl.so.3');
  if (hSsl = NilHandle) or (hCrypto = NilHandle) then
  begin
    LoadProblem := 'libssl.so.3 not found';
    Exit(False);
  end;
{$ENDIF}
  Pointer(OPENSSL_init_ssl) := Sym(hSsl, 'OPENSSL_init_ssl');
  Pointer(TLS_server_method) := Sym(hSsl, 'TLS_server_method');
  Pointer(SSL_CTX_new) := Sym(hSsl, 'SSL_CTX_new');
  Pointer(SSL_CTX_free) := Sym(hSsl, 'SSL_CTX_free');
  Pointer(SSL_CTX_ctrl) := Sym(hSsl, 'SSL_CTX_ctrl');
  Pointer(SSL_CTX_set_options) := Sym(hSsl, 'SSL_CTX_set_options');
  Pointer(SSL_CTX_use_certificate_chain_file) := Sym(hSsl, 'SSL_CTX_use_certificate_chain_file');
  Pointer(SSL_CTX_use_PrivateKey_file) := Sym(hSsl, 'SSL_CTX_use_PrivateKey_file');
  Pointer(SSL_CTX_check_private_key) := Sym(hSsl, 'SSL_CTX_check_private_key');
  Pointer(SSL_new) := Sym(hSsl, 'SSL_new');
  Pointer(SSL_free) := Sym(hSsl, 'SSL_free');
  Pointer(SSL_set_fd) := Sym(hSsl, 'SSL_set_fd');
  Pointer(SSL_accept) := Sym(hSsl, 'SSL_accept');
  Pointer(SSL_read) := Sym(hSsl, 'SSL_read');
  Pointer(SSL_write) := Sym(hSsl, 'SSL_write');
  Pointer(SSL_get_error) := Sym(hSsl, 'SSL_get_error');
  Pointer(SSL_shutdown) := Sym(hSsl, 'SSL_shutdown');
  Pointer(ERR_get_error) := Sym(hCrypto, 'ERR_get_error');
  Pointer(ERR_clear_error) := Sym(hCrypto, 'ERR_clear_error');
  Pointer(ERR_error_string_n) := Sym(hCrypto, 'ERR_error_string_n');
  if LoadProblem = '' then OPENSSL_init_ssl(0, nil);
  Result := LoadProblem = '';
end;

function Load: Boolean;
begin
  EnterCriticalSection(LoadLock);
  try
    Result := LoadLibraries;
  finally
    LeaveCriticalSection(LoadLock);
  end;
end;

function TlsServerAvailable: string;
begin
  Load;
  Result := LoadProblem;
end;

{ The first queued OpenSSL error as text, and its code; the queue is cleared. }
function ErrText(out Code: LongInt): string;
var
  E: QWord;
  Buf: array[0..255] of Char;
begin
  E := ERR_get_error();
  Code := LongInt(E and $7FFFFFFF);
  if E = 0 then Exit('');
  ERR_error_string_n(E, @Buf[0], SizeOf(Buf));
  ERR_clear_error();
  Result := StrPas(@Buf[0]);
end;

{ an error's text: OP 'SUBJECT': WHAT (DETAIL) (os error HEX) }
function TlsMessage(const Op, Subj, What, Detail: string; OsCode: LongInt): string;
begin
  Result := Op;
  if Subj <> '' then Result := Result + ' ''' + Subj + '''';
  Result := Result + ': ' + What;
  if Detail <> '' then Result := Result + ' (' + Detail + ')';
  if OsCode <> 0 then Result := Result + ' (os error ' + IntToHex(OsCode, 1) + ')';
end;

{ the words for an errno (fixed English, whatever the locale) }
function FsWords(Err: LongInt): string;
begin
  case Err of
    ESysENOENT: Result := 'no such file or directory';
    ESysEACCES, ESysEPERM: Result := 'access denied';
    ESysEISDIR: Result := 'is a directory';
    ESysENOTDIR: Result := 'not a directory';
    ESysENOSPC: Result := 'no space left on device';
    ESysEIO: Result := 'input/output error';
    ESysEEXIST: Result := 'already exists';
    ESysEINVAL: Result := 'invalid argument';
  else
    Result := LowerCase(SysErrorMessage(Err));
  end;
end;

{ A file's text (at most 16 MB); False with Why on a failure. }
function ReadText(const Path: string; out Text, Why: string): Boolean;
var
  Fd: cint;
  N: TSsize;
  Buf: array[0..65535] of Byte;
  Err: LongInt;
begin
  Text := '';
  Why := '';
  Fd := fpOpen(Path, O_RDONLY or &2000000);
  if Fd < 0 then
  begin
    Err := fpgeterrno;
    Why := TlsMessage('SetIdentityFiles', Path, 'invalid PEM data', FsWords(Err), Err);
    Exit(False);
  end;
  repeat
    N := fpRead(Fd, Buf[0], SizeOf(Buf));
    if (N < 0) and (fpgeterrno = ESysEINTR) then Continue;
    if N < 0 then
    begin
      Err := fpgeterrno;
      fpClose(Fd);
      Why := TlsMessage('SetIdentityFiles', Path, 'invalid PEM data', FsWords(Err), Err);
      Exit(False);
    end;
    if N > 0 then
    begin
      SetLength(Text, Length(Text) + N);
      Move(Buf[0], Text[Length(Text) - N + 1], N);
      if Length(Text) > 16 * 1024 * 1024 then
      begin
        fpClose(Fd);
        Why := TlsMessage('SetIdentityFiles', Path, 'invalid PEM data', 'too large', 0);
        Exit(False);
      end;
    end;
  until N = 0;
  fpClose(Fd);
  Result := True;
end;

{ True when the text, blanks and line ends aside, is base64 }
function IsBase64(const S: string): Boolean;
var
  I, N, Pad: LongInt;
begin
  N := 0;
  Pad := 0;
  for I := 1 to Length(S) do
    case S[I] of
      #13, #10, ' ', #9: ;
      'A'..'Z', 'a'..'z', '0'..'9', '+', '/':
        begin
          if Pad > 0 then Exit(False);
          Inc(N);
        end;
      '=':
        begin
          Inc(Pad);
          Inc(N);
          if Pad > 2 then Exit(False);
        end;
    else
      Exit(False);
    end;
  Result := (N mod 4) = 0;
end;

{ How many PEM blocks labelled Lbl the text holds, or -1 when one is not closed. }
function PemBlocks(const Pem, Lbl: string): LongInt;
var
  Head, Tail: string;
  P, A, B: SizeInt;
begin
  Head := '-----BEGIN ' + Lbl + '-----';
  Tail := '-----END ' + Lbl + '-----';
  Result := 0;
  P := 1;
  repeat
    A := Pos(Head, Pem, P);
    if A = 0 then Exit;
    B := Pos(Tail, Pem, A + Length(Head));
    if B = 0 then Exit(-1);
    if not IsBase64(Copy(Pem, A + Length(Head), B - A - Length(Head))) then Exit(-1);
    Inc(Result);
    P := B + Length(Tail);
  until False;
end;

destructor TMvTlsServer.Destroy;
begin
  if FCtx <> nil then SSL_CTX_free(FCtx);
  inherited Destroy;
end;

function TMvTlsServer.Configure(const CertPath, KeyPath: string): string;
var
  CertPem, KeyPem, Why, T: string;
  Code: LongInt;
begin
  { the files first: both readable, and PEM of the right kinds }
  if not ReadText(CertPath, CertPem, Why) then Exit(Why);
  if not ReadText(KeyPath, KeyPem, Why) then Exit(Why);
  if PemBlocks(CertPem, 'CERTIFICATE') <= 0 then
    Exit(TlsMessage('SetIdentityFiles', 'certificate', 'invalid PEM data', '', 0));
  Code := PemBlocks(KeyPem, 'PRIVATE KEY');
  if KeyPem <> '' then FillChar(KeyPem[1], Length(KeyPem), 0);     { the key's text is not kept }
  if Code <> 1 then
    Exit(TlsMessage('SetIdentityFiles', 'PKCS#8 private key', 'invalid PEM data', '', 0));
  if not Load then Exit(TlsMessage('Accept', '', 'TLS is not available', LoadProblem, 0));
  { then the context every connection shares }
  ERR_clear_error();
  FCtx := SSL_CTX_new(TLS_server_method());
  if FCtx = nil then
  begin
    T := ErrText(Code);
    Exit(TlsMessage('Accept', '', 'TLS is not available', T, Code));
  end;
  SSL_CTX_ctrl(FCtx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, nil);
  SSL_CTX_set_options(FCtx, SSL_OP_IGNORE_UNEXPECTED_EOF);
  Result := '';
  { no more than this when the PEM text does not parse }
  if SSL_CTX_use_certificate_chain_file(FCtx, PChar(CertPath)) <> 1 then
    FDeferred := TlsMessage('Accept', 'certificate', 'invalid PEM data', '', 0)
  else if SSL_CTX_use_PrivateKey_file(FCtx, PChar(KeyPath), SSL_FILETYPE_PEM) <> 1 then
  begin
    { a key that parses but is not the certificate's: OpenSSL's reason is given }
    T := ErrText(Code);
    if Pos('mismatch', T) > 0 then FDeferred := TlsMessage('Accept', '', 'invalid private key', T, Code)
    else FDeferred := TlsMessage('Accept', '', 'invalid private key', '', 0);
  end
  else if SSL_CTX_check_private_key(FCtx) <> 1 then
  begin
    T := ErrText(Code);
    FDeferred := TlsMessage('Accept', '', 'invalid private key', T, Code);
  end;
  ERR_clear_error();
end;

destructor TMvTlsConn.Destroy;
begin
  if FSsl <> nil then SSL_free(FSsl);
  inherited Destroy;
end;

function TMvTlsConn.Accept(Srv: TMvTlsServer; Fd: LongInt): string;
var
  R, Er, Code, Err: LongInt;
  T: string;
begin
  if (Srv = nil) or (Srv.FCtx = nil) then Exit(TlsMessage('Accept', '', 'no certificate and key to serve', '', 0));
  if Srv.FDeferred <> '' then Exit(Srv.FDeferred);
  FSsl := SSL_new(Srv.FCtx);
  if FSsl = nil then Exit(TlsMessage('Accept', '', 'TLS library call failed', '', 0));
  SSL_set_fd(FSsl, Fd);
  Started := True;
  repeat
    ERR_clear_error();
    ClearSockErrno;
    R := SSL_accept(FSsl);
    if R = 1 then Exit('');
    Er := SSL_get_error(FSsl, R);
    Err := SockErrno;
  until not ((Er = SSL_ERROR_SYSCALL) and (Err = ESysEINTR));
  T := ErrText(Code);
  { the socket blocks, so wanting more means its receive timeout ran out (EAGAIN) }
  if (Er = SSL_ERROR_WANT_READ) or (Er = SSL_ERROR_WANT_WRITE) then
    Exit(TlsMessage('Accept', '', 'timed out', '', ESysEAGAIN));
  if (Er = SSL_ERROR_SYSCALL) and (T = '') then
  begin
    if (Err = ESysEAGAIN) or (Err = ESysEWOULDBLOCK) then Exit(TlsMessage('Accept', '', 'timed out', '', Err));
    if Err = 0 then
      Exit(TlsMessage('Accept', '', 'transport failed during the handshake', 'connection closed during the handshake', 0));
    if (Err = ESysECONNRESET) then
      Exit(TlsMessage('Accept', '', 'transport failed during the handshake', 'connection reset by peer', Err));
    Exit(TlsMessage('Accept', '', 'transport failed during the handshake', FsWords(Err), Err));
  end;
  if (Er = SSL_ERROR_ZERO_RETURN) or ((Er = SSL_ERROR_SSL) and (Pos('unexpected eof', T) > 0)) then
    Exit(TlsMessage('Accept', '', 'transport failed during the handshake', 'connection closed during the handshake', 0));
  Result := TlsMessage('Accept', '', 'handshake failed', T, Code);
end;

function TMvTlsConn.Send(Buf: Pointer; N: LongInt): LongInt;
begin
  Result := SSL_write(FSsl, Buf, N);
end;

function TMvTlsConn.Recv(Buf: Pointer; N: LongInt): LongInt;
var
  Er: LongInt;
begin
  repeat
    Result := SSL_read(FSsl, Buf, N);
    if Result > 0 then Exit;
    Er := SSL_get_error(FSsl, Result);
    if Er = SSL_ERROR_ZERO_RETURN then Exit(0);
    if (Er = SSL_ERROR_SYSCALL) and (SockErrno = ESysEINTR) then Continue;
    { WANT_READ on a blocking socket: its receive timeout ran out }
    if Result = 0 then Result := -1;
    Exit;
  until False;
end;

procedure TMvTlsConn.Shutdown;
begin
  if FSsl <> nil then SSL_shutdown(FSsl);
end;

initialization
  InitCriticalSection(LoadLock);
finalization
  DoneCriticalSection(LoadLock);
end.
