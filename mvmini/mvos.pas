{ MvOs: on Windows, the few POSIX file calls MV Mini's storage uses (what BaseUnix gives it on
  Linux), built on Win32, so MvStore and MvEngine read the same on both systems.  Linux never
  compiles this unit.

  HANDLES.  A "file descriptor" here is a Win32 HANDLE held in a cint: Windows guarantees a
  kernel handle's value fits in 32 bits (it is shared with 32-bit processes).  -1 is no handle.

  SHARING.  Every file is opened with FILE_SHARE_READ, FILE_SHARE_WRITE and FILE_SHARE_DELETE,
  as a POSIX file is: another handle may read it, and it may be renamed over or removed while
  open (Compact swaps a file a flush may still hold).  Handles are not inherited (no
  O_CLOEXEC needed).  Paths are UTF-8, with / or \ between their parts.

  FLUSHES.  fsync and fdatasync are FlushFileBuffers.  A folder is flushed the same way, through
  a handle opened with FILE_FLAG_BACKUP_SEMANTICS and the right to add a folder to it, else to
  add a file (NTFS refuses to flush a handle with read access alone, and a standard user has no
  GENERIC_WRITE on C:\), so SyncDir's ordering holds as on Linux: a name made, renamed or removed is
  durable before what depends on it.

  RENAME AND REMOVE use POSIX semantics (SetFileInformationByHandle with FileRenameInfoEx and
  FileDispositionInfoEx, Windows 10 1809 and later, on NTFS): a rename replaces a file another
  handle still holds open, and that handle goes on reading and flushing the old file; a remove
  takes the name away at once.  Plain MoveFileEx is refused while the target is open.  Where
  the file system can't do POSIX semantics, the plain calls are used.

  LOCKS.  flock is LockFileEx on one byte far past any file's end, so the lock never stops
  another program reading the file's contents (Windows' byte locks are mandatory).

  PRIVATE FILES.  Windows has no mode bits.  A file or folder made with a mode that gives the
  group and others nothing (0600, 0700: everything MV Mini makes) gets a protected ACL instead:
  full control for the user who made it, SYSTEM and the Administrators group, nothing for anyone
  else, and nothing inherited from the folder above -- as near as Windows comes to 0600 (root,
  on Linux, can read it too).  When that ACL cannot be made, such a file or folder is not made
  at all (EACCES): never silently made as the folder above says.  OthersMayUse is the other
  half: the check a secret file (a token, a TLS key) must pass, from the file's ACL -- as
  Linux's "mode and 007", anyone else who may read it, write it, or change who may.

  LINKS.  A junction or a symbolic link (a reparse point of either kind) is, to FpLstat, a link
  (S_IFLNK), not a folder or a file, as lstat says on Linux; so RemoveDirAll removes the link
  and never goes through it.  FpStat follows it.

  ERRORS.  fpgeterrno answers the Linux errno number (ESysENOENT ...) the last call's Win32
  error maps to, per thread, so FsErrText and every errno test stay as they are. }
unit MvOs;

{$mode objfpc}{$H+}

interface

uses Windows, ctypes;

