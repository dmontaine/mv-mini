{ mvtls -- TLS for the MV Mini client, on the system's OpenSSL 3 (libssl.so.3), loaded the
  first time a program connects with "tls:".  A program that never uses TLS never needs it.

  FPC 3.2.2's own openssl unit looks for OpenSSL 1.x only, so this unit binds the dozen
  functions a client needs itself.  The server's certificate is checked against the system's
  roots (and a PEM file of extra roots, when given), and its name against the host the
  program connected to (or the name it gave).  On Windows the system's roots are the
  certificates in Windows' own trusted root store ("ROOT"), read through crypt32: OpenSSL's
  default place for them does not exist there. }
unit MvTls;

{$mode objfpc}{$H+}

interface

type
  TMvTls = class
  private
    FCtx, FSsl: Pointer;
  public
    destructor Destroy; override;
    { The handshake over the connected socket fd.  '' when it worked, else why not. }
    function Connect(Fd: LongInt; const ServerName, CaFile: string): string;
    function Send(Buf: Pointer; N: LongInt): LongInt;    { bytes written, or <= 0 }
    function Recv(Buf: Pointer; N: LongInt): LongInt;    { bytes read, or <= 0 }
    procedure Shutdown;
  end;

{ '' when OpenSSL 3 is there, else why it is not. }
function TlsAvailable: string;

implementation

uses SysUtils, DynLibs{$IFDEF WINDOWS}, MvOs{$ENDIF};

type
  TFnP = function: Pointer; cdecl;
  TFnInit = function(Opts: QWord; Settings: Pointer): LongInt; cdecl;
  TFnPP = function(P: Pointer): Pointer; cdecl;
  TFnIP = function(P: Pointer): LongInt; cdecl;
  TFnVP = procedure(P: Pointer); cdecl;
  TFnLoad = function(Ctx: Pointer; CaFile, CaPath: PChar): LongInt; cdecl;
  TFnSetVerify = procedure(Ctx: Pointer; Mode: LongInt; Cb: Pointer); cdecl;
  TFnCtrl = function(P: Pointer; Cmd: LongInt; Larg: PtrInt; Parg: Pointer): PtrInt; cdecl;
  TFnSetFd = function(Ssl: Pointer; Fd: LongInt): LongInt; cdecl;
  TFnHost = function(P: Pointer; Name: PChar): LongInt; cdecl;
  TFnIO = function(Ssl: Pointer; Buf: Pointer; N: LongInt): LongInt; cdecl;
  TFnGetErr = function(Ssl: Pointer; Ret: LongInt): LongInt; cdecl;
  TFnVerifyRes = function(Ssl: Pointer): PtrInt; cdecl;
  TFnVerifyStr = function(Code: PtrInt): PChar; cdecl;
  TFnErrGet = function: QWord; cdecl;
  TFnErrStr = procedure(E: QWord; Buf: PChar; Len: PtrUInt); cdecl;
  TFnD2i = function(Out_: Pointer; In_: PPointer; Len: LongInt): Pointer; cdecl;
  TFnAddCert = function(Store, X: Pointer): LongInt; cdecl;
  TFnV = procedure; cdecl;

var
  LoadLock: TRTLCriticalSection;        { the first TLS connection of several threads at once }
  Loaded: Boolean = False;
  LoadProblem: string = '';
  hSsl, hCrypto: TLibHandle;
  OPENSSL_init_ssl: TFnInit;
  TLS_client_method: TFnP;
  SSL_CTX_new: TFnPP;
  SSL_CTX_free: TFnVP;
  SSL_CTX_set_default_verify_paths: TFnIP;
  SSL_CTX_load_verify_locations: TFnLoad;
  SSL_CTX_set_verify: TFnSetVerify;
  SSL_CTX_ctrl: TFnCtrl;
  SSL_new: TFnPP;
  SSL_free: TFnVP;
  SSL_set_fd: TFnSetFd;
  SSL_ctrl: TFnCtrl;
  SSL_set1_host: TFnHost;
  SSL_get0_param: TFnPP;
  X509_VERIFY_PARAM_set1_ip_asc: TFnHost;
  SSL_connect: TFnIP;
  SSL_read: TFnIO;
  SSL_write: TFnIO;
  SSL_get_error: TFnGetErr;
  SSL_shutdown: TFnIP;
  SSL_get_verify_result: TFnVerifyRes;
  X509_verify_cert_error_string: TFnVerifyStr;
  ERR_get_error: TFnErrGet;
  ERR_error_string_n: TFnErrStr;
{$IFDEF WINDOWS}
  SSL_CTX_get_cert_store: TFnPP;
  d2i_X509: TFnD2i;
  X509_STORE_add_cert: TFnAddCert;
  X509_free: TFnVP;
  ERR_clear_error: TFnV;
{$ENDIF}

