{ The store: one MV file is one OS file, <name>.mvf, an append-only log of entries (the folder's
  DATA_FORMAT 1, in MvEngine):

      entry   "MVR1"  op(1)  keyLen(4)  valueLen(4)  crc32(4)  key  value
              op 1 = put, 2 = delete; little-endian; the CRC covers op, key and value

  Opening reads the log once, keeping each live key's entry offset in memory.  A torn or
  damaged entry at the end (a crash in the middle of a write) is cut off, so the file always
  holds a prefix of the writes that were made.  A damaged entry with a good entry anywhere
  after it is not a torn write: the file is left alone and Open answers MV_CORRUPT.  A write
  is one append, then an fsync when SyncWrites is on (the default).  When an fsync fails the
  entry is cut off again and the store refuses every later write (MV_IO) until it is opened
  again: after a failed fsync the kernel's copy of the file can no longer be trusted.

  GROUPS.  Several writes to one file stored as one, all or none, without a journal: BeginGroup
  appends a marker, the writes follow unflushed, and EndGroup appends a closing marker and flushes
  once.  The markers are deletes of keys no record can have (they start with chr(1)), so an
  older MV Mini reads them as deletes of nothing.  Opening applies a group's writes only when its
  closing marker is there: a group cut short by a crash is a torn write, and is cut off.

  RESERVED SPACE.  A file is grown ahead of its writes with fallocate (64 KB to 16 MB at a
  time), so an append doesn't change the file's size: a synced append then costs one data
  flush instead of a data and metadata flush (about half the time on ext4).  Past EndPos the
  file is always zeros.  Opening keeps an all-zero tail as reserved space; a tail with anything
  else in it is a torn write and is cut off as before.  (An older MV Mini cuts the zeros off
  too, so it still opens the file.)

  Compact rewrites the live entries to a new file and swaps it in atomically.  A file over 1 MB
  compacts on its own when more than half of it is dead: when it is opened, and after a write.

  DEFERRED FLUSHES (group commit).  A store with a Group does not flush a synced write itself:
  it appends the entry, notes that it has unflushed writes (Pending) in its Group, and leaves
  the flush to whoever acknowledges the write (TEngine.WaitDurable), which flushes every pending
  store at once, not holding the engine.  Without a Group (the default) a write is flushed in
  Append as before.  See GROUP COMMIT in mvengine.pas.

  THE SAVED KEY MAP (<name>.mvx, only for a store with UseSnapshot: the engine's data files).
  Reading a large log at every open is the slowest part of opening a file, so at a clean close
  (and after the engine's CompactFile) the key map is written beside the log, with the log
  position it covers (Cut), a fingerprint of the log's content (a CRC of its first 4 KB and of
  the 64 KB before Cut) and whatever the engine adds (its indexes):

      "MVX1"  cut(8)  fp1(4)  fp2(4)  liveBytes(8)  count(4)
              count x ( keyLen(1)  key  at(8)  vLen(4) )
              extraLen(8)  extra  crc32(4)              little-endian; the CRC covers all before it

  Opening loads it when it is whole, its fingerprint matches and the log reaches Cut, and then
  reads only the log after Cut (keeping, in Touched, where each key it changes was before).
  Anything else -- no file, a torn or damaged one, a log changed by an older MV Mini or restored
  from a backup -- and the log is read from the start, as without it.  The log stays the only
  truth: a .mvx can always be deleted.  It is a cache, so it is written without a flush (a torn
  one fails its CRC), and failing to write or delete it is never an error.  Compact deletes it
  (the offsets change).  Opening from it does not read the entries before Cut, so their keys
  are marked unchecked (TEntryLoc.Unchecked): the first Get of each after the open reads the
  whole entry and checks its CRC, and a damaged one answers MV_CORRUPT.  Every entry is so
  checked once per open, at the open or when first read, as when the whole log is read.

  Also here: the file-system helpers the engine shares (SyncDir, FolderOf, CreatePrivate,
  RenamePath ...) and Crc32.  Every file is opened with
  O_CLOEXEC, so nothing the server might start inherits it. }
unit MvStore;

{$mode objfpc}{$H+}
{$Q-}{$R-}
{ FPC 3.2.2's own Generics.Collections warns, at every TDictionary specialization, of an
  abstract enumerator it never constructs (warning 4046): not this unit's, so not shown }
{$WARN 4046 OFF}

interface

uses SysUtils, {$IFDEF UNIX}BaseUnix{$ELSE}MvOs{$ENDIF}, Generics.Collections, MvMini, MvKeyMap;
{$WARN 4046 OFF}   { again: compiling a used unit resets it }

const
  ENTRY_HEAD = 17;
  OP_PUT = 1;
  OP_DEL = 2;
  MAX_VALUE = Int64(256) * 1024 * 1024;        { 256 MB per record }
  GROUP_BEGIN = #1'group';
  GROUP_END = #1'commit';

  { PERMISSIONS.  Everything MV Mini makes is its owner's alone, whatever the umask: folders
    0700, files 0600.  In embedded mode these modes are the only access control there is. }
  PRIVATE_DIR = &700;
  PRIVATE_FILE = &600;

{$IFDEF UNIX}
  { not in FPC 3.2.2's BaseUnix (Linux values) }
  O_CLOEXEC = $80000;
  F_DUPFD_CLOEXEC = 1030;
  FD_CLOEXEC = 1;
{$ENDIF}

type
  { where a live entry is, and its value's length (unit MvKeyMap) }
  TEntryLoc = MvKeyMap.TEntryLoc;

  TLocMap = specialize TDictionary<string, TEntryLoc>;

  TMvStore = class;

  { The stores with deferred flushes (see DEFERRED FLUSHES), shared by an engine's stores.
    Used only holding the engine. }
  TSyncGroup = class
  public
    Seq: Int64;                                  { deferred flushes noted so far (only grows) }
    Stores: array of TMvStore;                   { stores that may have Pending writes }
    NStores: LongInt;
    procedure Note(S: TMvStore);                 { S made a write it did not flush }
    procedure Forget(S: TMvStore);               { S is closing }
    function Holds(S: TMvStore): Boolean;
  end;

  TMvStore = class
  public
    SyncWrites: Boolean;
    Failed: Boolean;                             { an fsync failed: no more writes until Open }
    LastMsg: string;
    Path_: string;
    Grouping: Boolean;                           { between BeginGroup and EndGroup }
    { DEFERRED FLUSHES: nil, every synced write is flushed in Append (the default) }
    Group: TSyncGroup;
    ForceSync: Boolean;                          { with a Group: flush in Append all the same }
    Pending: Boolean;                            { written with a flush deferred, not flushed yet }
    DurableEnd: Int64;                           { the log is on the disk up to here }
    Gen: Int64;                                  { a number of this open, unique in the process }
    { THE SAVED KEY MAP }
    UseSnapshot: Boolean;                        { load and save <name>.mvx (set before Open) }
    FromSnapshot: Boolean;                       { this open loaded the .mvx (until DropSnapState) }
    SnapExtra: string;                           { the engine's part of the loaded .mvx }
    SnapCut: Int64;                              { the log position the .mvx on the disk covers, or -1 }

    constructor Create;
    destructor Destroy; override;
    function Open(const Path: string; MayCreate: Boolean = True): LongInt;
    procedure Close;
    function Get(const Key: string; var Value: string): LongInt;
    function Put(const Key, Value: string): LongInt;
    function Del(const Key: string): LongInt;
    function Has(const Key: string): Boolean;
    function KeyList: TStringArray;
    function Count: LongInt;
    function Compact: LongInt;
    function Stamp(const Key: string): string;
    function SyncNow: LongInt;
    function SizeOnDisk: Int64;
    function LiveSize: Int64;
    function BeginGroup: LongInt;
    function EndGroup: LongInt;
    { DEFERRED FLUSHES, holding the engine: a duplicate of the file's handle to flush, and the
      end of the log it covers; False when nothing is pending (or no handle could be made) }
    function FlushJob(out DupFd: cint; out UpTo: Int64): Boolean;
    procedure FlushDone(UpTo: Int64);            { the log is on the disk up to UpTo }
    procedure FlushFailed(const Why: string);    { as a failed flush in Append }
    { THE SAVED KEY MAP.  SaveSnapshot writes the .mvx with Extra as the engine's part (False:
      not written, which is no error).  Touched: after an open from the .mvx, each key the log
      after Cut changed, and where its entry was at Cut (At = -1: it had none); nil otherwise.
      DropSnapState lets go of SnapExtra and Touched once the engine has used them. }
    function SnapPath: string;
    function SaveSnapshot(const Extra: string): Boolean;
    procedure RemoveSnapshot;
    function Touched: TLocMap;
    procedure DropSnapState;
    function LogEnd: Int64;
    { the value of the entry at Loc (a key's entry, now or earlier in the log) }
    function GetAt(const Key: string; const Loc: TEntryLoc; var Value: string): LongInt;
  private
    FD: cint;
    { Windows: the file opened a second time, for group commit's flushes (FlushJob copies it).
      A flush through a copy of FD holds FD's file object, and every write through FD waited for
      it (measured: 100-byte writes 5 ms on average, up to 0.2 s, against 3 us); through a file
      object of its own they do not wait, and FlushFileBuffers still flushes the whole file.  Kept
      open, since opening a file for writing costs a flush of its own (5.7 ms against 1 ms).
      -1 on Linux, or when it could not be opened: then FD is copied }
    FlushFD: cint;
    Offs: TKeyMap;                               { the key map: each live key's entry (unit MvKeyMap) }
    EndPos: Int64;                               { where the next entry goes: the log's end }
    AllocEnd: Int64;                             { the file's size: zeros from EndPos to here }
    NoReserve: Boolean;                          { the file system can't fallocate }
    Win: string;                                 { Scan: a piece of the file read ahead }
    WinAt: Int64;                                { where Win starts in the file }
    Big: string;                                 { Scan: an entry larger than the piece }
    LiveBytes: Int64;
    FTrack: TLocMap;                             { see Touched }
    function ReadFull(Pos_: Int64; var Buf: string; N: LongInt): Boolean;
    function ReadChecked(const Key: string; const Loc: TEntryLoc; var Value: string): LongInt;
    function ReadInto(Pos_: Int64; P: PByte; N: LongInt): Boolean;
    function Append(Op: LongInt; const Key, Value: string): LongInt;
    function Scan(From: Int64): LongInt;
    function LoadSnapshot(out Cut: Int64): Boolean;
    function Fingerprint(Cut: Int64; out F1, F2: LongWord): Boolean;
    function ScanPtr(Pos_: Int64; N: LongInt; Size: Int64; out P: PByte): Boolean;
    function EntryAt(Pos_, Size: Int64): Int64;
    function GoodEntryAfter(From, Size: Int64): Int64;
    function ZerosFrom(From, Size: Int64): Boolean;
    procedure ApplyEntry(Op: LongInt; const Key: string; At: Int64; VLen: LongInt);
    function Failed_(const Why: string): LongInt;
    function Reserve(Need: Int64): LongInt;
    function SetSize(N: Int64): Boolean;
    function FlushOrDefer: LongInt;
  end;

{ Continues a CRC-32 over N bytes at P.  Start with Crc = 0.  (The reflected polynomial
  $EDB88320, as zlib's.) }
function Crc32(Crc: LongWord; P: PByte; N: Int64): LongWord;

{ 4 bytes, little-endian (MkL), and back (CvL, from byte At, 1-based) }
function MkL(N: LongInt): string;
function CvL(const S: string; At: LongInt): LongInt;

{ Flushes a directory itself, so a file created, renamed or removed in it stays that way
  after a power cut (Linux: fsync on the directory). }
function SyncDir(const Dir: string; var Msg: string): LongInt;
function FolderOf(const Path: string): string;
{ Makes (or empties) a file for writing that only its owner may read or write. }
function CreatePrivate(const Path: string; out FD: cint; var Msg: string): Boolean;
{ Renames a file or a folder within one file system (atomic). }
function RenamePath(const A, B: string): Boolean;
{ rename, then the folder flushed }
function ReplaceFile(const Target, Replacement: string; var Msg: string): Boolean;

{ the file-system calls the engine uses }
function IsFilePath(const P: string): Boolean;
function IsDirPath(const P: string): Boolean;
function PathExists(const P: string): Boolean;
function CreateDirAll(const P: string; Mode: TMode; var Msg: string): Boolean;
function RemoveFilePath(const P: string; var Msg: string): Boolean;
function RemoveDirAll(const P: string): Boolean;
function WriteAllFd(FD: cint; P: PByte; N: Int64; var Msg: string): Boolean;
function SyncFd(FD: cint; var Msg: string): Boolean;
function SyncDataFd(FD: cint; var Msg: string): Boolean;
{ a fixed English text for an OS error (the same on every system, whatever the locale) }
function FsErrText(Err: LongInt): string;

implementation

{$IFDEF UNIX}
uses Unix, Syscall;

function c_fallocate(fd: cint; mode: cint; offset, len: Int64): cint; cdecl; external 'c' name 'fallocate';
{$ENDIF}

type
  TIoVec = record
    Base: Pointer;
    Len: SizeUInt;
  end;

{$IFDEF UNIX}
function c_pwritev(fd: cint; iov: Pointer; iovcnt: cint; offset: Int64): SizeInt; cdecl; external 'c' name 'pwritev';
{$ENDIF}

var
  StoreGens: Int64 = 0;                          { the last TMvStore.Gen given }

{ ------------------------------------------------------------------ CRC-32 }

{ Slicing-by-8: eight bytes per step through eight tables (T[0] is the byte-at-a-time table);
  the same CRC as one byte at a time.  Little-endian loads: x86-64 and other LE targets only. }
var
  CrcT: array[0..7, 0..255] of LongWord;

procedure CrcInit;
var
  I, K: LongInt;
  C: LongWord;
begin
  for I := 0 to 255 do
  begin
    C := I;
    for K := 1 to 8 do
      if (C and 1) <> 0 then C := $EDB88320 xor (C shr 1) else C := C shr 1;
    CrcT[0, I] := C;
  end;
  for I := 0 to 255 do
    for K := 1 to 7 do
      CrcT[K, I] := (CrcT[K - 1, I] shr 8) xor CrcT[0, CrcT[K - 1, I] and $FF];
end;

function Crc32(Crc: LongWord; P: PByte; N: Int64): LongWord;
var
  C, A, B: LongWord;
begin
  {$IFDEF ENDIAN_BIG}{$FATAL Crc32's slicing-by-8 assumes a little-endian CPU}{$ENDIF}
  C := Crc xor $FFFFFFFF;
  while N >= 8 do
  begin
    A := PLongWord(P)^ xor C;
    B := PLongWord(P + 4)^;
    C := CrcT[7, A and $FF] xor CrcT[6, (A shr 8) and $FF] xor CrcT[5, (A shr 16) and $FF] xor
         CrcT[4, A shr 24] xor CrcT[3, B and $FF] xor CrcT[2, (B shr 8) and $FF] xor
         CrcT[1, (B shr 16) and $FF] xor CrcT[0, B shr 24];
    Inc(P, 8);
    Dec(N, 8);
  end;
  while N > 0 do
  begin
    C := CrcT[0, (C xor P^) and $FF] xor (C shr 8);
    Inc(P);
    Dec(N);
  end;
  Result := C xor $FFFFFFFF;
end;

function MkL(N: LongInt): string;
var
  U: LongWord;
begin
  U := LongWord(N);
  Result := '';
  SetLength(Result, 4);
  Result[1] := Chr(U and $FF);
  Result[2] := Chr((U shr 8) and $FF);
  Result[3] := Chr((U shr 16) and $FF);
  Result[4] := Chr((U shr 24) and $FF);
end;

{ the 4 bytes at P, little-endian, as a signed number }
function LeAt(P: PByte): LongInt; inline;
begin
  Result := LongInt(LongWord(P[0]) or (LongWord(P[1]) shl 8) or (LongWord(P[2]) shl 16) or
                    (LongWord(P[3]) shl 24));
end;

function CvL(const S: string; At: LongInt): LongInt;
var
  B: array[0..3] of Byte;
  I: LongInt;
begin
  { a byte outside S (before it too) reads as 0 }
  for I := 0 to 3 do
    if (Int64(At) + I >= 1) and (Int64(At) + I <= Length(S)) then B[I] := Ord(S[At + I]) else B[I] := 0;
  Result := LeAt(@B[0]);
end;

{ ------------------------------------------------------------------ the file system }

function FsErrText(Err: LongInt): string;
begin
  case Err of
    0: Result := 'no error';
    ESysENOENT: Result := 'no such file or directory';
    ESysEACCES, ESysEPERM: Result := 'access denied';
    ESysEEXIST: Result := 'already exists';
    ESysENOTDIR: Result := 'not a directory';
    ESysEISDIR: Result := 'is a directory';
    ESysENOTEMPTY: Result := 'directory not empty';
    ESysENAMETOOLONG: Result := 'name too long';
    ESysELOOP: Result := 'too many symbolic links';
    ESysENOSPC, ESysEDQUOT: Result := 'no space left on device';
    ESysEROFS: Result := 'read-only';
    ESysEBUSY, ESysETXTBSY: Result := 'in use';
    ESysEXDEV: Result := 'cross-device link';
    ESysEINTR: Result := 'interrupted';
    ESysENOSYS, ESysEOPNOTSUPP: Result := 'unsupported';
    ESysEBADF: Result := 'file is closed';
    ESysESPIPE: Result := 'not seekable';
    ESysEFBIG: Result := 'too large';
    ESysEAGAIN: Result := 'would block';
    ESysEMLINK: Result := 'too many links';
    ESysEPIPE: Result := 'broken pipe';
    ESysEINVAL: Result := 'invalid argument';
  else
    Result := 'unknown error';
  end;
end;

function IsFilePath(const P: string): Boolean;
var
  St: Stat;
begin
  FillChar(St, SizeOf(St), 0);
  Result := (FpStat(P, St) = 0) and FPS_ISREG(St.st_mode);
end;

function IsDirPath(const P: string): Boolean;
var
  St: Stat;
begin
  FillChar(St, SizeOf(St), 0);
  Result := (FpStat(P, St) = 0) and FPS_ISDIR(St.st_mode);
end;

function PathExists(const P: string): Boolean;
var
  St: Stat;
begin
  FillChar(St, SizeOf(St), 0);
  Result := FpLstat(P, St) = 0;
end;

function CreateDirAll(const P: string; Mode: TMode; var Msg: string): Boolean;
var
  Parent: string;
  E: LongInt;
begin
  if (P = '') or IsDirPath(P) then Exit(True);
  Parent := FolderOf(P);
  if (Parent <> P) and (Parent <> '.') and (Parent <> '/') and not IsDirPath(Parent) then
    if not CreateDirAll(Parent, Mode, Msg) then Exit(False);
  if FpMkdir(P, Mode) <> 0 then
  begin
    E := fpgeterrno;
    if E = ESysEEXIST then
    begin
      if IsDirPath(P) then Exit(True);
      E := ESysENOTDIR;                          { a file in the way: not a directory }
    end;
    Msg := FsErrText(E);
    Exit(False);
  end;
  Result := True;
end;

function RemoveFilePath(const P: string; var Msg: string): Boolean;
begin
  if FpUnlink(P) = 0 then Exit(True);
  Msg := FsErrText(fpgeterrno);
  Result := False;
end;

function RemoveDirAll(const P: string): Boolean;
var
  D: pDir;
  E: pDirent;
  Nm, Full: string;
  St: Stat;
begin
  FillChar(St, SizeOf(St), 0);
  D := FpOpendir(P);
  if D <> nil then
  begin
    FpFcntl(D^.dd_fd, F_SETFD, FD_CLOEXEC);      { FPC's opendir has no O_CLOEXEC }
    repeat
      E := FpReaddir(D^);
      if E = nil then Break;
      Nm := StrPas(PChar(@E^.d_name[0]));
      if (Nm = '.') or (Nm = '..') then Continue;
      Full := P + '/' + Nm;
      if (FpLstat(Full, St) = 0) and FPS_ISDIR(St.st_mode) then
        RemoveDirAll(Full)
      else
        FpUnlink(Full);
    until False;
    FpClosedir(D^);
  end;
  Result := FpRmdir(P) = 0;
end;

function SyncDir(const Dir: string; var Msg: string): LongInt;
var
  D: string;
  FD: cint;
  R: cint;
begin
  if Length(Dir) > 0 then D := Dir else D := '.';
  FD := FpOpen(D, O_RDONLY or O_CLOEXEC);
  if FD < 0 then
  begin
    Msg := 'cannot open the folder ' + D + ' to flush it';
    Exit(MV_IO);
  end;
  repeat
    R := FpFsync(FD);
  until (R = 0) or (fpgeterrno <> ESysEINTR);
  FpClose(FD);
  if R <> 0 then
  begin
    Msg := 'flushing the folder ' + D + ' failed';
    Exit(MV_IO);
  end;
  Result := MV_OK;
end;

function FolderOf(const Path: string): string;
var
  I: LongInt;
begin
  I := Length(Path);
{$IFDEF WINDOWS}
  { \ too, and a drive's root (C:\ or C:/) is a folder of its own; C:data is in the current
    folder of drive C:, which is C:. }
  while (I > 0) and not (Path[I] in ['/', '\']) do Dec(I);
  if I = 0 then
  begin
    if (Length(Path) >= 2) and (Path[2] = ':') then Exit(Copy(Path, 1, 2) + '.');
    Exit('.');
  end;
  if I = 1 then Exit(Path[1]);
  if (I = 3) and (Path[2] = ':') then Exit(Copy(Path, 1, 3));
{$ELSE}
  while (I > 0) and (Path[I] <> '/') do Dec(I);
  if I = 0 then Exit('.');
  if I = 1 then Exit('/');
{$ENDIF}
  Result := Copy(Path, 1, I - 1);
end;

function CreatePrivate(const Path: string; out FD: cint; var Msg: string): Boolean;
begin
  FD := FpOpen(Path, O_WRONLY or O_CREAT or O_TRUNC or O_CLOEXEC, PRIVATE_FILE);
  if FD < 0 then
  begin
    Msg := FsErrText(fpgeterrno);
    FD := -1;
    Exit(False);
  end;
  Result := True;
end;

function RenamePath(const A, B: string): Boolean;
begin
  Result := FpRename(A, B) = 0;
end;

function ReplaceFile(const Target, Replacement: string; var Msg: string): Boolean;
begin
  if FpRename(Replacement, Target) <> 0 then
  begin
    Msg := FsErrText(fpgeterrno);
    Exit(False);
  end;
  Result := SyncDir(FolderOf(Target), Msg) = MV_OK;
end;

function WriteAllFd(FD: cint; P: PByte; N: Int64; var Msg: string): Boolean;
var
  Done, W: Int64;
begin
  Done := 0;
  while Done < N do
  begin
    W := FpWrite(FD, PChar(P) + Done, N - Done);
    if W < 0 then
    begin
      if fpgeterrno = ESysEINTR then Continue;
      Msg := FsErrText(fpgeterrno);
      Exit(False);
    end;
    if W = 0 then
    begin
      Msg := FsErrText(ESysENOSPC);
      Exit(False);
    end;
    Inc(Done, W);
  end;
  Result := True;
end;

{ The flushes are tried again when a signal interrupts them (EINTR): that is no failure. }
function SyncFd(FD: cint; var Msg: string): Boolean;
begin
  repeat
    if FpFsync(FD) = 0 then Exit(True);
  until fpgeterrno <> ESysEINTR;
  Msg := FsErrText(fpgeterrno);
  Result := False;
end;

function SyncDataFd(FD: cint; var Msg: string): Boolean;
begin
  repeat
{$IFDEF UNIX}
    if Do_SysCall(syscall_nr_fdatasync, TSysParam(FD)) = 0 then Exit(True);
{$ELSE}
    if FpFdatasync(FD) = 0 then Exit(True);
{$ENDIF}
  until fpgeterrno <> ESysEINTR;
  Msg := FsErrText(fpgeterrno);
  Result := False;
end;

{ ------------------------------------------------------------------ entries }

{ The CRC of an entry: of its op, then its key and value (body), without copying them. }
function EntryCrc(Op: LongInt; Body: PByte; N: Int64): LongWord;
var
  O: Byte;
begin
  O := Op;
  Result := Crc32(0, @O, 1);
  if N > 0 then Result := Crc32(Result, Body, N);
end;

{ An entry's header and key (the value follows it), without copying the value. }
function EncodeHead(Op: LongInt; const Key, Value: string): string;
var
  O: Byte;
  Crc: LongWord;
  P: PByte;
  KL, VL: LongInt;
begin
  KL := Length(Key);
  VL := Length(Value);
  O := Op;
  Crc := Crc32(0, @O, 1);
  if KL > 0 then Crc := Crc32(Crc, PByte(Key), KL);
  if VL > 0 then Crc := Crc32(Crc, PByte(Value), VL);
  Result := '';
  SetLength(Result, ENTRY_HEAD + KL);
  P := PByte(Result);
  P[0] := Ord('M'); P[1] := Ord('V'); P[2] := Ord('R'); P[3] := Ord('1');
  P[4] := Byte(Op);
  P[5] := KL and $FF; P[6] := (KL shr 8) and $FF; P[7] := (KL shr 16) and $FF; P[8] := (KL shr 24) and $FF;
  P[9] := VL and $FF; P[10] := (VL shr 8) and $FF; P[11] := (VL shr 16) and $FF; P[12] := (VL shr 24) and $FF;
  P[13] := Crc and $FF; P[14] := (Crc shr 8) and $FF; P[15] := (Crc shr 16) and $FF; P[16] := (Crc shr 24) and $FF;
  if KL > 0 then Move(PByte(Key)^, P[ENTRY_HEAD], KL);
end;

function EncodeEntry(Op: LongInt; const Key, Value: string): string;
var
  O: Byte;
  Crc: LongWord;
  P: PByte;
  KL, VL: LongInt;
begin
  KL := Length(Key);
  VL := Length(Value);
  O := Op;
  Crc := Crc32(0, @O, 1);
  if KL > 0 then Crc := Crc32(Crc, PByte(Key), KL);
  if VL > 0 then Crc := Crc32(Crc, PByte(Value), VL);
  Result := '';
  SetLength(Result, ENTRY_HEAD + KL + VL);
  P := PByte(Result);
  P[0] := Ord('M'); P[1] := Ord('V'); P[2] := Ord('R'); P[3] := Ord('1');
  P[4] := Byte(Op);
  P[5] := KL and $FF; P[6] := (KL shr 8) and $FF; P[7] := (KL shr 16) and $FF; P[8] := (KL shr 24) and $FF;
  P[9] := VL and $FF; P[10] := (VL shr 8) and $FF; P[11] := (VL shr 16) and $FF; P[12] := (VL shr 24) and $FF;
  P[13] := Crc and $FF; P[14] := (Crc shr 8) and $FF; P[15] := (Crc shr 16) and $FF; P[16] := (Crc shr 24) and $FF;
  if KL > 0 then Move(PByte(Key)^, P[ENTRY_HEAD], KL);
  if VL > 0 then Move(PByte(Value)^, P[ENTRY_HEAD + KL], VL);
end;

{ ------------------------------------------------------------------ TMvStore }

constructor TMvStore.Create;
begin
  inherited Create;
  SyncWrites := True;
  Failed := False;
  FD := -1;
  FlushFD := -1;
  SnapCut := -1;
  Offs := TKeyMap.Create;
end;

destructor TMvStore.Destroy;
begin
  Close;
  Offs.Free;
  FTrack.Free;
  inherited Destroy;
end;

function TMvStore.Failed_(const Why: string): LongInt;
begin
  Failed := True;
  LastMsg := Why + ' (' + Path_ + ' takes no more writes until the database is opened again)';
  Result := MV_IO;
end;

function TMvStore.ReadInto(Pos_: Int64; P: PByte; N: LongInt): Boolean;
var
  Got, R: Int64;
begin
  Got := 0;
  while Got < N do
  begin
    R := FpPRead(FD, PChar(P) + Got, N - Got, Pos_ + Got);
    if R < 0 then
    begin
      if fpgeterrno = ESysEINTR then Continue;
      LastMsg := FsErrText(fpgeterrno);
      Exit(False);
    end;
    if R = 0 then
    begin
      LastMsg := 'unexpected end of ' + Path_;
      Exit(False);
    end;
    Inc(Got, R);
  end;
  Result := True;
end;

function TMvStore.ReadFull(Pos_: Int64; var Buf: string; N: LongInt): Boolean;
begin
  SetLength(Buf, N);
  if N = 0 then Exit(True);
  Result := ReadInto(Pos_, PByte(Buf), N);
end;

function TMvStore.SetSize(N: Int64): Boolean;
begin
  if FpFtruncate(FD, N) = 0 then Exit(True);
  LastMsg := FsErrText(fpgeterrno);
  Result := False;
end;

function TMvStore.Open(const Path: string; MayCreate: Boolean): LongInt;
var
  Existed: Boolean;
  M: string;
  St: LongInt;
  Cut: Int64;
begin
  if FD >= 0 then Exit(MV_ALREADY_OPEN);
  Path_ := Path;
  Failed := False;
  NoReserve := False;
  Grouping := False;
  Existed := IsFilePath(Path);
  if (not Existed) and (not MayCreate) then
  begin
    LastMsg := Path + ' is missing: restore it from a backup (it was not made empty again)';
    Exit(MV_CORRUPT);
  end;
  FD := FpOpen(Path, O_RDWR or O_CREAT or O_CLOEXEC, PRIVATE_FILE);
  if FD < 0 then
  begin
    LastMsg := FsErrText(fpgeterrno);
    FD := -1;
    Exit(MV_IO);
  end;
{$IFDEF WINDOWS}
  FlushFD := FpReopen(FD);
  if FlushFD < 0 then FlushFD := -1;
{$ENDIF}
  if not Existed then
  begin
    { a new file: make its name in the folder durable before anything is stored in it }
    M := '';
    if SyncDir(FolderOf(Path), M) <> MV_OK then
    begin
      LastMsg := M;
      Close;
      Exit(MV_IO);
    end;
  end;
  { THE SAVED KEY MAP: from the .mvx and the log after it, else the whole log }
  DropSnapState;
  SnapCut := -1;
  if UseSnapshot and Existed and LoadSnapshot(Cut) then
  begin
    FromSnapshot := True;
    SnapCut := Cut;
    FTrack := TLocMap.Create;
    St := Scan(Cut);
  end
  else
    St := Scan(0);
  if St <> MV_OK then
  begin
    Close;
    Exit(St);
  end;
  Pending := False;
  DurableEnd := EndPos;
  Gen := InterLockedIncrement64(StoreGens);
  { more than half dead and worth the trouble: compact now }
  if (EndPos > 1024 * 1024) and (LiveBytes * 2 < EndPos) then Exit(Compact);
  Result := MV_OK;
end;

{ Scan's reads: from a 1 MB piece of the file read ahead, so a log of small entries costs a
  read per megabyte instead of two per entry.  An entry larger than the piece is read alone.
  P points into the piece (or into Big): good until the next ScanPtr. }
function TMvStore.ScanPtr(Pos_: Int64; N: LongInt; Size: Int64; out P: PByte): Boolean;
const
  PIECE = 1024 * 1024;
var
  Want: Int64;
begin
  P := nil;
  if (Pos_ >= WinAt) and (Pos_ + N <= WinAt + Length(Win)) then
  begin
    P := PByte(Win) + (Pos_ - WinAt);
    Exit(True);
  end;
  if N > PIECE then
  begin
    if not ReadFull(Pos_, Big, N) then Exit(False);
    P := PByte(Big);
    Exit(True);
  end;
  Want := PIECE;
  if Pos_ + Want > Size then Want := Size - Pos_;
  if Want < N then Want := N;
  if not ReadFull(Pos_, Win, Want) then
  begin
    Win := '';
    Exit(False);
  end;
  WinAt := Pos_;
  P := PByte(Win);
  Result := True;
end;

{ Reads the log from From (0: the whole log; else the end of what the saved key map covers,
  which is then in Offs already) to its end. }
function TMvStore.Scan(From: Int64): LongInt;
var
  Size, Pos_, KLen, VLen, GroupAt, CutAt, Later: Int64;
  St: Stat;
  H, B: PByte;
  Op: LongInt;
  Crc: LongWord;
  Key: string;
  GKeys: TStringArray;
  GOps, GLen: array of LongInt;
  GAt: array of Int64;
  GN, G: LongInt;

  procedure GroupPush;
  begin
    if GN >= Length(GKeys) then
    begin
      SetLength(GKeys, GN * 2 + 16);
      SetLength(GOps, GN * 2 + 16);
      SetLength(GLen, GN * 2 + 16);
      SetLength(GAt, GN * 2 + 16);
    end;
    GKeys[GN] := Key;
    GOps[GN] := Op;
    GAt[GN] := Pos_;
    GLen[GN] := VLen;
    Inc(GN);
  end;

begin
  Win := '';
  WinAt := 0;
  if From = 0 then
  begin
    Offs.Clear;
    LiveBytes := 0;
  end;
  FillChar(St, SizeOf(St), 0);
  if FpFStat(FD, St) <> 0 then
  begin
    LastMsg := FsErrText(fpgeterrno);
    Exit(MV_IO);
  end;
  Size := St.st_size;
  Pos_ := From;
  GroupAt := -1;                                 { where an unfinished group began }
  GN := 0;
  GKeys := nil;
  while Pos_ + ENTRY_HEAD <= Size do
  begin
    if not ScanPtr(Pos_, ENTRY_HEAD, Size, H) then Exit(MV_IO);
    if (H[0] <> Ord('M')) or (H[1] <> Ord('V')) or (H[2] <> Ord('R')) or (H[3] <> Ord('1')) then Break;
    Op := H[4];
    KLen := LeAt(H + 5);
    VLen := LeAt(H + 9);
    Crc := LongWord(LeAt(H + 13));
    if (Op <> OP_PUT) and (Op <> OP_DEL) then Break;
    if (KLen < 1) or (KLen > 255) or (VLen < 0) or (VLen > MAX_VALUE) then Break;
    if Pos_ + ENTRY_HEAD + KLen + VLen > Size then Break;
    if not ScanPtr(Pos_ + ENTRY_HEAD, KLen + VLen, Size, B) then Exit(MV_IO);
    if EntryCrc(Op, B, KLen + VLen) <> Crc then Break;
    SetString(Key, PChar(B), KLen);
    if (Op = OP_DEL) and (Key = GROUP_BEGIN) then
    begin
      { a group: its writes are held back until its closing marker (see GROUPS) }
      GroupAt := Pos_;
      GN := 0;
    end
    else if (Op = OP_DEL) and (Key = GROUP_END) then
    begin
      for G := 0 to GN - 1 do
        ApplyEntry(GOps[G], GKeys[G], GAt[G], GLen[G]);
      GN := 0;
      GroupAt := -1;
    end
    else if GroupAt >= 0 then
      GroupPush
    else
      ApplyEntry(Op, Key, Pos_, VLen);
    Pos_ := Pos_ + ENTRY_HEAD + KLen + VLen;
  end;
  Win := '';                                     { the read-ahead piece is not needed after this }
  Big := '';
  { where the log really ends: before an unfinished group, whose writes never happened }
  if GroupAt >= 0 then CutAt := GroupAt else CutAt := Pos_;
  AllocEnd := Size;
  if (CutAt = Pos_) and (Pos_ < Size) and ZerosFrom(Pos_, Size) then
  begin
    { reserved space (see RESERVED SPACE): nothing was written there }
    EndPos := Pos_;
    Exit(MV_OK);
  end;
  if (CutAt < Pos_) and ((Pos_ >= Size) or ZerosFrom(Pos_, Size)) then
  begin
    { an unfinished group, and nothing after it: a torn write, cut off }
    if not SetSize(CutAt) then Exit(MV_IO);
    while (FpFsync(FD) <> 0) and (fpgeterrno = ESysEINTR) do ;
    AllocEnd := CutAt;
    EndPos := CutAt;
    Exit(MV_OK);
  end;
  if Pos_ < Size then
  begin
    { damage in the middle of the log is not a torn write: cutting there would throw away
      every later write without a word, so refuse and leave the file as it is }
    Later := GoodEntryAfter(Pos_ + 1, Size);
    if Later >= 0 then
    begin
      LastMsg := Path_ + ' is damaged at byte ' + IntToStr(Pos_) + ' and has good entries after it (from byte ' +
                 IntToStr(Later) + '); it was left as it is: restore it from a backup, or copy it aside and salvage it';
      Exit(MV_CORRUPT);
    end;
    { a torn or damaged tail (and any unfinished group before it): cut it off so the next
      append starts clean }
    if not SetSize(CutAt) then Exit(MV_IO);
    while (FpFsync(FD) <> 0) and (fpgeterrno = ESysEINTR) do ;
    AllocEnd := CutAt;
  end;
  EndPos := CutAt;
  Result := MV_OK;
end;

{ One entry read back from the log takes effect in the key map. }
procedure TMvStore.ApplyEntry(Op: LongInt; const Key: string; At: Int64; VLen: LongInt);
var
  Old, Loc: TEntryLoc;
  Had: Boolean;
begin
  Had := Offs.TryGet(Key, Old);
  if (FTrack <> nil) and not FTrack.ContainsKey(Key) then
  begin
    { THE SAVED KEY MAP: where the key's entry was at Cut, the first time the tail changes it }
    if not Had then Old.At := -1;
    FTrack.Add(Key, Old);
  end;
  if Had then
  begin
    LiveBytes := LiveBytes - (ENTRY_HEAD + Length(Key) + Old.VLen);
    if Op <> OP_PUT then Offs.Remove(Key);
  end;
  if Op = OP_PUT then
  begin
    Loc.At := At;
    Loc.VLen := VLen;
    Loc.Unchecked := False;                      { the scan checked it }
    Offs.Put(Key, Loc);
    LiveBytes := LiveBytes + ENTRY_HEAD + Length(Key) + VLen;
  end;
end;

{ See GROUPS.  The writes between BeginGroup and EndGroup are not flushed one by one. }
function TMvStore.BeginGroup: LongInt;
begin
  if Grouping then Exit(MV_IN_TRANSACTION);
  Grouping := True;                              { first, so the marker isn't flushed on its own }
  Result := Append(OP_DEL, GROUP_BEGIN, '');
  if Result <> MV_OK then Grouping := False;
end;

{ Closes the group and flushes it: from here on its writes survive a crash, and before here none
  of them do.  On failure the store refuses writes until it is opened again (see Append). }
function TMvStore.EndGroup: LongInt;
var
  St: LongInt;
  Keep: string;
begin
  if not Grouping then Exit(MV_NO_TRANSACTION);
  St := Append(OP_DEL, GROUP_END, '');
  Grouping := False;
  if St <> MV_OK then Exit(St);
  St := FlushOrDefer;
  if St <> MV_OK then Exit(St);
  if (EndPos > 1024 * 1024) and (LiveBytes * 2 < EndPos) then
  begin
    Keep := LastMsg;
    Compact;
    LastMsg := Keep;
  end;
  Result := MV_OK;
end;

{ True when every byte from From to Size is zero. }
function TMvStore.ZerosFrom(From, Size: Int64): Boolean;
const
  PIECE = 1024 * 1024;
var
  At: Int64;
  N, I: LongInt;
  Buf: string;
  P: PByte;
begin
  At := From;
  Buf := '';
  while At < Size do
  begin
    N := PIECE;
    if At + N > Size then N := Size - At;
    if not ReadFull(At, Buf, N) then Exit(False);
    P := PByte(Buf);
    I := 0;
    while (I + 8 <= N) and (PQWord(P + I)^ = 0) do Inc(I, 8);
    while I < N do
    begin
      if P[I] <> 0 then Exit(False);
      Inc(I);
    end;
    At := At + N;
  end;
  Result := True;
end;

{ Makes room for Need more bytes at EndPos without the file growing at the write itself.
  MV_OK also when the file system can't reserve: the write then grows the file as before. }
function TMvStore.Reserve(Need: Int64): LongInt;
var
  Slack, NewEnd: Int64;
begin
  Result := MV_OK;
  if NoReserve or (EndPos + Need <= AllocEnd) then Exit;
  Slack := EndPos div 2;
  if Slack < 64 * 1024 then Slack := 64 * 1024;
  if Slack > 16 * 1024 * 1024 then Slack := 16 * 1024 * 1024;
  NewEnd := EndPos + Need + Slack;
  if c_fallocate(FD, 0, AllocEnd, NewEnd - AllocEnd) <> 0 then
  begin
    NoReserve := True;                           { not supported here (or no room): append as before }
    Exit;
  end;
  AllocEnd := NewEnd;
end;

{ The length of a whole, valid entry at Pos_ (its header, its sizes and its CRC), else 0. }
function TMvStore.EntryAt(Pos_, Size: Int64): Int64;
var
  H, Body: string;
  Op: LongInt;
  KLen, VLen: Int64;
begin
  Result := 0;
  if Pos_ + ENTRY_HEAD > Size then Exit;
  H := '';
  Body := '';
  if not ReadFull(Pos_, H, ENTRY_HEAD) then Exit;
  if Copy(H, 1, 4) <> 'MVR1' then Exit;
  Op := Ord(H[5]);
  KLen := CvL(H, 6);
  VLen := CvL(H, 10);
  if (Op <> OP_PUT) and (Op <> OP_DEL) then Exit;
  if (KLen < 1) or (KLen > 255) or (VLen < 0) or (VLen > MAX_VALUE) then Exit;
  if Pos_ + ENTRY_HEAD + KLen + VLen > Size then Exit;
  if not ReadFull(Pos_ + ENTRY_HEAD, Body, KLen + VLen) then Exit;
  if EntryCrc(Op, PByte(Body), KLen + VLen) <> LongWord(CvL(H, 14)) then Exit;
  Result := ENTRY_HEAD + KLen + VLen;
end;

{ Where the first valid entry at or after byte From starts, or -1: read in 1 MB pieces that
  overlap by a header, so a marker split between two pieces is still seen. }
function TMvStore.GoodEntryAfter(From, Size: Int64): Int64;
const
  PIECE = 1024 * 1024;
var
  At: Int64;
  N, K: LongInt;
  Buf: string;
begin
  At := From;
  Buf := '';
  while At + ENTRY_HEAD <= Size do
  begin
    N := PIECE;
    if At + N > Size then N := Size - At;
    if not ReadFull(At, Buf, N) then Exit(-1);
    K := Pos('MVR1', Buf);
    while K > 0 do
    begin
      if EntryAt(At + K - 1, Size) > 0 then Exit(At + K - 1);
      K := Pos('MVR1', Buf, K + 1);
    end;
    if At + N >= Size then Break;
    At := At + N - ENTRY_HEAD;
  end;
  Result := -1;
end;

procedure TMvStore.Close;
var
  M: string;
begin
  if FD >= 0 then
  begin
    { a deferred flush not made yet is made now (best effort: the store is going) }
    M := '';
    if Pending and not Failed then SyncDataFd(FD, M);
    FpClose(FD);
    FD := -1;
  end;
  if FlushFD >= 0 then
  begin
    FpClose(FlushFD);
    FlushFD := -1;
  end;
  Pending := False;
  if Group <> nil then Group.Forget(Self);
  Offs.Clear;
  DropSnapState;
end;

function TMvStore.Has(const Key: string): Boolean;
begin
  Result := Offs.Has(Key);
end;

function TMvStore.Count: LongInt;
begin
  Result := Offs.Count;
end;

function TMvStore.KeyList: TStringArray;
var
  I: LongInt;
  K: string;
  Cur: Int64;
  L: TEntryLoc;
begin
  Result := nil;
  SetLength(Result, Offs.Count);
  I := 0;
  Cur := 0;
  while Offs.Next(Cur, K, L) do
  begin
    Result[I] := K;
    Inc(I);
  end;
end;

{ The value of Key's entry at Loc, reading the whole entry and checking its header and CRC:
  MV_CORRUPT when it is not the entry it should be. }
function TMvStore.ReadChecked(const Key: string; const Loc: TEntryLoc; var Value: string): LongInt;
var
  Total, KLen: LongInt;
  P: PByte;
begin
  KLen := Length(Key);
  Total := ENTRY_HEAD + KLen + Loc.VLen;
  if not ReadFull(Loc.At, Value, Total) then Exit(MV_IO);
  P := PByte(Value);
  if (P[0] <> Ord('M')) or (P[1] <> Ord('V')) or (P[2] <> Ord('R')) or (P[3] <> Ord('1')) or
     (P[4] <> OP_PUT) or (LeAt(P + 5) <> KLen) or (LeAt(P + 9) <> Loc.VLen) or
     ((KLen > 0) and (CompareByte(P[ENTRY_HEAD], PByte(Key)^, KLen) <> 0)) or
     (LongWord(LeAt(P + 13)) <> EntryCrc(OP_PUT, P + ENTRY_HEAD, KLen + Loc.VLen)) then
  begin
    Value := '';
    LastMsg := 'record ' + Key + ' in ' + Path_ + ' is damaged (its entry at byte ' +
               IntToStr(Loc.At) + ' fails its check)';
    Exit(MV_CORRUPT);
  end;
  if Loc.VLen > 0 then Move(P[ENTRY_HEAD + KLen], P[0], Loc.VLen);
  SetLength(Value, Loc.VLen);
  Result := MV_OK;
end;

function TMvStore.Get(const Key: string; var Value: string): LongInt;
var
  Loc: TEntryLoc;
begin
  if not Offs.TryGet(Key, Loc) then Exit(MV_NOT_FOUND);
  if Loc.Unchecked then
  begin
    { the first read since an open from the .mvx: check the entry once (see THE SAVED KEY MAP) }
    Result := ReadChecked(Key, Loc, Value);
    if Result = MV_OK then
    begin
      Loc.Unchecked := False;
      Offs.Put(Key, Loc);                        { (in place: an existing key never moves) }
    end;
    Exit;
  end;
  if Loc.VLen = 0 then
  begin
    Value := '';
    Exit(MV_OK);
  end;
  if not ReadFull(Loc.At + ENTRY_HEAD + Length(Key), Value, Loc.VLen) then Exit(MV_IO);
  Result := MV_OK;
end;

{ The value of an entry that may no longer be Key's latest (the saved indexes: what a record
  was at Cut), checked as ReadChecked does }
function TMvStore.GetAt(const Key: string; const Loc: TEntryLoc; var Value: string): LongInt;
begin
  if FD < 0 then Exit(MV_NOT_OPEN);
  Result := ReadChecked(Key, Loc, Value);
end;

{ ------------------------------------------------------------ THE SAVED KEY MAP }

function Le64At(P: PByte): Int64; inline;
begin
  Result := Int64(LongWord(LeAt(P))) or (Int64(LongWord(LeAt(P + 4))) shl 32);
end;

procedure PutLe32(P: PByte; N: LongWord); inline;
begin
  P[0] := N and $FF; P[1] := (N shr 8) and $FF; P[2] := (N shr 16) and $FF; P[3] := (N shr 24) and $FF;
end;

procedure PutLe64(P: PByte; N: Int64); inline;
begin
  PutLe32(P, LongWord(N and $FFFFFFFF));
  PutLe32(P + 4, LongWord(QWord(N) shr 32));
end;

const
  SNAP_HEAD = 4 + 8 + 4 + 4 + 8 + 4;             { magic, cut, fp1, fp2, liveBytes, count }
  FP_HEAD = 4096;                                { fp1: the log's first 4 KB }
  FP_TAIL = 65536;                               { fp2: the 64 KB before cut }

function TMvStore.SnapPath: string;
var
  L: LongInt;
begin
  L := Length(Path_);
  if (L > 4) and (Copy(Path_, L - 3, 4) = '.mvf') then
    Result := Copy(Path_, 1, L - 4) + '.mvx'
  else
    Result := Path_ + '.mvx';
end;

procedure TMvStore.RemoveSnapshot;
var
  M: string;
begin
  M := '';
  if PathExists(SnapPath) then RemoveFilePath(SnapPath, M);
  SnapCut := -1;
end;

function TMvStore.Touched: TLocMap;
begin
  Result := FTrack;
end;

procedure TMvStore.DropSnapState;
begin
  FromSnapshot := False;
  SnapExtra := '';
  FreeAndNil(FTrack);
end;

function TMvStore.LogEnd: Int64;
begin
  Result := EndPos;
end;

{ The fingerprint of the log up to Cut: CRCs of its first FP_HEAD bytes and of the FP_TAIL
  bytes before Cut (fewer when the log is shorter). }
function TMvStore.Fingerprint(Cut: Int64; out F1, F2: LongWord): Boolean;
var
  Buf: string;
  N: Int64;
begin
  F1 := 0;
  F2 := 0;
  Buf := '';
  N := FP_HEAD;
  if N > Cut then N := Cut;
  if N > 0 then
  begin
    if not ReadFull(0, Buf, N) then Exit(False);
    F1 := Crc32(0, PByte(Buf), N);
  end;
  N := FP_TAIL;
  if N > Cut then N := Cut;
  if N > 0 then
  begin
    if not ReadFull(Cut - N, Buf, N) then Exit(False);
    F2 := Crc32(0, PByte(Buf), N);
  end;
  Result := True;
end;

{ Reads the whole of a file into S; False when it can't. }
function ReadWholeFile(const Path: string; var S: string): Boolean;
var
  F: cint;
  St: Stat;
  Got, R, Size: Int64;
begin
  Result := False;
  F := FpOpen(Path, O_RDONLY or O_CLOEXEC);
  if F < 0 then Exit;
  try
    FillChar(St, SizeOf(St), 0);
    if FpFStat(F, St) <> 0 then Exit;
    Size := St.st_size;
    if (Size < 0) or (Size > High(LongInt)) then Exit;
    SetLength(S, Size);
    Got := 0;
    while Got < Size do
    begin
      R := FpPRead(F, PChar(S) + Got, Size - Got, Got);
      if R < 0 then
      begin
        if fpgeterrno = ESysEINTR then Continue;
        Exit;
      end;
      if R = 0 then Exit;
      Inc(Got, R);
    end;
    Result := True;
  finally
    FpClose(F);
  end;
end;

{ Fills Offs, LiveBytes and SnapExtra from the .mvx when it is whole and its fingerprint
  matches the log; False (and Offs empty) otherwise. }
function TMvStore.LoadSnapshot(out Cut: Int64): Boolean;
var
  S, Key, M: string;
  P, E: PByte;
  Len, Live, XLen, LogSize: Int64;
  NKeys, I, KLen: LongInt;
  F1, F2, G1, G2: LongWord;
  Loc: TEntryLoc;
  St: Stat;
begin
  Result := False;
  Cut := 0;
  M := '';
  if PathExists(SnapPath + '.tmp') then RemoveFilePath(SnapPath + '.tmp', M);   { a write cut short }
  S := '';
  if not IsFilePath(SnapPath) or not ReadWholeFile(SnapPath, S) then Exit;
  Len := Length(S);
  if Len < SNAP_HEAD + 8 + 4 then Exit;
  P := PByte(S);
  if LongWord(LeAt(P + Len - 4)) <> Crc32(0, P, Len - 4) then Exit;
  if (P[0] <> Ord('M')) or (P[1] <> Ord('V')) or (P[2] <> Ord('X')) or (P[3] <> Ord('1')) then Exit;
  Cut := Le64At(P + 4);
  F1 := LongWord(LeAt(P + 12));
  F2 := LongWord(LeAt(P + 16));
  Live := Le64At(P + 20);
  NKeys := LeAt(P + 28);
  { each key takes at least 14 bytes (a 1-byte key): a count the file cannot hold is refused
    before anything is reserved for it }
  if (Cut < 0) or (Live < 0) or (NKeys < 0) or (Int64(NKeys) > (Len - SNAP_HEAD - 12) div 14) then Exit;
  { the log must still be the one it was taken from }
  FillChar(St, SizeOf(St), 0);
  if FpFStat(FD, St) <> 0 then Exit;
  LogSize := St.st_size;
  if LogSize < Cut then Exit;
  if not Fingerprint(Cut, G1, G2) then Exit;
  if (G1 <> F1) or (G2 <> F2) then Exit;
  E := P + Len - 4;                              { the end of what may be read }
  P := P + SNAP_HEAD;
  Offs.Clear;
  Offs.Reserve(NKeys);
  Key := '';
  for I := 1 to NKeys do
  begin
    if P + 1 > E then Break;
    KLen := P[0];
    if (KLen < 1) or (P + 1 + KLen + 12 > E) then Break;
    SetString(Key, PChar(P + 1), KLen);
    Loc.At := Le64At(P + 1 + KLen);
    Loc.VLen := LeAt(P + 9 + KLen);
    Loc.Unchecked := True;                       { see THE SAVED KEY MAP }
    if (Loc.At < 0) or (Loc.VLen < 0) or (Loc.VLen > MAX_VALUE) or
       (Loc.At + ENTRY_HEAD + KLen + Loc.VLen > Cut) then Break;
    Offs.Put(Key, Loc);
    P := P + 13 + KLen;
  end;
  if (Offs.Count <> NKeys) or (P + 8 > E) then
  begin
    Offs.Clear;
    Exit;
  end;
  XLen := Le64At(P);
  if (XLen < 0) or (P + 8 + XLen <> E) then
  begin
    Offs.Clear;
    Exit;
  end;
  SetString(SnapExtra, PChar(P + 8), XLen);
  LiveBytes := Live;
  Result := True;
end;

function TMvStore.SaveSnapshot(const Extra: string): Boolean;
var
  K: string;
  L: TEntryLoc;
  Cur: Int64;
  Buf, Tmp, M: string;
  P, Q: PByte;
  Size: Int64;
  F1, F2: LongWord;
  NF: cint;
begin
  Result := False;
  if (not UseSnapshot) or (FD < 0) or Failed or Grouping then Exit;
  M := '';
  { the log first: a map that covers more than the disk has would fail its fingerprint, but
    there is no need to find out that way }
  if not SyncDataFd(FD, M) then Exit;
  if not Fingerprint(EndPos, F1, F2) then Exit;
  Size := SNAP_HEAD + 8 + Length(Extra) + 4;
  Cur := 0;
  while Offs.Next(Cur, K, L) do
  begin
    { the map keeps a key's length in one byte: a file with an empty or longer key (only a
      journal replay writes one) is not saved, and opens from the log as before }
    if (Length(K) = 0) or (Length(K) > 255) then Exit;
    Size := Size + 13 + Length(K);
  end;
  if Size > High(LongInt) then Exit;
  Buf := '';
  SetLength(Buf, Size);
  P := PByte(Buf);
  P[0] := Ord('M'); P[1] := Ord('V'); P[2] := Ord('X'); P[3] := Ord('1');
  PutLe64(P + 4, EndPos);
  PutLe32(P + 12, F1);
  PutLe32(P + 16, F2);
  PutLe64(P + 20, LiveBytes);
  PutLe32(P + 28, LongWord(Offs.Count));
  Q := P + SNAP_HEAD;
  Cur := 0;
  while Offs.Next(Cur, K, L) do
  begin
    Q[0] := Length(K);
    Move(PByte(K)^, Q[1], Length(K));
    Q := Q + 1 + Length(K);
    PutLe64(Q, L.At);
    PutLe32(Q + 8, LongWord(L.VLen));
    Q := Q + 12;
  end;
  PutLe64(Q, Length(Extra));
  if Length(Extra) > 0 then Move(PByte(Extra)^, Q[8], Length(Extra));
  Q := Q + 8 + Length(Extra);
  PutLe32(Q, Crc32(0, P, Size - 4));
  { written whole under another name, then renamed: no flush, see THE SAVED KEY MAP }
  Tmp := SnapPath + '.tmp';
  if not CreatePrivate(Tmp, NF, M) then Exit;
  if not WriteAllFd(NF, P, Size, M) then
  begin
    FpClose(NF);
    FpUnlink(Tmp);
    Exit;
  end;
  FpClose(NF);
  if not RenamePath(Tmp, SnapPath) then
  begin
    FpUnlink(Tmp);
    Exit;
  end;
  SnapCut := EndPos;
  Result := True;
end;

function TMvStore.Append(Op: LongInt; const Key, Value: string): LongInt;
var
  E, Why: string;
  W, Done, Total: Int64;
  Old, Loc: TEntryLoc;
  Keep: string;
  Iov: array[0..1] of TIoVec;
begin
  if FD < 0 then Exit(MV_NOT_OPEN);
  if Failed then
  begin
    LastMsg := Path_ + ' takes no more writes until the database is opened again (an earlier flush failed)';
    Exit(MV_IO);
  end;
  if Length(Value) > MAX_VALUE then
  begin
    LastMsg := 'record larger than 256 MB';
    Exit(MV_BAD_ARGUMENT);
  end;
  { the scan reads a key of 1 to 255 bytes and takes any other length for damage: such a key
    would be cut off, or the file refused, at the next open }
  if (Length(Key) < 1) or (Length(Key) > 255) then
  begin
    LastMsg := 'a key is 1 to 255 bytes';
    Exit(MV_BAD_ARGUMENT);
  end;
  { the header and key, then the value from where it is: one pwritev, no copy of the value }
  E := EncodeHead(Op, Key, Value);
  Total := Length(E) + Length(Value);
  Reserve(Total);
  Done := 0;
  while Done < Total do
  begin
    if Done < Length(E) then
    begin
      Iov[0].Base := PChar(E) + Done;
      Iov[0].Len := Length(E) - Done;
      Iov[1].Base := PChar(Value);
      Iov[1].Len := Length(Value);
      if Length(Value) > 0 then
        W := c_pwritev(FD, @Iov[0], 2, EndPos + Done)
      else
        W := c_pwritev(FD, @Iov[0], 1, EndPos + Done);
    end
    else
      W := FpPWrite(FD, PChar(Value) + (Done - Length(E)), Total - Done, EndPos + Done);
    if W < 0 then
    begin
      if fpgeterrno = ESysEINTR then Continue;
      if Done = 0 then
      begin
        LastMsg := FsErrText(fpgeterrno);
        Exit(MV_IO);
      end;
      Break;
    end;
    if W = 0 then Break;
    Inc(Done, W);
  end;
  if Done <> Total then
  begin
    LastMsg := 'short write to ' + Path_;
    FpFtruncate(FD, EndPos);                     { leave no partial entry behind }
    AllocEnd := EndPos;
    Exit(MV_IO);
  end;
  if SyncWrites and not Grouping then
  begin
    if (Group <> nil) and not ForceSync then
    begin
      { DEFERRED FLUSHES: flushed before the write is acknowledged, not here }
      Pending := True;
      Group.Note(Self);
    end
    else
    begin
      Why := '';
      if not SyncDataFd(FD, Why) then
      begin
        { the write was refused, so it must not come back after a restart: cut it off }
        FpFtruncate(FD, EndPos);
        AllocEnd := EndPos;
        Exit(Failed_(Why));
      end;
      Pending := False;                          { earlier deferred writes went with it }
      DurableEnd := EndPos + Total;
    end;
  end;
  if Offs.TryGet(Key, Old) then
  begin
    LiveBytes := LiveBytes - (ENTRY_HEAD + Length(Key) + Old.VLen);
    if Op <> OP_PUT then Offs.Remove(Key);
  end;
  if Op = OP_PUT then
  begin
    Loc.At := EndPos;
    Loc.VLen := Length(Value);
    Loc.Unchecked := False;
    Offs.Put(Key, Loc);
    LiveBytes := LiveBytes + Total;
  end;
  EndPos := EndPos + Total;
  { more than half dead and worth the trouble: compact now (the write itself is done either way;
    never inside a group, whose markers a compaction would drop) }
  if (not Grouping) and (EndPos > 1024 * 1024) and (LiveBytes * 2 < EndPos) then
  begin
    Keep := LastMsg;
    Compact;
    LastMsg := Keep;
  end;
  Result := MV_OK;
end;

function TMvStore.Put(const Key, Value: string): LongInt;
begin
  Result := Append(OP_PUT, Key, Value);
end;

function TMvStore.Del(const Key: string): LongInt;
begin
  if not Offs.Has(Key) then Exit(MV_NOT_FOUND);
  Result := Append(OP_DEL, Key, '');
end;

type
  TKeyAt = record
    Key: string;
    At: Int64;
  end;
  TKeyAtArray = array of TKeyAt;

procedure SortByAt(var A: TKeyAtArray; Lo, Hi: LongInt);
var
  I, J: LongInt;
  Pivot: Int64;
  T: TKeyAt;
begin
  while Lo < Hi do
  begin
    I := Lo;
    J := Hi;
    Pivot := A[(Lo + Hi) div 2].At;
    repeat
      while A[I].At < Pivot do Inc(I);
      while A[J].At > Pivot do Dec(J);
      if I <= J then
      begin
        T := A[I]; A[I] := A[J]; A[J] := T;
        Inc(I);
        Dec(J);
      end;
    until I > J;
    if J - Lo < Hi - I then
    begin
      SortByAt(A, Lo, J);
      Lo := I;
    end
    else
    begin
      SortByAt(A, I, Hi);
      Hi := J;
    end;
  end;
end;

{ The live entries are written in the order they are in the log (any order reads the same). }
function TMvStore.Compact: LongInt;
var
  Tmp, OutBuf, V, P, M: string;
  NF: cint;
  Keys: TKeyAtArray;
  I, N, St: LongInt;
  PK: string;
  PL: TEntryLoc;
  Cur: Int64;
  Sw: Boolean;
begin
  if FD < 0 then Exit(MV_NOT_OPEN);
  { THE SAVED KEY MAP: its offsets are about to be wrong (if it can't be deleted, its
    fingerprint no longer matches the new log) }
  RemoveSnapshot;
  Tmp := Path_ + '.compact';
  M := '';
  if not CreatePrivate(Tmp, NF, M) then
  begin
    LastMsg := M;
    Exit(MV_IO);
  end;
  Keys := nil;
  SetLength(Keys, Offs.Count);
  N := 0;
  Cur := 0;
  while Offs.Next(Cur, PK, PL) do
  begin
    Keys[N].Key := PK;
    Keys[N].At := PL.At;
    Inc(N);
  end;
  if N > 1 then SortByAt(Keys, 0, N - 1);
  OutBuf := '';
  V := '';
  for I := 0 to N - 1 do
  begin
    St := Get(Keys[I].Key, V);
    if St <> MV_OK then
    begin
      FpClose(NF);
      FpUnlink(Tmp);
      Exit(St);
    end;
    OutBuf := OutBuf + EncodeEntry(OP_PUT, Keys[I].Key, V);
    { written a megabyte at a time }
    if (Length(OutBuf) >= 1024 * 1024) or (I = N - 1) then
    begin
      if not WriteAllFd(NF, PByte(OutBuf), Length(OutBuf), M) then
      begin
        LastMsg := M;
        FpClose(NF);
        FpUnlink(Tmp);
        Exit(MV_IO);
      end;
      OutBuf := '';
    end;
  end;
  if not SyncFd(NF, M) then
  begin
    LastMsg := M;
    FpClose(NF);
    FpUnlink(Tmp);
    Exit(MV_IO);
  end;
  FpClose(NF);
  P := Path_;
  Sw := SyncWrites;
  Close;                                         { (flushes deferred writes: the swap may fail) }
  if not ReplaceFile(P, Tmp, M) then
  begin
    LastMsg := M;
    FpUnlink(Tmp);
    St := Open(P);                               { carry on with the old file }
    if St = MV_OK then Exit(MV_IO);
    Exit(St);
  end;
  SyncWrites := Sw;
  Result := Open(P);
end;

{ A record's stamp: a 64-bit FNV-1a hash of its contents and their length, "0" when there is no
  such record.  It changes when the record's contents do, and not when the file is compacted;
  an old stamp never matches different contents (only by a hash collision, 1 in 2^64).  A record
  changed and then changed back to what was read has its old stamp again: WriteIf accepts it,
  rightly, because the contents the writer based its change on are the current ones. }
function TMvStore.Stamp(const Key: string): string;
var
  V: string;
  H: QWord;
  I: LongInt;
  P: PByte;
begin
  V := '';
  if Get(Key, V) <> MV_OK then Exit('0');
  H := QWord($cbf29ce484222325);
  P := PByte(V);
  for I := 0 to Length(V) - 1 do
    H := (H xor P[I]) * QWord($100000001b3);
  Result := LowerCase(IntToHex(Int64(H), 16)) + '.' + IntToStr(Length(V));
end;

{ Flushes what was written without SyncWrites (a transaction's writes, for one). }
function TMvStore.SyncNow: LongInt;
var
  M: string;
begin
  if FD < 0 then Exit(MV_NOT_OPEN);
  if Failed then Exit(MV_IO);
  M := '';
  if not SyncDataFd(FD, M) then Exit(Failed_(M));
  Pending := False;
  DurableEnd := EndPos;
  Result := MV_OK;
end;

{ EndGroup's flush: made now, or (DEFERRED FLUSHES) left to the one who acknowledges it }
function TMvStore.FlushOrDefer: LongInt;
begin
  if (Group <> nil) and not ForceSync then
  begin
    if FD < 0 then Exit(MV_NOT_OPEN);
    if Failed then Exit(MV_IO);
    Pending := True;
    Group.Note(Self);
    Exit(MV_OK);
  end;
  Result := SyncNow;
end;

function TMvStore.FlushJob(out DupFd: cint; out UpTo: Int64): Boolean;
begin
  DupFd := -1;
  UpTo := EndPos;
  if (FD < 0) or (not Pending) or Failed then Exit(False);
  { a handle of its own: the store may close or swap its file (Compact) while it is flushed }
  if FlushFD >= 0 then DupFd := FpFcntl(FlushFD, F_DUPFD_CLOEXEC, 0)
  else DupFd := FpFcntl(FD, F_DUPFD_CLOEXEC, 0);
  Result := DupFd >= 0;
end;

procedure TMvStore.FlushDone(UpTo: Int64);
begin
  if UpTo > DurableEnd then DurableEnd := UpTo;
  if DurableEnd >= EndPos then Pending := False;
end;

procedure TMvStore.FlushFailed(const Why: string);
begin
  { as Append's failed flush: what was not flushed must not come back after a restart }
  if FD >= 0 then
  begin
    FpFtruncate(FD, DurableEnd);
    AllocEnd := DurableEnd;
  end;
  Failed_(Why);
end;

{ ------------------------------------------------------------------ TSyncGroup }

procedure TSyncGroup.Note(S: TMvStore);
begin
  Inc(Seq);
  if Holds(S) then Exit;
  if NStores >= Length(Stores) then SetLength(Stores, NStores * 2 + 8);
  Stores[NStores] := S;
  Inc(NStores);
end;

procedure TSyncGroup.Forget(S: TMvStore);
var
  I: LongInt;
begin
  for I := 0 to NStores - 1 do
    if Stores[I] = S then
    begin
      Stores[I] := Stores[NStores - 1];
      Dec(NStores);
      Exit;
    end;
end;

function TSyncGroup.Holds(S: TMvStore): Boolean;
var
  I: LongInt;
begin
  for I := 0 to NStores - 1 do
    if Stores[I] = S then Exit(True);
  Result := False;
end;

function TMvStore.SizeOnDisk: Int64;
begin
  Result := EndPos;
end;

function TMvStore.LiveSize: Int64;
begin
  Result := LiveBytes;
end;

initialization
  CrcInit;
end.
