{ The store: one MV file is one OS file, <name>.mvf, an append-only log of entries (the folder's
  DATA_FORMAT 1, in MvEngine):

      entry   "MVR1"  op(1)  keyLen(4)  valueLen(4)  crc32(4)  key  value
              op 1 = put, 2 = delete; little-endian; the CRC covers op, key and value

  Opening reads the log once, keeping each live key's entry offset in memory.  A torn or
  damaged entry at the end (a crash in the middle of a write) is cut off, so the file always
  holds a prefix of the writes that were made.  A damaged entry with a good entry anywhere
  after it is not a torn write, unless FLUSH MARKS says so: the file is left alone and Open
  answers MV_CORRUPT.  A write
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
  One that fails before the swap (a full disk, for one) has changed nothing: the open or the
  write goes on with the file as it is, and it is not tried again for COMPACT_RETRY.  When the
  swap was made and its name could not be flushed, a power cut could bring the old file back, so
  the store then takes no more writes (as after a failed flush), and Open answers MV_IO.

  DEFERRED FLUSHES (group commit).  A store with a Group does not flush a synced write itself:
  it appends the entry, notes that it has unflushed writes (Pending) in its Group, and leaves
  the flush to whoever acknowledges the write (TEngine.WaitDurable), which flushes every pending
  store at once, not holding the engine.  Without a Group (the default) a write is flushed in
  Append as before.  See GROUP COMMIT in mvengine.pas.

  FLUSH MARKS.  The disk is free to write unflushed pages in any order, so after a power cut a
  later one can be there and an earlier one not: a hole in the log with good entries after it,
  which is no damage, since nothing after the last flush was promised.  To tell the two apart,
  an entry written while something before it was not flushed yet has a flush mark before it: a
  delete of the reserved key chr(1) & "mark" whose value is DurableEnd (8 bytes, and a dot), how
  far the log was on the disk when it was written.  An older MV Mini reads a mark as a delete of nothing.
    - A mark speaks for the entries that begin after it in the same 512 bytes (a SECTOR, the
      least a disk writes whole), so one mark serves many small entries, and an entry that
      reached the disk always has its mark there too.  An entry with no mark in its sector was
      written when everything before it was on the disk, as every entry of an older MV Mini is
      taken to be.  A store whose writes are flushed one by one writes no marks.
    - Opening finds damage at P and good entries after it.  When every one of them has a mark
      in its sector and no mark after P says more than P was on the disk, P was never flushed:
      a torn write, cut off with all after it.  Otherwise flushed data is damaged: refused.
    - The .mvx of a clean close is a witness too: damage before the end of the log it covers
      (SaidFlushed) is refused, also in the last entry.  One that does not match a log which
      opened is deleted, so that it is never a witness against a later log.
    - An entry that needs no mark but would begin in a marked sector gets one that says
      everything before it was on the disk, and so does the end of the log at a clean close.
    - Nothing is ever cut off on the strength of a read that failed: Open then answers MV_IO and
      leaves the file as it is.
  What cannot be told apart from a power cut, and is cut off: damage to what was written since
  the last flush but one, when nothing was written since that flush and the file was not closed
  cleanly, or its .mvx is gone (the last write or group of the log has always been so); and after a run without flushes
  (--no-sync) that was not closed, damage anywhere in what that run wrote.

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
  COMPACT_RETRY = 5 * 60 * 1000;               { ms until a compaction that failed is tried again }
  GROUP_BEGIN = #1'group';
  GROUP_END = #1'commit';
  FLUSH_MARK = #1'mark';                       { see FLUSH MARKS }
  MARK_LEN = ENTRY_HEAD + 5 + 9;
  SECTOR = 512;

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
    CutNote: string;                             { what the last Open cut off the end of the log, or '' }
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
    function Stamp(const Key: string; out S: string): LongInt;
    function SyncNow: LongInt;
    function SizeOnDisk: Int64;
    function LiveSize: Int64;
    function BeginGroup: LongInt;
    function EndGroup: LongInt;
    { DEFERRED FLUSHES, holding the engine: a duplicate of the file's handle to flush, and the
      end of the log it covers; False when nothing is pending (or no handle could be made) }
    function FlushJob(out DupFd: cint; out UpTo: Int64): Boolean;
    { the log is on the disk up to UpTo.  Not when it was cut back below UpTo meanwhile (CutBelow) }
    procedure FlushDone(UpTo: Int64);
    function CutBelow(UpTo: Int64): Boolean;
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
    GroupFrom: Int64;                            { where the group going on begins }
    { FLUSH MARKS }
    Unsynced: Boolean;                           { opened, and not known to be on the disk up to DurableEnd }
    MarkSector: Int64;                           { the sector the last mark is in, or -1 }
    MarkUpTo: Int64;                             { what it says }
    RunOpen: Boolean;                            { and nothing written since says more was flushed }
    CompactAt: QWord;                            { a compaction failed: the next no sooner than this tick }
    ReadBad: Boolean;                            { a read of the log failed since this was last cleared }
    PendFrom: Int64;                             { while Pending: where the first write not flushed yet begins }
    CutTo: Int64;                                { a flush failed and the log was cut back to here, or -1 }
    function CannotJudge: LongInt;
    function SyncFrom(From: Int64): LongInt;
    function FlushLost(const Why: string; From: Int64): LongInt;
    procedure Defer(From: Int64);
    function Marks: string;
    procedure MarkEnd;
    function NeverFlushed(At, Size: Int64): Boolean;
    function SaidFlushed(At: Int64): Boolean;
    function CompactDue: Boolean;
    function ReadFull(Pos_: Int64; var Buf: string; N: LongInt): Boolean;
    function ReadChecked(const Key: string; const Loc: TEntryLoc; var Value: string): LongInt;
    function ReadInto(Pos_: Int64; P: PByte; N: LongInt): Boolean;
    function Append(Op: LongInt; const Key, Value: string): LongInt;
    function Scan(From: Int64): LongInt;
    function LoadSnapshot(out Cut: Int64): Boolean;
    function Fingerprint(Cut: Int64; out F1, F2: LongWord): Boolean;
    function ScanPtr(Pos_: Int64; N: LongInt; Size: Int64; out P: PByte): Boolean;
    function EntryAt(Pos_, Size: Int64; out Mark: Int64): Int64;
    function GoodEntryAfter(From, Size: Int64): Int64;
    function ZerosFrom(From, Size: Int64): Boolean;
    procedure ApplyEntry(Op: LongInt; const Key: string; At: Int64; VLen: LongInt);
    function Failed_(const Why: string): LongInt;
    function Reserve(Need: Int64): LongInt;
    function SetSize(N: Int64): Boolean;
  end;

type
  { CHECKING A LOG without opening it (backups, mvmini-server --check): the file's bytes are fed
    from its start, in pieces of any size, and every entry's header and CRC is looked at.  It
    keeps nothing but the entry it is in, and writes nothing. }
  TLogCheck = class
  public
    BadAt: Int64;                                { where an entry that is not whole begins, or -1 }
    LogEnd: Int64;                               { the end of the last whole entry }
    GroupAt: Int64;                              { where a group without its closing marker begins, or -1 }
    Entries: Int64;                              { whole ones }
    constructor Create;
    procedure Feed(P: PByte; N: Int64);
    function Finish: Boolean;                    { all was fed: True when it is whole to its end }
    function Keeps: Int64;                       { how much of the log an open would keep }
  private
    Head: array[0..ENTRY_HEAD - 1] of Byte;
    NHead: LongInt;
    KLen: LongInt;
    Left: Int64;                                 { of the entry's key and value }
    Key: string;
    Crc: LongWord;
    Zeros: Boolean;                              { past the log: reserved space }
  end;

type
  { a write cut short, which opening the file cuts off; damage; or not known: a read failed }
  TBadKind = (bkTorn, bkDamage, bkUnread);

{ What it is that TLogCheck found bad at At.  FD: the file, open for reading; Path: its name (for
  its .mvx); Msg: with bkUnread, why. }
function KindOfBad(FD: cint; const Path: string; At, Size: Int64; var Msg: string): TBadKind;

{ Continues a CRC-32 over N bytes at P.  Start with Crc = 0.  (The reflected polynomial
  $EDB88320, as zlib's.) }
function Crc32(Crc: LongWord; P: PByte; N: Int64): LongWord;

var
  { for the tests: flushes asked for (SyncFd, SyncDataFd, SyncDir), and which one from now is made to
    fail as a disk's would (1: the next; 0: none; -1: every one) }
  FlushCount: Int64 = 0;
  FailFlush: LongInt = 0;
  { the same for reads (PReadFd), for asking what a path or an open file is (KindOfPath, SizeOfFd),
    and for making a file shorter (CutFd) }
  FailRead: LongInt = 0;
  FailStat: LongInt = 0;
  FailCut: LongInt = 0;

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

{ the file-system calls the engine uses }
function IsFilePath(const P: string): Boolean;
function IsDirPath(const P: string): Boolean;
function PathExists(const P: string): Boolean;

type
  TPathKind = (pkNone, pkFile, pkOther, pkUnknown);

{ What P is, for a caller that would do harm by taking an error for "not there": pkUnknown, with
  Msg, when the system would not say. }
function KindOfPath(const P: string; var Msg: string): TPathKind;
{ The reads, sizes and cuts whose failure must not be taken for something else: each says in Msg
  why it failed.  PReadFd is tried again when a signal interrupts it; it answers the bytes read,
  0 at the end of the file, -1 when it failed. }
function PReadFd(FD: cint; P: Pointer; N, Ofs: Int64; var Msg: string): Int64;
function SizeOfFd(FD: cint; out Size: Int64; var Msg: string): Boolean;
function CutFd(FD: cint; N: Int64; var Msg: string): Boolean;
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
    ESysEIO: Result := 'input/output error';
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

{ Counts Which down; True (and Msg) when a test asked for this one to fail. }
function MadeToFail(var Which: LongInt; var Msg: string): Boolean;
begin
  Result := (Which < 0) or ((Which > 0) and (InterLockedDecrement(Which) = 0));
  if Result then Msg := FsErrText(ESysEIO);
end;

function KindOfPath(const P: string; var Msg: string): TPathKind;
var
  St: Stat;
  E: LongInt;
begin
  if MadeToFail(FailStat, Msg) then Exit(pkUnknown);
  FillChar(St, SizeOf(St), 0);
  if FpStat(P, St) = 0 then
  begin
    if FPS_ISREG(St.st_mode) then Result := pkFile else Result := pkOther;
    Exit;
  end;
  E := fpgeterrno;
  if (E = ESysENOENT) or (E = ESysENOTDIR) then Exit(pkNone);
  Msg := FsErrText(E);
  Result := pkUnknown;
end;

function PReadFd(FD: cint; P: Pointer; N, Ofs: Int64; var Msg: string): Int64;
begin
  if MadeToFail(FailRead, Msg) then Exit(-1);
  repeat
    Result := FpPRead(FD, PChar(P), N, Ofs);
  until (Result >= 0) or (fpgeterrno <> ESysEINTR);
  if Result < 0 then Msg := FsErrText(fpgeterrno);
end;

function SizeOfFd(FD: cint; out Size: Int64; var Msg: string): Boolean;
var
  St: Stat;
begin
  Size := 0;
  if MadeToFail(FailStat, Msg) then Exit(False);
  FillChar(St, SizeOf(St), 0);
  if FpFStat(FD, St) <> 0 then
  begin
    Msg := FsErrText(fpgeterrno);
    Exit(False);
  end;
  Size := St.st_size;
  Result := True;
end;

function CutFd(FD: cint; N: Int64; var Msg: string): Boolean;
begin
  if MadeToFail(FailCut, Msg) then Exit(False);
  repeat
    if FpFtruncate(FD, N) = 0 then Exit(True);
  until fpgeterrno <> ESysEINTR;
  Msg := FsErrText(fpgeterrno);
  Result := False;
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

{ Counts a flush; True when a test asked for this one to fail. }
function FlushFails(var Msg: string): Boolean;
begin
  InterLockedIncrement64(FlushCount);
  Result := MadeToFail(FailFlush, Msg);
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
  if FlushFails(Msg) then
    R := -1
  else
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
  if FlushFails(Msg) then Exit(False);
  repeat
    if FpFsync(FD) = 0 then Exit(True);
  until fpgeterrno <> ESysEINTR;
  Msg := FsErrText(fpgeterrno);
  Result := False;
end;

function SyncDataFd(FD: cint; var Msg: string): Boolean;
begin
  if FlushFails(Msg) then Exit(False);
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
    R := PReadFd(FD, P + Got, N - Got, Pos_ + Got, LastMsg);
    if R = 0 then LastMsg := 'unexpected end of ' + Path_;
    if R <= 0 then
    begin
      ReadBad := True;
      Exit(False);
    end;
    Inc(Got, R);
  end;
  Result := True;
end;

{ Open's answer when a read failed while it looked at what is not whole at the end of the log: to
  cut there could throw away good entries (see FLUSH MARKS). }
function TMvStore.CannotJudge: LongInt;
begin
  LastMsg := Path_ + ' is not whole at its end, and could not be read to see why (' + LastMsg +
             '); it was left as it is';
  Result := MV_IO;
end;

function TMvStore.ReadFull(Pos_: Int64; var Buf: string; N: LongInt): Boolean;
begin
  SetLength(Buf, N);
  if N = 0 then Exit(True);
  Result := ReadInto(Pos_, PByte(Buf), N);
end;

function TMvStore.SetSize(N: Int64): Boolean;
begin
  Result := CutFd(FD, N, LastMsg);
end;

function TMvStore.Open(const Path: string; MayCreate: Boolean): LongInt;
var
  Existed: Boolean;
  M, Note_: string;
  St: LongInt;
  Cut: Int64;
begin
  if FD >= 0 then Exit(MV_ALREADY_OPEN);
  Path_ := Path;
  Failed := False;
  NoReserve := False;
  Grouping := False;
  CutNote := '';
  CutTo := -1;
  PendFrom := 0;
  M := '';
  case KindOfPath(Path, M) of
    pkUnknown:
      begin
        LastMsg := Path + ': ' + M;
        Exit(MV_IO);
      end;
    pkFile: Existed := True;
  else
    Existed := False;
  end;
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
  { the new file of a compaction cut short: nothing else would ever take it away.  (Only the
    program that holds the folder's lock opens a store.) }
  if PathExists(Path + '.compact') then
  begin
    M := '';
    RemoveFilePath(Path + '.compact', M);
  end;
  if UseSnapshot and PathExists(SnapPath + '.tmp') then
  begin
    M := '';
    RemoveFilePath(SnapPath + '.tmp', M);        { an .mvx cut short }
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
    RunOpen := False;                            { (Close writes nothing into a damaged file) }
    Close;
    Exit(St);
  end;
  { an .mvx that does not match a log which is good is another log's }
  if UseSnapshot and not FromSnapshot then RemoveSnapshot;
  Pending := False;
  DurableEnd := EndPos;
  { the program that wrote it may have been killed before it flushed: the first write makes sure,
    unless the .mvx (written after a flush) covers it all }
  if SnapCut = EndPos then Unsynced := False;
  Gen := InterLockedIncrement64(StoreGens);
  { more than half dead and worth the trouble: compact now.  If that fails and the file is still
    open, taking writes, it is as good as it was }
  if CompactDue then
  begin
    Note_ := CutNote;
    St := Compact;
    if CutNote = '' then CutNote := Note_;       { (it opened the file again) }
    if (St <> MV_OK) and ((FD < 0) or Failed) then
    begin
      Close;
      Exit(St);
    end;
  end;
  Result := MV_OK;
end;

{ More than half dead and worth the trouble, and no compaction failed a short while ago. }
function TMvStore.CompactDue: Boolean;
begin
  Result := (EndPos > 1024 * 1024) and (LiveBytes * 2 < EndPos) and
            ((CompactAt = 0) or (GetTickCount64 >= CompactAt));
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
  Zeros, Flushed: Boolean;
  H, B: PByte;
  Op: LongInt;
  Crc: LongWord;
  Key: string;
  GKeys: TStringArray;
  GOps, GLen: array of LongInt;
  GAt: array of Int64;
  GN, G: LongInt;
  M: string;

  { FLUSH MARKS: the marks past the cut went with it; one before it may be in the same sector }
  procedure WasCut;
  begin
    MarkSector := CutAt div SECTOR;
    MarkUpTo := -1;
    RunOpen := CutAt > 0;
  end;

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
  if not SizeOfFd(FD, Size, LastMsg) then Exit(MV_IO);
  Pos_ := From;
  Unsynced := Size > 0;
  MarkSector := -1;
  RunOpen := False;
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
    if (Op = OP_DEL) and (Key = FLUSH_MARK) and (VLen >= 8) then
    begin
      MarkSector := Pos_ div SECTOR;
      MarkUpTo := Le64At(B + KLen);
      RunOpen := MarkUpTo < Pos_;
      Pos_ := Pos_ + ENTRY_HEAD + KLen + VLen;
      Continue;
    end;
    if Pos_ div SECTOR <> MarkSector then RunOpen := False;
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
  ReadBad := False;                              { from here on a failed read stops the open: nothing is cut }
  Zeros := (Pos_ >= Size) or ZerosFrom(Pos_, Size);
  if ReadBad then Exit(CannotJudge);
  if (CutAt = Pos_) and (Pos_ < Size) and Zeros then
  begin
    { reserved space (see RESERVED SPACE): nothing was written there }
    EndPos := Pos_;
    Exit(MV_OK);
  end;
  if (CutAt < Pos_) and Zeros then
  begin
    { an unfinished group, and nothing after it: a torn write, cut off }
    CutNote := Path_ + ': a transaction that was not finished when the program stopped was taken away (from byte ' +
               IntToStr(CutAt) + ' of ' + IntToStr(Size) + ')';
    if not SetSize(CutAt) then Exit(MV_IO);
    M := '';
    Unsynced := not SyncFd(FD, M);
    WasCut;
    AllocEnd := CutAt;
    EndPos := CutAt;
    Exit(MV_OK);
  end;
  if Pos_ < Size then
  begin
    { damage in the middle of the log is not a torn write, unless none of what follows it was
      ever flushed (FLUSH MARKS): cutting there would throw away every later write without a
      word, so refuse and leave the file as it is }
    Later := GoodEntryAfter(Pos_ + 1, Size);
    Flushed := ((Later >= 0) and not NeverFlushed(Pos_, Size)) or SaidFlushed(Pos_);
    if ReadBad then Exit(CannotJudge);
    if Flushed then
    begin
      if Later >= 0 then
        LastMsg := ' and has good entries after it (from byte ' + IntToStr(Later) + ')'
      else
        LastMsg := ', which was on the disk when the file was last closed';
      LastMsg := Path_ + ' is damaged at byte ' + IntToStr(Pos_) + LastMsg + '; it was left as it is: restore it from a backup, or copy it aside and salvage it';
      Exit(MV_CORRUPT);
    end;
    if Later >= 0 then
      CutNote := Path_ + ': the end of the log, from byte ' + IntToStr(CutAt) + ' of ' + IntToStr(Size) +
                 ', was written but never flushed and is not whole (a power cut); it was cut off'
    else
      CutNote := Path_ + ': a write cut short at the end of the log, from byte ' + IntToStr(CutAt) + ' of ' +
                 IntToStr(Size) + ', was cut off';
    { a torn or damaged tail (and any unfinished group before it): cut it off so the next
      append starts clean }
    if not SetSize(CutAt) then Exit(MV_IO);
    M := '';
    Unsynced := not SyncFd(FD, M);
    WasCut;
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
  GroupFrom := EndPos;
  Grouping := True;                              { first, so the marker isn't flushed on its own }
  Result := Append(OP_DEL, GROUP_BEGIN, '');
  if Result <> MV_OK then Grouping := False;
end;

{ Closes the group and flushes it: from here on its writes survive a crash, and before here none
  of them do.  On failure the store refuses writes until it is opened again (see Append), and the
  group, refused, is cut off so that it does not come back then. }
function TMvStore.EndGroup: LongInt;
var
  St: LongInt;
  Keep: string;
begin
  if not Grouping then Exit(MV_NO_TRANSACTION);
  St := Append(OP_DEL, GROUP_END, '');
  Grouping := False;
  if St <> MV_OK then Exit(St);
  { its flush: made now, or (DEFERRED FLUSHES) left to the one who acknowledges it }
  if (Group <> nil) and not ForceSync then
    Defer(GroupFrom)
  else
  begin
    St := SyncFrom(GroupFrom);
    if St <> MV_OK then Exit(St);
  end;
  if CompactDue then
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

{ The length of a whole, valid entry at Pos_ (its header, its sizes and its CRC), else 0.
  This one, NeverFlushed, GoodEntryAfter and ZerosFrom set ReadBad when a read fails: what they
  answer then means nothing, and who asks them looks at it before acting on it.
  Mark: what it says when it is a flush mark, else -1. }
function TMvStore.EntryAt(Pos_, Size: Int64; out Mark: Int64): Int64;
var
  H, Body: string;
  Op: LongInt;
  KLen, VLen: Int64;
begin
  Result := 0;
  Mark := -1;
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
  if (Op = OP_DEL) and (VLen >= 8) and (Copy(Body, 1, KLen) = FLUSH_MARK) then Mark := Le64At(PByte(Body) + KLen);
  Result := ENTRY_HEAD + KLen + VLen;
end;

{ FLUSH MARKS: whether the damage at At, which has good entries after it, was never flushed. }
function TMvStore.NeverFlushed(At, Size: Int64): Boolean;
var
  P, N, Mark, Marked: Int64;
begin
  Marked := -1;                                  { the sector of the last mark found }
  P := At + 1;
  repeat
    N := EntryAt(P, Size, Mark);
    if N = 0 then
    begin
      P := GoodEntryAfter(P + 1, Size);
      if P < 0 then Exit(True);
      Continue;
    end;
    if Mark >= 0 then
    begin
      if Mark > At then Exit(False);
      Marked := P div SECTOR;
    end
    else if P div SECTOR <> Marked then
      Exit(False);
    P := P + N;
  until False;
end;

{ Where the first valid entry at or after byte From starts, or -1: read in 1 MB pieces that
  overlap by a header, so a marker split between two pieces is still seen. }
function TMvStore.GoodEntryAfter(From, Size: Int64): Int64;
const
  PIECE = 1024 * 1024;
var
  At, Mark: Int64;
  N, K: LongInt;
  Buf: string;
begin
  At := From;
  Buf := '';
  N := PIECE div 64;                             { (the next one is often near) }
  while At + ENTRY_HEAD <= Size do
  begin
    if At + N > Size then N := Size - At;
    if not ReadFull(At, Buf, N) then Exit(-1);
    K := Pos('MVR1', Buf);
    while K > 0 do
    begin
      if EntryAt(At + K - 1, Size, Mark) > 0 then Exit(At + K - 1);
      K := Pos('MVR1', Buf, K + 1);
    end;
    if At + N >= Size then Break;
    At := At + N - ENTRY_HEAD;
    N := PIECE;
  end;
  Result := -1;
end;

procedure TMvStore.Close;
var
  M: string;
begin
  if FD >= 0 then
  begin
    MarkEnd;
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
  S, Key: string;
  P, E: PByte;
  Len, Live, XLen, LogSize: Int64;
  NKeys, I, KLen: LongInt;
  F1, F2, G1, G2: LongWord;
  Loc: TEntryLoc;
  St: Stat;
begin
  Result := False;
  Cut := 0;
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

{ FLUSH MARKS: whether a whole .mvx covers byte At, where the log is damaged.  Its fingerprint may
  fail for the damage itself, so only the log's beginning is compared, when that is before At. }
function TMvStore.SaidFlushed(At: Int64): Boolean;
var
  S: string;
  P: PByte;
  F1, F2: LongWord;
begin
  Result := False;
  S := '';
  if not IsFilePath(SnapPath) or not ReadWholeFile(SnapPath, S) or (Length(S) < SNAP_HEAD + 8 + 4) then Exit;
  P := PByte(S);
  if (Copy(S, 1, 4) <> 'MVX1') or (LongWord(LeAt(P + Length(S) - 4)) <> Crc32(0, P, Length(S) - 4)) then Exit;
  if Le64At(P + 4) <= At then Exit;
  if At >= FP_HEAD then
    if not Fingerprint(FP_HEAD, F1, F2) or (F1 <> LongWord(LeAt(P + 12))) then Exit;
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
    there is no need to find out that way; and Open takes what it covers to be on the disk }
  MarkEnd;
  if SyncNow <> MV_OK then Exit;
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

function MarkEntry(UpTo: Int64): string;
var
  V: string;
begin
  V := '';
  SetLength(V, 9);
  PutLe64(PByte(V), UpTo);
  V[9] := '.';                                   { (so that a log never ends in zeros) }
  Result := EncodeEntry(OP_DEL, FLUSH_MARK, V);
end;

{ FLUSH MARKS: those the entry about to be written at EndPos needs before it ('' : none).  When
  the first ends in the next sector the entry would begin there without one: then two. }
function TMvStore.Marks: string;
var
  At, Sec, UpTo: Int64;
begin
  Result := '';
  Sec := MarkSector;
  UpTo := MarkUpTo;
  if (EndPos = DurableEnd) and not (RunOpen and (Sec = EndPos div SECTOR)) then Exit;
  At := EndPos;
  while (Sec <> At div SECTOR) or (UpTo <> DurableEnd) do
  begin
    Result := Result + MarkEntry(DurableEnd);
    Sec := At div SECTOR;
    UpTo := DurableEnd;
    At := At + MARK_LEN;
  end;
end;

{ FLUSH MARKS: flushes the log and says at its end that it is, so damage found in it later is
  not taken for a power cut.  Best effort: without it the log is as good, only less sure.  The
  mark is flushed too: an entry may follow it that says nothing of what is before it. }
procedure TMvStore.MarkEnd;
var
  E, M: string;
begin
  if (FD < 0) or Failed or Grouping or not RunOpen then Exit;
  if SyncNow <> MV_OK then Exit;
  E := MarkEntry(EndPos);
  M := '';
  if FpPWrite(FD, PChar(E), MARK_LEN, EndPos) <> MARK_LEN then
  begin
    { (a part of a mark that cannot be taken away is a write cut short for the next open) }
    if CutFd(FD, EndPos, M) then AllocEnd := EndPos;
    Exit;
  end;
  MarkSector := EndPos div SECTOR;
  MarkUpTo := EndPos;
  RunOpen := False;
  EndPos := EndPos + MARK_LEN;
  if AllocEnd < EndPos then AllocEnd := EndPos;
  M := '';
  if SyncDataFd(FD, M) then DurableEnd := EndPos else Failed_(M);
end;

function TMvStore.Append(Op: LongInt; const Key, Value: string): LongInt;
var
  E, Mk, Why: string;
  W, Done, Total, ML, LastSaid: Int64;
  Unflushed: Boolean;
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
  { FLUSH MARKS: what was there at the open must be on the disk before DurableEnd is told }
  if Unsynced then
  begin
    Why := '';
    if not SyncDataFd(FD, Why) then Exit(Failed_(Why));
    Unsynced := False;
  end;
  { the marks, header and key, then the value from where it is: one pwritev, no copy of the value }
  Mk := Marks;
  ML := Length(Mk);
  Unflushed := EndPos > DurableEnd;
  LastSaid := DurableEnd;                        { (what the marks say; the flush below moves it) }
  E := EncodeHead(Op, Key, Value);
  if ML > 0 then E := Mk + E;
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
    { leave no partial entry behind.  When it cannot be taken away the store stops: a shorter
      entry written over it would be followed by what is left of it }
    Why := '';
    if not CutFd(FD, EndPos, Why) then
      Exit(Failed_('short write to ' + Path_ + ', which could not be taken back: ' + Why));
    AllocEnd := EndPos;
    LastMsg := 'short write to ' + Path_;
    Exit(MV_IO);
  end;
  if SyncWrites and not Grouping then
  begin
    if (Group <> nil) and not ForceSync then
    begin
      { DEFERRED FLUSHES: flushed before the write is acknowledged, not here }
      Defer(EndPos);
    end
    else
    begin
      Why := '';
      if not SyncDataFd(FD, Why) then Exit(FlushLost(Why, EndPos));
      Pending := False;                          { earlier deferred writes went with it }
      DurableEnd := EndPos + Total;
    end;
  end;
  if ML > 0 then
  begin
    MarkSector := (EndPos + ML - MARK_LEN) div SECTOR;
    MarkUpTo := LastSaid;
  end;
  RunOpen := Unflushed;
  if Offs.TryGet(Key, Old) then
  begin
    LiveBytes := LiveBytes - (ENTRY_HEAD + Length(Key) + Old.VLen);
    if Op <> OP_PUT then Offs.Remove(Key);
  end;
  if Op = OP_PUT then
  begin
    Loc.At := EndPos + ML;
    Loc.VLen := Length(Value);
    Loc.Unchecked := False;
    Offs.Put(Key, Loc);
    LiveBytes := LiveBytes + Total - ML;
  end;
  EndPos := EndPos + Total;
  { more than half dead and worth the trouble: compact now (the write itself is done either way;
    never inside a group, whose markers a compaction would drop) }
  if (not Grouping) and CompactDue then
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

{ The live entries are written in the order they are in the log (any order reads the same).
  On failure the store goes on with the file it had, unless it is Failed or closed after it. }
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

  { before the swap: nothing has changed }
  function GiveUp(Status: LongInt; const Why: string): LongInt;
  begin
    if Why <> '' then LastMsg := Why;
    FpClose(NF);
    FpUnlink(Tmp);
    Result := Status;
  end;

begin
  if FD < 0 then Exit(MV_NOT_OPEN);
  CompactAt := GetTickCount64 + COMPACT_RETRY;   { until this one is done, it has failed }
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
    if St <> MV_OK then Exit(GiveUp(St, ''));
    OutBuf := OutBuf + EncodeEntry(OP_PUT, Keys[I].Key, V);
    { written a megabyte at a time }
    if (Length(OutBuf) >= 1024 * 1024) or (I = N - 1) then
    begin
      if not WriteAllFd(NF, PByte(OutBuf), Length(OutBuf), M) then Exit(GiveUp(MV_IO, M));
      OutBuf := '';
    end;
  end;
  if not SyncFd(NF, M) then Exit(GiveUp(MV_IO, M));
  { deferred writes are flushed first: the swap may fail, and the old file is then the one }
  if Pending then
  begin
    St := SyncNow;
    if St <> MV_OK then Exit(GiveUp(St, ''));
  end;
  FpClose(NF);
  { THE SAVED KEY MAP: its offsets are about to be wrong (if it can't be deleted, its
    fingerprint no longer matches the new log) }
  RemoveSnapshot;
  P := Path_;
  Sw := SyncWrites;
  RunOpen := False;                              { (no MarkEnd in a file about to be replaced) }
  Close;
  if not RenamePath(Tmp, P) then
  begin
    M := FsErrText(fpgeterrno);
    FpUnlink(Tmp);
    St := Open(P);                               { carry on with the old file (CompactAt: not again now) }
    if St <> MV_OK then Exit(St);
    LastMsg := M;
    Exit(MV_IO);
  end;
  St := SyncDir(FolderOf(P), M);
  Result := Open(P);
  SyncWrites := Sw;
  if Result <> MV_OK then Exit;
  if St <> MV_OK then Exit(Failed_(M));
  CompactAt := 0;
end;

{ A record's stamp: a 64-bit FNV-1a hash of its contents and their length, "0" when there is no
  such record.  It changes when the record's contents do, and not when the file is compacted;
  an old stamp never matches different contents (only by a hash collision, 1 in 2^64).  A record
  changed and then changed back to what was read has its old stamp again: WriteIf accepts it,
  rightly, because the contents the writer based its change on are the current ones. }
{ (A record that cannot be read has no stamp: the status says so.) }
function TMvStore.Stamp(const Key: string; out S: string): LongInt;
var
  V: string;
  H: QWord;
  I: LongInt;
  P: PByte;
begin
  S := '0';
  V := '';
  Result := Get(Key, V);
  if Result = MV_NOT_FOUND then Exit(MV_OK);
  if Result <> MV_OK then
  begin
    S := '';
    Exit;
  end;
  H := QWord($cbf29ce484222325);
  P := PByte(V);
  for I := 0 to Length(V) - 1 do
    H := (H xor P[I]) * QWord($100000001b3);
  S := LowerCase(IntToHex(Int64(H), 16)) + '.' + IntToStr(Length(V));
end;

{ Flushes what was written without SyncWrites (a transaction's writes, for one). }
function TMvStore.SyncNow: LongInt;
begin
  Result := SyncFrom(EndPos);
end;

{ SyncNow, for writes from From on that are refused when it fails (EndPos: none of its own). }
function TMvStore.SyncFrom(From: Int64): LongInt;
var
  M: string;
begin
  if FD < 0 then Exit(MV_NOT_OPEN);
  if Failed then Exit(MV_IO);
  M := '';
  if not SyncDataFd(FD, M) then Exit(FlushLost(M, From));
  Pending := False;
  Unsynced := False;
  DurableEnd := EndPos;
  Result := MV_OK;
end;

{ DEFERRED FLUSHES: the write at From is flushed before it is acknowledged, not here. }
procedure TMvStore.Defer(From: Int64);
begin
  if not Pending then PendFrom := From;
  Pending := True;
  Group.Note(Self);
end;

{ A flush failed.  The writes that waited for it, from From on, are refused, and every deferred
  one not flushed yet with them (whoever waits for those is told MV_IO too), so none of them may
  come back after a restart: they are cut off.  Writes that were acknowledged without a flush
  (--no-sync) and lie before them stay. }
function TMvStore.FlushLost(const Why: string; From: Int64): LongInt;
var
  At: Int64;
  M, Tail: string;
begin
  At := From;
  if Pending then
  begin
    if PendFrom < At then At := PendFrom;
    if At < DurableEnd then At := DurableEnd;
  end;
  M := '';
  Tail := '';
  if (FD >= 0) and ((CutTo < 0) or (At < CutTo)) then
  begin
    if CutFd(FD, At, M) then
    begin
      CutTo := At;
      AllocEnd := At;
      { (best effort: a power cut before the disk has the new length could bring it back) }
      SyncDataFd(FD, M);
    end
    else
      Tail := '; what was refused could not be taken out of the file (' + M + ') and may be there when it is opened again';
  end;
  Result := Failed_(Why + Tail);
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

{ While the flush of a FlushJob ran, another one of this file failed in place and the log was cut
  back (FlushLost): what was flushed is not in the file any more. }
function TMvStore.CutBelow(UpTo: Int64): Boolean;
begin
  Result := (CutTo >= 0) and (CutTo < UpTo);
end;

procedure TMvStore.FlushDone(UpTo: Int64);
begin
  if CutBelow(UpTo) then Exit;
  if UpTo > DurableEnd then DurableEnd := UpTo;
  if DurableEnd >= EndPos then Pending := False;
end;

procedure TMvStore.FlushFailed(const Why: string);
begin
  FlushLost(Why, EndPos);
end;

{ ------------------------------------------------------------------ TLogCheck }

constructor TLogCheck.Create;
begin
  inherited Create;
  BadAt := -1;
  GroupAt := -1;
end;

procedure TLogCheck.Feed(P: PByte; N: Int64);
var
  K: Int64;
  I, VLen: LongInt;
begin
  while (N > 0) and (BadAt < 0) do
  begin
    if Zeros then
    begin
      while (N >= 8) and (PQWord(P)^ = 0) do
      begin
        Inc(P, 8);
        Dec(N, 8);
      end;
      while (N > 0) and (P^ = 0) do
      begin
        Inc(P);
        Dec(N);
      end;
      if N > 0 then BadAt := LogEnd;
      Exit;
    end;
    if NHead < ENTRY_HEAD then
    begin
      Head[NHead] := P^;
      Inc(NHead);
      Inc(P);
      Dec(N);
      if NHead < ENTRY_HEAD then Continue;
      Zeros := True;
      for I := 0 to ENTRY_HEAD - 1 do
        if Head[I] <> 0 then Zeros := False;
      if Zeros then Continue;
      KLen := LeAt(@Head[5]);
      VLen := LeAt(@Head[9]);
      if (Head[0] <> Ord('M')) or (Head[1] <> Ord('V')) or (Head[2] <> Ord('R')) or (Head[3] <> Ord('1')) or
         ((Head[4] <> OP_PUT) and (Head[4] <> OP_DEL)) or
         (KLen < 1) or (KLen > 255) or (VLen < 0) or (VLen > MAX_VALUE) then
      begin
        BadAt := LogEnd;
        Exit;
      end;
      Left := Int64(KLen) + VLen;
      Key := '';
      Crc := Crc32(0, @Head[4], 1);
      Continue;
    end;
    K := Left;
    if K > N then K := N;
    I := Length(Key);
    if I < KLen then
    begin
      if K > KLen - I then K := KLen - I;        { the key first, then the value }
      SetLength(Key, I + K);
      Move(P^, Key[I + 1], K);
    end;
    Crc := Crc32(Crc, P, K);
    Inc(P, K);
    Dec(N, K);
    Dec(Left, K);
    if Left > 0 then Continue;
    if Crc <> LongWord(LeAt(@Head[13])) then
    begin
      BadAt := LogEnd;
      Exit;
    end;
    if Head[4] = OP_DEL then
    begin
      if Key = GROUP_BEGIN then GroupAt := LogEnd
      else if Key = GROUP_END then GroupAt := -1;
    end;
    Inc(Entries);
    LogEnd := LogEnd + ENTRY_HEAD + KLen + LeAt(@Head[9]);
    NHead := 0;
  end;
end;

function TLogCheck.Finish: Boolean;
var
  I: LongInt;
begin
  if (BadAt < 0) and not Zeros then
  begin
    { an entry (or a header) the file ends in; a few zeros are reserved space }
    for I := 0 to NHead - 1 do
      if Head[I] <> 0 then BadAt := LogEnd;
  end;
  Result := (BadAt < 0) and (GroupAt < 0);
end;

function TLogCheck.Keeps: Int64;
begin
  if GroupAt >= 0 then Result := GroupAt else Result := LogEnd;
end;

function KindOfBad(FD: cint; const Path: string; At, Size: Int64; var Msg: string): TBadKind;
var
  S: TMvStore;
begin
  S := TMvStore.Create;
  try
    S.FD := FD;
    S.Path_ := Path;
    if ((S.GoodEntryAfter(At + 1, Size) < 0) or S.NeverFlushed(At, Size)) and not S.SaidFlushed(At) then
      Result := bkTorn
    else
      Result := bkDamage;
    if S.ReadBad then
    begin
      Result := bkUnread;
      Msg := S.LastMsg;
    end;
  finally
    S.FD := -1;                                  { the caller's }
    S.Free;
  end;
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