const
  SSL_VERIFY_PEER = 1;
  SSL_CTRL_SET_TLSEXT_HOSTNAME = 55;
  SSL_CTRL_SET_MIN_PROTO_VERSION = 123;
  TLS1_2_VERSION = $0303;
  SSL_ERROR_SYSCALL = 5;

function LoadLibraries: Boolean; forward;

{ OpenSSL's libraries and functions, loaded once; safe to call from any thread }
function Load: Boolean;
begin
  EnterCriticalSection(LoadLock);
  try
    Result := LoadLibraries;
  finally
    LeaveCriticalSection(LoadLock);
  end;
end;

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
    LoadProblem := 'TLS needs OpenSSL 3 (libssl.so.3; Debian: sudo apt install libssl3)';
    Exit(False);
  end;
{$ENDIF}
  Pointer(OPENSSL_init_ssl) := Sym(hSsl, 'OPENSSL_init_ssl');
  Pointer(TLS_client_method) := Sym(hSsl, 'TLS_client_method');
  Pointer(SSL_CTX_new) := Sym(hSsl, 'SSL_CTX_new');
  Pointer(SSL_CTX_free) := Sym(hSsl, 'SSL_CTX_free');
  Pointer(SSL_CTX_set_default_verify_paths) := Sym(hSsl, 'SSL_CTX_set_default_verify_paths');
  Pointer(SSL_CTX_load_verify_locations) := Sym(hSsl, 'SSL_CTX_load_verify_locations');
  Pointer(SSL_CTX_set_verify) := Sym(hSsl, 'SSL_CTX_set_verify');
  Pointer(SSL_CTX_ctrl) := Sym(hSsl, 'SSL_CTX_ctrl');
  Pointer(SSL_new) := Sym(hSsl, 'SSL_new');
  Pointer(SSL_free) := Sym(hSsl, 'SSL_free');
  Pointer(SSL_set_fd) := Sym(hSsl, 'SSL_set_fd');
  Pointer(SSL_ctrl) := Sym(hSsl, 'SSL_ctrl');
  Pointer(SSL_set1_host) := Sym(hSsl, 'SSL_set1_host');
  Pointer(SSL_get0_param) := Sym(hSsl, 'SSL_get0_param');
  Pointer(SSL_connect) := Sym(hSsl, 'SSL_connect');
  Pointer(SSL_read) := Sym(hSsl, 'SSL_read');
  Pointer(SSL_write) := Sym(hSsl, 'SSL_write');
  Pointer(SSL_get_error) := Sym(hSsl, 'SSL_get_error');
  Pointer(SSL_shutdown) := Sym(hSsl, 'SSL_shutdown');
  Pointer(SSL_get_verify_result) := Sym(hSsl, 'SSL_get_verify_result');
  Pointer(X509_VERIFY_PARAM_set1_ip_asc) := Sym(hCrypto, 'X509_VERIFY_PARAM_set1_ip_asc');
  Pointer(X509_verify_cert_error_string) := Sym(hCrypto, 'X509_verify_cert_error_string');
  Pointer(ERR_get_error) := Sym(hCrypto, 'ERR_get_error');
  Pointer(ERR_error_string_n) := Sym(hCrypto, 'ERR_error_string_n');
{$IFDEF WINDOWS}
  Pointer(SSL_CTX_get_cert_store) := Sym(hSsl, 'SSL_CTX_get_cert_store');
  Pointer(d2i_X509) := Sym(hCrypto, 'd2i_X509');
  Pointer(X509_STORE_add_cert) := Sym(hCrypto, 'X509_STORE_add_cert');
  Pointer(X509_free) := Sym(hCrypto, 'X509_free');
  Pointer(ERR_clear_error) := Sym(hCrypto, 'ERR_clear_error');
{$ENDIF}
  if LoadProblem = '' then OPENSSL_init_ssl(0, nil);
  Result := LoadProblem = '';
end;

function TlsAvailable: string;
begin
  Load;
  Result := LoadProblem;
end;

{$IFDEF WINDOWS}
type
  TCertContext = record                  { CERT_CONTEXT }
    dwCertEncodingType: DWord;
    pbCertEncoded: Pointer;
    cbCertEncoded: DWord;
    pCertInfo: Pointer;
    hCertStore: Pointer;
  end;
  PCertContext = ^TCertContext;

function CertOpenSystemStoreW(Prov: PtrUInt; Name: PWideChar): Pointer; stdcall; external 'crypt32';
function CertEnumCertificatesInStore(Store: Pointer; Prev: PCertContext): PCertContext; stdcall; external 'crypt32';
function CertCloseStore(Store: Pointer; Flags: DWord): LongBool; stdcall; external 'crypt32';

const
  X509_ASN_ENCODING = 1;

{ Windows' trusted roots (the user's view of the ROOT store, which holds the machine's too) into
  the context's store; the number added }
function AddWindowsRoots(Ctx: Pointer): LongInt;
var
  Store, X, P: Pointer;
  C: PCertContext;
begin
  Result := 0;
  Store := CertOpenSystemStoreW(0, 'ROOT');
  if Store = nil then Exit;
  try
    C := nil;
    repeat
      C := CertEnumCertificatesInStore(Store, C);   { frees the one before }
      if C = nil then Break;
      if (C^.dwCertEncodingType and X509_ASN_ENCODING) = 0 then Continue;
      P := C^.pbCertEncoded;
      X := d2i_X509(nil, @P, LongInt(C^.cbCertEncoded));
      if X = nil then Continue;
      if X509_STORE_add_cert(SSL_CTX_get_cert_store(Ctx), X) = 1 then Inc(Result);
      X509_free(X);
    until False;
  finally
    CertCloseStore(Store, 0);
  end;
  ERR_clear_error();                     { a root OpenSSL cannot read is left out, not an error }
end;
{$ENDIF}

function IsIpAddress(const S: string): Boolean;
var
  I, Dots: Integer;
begin
  if Pos(':', S) > 0 then Exit(True);           { IPv6 }
  Dots := 0;
  for I := 1 to Length(S) do
    if S[I] = '.' then Inc(Dots)
    else if not (S[I] in ['0'..'9']) then Exit(False);
  Result := (Dots = 3) and (Length(S) >= 7);
end;

function LastSslError: string;
var
  E: QWord;
  Buf: array[0..255] of Char;
begin
  E := ERR_get_error();
  if E = 0 then Exit('');
  ERR_error_string_n(E, @Buf[0], SizeOf(Buf));
  Result := StrPas(@Buf[0]);
end;

destructor TMvTls.Destroy;
begin
  if FSsl <> nil then SSL_free(FSsl);
  if FCtx <> nil then SSL_CTX_free(FCtx);
  inherited Destroy;
end;

function TMvTls.Connect(Fd: LongInt; const ServerName, CaFile: string): string;
var
  R, Code: LongInt;
  V: PtrInt;
begin
  if not Load then Exit(LoadProblem);
  FCtx := SSL_CTX_new(TLS_client_method());
  if FCtx = nil then Exit('cannot make a TLS context: ' + LastSslError);
  SSL_CTX_ctrl(FCtx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, nil);
  SSL_CTX_set_default_verify_paths(FCtx);
{$IFDEF WINDOWS}
  { as on Linux, the file's roots are extra ones: the system's count too }
  if (AddWindowsRoots(FCtx) = 0) and (CaFile = '') then
    Exit('cannot read Windows'' trusted root certificates');
{$ENDIF}
  if CaFile <> '' then
    if SSL_CTX_load_verify_locations(FCtx, PChar(CaFile), nil) <> 1 then
      Exit('cannot read the trusted certificates in ' + CaFile);
  SSL_CTX_set_verify(FCtx, SSL_VERIFY_PEER, nil);
  FSsl := SSL_new(FCtx);
  if FSsl = nil then Exit('cannot start TLS: ' + LastSslError);
  SSL_set_fd(FSsl, Fd);
  if IsIpAddress(ServerName) then
    X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(FSsl), PChar(ServerName))
  else
  begin
    SSL_ctrl(FSsl, SSL_CTRL_SET_TLSEXT_HOSTNAME, 0, PChar(ServerName));   { SNI }
    SSL_set1_host(FSsl, PChar(ServerName));
  end;
  R := SSL_connect(FSsl);
  if R = 1 then Exit('');
  V := SSL_get_verify_result(FSsl);
  if V <> 0 then
    Exit('the server''s certificate is not trusted for ' + ServerName + ': ' +
         StrPas(X509_verify_cert_error_string(V)));
  Code := SSL_get_error(FSsl, R);
  Result := LastSslError;
  if Result = '' then
    if Code = SSL_ERROR_SYSCALL then Result := 'the connection was closed during the handshake'
    else Result := 'handshake failed (' + IntToStr(Code) + ')';
end;

function TMvTls.Send(Buf: Pointer; N: LongInt): LongInt;
begin
  Result := SSL_write(FSsl, Buf, N);
end;

function TMvTls.Recv(Buf: Pointer; N: LongInt): LongInt;
begin
  Result := SSL_read(FSsl, Buf, N);
end;

procedure TMvTls.Shutdown;
begin
  if FSsl <> nil then SSL_shutdown(FSsl);
end;

initialization
  InitCriticalSection(LoadLock);
finalization
  DoneCriticalSection(LoadLock);
end.