type
  cint = ctypes.cint;
  TMode = LongWord;
  TSize = SizeInt;
  TSsize = SizeInt;

  Stat = record
    st_mode: LongWord;
    st_size: Int64;
    st_mtime: Int64;                             { seconds since 1970, UTC }
  end;
  TStat = Stat;
  PStat = ^Stat;

  TDir = record
    dd_fd: cint;                                 { -1: there is no handle to set flags on }
    H: THandle;                                  { FindFirstFileW's }
    First: Boolean;                              { Data holds an entry not read yet }
    Done: Boolean;
    Data: WIN32_FIND_DATAW;
  end;
  PDir = ^TDir;

  TDirent = record
    d_name: array[0..1023] of Char;              { UTF-8, NUL-ended }
  end;
  PDirent = ^TDirent;

  TTimeVal = record
    tv_sec: Int64;
    tv_usec: Int64;
  end;
  PTimeVal = ^TTimeVal;

const
  O_RDONLY = 0;
  O_WRONLY = 1;
  O_RDWR = 2;
  O_CREAT = $40;
  O_EXCL = $80;
  O_TRUNC = $200;
  O_APPEND = $400;
  O_CLOEXEC = $80000;                            { every handle is already not inherited }

  F_SETFD = 2;
  FD_CLOEXEC = 1;
  F_DUPFD_CLOEXEC = 1030;

  LOCK_SH = 1;
  LOCK_EX = 2;
  LOCK_NB = 4;
  LOCK_UN = 8;

  S_IFMT = $F000;
  S_IFDIR = $4000;
  S_IFREG = $8000;
  S_IFLNK = $A000;

  { Linux's numbers, so errno tests and messages read as there }
  ESysEPERM = 1;
  ESysENOENT = 2;
  ESysEINTR = 4;
  ESysEIO = 5;
  ESysEBADF = 9;
  ESysEAGAIN = 11;
  ESysEWOULDBLOCK = 11;
  ESysENOMEM = 12;
  ESysEACCES = 13;
  ESysEBUSY = 16;
  ESysEEXIST = 17;
  ESysEXDEV = 18;
  ESysENOTDIR = 20;
  ESysEISDIR = 21;
  ESysEINVAL = 22;
  ESysEMFILE = 24;
  ESysETXTBSY = 26;
  ESysEFBIG = 27;
  ESysENOSPC = 28;
  ESysESPIPE = 29;
  ESysEROFS = 30;
  ESysEMLINK = 31;
  ESysEPIPE = 32;
  ESysENAMETOOLONG = 36;
  ESysENOSYS = 38;
  ESysENOTEMPTY = 39;
  ESysELOOP = 40;
  ESysEMSGSIZE = 90;
  ESysEOPNOTSUPP = 95;
  ESysEAFNOSUPPORT = 97;
  ESysEADDRINUSE = 98;
  ESysEADDRNOTAVAIL = 99;
  ESysENETDOWN = 100;
  ESysENETUNREACH = 101;
  ESysECONNABORTED = 103;
  ESysECONNRESET = 104;
  ESysENOTCONN = 107;
  ESysETIMEDOUT = 110;
  ESysECONNREFUSED = 111;
  ESysEHOSTUNREACH = 113;
  ESysEINPROGRESS = 115;
  ESysEDQUOT = 122;

function fpgeterrno: LongInt;
procedure fpseterrno(E: LongInt);
{ the errno a Win32 error is, as Linux would say it }
function ErrnoOfWin(E: DWORD): LongInt;

function FpOpen(const Path: string; Flags: cint; Mode: TMode = &666): cint;
function FpClose(FD: cint): cint;
function FpRead(FD: cint; Buf: PChar; N: TSize): TSize; overload;
function FpWrite(FD: cint; Buf: PChar; N: TSize): TSize; overload;
function FpRead(FD: cint; var Buf; N: TSize): TSize; overload;
function FpWrite(FD: cint; const Buf; N: TSize): TSize; overload;
function FpPRead(FD: cint; Buf: PChar; N: TSize; Ofs: Int64): TSize;
function FpPWrite(FD: cint; Buf: PChar; N: TSize; Ofs: Int64): TSize;
function FpFtruncate(FD: cint; N: Int64): cint;
function FpFsync(FD: cint): cint;
function FpFdatasync(FD: cint): cint;
function FpFStat(FD: cint; var St: Stat): cint;
function FpStat(const Path: string; var St: Stat): cint;
function FpLstat(const Path: string; var St: Stat): cint;
function FpUnlink(const Path: string): cint;
function FpRename(const A, B: string): cint;
function FpMkdir(const Path: string; Mode: TMode): cint;
function FpRmdir(const Path: string): cint;
function FpChmod(const Path: string; Mode: TMode): cint;
function FpFcntl(FD: cint; Cmd: cint; Arg: cint): cint;
{ the same file opened anew, read and write: a file object of its own (see FLUSHES in MvStore) }
function FpReopen(FD: cint): cint;
function FpFlock(FD: cint; Op: cint): cint;
function FpOpendir(const Path: string): PDir;
function FpReaddir(var D: TDir): PDirent;
function FpClosedir(var D: TDir): cint;
function FpGetTimeOfDay(Tv: PTimeVal; Tz: Pointer): cint;
function FPS_ISDIR(M: LongWord): Boolean;
function FPS_ISREG(M: LongWord): Boolean;

{ fallocate: grow the file to Ofs + Len, the new part reading as zeros }
function c_fallocate(FD: cint; Mode: cint; Ofs, Len: Int64): cint;
{ pwritev: the pieces one after another from Ofs (not atomic, as pwritev isn't after a crash) }
function c_pwritev(FD: cint; Iov: Pointer; IovCnt: cint; Ofs: Int64): SizeInt;

{ pthreads' mutex and condition variable (GROUP COMMIT in MvEngine), as a slim reader/writer
  lock and a condition variable; M and C point to space of at least a pointer, zeroed or not }
function pthread_mutex_init(M: Pointer; Attr: Pointer): cint;
function pthread_mutex_destroy(M: Pointer): cint;
function pthread_mutex_lock(M: Pointer): cint;
function pthread_mutex_unlock(M: Pointer): cint;
function pthread_cond_init(C: Pointer; Attr: Pointer): cint;
function pthread_cond_destroy(C: Pointer): cint;
function pthread_cond_wait(C: Pointer; M: Pointer): cint;
function pthread_cond_broadcast(C: Pointer): cint;

{ SOCKETS.  The thread's last Winsock error (WSAGetLastError) as Linux's errno number, and a
  way to clear it; a socket's receive timeout running out reads as EAGAIN, as on Linux. }
function SockErrno: LongInt;
procedure ClearSockErrno;
function ErrnoOfWsa(E: LongInt): LongInt;

{ The folder this program, or this DLL, was loaded from, ending in \: where the DLLs it
  loads (OpenSSL, Lua) are taken from, by full path, never from the search path. }
function OwnFolder: string;

{ Name (a DLL) loaded from OwnFolder by its full path, given to Windows as UTF-16 (so whatever
  code page the host program runs in), its own folder searched for the DLLs it needs; 0 when it
  cannot be loaded }
function LoadOwnDll(const Name: string): PtrInt;

{ True when Path is a folder (through WidePath, so long and non-ASCII paths too) }
function IsFolder(const Path: string): Boolean;

{ PRIVATE FILES: True when the ACL of Path lets someone other than its owner, the current user,
  SYSTEM and Administrators read it, write to it, delete it or change its ACL or owner (a
  missing ACL lets everyone); Known is False when the ACL could not be read, which callers treat
  as not private. }
function OthersMayUse(const Path: string; out Known: Boolean): Boolean;

{ a path as Win32's wide functions take it }
function WidePath(const Path: string): UnicodeString;

implementation

threadvar
  LastErrno: LongInt;

{ STRINGS.  MV Mini's strings hold UTF-8, as on Linux, whatever code page the program runs in.
  UTF8Encode's result is marked UTF-8, and assigning it to a string would convert it to the
  program's code page (tried: in a program without the UTF-8 manifest, 1252, Cyrillic became
  ?), so U8 keeps the UTF-8 bytes and only marks them as the string's own. }
function U8(const W: UnicodeString): string;
var
  R: RawByteString;
begin
  R := UTF8Encode(W);
  SetCodePage(R, DefaultSystemCodePage, False);
  Result := R;
end;

{ ---------------------------------------------------------------- private files }

function OpenProcessToken(P: THandle; Access: DWORD; var Tok: THandle): BOOL; stdcall; external 'advapi32';
function GetTokenInformation(Tok: THandle; Cls: DWORD; Info: Pointer; Len: DWORD; var Ret: DWORD): BOOL;
  stdcall; external 'advapi32';
function ConvertSidToStringSidW(Sid: Pointer; var Str: PWideChar): BOOL; stdcall; external 'advapi32';
function ConvertStringSecurityDescriptorToSecurityDescriptorW(Str: PWideChar; Rev: DWORD; var SD: Pointer;
  Size: PDWORD): BOOL; stdcall; external 'advapi32';
function GetNamedSecurityInfoW(Name: PWideChar; ObjType: DWORD; Info: DWORD; Owner, Group, Dacl, Sacl: PPointer;
  var SD: Pointer): DWORD; stdcall; external 'advapi32';
function GetAce(Acl: Pointer; Index: DWORD; var Ace: Pointer): BOOL; stdcall; external 'advapi32';

const
  TOKEN_QUERY_ = 8;
  TOKEN_USER_CLASS = 1;
  SE_FILE_OBJECT_ = 1;
  OWNER_INFO = 1;
  DACL_INFO = 4;
  ACE_ALLOWED = 0;
  ACE_DENIED = 1;
  ACE_INHERIT_ONLY = 8;
  { GENERIC_READ, GENERIC_WRITE, GENERIC_ALL, FILE_READ_DATA, FILE_WRITE_DATA, FILE_APPEND_DATA,
    DELETE, WRITE_DAC, WRITE_OWNER: any of them makes a secret file someone else's too }
  USE_RIGHTS = DWORD($80000000) or DWORD($40000000) or DWORD($10000000) or 1 or 2 or 4 or
               DWORD($00010000) or DWORD($00040000) or DWORD($00080000);

type
  TAclHead = packed record
    Rev, Sbz1: Byte;
    Size, Count, Sbz2: Word;
  end;
  PAclHead = ^TAclHead;
  TAceHead = packed record
    AceType, Flags: Byte;
    Size: Word;
    Mask: DWORD;
    SidStart: DWORD;
  end;
  PAceHead = ^TAceHead;

var
  UserSid: string = '';                          { the current user's SID, as text }
  PrivFileSA, PrivDirSA: TSecurityAttributes;
  PrivReady: Boolean = False;

function SidText(Sid: Pointer): string;
var
  W: PWideChar;
begin
  Result := '';
  W := nil;
  if (Sid <> nil) and ConvertSidToStringSidW(Sid, W) then
  begin
    Result := U8(UnicodeString(W));
    LocalFree(HLOCAL(W));
  end;
end;

procedure MakePrivate;
var
  Tok: THandle;
  Buf: array[0..511] of Byte;
  N: DWORD;
  SD: Pointer;
  F, D: UnicodeString;
begin
  Tok := 0;
  if OpenProcessToken(GetCurrentProcess, TOKEN_QUERY_, Tok) then
  begin
    N := 0;
    if GetTokenInformation(Tok, TOKEN_USER_CLASS, @Buf[0], SizeOf(Buf), N) then
      UserSid := SidText(PPointer(@Buf[0])^);   { TOKEN_USER starts with the SID's address }
    CloseHandle(Tok);
  end;
  if UserSid = '' then Exit;                     { then files are made as the folder says }
  F := UnicodeString('D:P(A;;FA;;;' + UserSid + ')(A;;FA;;;SY)(A;;FA;;;BA)');
  D := UnicodeString('D:P(A;OICI;FA;;;' + UserSid + ')(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)');
  SD := nil;
  if not ConvertStringSecurityDescriptorToSecurityDescriptorW(PWideChar(F), 1, SD, nil) then Exit;
  PrivFileSA.nLength := SizeOf(PrivFileSA);
  PrivFileSA.lpSecurityDescriptor := SD;
  PrivFileSA.bInheritHandle := False;
  SD := nil;
  if not ConvertStringSecurityDescriptorToSecurityDescriptorW(PWideChar(D), 1, SD, nil) then Exit;
  PrivDirSA.nLength := SizeOf(PrivDirSA);
  PrivDirSA.lpSecurityDescriptor := SD;
  PrivDirSA.bInheritHandle := False;
  PrivReady := True;
end;

{ the security a new file or folder gets for Mode: private, or nil (as the folder above says);
  False when it must be private and cannot be (see PRIVATE FILES) }
function SecurityFor(Mode: TMode; IsDir: Boolean; out SA: PSecurityAttributes): Boolean;
begin
  SA := nil;
  if (Mode and &077) <> 0 then Exit(True);
  if not PrivReady then
  begin
    LastErrno := ESysEACCES;
    Exit(False);
  end;
  if IsDir then SA := @PrivDirSA else SA := @PrivFileSA;
  Result := True;
end;

function OthersMayUse(const Path: string; out Known: Boolean): Boolean;
var
  W: UnicodeString;
  SD, Owner, Dacl, Ace: Pointer;
  I: LongInt;
  A: PAceHead;
  Who, OwnerSid: string;
begin
  Known := False;
  Result := True;
  W := WidePath(Path);
  SD := nil; Owner := nil; Dacl := nil;
  if GetNamedSecurityInfoW(PWideChar(W), SE_FILE_OBJECT_, OWNER_INFO or DACL_INFO, @Owner, nil, @Dacl, nil, SD) <> 0 then
    Exit;
  try
    Known := True;
    if Dacl = nil then Exit(True);               { no ACL at all: everyone may }
    { the owner may always change the ACL: it must be me, SYSTEM or Administrators }
    OwnerSid := SidText(Owner);
    if (OwnerSid = '') or not ((OwnerSid = UserSid) or (OwnerSid = 'S-1-5-18') or (OwnerSid = 'S-1-5-32-544')) then
      Exit(True);
    for I := 0 to PAclHead(Dacl)^.Count - 1 do
    begin
      Ace := nil;
      if not GetAce(Dacl, I, Ace) then Exit(True);
      A := PAceHead(Ace);
      if (A^.Flags and ACE_INHERIT_ONLY) <> 0 then Continue;
      if A^.AceType = ACE_DENIED then Continue;
      if A^.AceType <> ACE_ALLOWED then Exit(True);    { a kind this does not read: assume the worst }
      if (A^.Mask and USE_RIGHTS) = 0 then Continue;
      Who := SidText(@A^.SidStart);
      if Who = '' then Exit(True);               { cannot say who: assume the worst }
      if (Who = OwnerSid) or (Who = UserSid) or (Who = 'S-1-5-18') or (Who = 'S-1-5-32-544') or
         (Who = 'S-1-3-4') then Continue;        { the owner, me, SYSTEM, Administrators, OWNER RIGHTS }
      Exit(True);
    end;
    Result := False;
  finally
    LocalFree(HLOCAL(SD));
  end;
end;

function WSAGetLastError: LongInt; stdcall; external 'ws2_32';
procedure WSASetLastError(E: LongInt); stdcall; external 'ws2_32';

function ErrnoOfWsa(E: LongInt): LongInt;
begin
  case E of
    0: Result := 0;
    10004: Result := ESysEINTR;                  { WSAEINTR }
    10009: Result := ESysEBADF;                  { WSAEBADF }
    10013: Result := ESysEACCES;                 { WSAEACCES }
    10022: Result := ESysEINVAL;                 { WSAEINVAL }
    10024: Result := ESysEMFILE;                 { WSAEMFILE }
    10035: Result := ESysEAGAIN;                 { WSAEWOULDBLOCK }
    10036: Result := ESysEINPROGRESS;            { WSAEINPROGRESS }
    10040: Result := ESysEMSGSIZE;               { WSAEMSGSIZE }
    10047: Result := ESysEAFNOSUPPORT;           { WSAEAFNOSUPPORT }
    10048: Result := ESysEADDRINUSE;             { WSAEADDRINUSE }
    10049: Result := ESysEADDRNOTAVAIL;          { WSAEADDRNOTAVAIL }
    10050: Result := ESysENETDOWN;               { WSAENETDOWN }
    10051: Result := ESysENETUNREACH;            { WSAENETUNREACH }
    10053: Result := ESysECONNABORTED;           { WSAECONNABORTED }
    10054: Result := ESysECONNRESET;             { WSAECONNRESET }
    10057: Result := ESysENOTCONN;               { WSAENOTCONN }
    10058: Result := ESysEPIPE;                  { WSAESHUTDOWN }
    10060: Result := ESysEAGAIN;                 { WSAETIMEDOUT: SO_RCVTIMEO ran out }
    10061: Result := ESysECONNREFUSED;           { WSAECONNREFUSED }
    10065: Result := ESysEHOSTUNREACH;           { WSAEHOSTUNREACH }
  else
    Result := ESysEIO;
  end;
end;

function SockErrno: LongInt;
begin
  Result := ErrnoOfWsa(WSAGetLastError);
end;

procedure ClearSockErrno;
begin
  WSASetLastError(0);
end;

function OwnFolder: string;
var
  Buf: array[0..32767] of WideChar;
  N, I: DWORD;
  S: UnicodeString;
begin
  N := GetModuleFileNameW(HInstance, @Buf[0], Length(Buf));
  SetString(S, PWideChar(@Buf[0]), N);
  I := Length(S);
  while (I > 0) and (S[I] <> '\') and (S[I] <> '/') do Dec(I);
  Result := U8(Copy(S, 1, I));
end;

function LoadLibraryExW_(Name: PWideChar; F: THandle; Flags: DWORD): THandle; stdcall;
  external 'kernel32' name 'LoadLibraryExW';

function LoadOwnDll(const Name: string): PtrInt;
const
  LOAD_WITH_ALTERED_SEARCH_PATH = 8;
var
  Dir: string;
begin
  { by full path only: with no folder to name, a bare name would be looked for on the search path }
  Dir := OwnFolder;
  if Dir = '' then Exit(0);
  Result := PtrInt(LoadLibraryExW_(PWideChar(WidePath(Dir + Name)), 0, LOAD_WITH_ALTERED_SEARCH_PATH));   { see STRINGS }
end;

{ not in FPC 3.2.2's Windows unit }
const
  FILE_FLAG_OPEN_REPARSE_POINT = $00200000;
  DIR_ADD_FILE = 2;                              { FILE_ADD_FILE (FILE_WRITE_DATA) }
  DIR_ADD_SUBDIR = 4;                            { FILE_ADD_SUBDIRECTORY (FILE_APPEND_DATA) }
  ACCESS_SYNC = $00100000;                       { SYNCHRONIZE }
  REPARSE_SYMLINK = $A000000C;
  REPARSE_JUNCTION = $A0000003;                  { IO_REPARSE_TAG_MOUNT_POINT }
  CLASS_END_OF_FILE = 6;                         { FileEndOfFileInfo }

function SetFileInformationByHandle(Hd: THandle; Cls: DWORD; Info: Pointer; Size: DWORD): BOOL;
  stdcall; external 'kernel32';

function Fail: cint; forward;

procedure InitializeSRWLock(L: Pointer); stdcall; external 'kernel32';
procedure AcquireSRWLockExclusive(L: Pointer); stdcall; external 'kernel32';
procedure ReleaseSRWLockExclusive(L: Pointer); stdcall; external 'kernel32';
procedure InitializeConditionVariable(C: Pointer); stdcall; external 'kernel32';
function SleepConditionVariableSRW(C, L: Pointer; Ms: DWORD; Flags: ULONG): BOOL; stdcall; external 'kernel32';
procedure WakeAllConditionVariable(C: Pointer); stdcall; external 'kernel32';

function pthread_mutex_init(M: Pointer; Attr: Pointer): cint;
begin
  InitializeSRWLock(M);
  Result := 0;
end;

function pthread_mutex_destroy(M: Pointer): cint;
begin
  Result := 0;
end;

function pthread_mutex_lock(M: Pointer): cint;
begin
  AcquireSRWLockExclusive(M);
  Result := 0;
end;

function pthread_mutex_unlock(M: Pointer): cint;
begin
  ReleaseSRWLockExclusive(M);
  Result := 0;
end;

function pthread_cond_init(C: Pointer; Attr: Pointer): cint;
begin
  InitializeConditionVariable(C);
  Result := 0;
end;

function pthread_cond_destroy(C: Pointer): cint;
begin
  Result := 0;
end;

function pthread_cond_wait(C: Pointer; M: Pointer): cint;
begin
  if SleepConditionVariableSRW(C, M, INFINITE, 0) then Result := 0 else Result := Fail;
end;

function pthread_cond_broadcast(C: Pointer): cint;
begin
  WakeAllConditionVariable(C);
  Result := 0;
end;

function fpgeterrno: LongInt;
begin
  Result := LastErrno;
end;

procedure fpseterrno(E: LongInt);
begin
  LastErrno := E;
end;

function ErrnoOfWin(E: DWORD): LongInt;
begin
  case E of
    0: Result := 0;
    ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND, ERROR_INVALID_DRIVE, ERROR_INVALID_NAME,
    ERROR_DIRECTORY: Result := ESysENOENT;
    { a share that does not answer says nothing of what is on it }
    ERROR_BAD_NETPATH, ERROR_BAD_NET_NAME: Result := ESysEIO;
    ERROR_ACCESS_DENIED, ERROR_INVALID_ACCESS, ERROR_PRIVILEGE_NOT_HELD: Result := ESysEACCES;
    ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION, ERROR_BUSY, ERROR_USER_MAPPED_FILE: Result := ESysEBUSY;
    ERROR_FILE_EXISTS, ERROR_ALREADY_EXISTS: Result := ESysEEXIST;
    ERROR_NOT_SAME_DEVICE: Result := ESysEXDEV;
    ERROR_DIR_NOT_EMPTY: Result := ESysENOTEMPTY;
    ERROR_FILENAME_EXCED_RANGE, ERROR_BUFFER_OVERFLOW: Result := ESysENAMETOOLONG;
    ERROR_DISK_FULL, ERROR_HANDLE_DISK_FULL, 1295 { ERROR_DISK_QUOTA_EXCEEDED }: Result := ESysENOSPC;
    ERROR_WRITE_PROTECT: Result := ESysEROFS;
    ERROR_INVALID_HANDLE: Result := ESysEBADF;
    ERROR_NOT_SUPPORTED, ERROR_INVALID_FUNCTION, ERROR_CALL_NOT_IMPLEMENTED: Result := ESysEOPNOTSUPP;
    ERROR_NEGATIVE_SEEK, ERROR_SEEK: Result := ESysEINVAL;
    ERROR_BROKEN_PIPE, ERROR_NO_DATA: Result := ESysEPIPE;
    ERROR_NOT_ENOUGH_MEMORY, ERROR_OUTOFMEMORY: Result := ESysENOMEM;
    ERROR_TOO_MANY_OPEN_FILES: Result := ESysEMFILE;
    ERROR_INVALID_PARAMETER: Result := ESysEINVAL;
  else
    Result := ESysEIO;
  end;
end;

{ fails with the thread's Win32 error, as -1 }
function Fail: cint;
begin
  LastErrno := ErrnoOfWin(GetLastError);
  Result := -1;
end;

function GetFullPathNameW_(Name: PWideChar; Len: DWORD; Buf: PWideChar; FilePart: Pointer): DWORD; stdcall;
  external 'kernel32' name 'GetFullPathNameW';

{ LONG PATHS.  A path whose whole form (GetFullPathNameW: the current folder put in front, / to
  \, . and .. resolved) is 248 characters or more (where a folder stops working) is given to
  Win32 in its \\?\ form, so it works whether or not long paths are turned on in the registry
  (tried: they are off as Windows comes, and the manifest alone does not do it).  A short
  relative path can have a long whole form, so the test is on that. }
function WidePath(const Path: string): UnicodeString;
var
  Full: UnicodeString;
  N: DWORD;
begin
  Result := UTF8Decode(Path);
  if (Result = '') or (Copy(Result, 1, 4) = '\\?\') then Exit;
  N := GetFullPathNameW_(PWideChar(Result), 0, nil, nil);
  if (N < 248) and (Length(Result) < 248) then Exit;   { N counts the closing #0 }
  if N = 0 then Exit;
  SetLength(Full, N);
  N := GetFullPathNameW_(PWideChar(Result), N, PWideChar(Full), nil);
  if (N = 0) or (N >= DWORD(Length(Full))) then Exit;
  SetLength(Full, N);
  if Copy(Full, 1, 4) = '\\.\' then Exit;                  { a device: \\.\NUL }
  if Copy(Full, 1, 2) = '\\' then Result := '\\?\UNC\' + Copy(Full, 3, MaxInt)   { \\server\share }
  else Result := '\\?\' + Full;
end;

function H(FD: cint): THandle; inline;
begin
  Result := THandle(PtrInt(FD));
end;

function FileTimeToUnix(const F: FILETIME): Int64;
begin
  Result := ((Int64(F.dwHighDateTime) shl 32) or F.dwLowDateTime) div 10000000 - 11644473600;
end;

function FpOpen(const Path: string; Flags: cint; Mode: TMode): cint;
var
  Access, Disp, Attr, A: DWORD;
  Hd: THandle;
  W: UnicodeString;
  SA: PSecurityAttributes;
begin
  if (Flags and O_APPEND) <> 0 then
  begin
    LastErrno := ESysEINVAL;                     { not done here: refused rather than ignored }
    Exit(-1);
  end;
  W := WidePath(Path);
  case Flags and 3 of
    O_WRONLY: Access := GENERIC_WRITE;
    O_RDWR: Access := GENERIC_READ or GENERIC_WRITE;
  else
    Access := GENERIC_READ;
  end;
  if (Flags and O_CREAT) <> 0 then
  begin
    if (Flags and O_EXCL) <> 0 then Disp := CREATE_NEW
    else if (Flags and O_TRUNC) <> 0 then Disp := CREATE_ALWAYS
    else Disp := OPEN_ALWAYS;
  end
  else if (Flags and O_TRUNC) <> 0 then Disp := TRUNCATE_EXISTING
  else Disp := OPEN_EXISTING;
  Attr := FILE_ATTRIBUTE_NORMAL;
  { a folder opens only to be flushed (SyncDir) }
  A := GetFileAttributesW(PWideChar(W));
  if (A <> INVALID_FILE_ATTRIBUTES) and ((A and FILE_ATTRIBUTE_DIRECTORY) <> 0) then
  begin
    if (Flags and 3) <> O_RDONLY then
    begin
      LastErrno := ESysEISDIR;
      Exit(-1);
    end;
    Attr := FILE_FLAG_BACKUP_SEMANTICS;
    { see FLUSHES: the least that lets NTFS flush it -- the right to add a folder to it (tried: a
      standard user may flush C:\ so, not with GENERIC_WRITE, nor with read access alone) }
    Access := DIR_ADD_SUBDIR or ACCESS_SYNC;
    Disp := OPEN_EXISTING;
  end;
  SA := nil;
  if ((Flags and O_CREAT) <> 0) and (Attr <> FILE_FLAG_BACKUP_SEMANTICS) and not SecurityFor(Mode, False, SA) then
    Exit(-1);
  Hd := CreateFileW(PWideChar(W), Access, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
                    SA, Disp, Attr, 0);
  if (Hd = INVALID_HANDLE_VALUE) and (Attr = FILE_FLAG_BACKUP_SEMANTICS) and (GetLastError = ERROR_ACCESS_DENIED) then
  begin
    { a folder that lets this user add files but not folders: flushed through that right }
    Access := DIR_ADD_FILE or ACCESS_SYNC;
    Hd := CreateFileW(PWideChar(W), Access, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
                      nil, Disp, Attr, 0);
  end;
  if Hd = INVALID_HANDLE_VALUE then Exit(Fail);
  Result := cint(PtrInt(Hd));
end;

function FpClose(FD: cint): cint;
begin
  if CloseHandle(H(FD)) then Result := 0 else Result := Fail;
end;

function FpRead(FD: cint; Buf: PChar; N: TSize): TSize;
var
  Got: DWORD;
begin
  if N > $40000000 then N := $40000000;
  Got := 0;
  if not ReadFile(H(FD), Buf^, DWORD(N), Got, nil) then
  begin
    if GetLastError = ERROR_HANDLE_EOF then Exit(0);
    if GetLastError = ERROR_BROKEN_PIPE then Exit(0);
    Exit(Fail);
  end;
  Result := Got;
end;

function FpWrite(FD: cint; Buf: PChar; N: TSize): TSize;
var
  Put: DWORD;
begin
  if N > $40000000 then N := $40000000;
  Put := 0;
  if not WriteFile(H(FD), Buf^, DWORD(N), Put, nil) then Exit(Fail);
  Result := Put;
end;

function FpRead(FD: cint; var Buf; N: TSize): TSize;
begin
  Result := FpRead(FD, PChar(@Buf), N);
end;

function FpWrite(FD: cint; const Buf; N: TSize): TSize;
begin
  Result := FpWrite(FD, PChar(@Buf), N);
end;

function FpPRead(FD: cint; Buf: PChar; N: TSize; Ofs: Int64): TSize;
var
  Ov: TOverlapped;
  Got: DWORD;
begin
  if N > $40000000 then N := $40000000;
  FillChar(Ov, SizeOf(Ov), 0);
  Ov.Offset := DWORD(Ofs and $FFFFFFFF);
  Ov.OffsetHigh := DWORD(Ofs shr 32);
  Got := 0;
  if not ReadFile(H(FD), Buf^, DWORD(N), Got, @Ov) then
  begin
    if GetLastError = ERROR_HANDLE_EOF then Exit(0);
    Exit(Fail);
  end;
  Result := Got;
end;

function FpPWrite(FD: cint; Buf: PChar; N: TSize; Ofs: Int64): TSize;
var
  Ov: TOverlapped;
  Put: DWORD;
begin
  if N > $40000000 then N := $40000000;
  FillChar(Ov, SizeOf(Ov), 0);
  Ov.Offset := DWORD(Ofs and $FFFFFFFF);
  Ov.OffsetHigh := DWORD(Ofs shr 32);
  Put := 0;
  if not WriteFile(H(FD), Buf^, DWORD(N), Put, @Ov) then Exit(Fail);
  Result := Put;
end;

function FpFtruncate(FD: cint; N: Int64): cint;
var
  Info: Int64;                                   { FILE_END_OF_FILE_INFO }
begin
  Info := N;
  if SetFileInformationByHandle(H(FD), CLASS_END_OF_FILE, @Info, SizeOf(Info)) then Result := 0
  else Result := Fail;
end;

function FpFsync(FD: cint): cint;
begin
  if FlushFileBuffers(H(FD)) then Exit(0);
  Result := Fail;
end;

function FpFdatasync(FD: cint): cint;
begin
  Result := FpFsync(FD);
end;

function AttrMode(Attr: DWORD): LongWord;
begin
  if (Attr and FILE_ATTRIBUTE_DIRECTORY) <> 0 then Result := S_IFDIR or &700
  else Result := S_IFREG or &600;
end;

function FpFStat(FD: cint; var St: Stat): cint;
var
  I: BY_HANDLE_FILE_INFORMATION;
begin
  if not GetFileInformationByHandle(H(FD), I) then Exit(Fail);
  St.st_mode := AttrMode(I.dwFileAttributes);
  St.st_size := (Int64(I.nFileSizeHigh) shl 32) or I.nFileSizeLow;
  St.st_mtime := FileTimeToUnix(I.ftLastWriteTime);
  Result := 0;
end;

function FpStat(const Path: string; var St: Stat): cint;
var
  D: WIN32_FILE_ATTRIBUTE_DATA;
  W: UnicodeString;
  Hd: THandle;
begin
  W := WidePath(Path);
  if not GetFileAttributesExW(PWideChar(W), GetFileExInfoStandard, @D) then Exit(Fail);
  if (D.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT) <> 0 then
  begin
    { a link: what it points at (CreateFileW follows it) }
    Hd := CreateFileW(PWideChar(W), 0, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
                      OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0);
    if Hd = INVALID_HANDLE_VALUE then Exit(Fail);
    Result := FpFStat(cint(PtrInt(Hd)), St);
    CloseHandle(Hd);
    Exit;
  end;
  St.st_mode := AttrMode(D.dwFileAttributes);
  St.st_size := (Int64(D.nFileSizeHigh) shl 32) or D.nFileSizeLow;
  St.st_mtime := FileTimeToUnix(D.ftLastWriteTime);
  Result := 0;
end;

{ the reparse tag of Path, a reparse point (0 when it can't be read) }
function ReparseTag(const W: UnicodeString): DWORD;
var
  F: WIN32_FIND_DATAW;
  Hd: THandle;
begin
  Result := 0;
  Hd := FindFirstFileW(PWideChar(W), F);
  if Hd = INVALID_HANDLE_VALUE then Exit;
  Result := F.dwReserved0;
  Windows.FindClose(Hd);
end;

{ the thing itself, a link not followed (see LINKS) }
function FpLstat(const Path: string; var St: Stat): cint;
var
  D: WIN32_FILE_ATTRIBUTE_DATA;
  W: UnicodeString;
  T: DWORD;
begin
  W := WidePath(Path);
  if not GetFileAttributesExW(PWideChar(W), GetFileExInfoStandard, @D) then Exit(Fail);
  St.st_mode := AttrMode(D.dwFileAttributes);
  St.st_size := (Int64(D.nFileSizeHigh) shl 32) or D.nFileSizeLow;
  St.st_mtime := FileTimeToUnix(D.ftLastWriteTime);
  if (D.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT) <> 0 then
  begin
    T := ReparseTag(W);
    if (T = REPARSE_SYMLINK) or (T = REPARSE_JUNCTION) then St.st_mode := S_IFLNK or &777;
  end;
  Result := 0;
end;

const
  ACCESS_DELETE = $00010000;
  ACCESS_SYNCHRONIZE = $00100000;
  CLASS_DISPOSITION_EX = 21;                     { FileDispositionInfoEx }
  CLASS_RENAME_EX = 22;                          { FileRenameInfoEx }
  DISPOSITION_DELETE = 1;
  DISPOSITION_POSIX = 2;
  DISPOSITION_IGNORE_READONLY = $10;             { FILE_DISPOSITION_FLAG_IGNORE_READONLY_ATTRIBUTE }
  RENAME_REPLACE = 1;
  RENAME_POSIX = 2;
  MOVE_WRITE_THROUGH = 8;

type
  TRenameInfoEx = record
    Flags: DWORD;
    RootDirectory: THandle;
    FileNameLength: DWORD;                       { in bytes }
    FileName: array[0..0] of WideChar;           { more follow }
  end;
  PRenameInfoEx = ^TRenameInfoEx;

{ the file system said no to POSIX semantics: try the plain call }
function NoPosix(E: DWORD): Boolean;
begin
  Result := (E = ERROR_INVALID_PARAMETER) or (E = ERROR_NOT_SUPPORTED) or
            (E = ERROR_INVALID_FUNCTION) or (E = ERROR_CALL_NOT_IMPLEMENTED);
end;

{ a handle for renaming or removing Path (a file or a folder) }
function OpenForDelete(const W: UnicodeString): THandle;
begin
  Result := CreateFileW(PWideChar(W), ACCESS_DELETE or ACCESS_SYNCHRONIZE,
                        FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil, OPEN_EXISTING,
                        FILE_FLAG_BACKUP_SEMANTICS or FILE_FLAG_OPEN_REPARSE_POINT, 0);
end;

function FpUnlink(const Path: string): cint;
var
  W: UnicodeString;
  Hd: THandle;
  Fl: DWORD;
  E: DWORD;
  St: Stat;
begin
  W := WidePath(Path);
  FillChar(St, SizeOf(St), 0);
  if FpLstat(Path, St) <> 0 then St.st_mode := 0;          { also says below whether it is a link }
  if FPS_ISDIR(St.st_mode) then
  begin
    LastErrno := ESysEISDIR;
    Exit(-1);
  end;
  Hd := OpenForDelete(W);
  if Hd = INVALID_HANDLE_VALUE then Exit(Fail);
  { a read-only file goes too, as unlink removes it on Linux }
  Fl := DISPOSITION_DELETE or DISPOSITION_POSIX or DISPOSITION_IGNORE_READONLY;
  if SetFileInformationByHandle(Hd, CLASS_DISPOSITION_EX, @Fl, SizeOf(Fl)) then
  begin
    CloseHandle(Hd);
    Exit(0);
  end;
  E := GetLastError;
  CloseHandle(Hd);
  if not NoPosix(E) then
  begin
    SetLastError(E);
    Exit(Fail);
  end;
  if DeleteFileW(PWideChar(W)) then Result := 0
  else if (St.st_mode and S_IFMT) = S_IFLNK then
  begin
    { a junction or a folder link is removed as a folder, never what it points at }
    if RemoveDirectoryW(PWideChar(W)) then Result := 0 else Result := Fail;
  end
  else Result := Fail;
end;

function FpRename(const A, B: string): cint;
var
  WA, WB: UnicodeString;
  Hd: THandle;
  Buf: array of Byte;
  Ri: PRenameInfoEx;
  N: SizeInt;
  E: DWORD;
begin
  WA := WidePath(A);
  WB := WidePath(B);
  Hd := OpenForDelete(WA);
  if Hd = INVALID_HANDLE_VALUE then Exit(Fail);
  N := Length(WB) * SizeOf(WideChar);
  SetLength(Buf, SizeOf(TRenameInfoEx) + N);
  FillChar(Buf[0], Length(Buf), 0);
  Ri := PRenameInfoEx(@Buf[0]);
  Ri^.Flags := RENAME_REPLACE or RENAME_POSIX;
  Ri^.RootDirectory := 0;
  Ri^.FileNameLength := N;
  if N > 0 then Move(WB[1], Ri^.FileName[0], N);
  if SetFileInformationByHandle(Hd, CLASS_RENAME_EX, Ri, Length(Buf)) then
  begin
    CloseHandle(Hd);
    Exit(0);
  end;
  E := GetLastError;
  CloseHandle(Hd);
  if not NoPosix(E) then
  begin
    SetLastError(E);
    Exit(Fail);
  end;
  if MoveFileExW(PWideChar(WA), PWideChar(WB), MOVEFILE_REPLACE_EXISTING or MOVE_WRITE_THROUGH) then
    Result := 0
  else
    Result := Fail;
end;

function FpMkdir(const Path: string; Mode: TMode): cint;
var
  W: UnicodeString;
  SA: PSecurityAttributes;
begin
  W := WidePath(Path);
  if not SecurityFor(Mode, True, SA) then Exit(-1);
  if CreateDirectoryW(PWideChar(W), SA) then Result := 0 else Result := Fail;
end;

function FpRmdir(const Path: string): cint;
var
  W: UnicodeString;
begin
  W := WidePath(Path);
  if RemoveDirectoryW(PWideChar(W)) then Result := 0 else Result := Fail;
end;

{ Windows has no mode bits, and this does not pretend to set them: it fails (ENOSYS), so no caller
  takes a file for private that is not.  MV Mini gives its private files an access list when it
  makes them (see PRIVATE FILES) }
function FpChmod(const Path: string; Mode: TMode): cint;
begin
  LastErrno := ESysENOSYS;
  Result := -1;
end;

function ReOpenFile(Hd: THandle; Access, Share, Flags: DWORD): THandle; stdcall; external 'kernel32';

function FpReopen(FD: cint): cint;
var
  D: THandle;
begin
  D := ReOpenFile(H(FD), GENERIC_READ or GENERIC_WRITE, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, 0);
  if D = INVALID_HANDLE_VALUE then Exit(Fail);
  Result := cint(PtrInt(D));
end;

function FpFcntl(FD: cint; Cmd: cint; Arg: cint): cint;
var
  D: THandle;
begin
  case Cmd of
    F_DUPFD_CLOEXEC:
      begin
        D := 0;
        if not DuplicateHandle(GetCurrentProcess, H(FD), GetCurrentProcess, @D, 0, False,
                               DUPLICATE_SAME_ACCESS) then Exit(Fail);
        Result := cint(PtrInt(D));
      end;
    F_SETFD: Result := 0;
  else
    LastErrno := ESysEINVAL;
    Result := -1;
  end;
end;

const
  LOCK_AT_LOW = 0;
  LOCK_AT_HIGH = $7FFFFFF0;                      { far past the end of any file }

function FpFlock(FD: cint; Op: cint): cint;
var
  Ov: TOverlapped;
  Fl: DWORD;
begin
  FillChar(Ov, SizeOf(Ov), 0);
  Ov.Offset := LOCK_AT_LOW;
  Ov.OffsetHigh := LOCK_AT_HIGH;
  if (Op and LOCK_UN) <> 0 then
  begin
    if UnlockFileEx(H(FD), 0, 1, 0, @Ov) then Exit(0);
    if GetLastError = 158 { ERROR_NOT_LOCKED } then Exit(0);   { as flock: unlocking what is not locked is no error }
    Exit(Fail);
  end;
  Fl := 0;
  if (Op and LOCK_EX) <> 0 then Fl := Fl or LOCKFILE_EXCLUSIVE_LOCK;
  if (Op and LOCK_NB) <> 0 then Fl := Fl or LOCKFILE_FAIL_IMMEDIATELY;
  if LockFileEx(H(FD), Fl, 0, 1, 0, @Ov) then Exit(0);
  Result := Fail;
  if LastErrno = ESysEBUSY then LastErrno := ESysEWOULDBLOCK;
end;

function NameOf(const D: TDir): string;
begin
  Result := U8(UnicodeString(PWideChar(@D.Data.cFileName[0])));
end;

function FpOpendir(const Path: string): PDir;
var
  W: UnicodeString;
  D: PDir;
begin
  W := WidePath(Path) + '\*';
  New(D);
  FillChar(D^, SizeOf(D^), 0);
  D^.dd_fd := -1;
  D^.H := FindFirstFileW(PWideChar(W), D^.Data);
  if D^.H = INVALID_HANDLE_VALUE then
  begin
    if GetLastError = ERROR_FILE_NOT_FOUND then
      D^.Done := True                            { an empty folder (not even . and ..) }
    else
    begin
      Fail;
      Dispose(D);
      Exit(nil);
    end;
  end
  else
    D^.First := True;
  Result := D;
end;

threadvar
  DirEnt: TDirent;

function FpReaddir(var D: TDir): PDirent;
var
  S: string;
  N: SizeInt;
begin
  if D.Done then Exit(nil);
  if D.First then D.First := False
  else if not FindNextFileW(D.H, D.Data) then
  begin
    { the end of the folder is ERROR_NO_MORE_FILES (errno left 0, as readdir does); anything
      else is an error, said in errno }
    if GetLastError = ERROR_NO_MORE_FILES then LastErrno := 0 else LastErrno := ErrnoOfWin(GetLastError);
    D.Done := True;
    Exit(nil);
  end;
  S := NameOf(D);
  N := Length(S);
  if N > High(DirEnt.d_name) then N := High(DirEnt.d_name);
  if N > 0 then Move(S[1], DirEnt.d_name[0], N);
  DirEnt.d_name[N] := #0;
  Result := @DirEnt;
end;

function FpClosedir(var D: TDir): cint;
var
  P: PDir;
begin
  if (D.H <> 0) and (D.H <> INVALID_HANDLE_VALUE) then Windows.FindClose(D.H);
  P := @D;
  Dispose(P);
  Result := 0;
end;

function FpGetTimeOfDay(Tv: PTimeVal; Tz: Pointer): cint;
var
  F: FILETIME;
  T: Int64;
begin
  GetSystemTimeAsFileTime(F);
  T := ((Int64(F.dwHighDateTime) shl 32) or F.dwLowDateTime) - Int64(116444736000000000);
  Tv^.tv_sec := T div 10000000;
  Tv^.tv_usec := (T mod 10000000) div 10;
  Result := 0;
end;

function IsFolder(const Path: string): Boolean;
var
  St: Stat;
begin
  FillChar(St, SizeOf(St), 0);
  Result := (FpStat(Path, St) = 0) and FPS_ISDIR(St.st_mode);
end;

function FPS_ISDIR(M: LongWord): Boolean;
begin
  Result := (M and S_IFMT) = S_IFDIR;
end;

function FPS_ISREG(M: LongWord): Boolean;
begin
  Result := (M and S_IFMT) = S_IFREG;
end;

function c_fallocate(FD: cint; Mode: cint; Ofs, Len: Int64): cint;
var
  St: Stat;
begin
  if FpFStat(FD, St) <> 0 then Exit(-1);
  if St.st_size >= Ofs + Len then Exit(0);
  Result := FpFtruncate(FD, Ofs + Len);          { NTFS reads a grown part as zeros }
end;

type
  TIoVecW = record
    Base: Pointer;
    Len: SizeUInt;
  end;
  PIoVecW = ^TIoVecW;

function c_pwritev(FD: cint; Iov: Pointer; IovCnt: cint; Ofs: Int64): SizeInt;
var
  I: LongInt;
  V: PIoVecW;
  Done, W: SizeInt;
begin
  Done := 0;
  V := PIoVecW(Iov);
  for I := 0 to IovCnt - 1 do
  begin
    if V[I].Len > 0 then
    begin
      W := FpPWrite(FD, V[I].Base, V[I].Len, Ofs + Done);
      if W < 0 then
      begin
        if Done > 0 then Exit(Done);
        Exit(-1);
      end;
      Inc(Done, W);
      if SizeUInt(W) < V[I].Len then Exit(Done);   { a short write: the caller writes the rest }
    end;
  end;
  Result := Done;
end;

initialization
  MakePrivate;
end.
