{ The engine: one open database folder, shared by every connection in mvmini-server (or every
  session of an embedded database), with the write hooks.  The files themselves are unit
  MvStore.  Every call is made through the dispatcher (MvProto), which holds the engine's Mutex
  around it, so the methods here are not thread-safe alone (BackupCopy excepted: it runs
  without the engine, see BACKUP).

  The public part of the interface below is what the dispatcher, the service and the
  embedded database use; what is private is this unit's own.

  THE FOLDER
      mvmini.lock       held with an exclusive OS lock (flock) by the one program that owns the folder
      _catalog.mvf      the catalog: one record per file (layout below), plus _options and
                        _sequences (names that can never be file names)
      _journal.mvj      only while a transaction of several writes is being stored
      <FILE>.mvf        one per file

  FILE NAMES are case-sensitive, but CreateFile refuses (MV_BAD_NAME) one that differs only in
  case from a file there is, and one Windows keeps for a device: on Windows two such files would
  be one, and a folder must work on either system.  A folder that has such files already
  goes on working here.

  A CATALOG RECORD (id = the file's name) is itself a dynamic array:
      1  indexed field numbers                      (multivalued, 1 and 8 associated)
      2  dictionary: field names                    (multivalued, 2-6 associated)
      3  dictionary: field numbers
      4  dictionary: output conversions
      5  dictionary: input conversions
      6  dictionary: descriptions
      7  the last sequential id NextId gave
      8  each index's conversion: "" exact, "N" numeric order, or a conversion code
      9  sync mode (MV_SYNC_DEFAULT / ON / OFF)
     10  largest record allowed, in bytes (0: no limit)
     11  most records allowed (0: no limit)
     12  "1": the file's .mvf exists (made by CreateFile); a missing one is damage

  LOCKS belong to a session (each service connection is a session of its own) and are
  MANDATORY: a write of a record another session has locked -- exclusively, shared, or by
  locking the whole file -- is refused with MV_LOCKED.  They live in memory only, and a
  session's locks go when it ends.

  INDEXES are kept in memory in key order, rebuilt from the data when a file is opened, and
  updated by every write, so they can never be out of step with the records.  An index on a
  field holds every value and subvalue of it (empty ones excepted).

  TRANSACTIONS buffer a session's writes until Commit.  Commit checks every write (locks,
  limits, hooks), then -- when there is more than one -- writes them all to _journal.mvj and
  flushes it, then stores them and removes the journal.  Opening a folder with a whole journal
  in it finishes storing it; a torn one is discarded (its Commit never returned).  So after a
  crash a transaction's writes are all there or none are.

  FAIL-STOP: when a commit fails after its journal is on the disk (a write or a flush refused
  by the operating system), part of it may be stored and part not.  The engine then stops:
  every later command answers MV_IO until the folder is opened again, and opening it replays
  the journal.  Nothing can be written in between, so a journal can never be replayed over
  newer writes, and a half-stored transaction is never seen as final.

  HOOKS -- functions the engine calls around every write and delete of a file.

    BEFORE   function( file, id, oldRec, var newRec, deleting, var msg ): LongInt
             Runs before the write is stored.  It may change newRec (a derived field, a
             normalised value, a last-changed date) or refuse the write by returning any
             status but MV_OK (the writer gets MV_REFUSED and msg).  oldRec is "" for a new
             record; for a delete, deleting is True and newRec is "".
    AFTER    procedure( file, id, oldRec, newRec, deleting )
             Runs after the write is stored (a counter, a log line, a cache to clear).

  Register them for one file or for "*" (every file; it runs after the file's own): the
  process's hooks (RegisterHook, at startup, before the folder is opened or served) run for
  every engine of the process; an engine's own (TEngine.SetHooks, holding its mutex: what an
  embedded database's RegisterHook does, see MvEmbedded) run for that engine only, before the
  process's.

  RULES.  Hooks run inside the engine, holding it, for every session's writes, and inside a
  transaction at Commit.  So a hook must be quick and must NOT call the engine (that would
  wait for it forever); it sees and changes only the record it is given.  An exception a hook
  raises is caught: from a before hook it refuses the write (MV_REFUSED, the exception's
  message); from an after hook it is ignored (the write is stored already).

  GROUP COMMIT (optional; off unless the dispatcher turns it on with GroupCommit := True).
  Without it a synced write is flushed (fdatasync) inside the command, holding the engine, so
  every other session waits for each flush.  With it a store appends a synced write and only
  notes that it is not flushed yet (DEFERRED FLUSHES in mvstore.pas); the dispatcher, after the
  command and still holding the engine, takes DurableTicket, lets go of the engine, and calls
  WaitDurable( ticket ) before it answers.  WaitDurable flushes every store with deferred writes
  in one go -- one waiting session leads, the others wait for its flush -- so one fdatasync per
  file covers every write made before it, and nobody holds the engine during a flush.
    - A command's answer is sent only when every write made before the command finished (its
      own and any other session's it may have seen) is on the disk: the ticket is the count of
      deferred flushes at that moment, so nothing a client is told can be lost by a crash.
    - A flush that fails stops the engine (FAIL-STOP), cuts the failed file's unflushed tail off
      (as a failed flush in a write does), and every waiter not yet covered gets MV_IO.
    - What must be on the disk before a step that cannot be undone is still flushed in place:
      a commit's journal and its files, the catalog before DeleteFile removes a data file,
      the replay of a journal; a store flushes its deferred writes when it is closed. }
unit MvEngine;

{$mode objfpc}{$H+}
{$Q-}{$R-}
{ FPC 3.2.2's own Generics.Collections warns, at every TDictionary specialization, of an
  abstract enumerator it never constructs (warning 4046): not this unit's, so not shown }
{$WARN 4046 OFF}

interface

uses SysUtils, Classes, MvMini, Generics.Collections, AVL_Tree, MvStore;
{$WARN 4046 OFF}   { again: compiling a used unit resets it }

type
  { before- and after-write hooks (HOOKS above) }
  TMvBeforeWrite = function(const AFile, Id, OldRec: string; var NewRec: string;
                            Deleting: Boolean; var Msg: string): LongInt;
  TMvAfterWrite = procedure(const AFile, Id, OldRec, NewRec: string; Deleting: Boolean);

  { BackupBegin fills it holding the engine; BackupCopy copies from it, not holding it }
  TBackupPlan = class
  public
    Folder: string;
    Names: TStringArray;
    Files: array of LongInt;                    { opened for reading }
    Lengths: array of Int64;
    destructor Destroy; override;
  end;

  { ---- the engine's own types ---- }

  { An ordered set of strings in byte order: an AVL tree whose nodes hold the strings themselves (each node's Data is an
    AnsiString reference, counted by hand). }
  { An AVL tree of AnsiStrings (in node.Data, a counted reference) with a one-descent insert.
    Each tree has a node manager of its own (FPC's default is the global NodeMemManager, which
    is not thread-safe): so a tree is safe wherever its owner is -- here under the engine's
    mutex -- whatever other trees in the process do. }
  TKeyTree = class(TAVLTree)
  public
    function AddKey(const K: string): Boolean;  { False: K was there already }
    function FindKey(const K: string): TAVLTreeNode;
  end;

  TIndexTree = class
  private
    FTree: TKeyTree;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Put(const K: string);
    procedure Remove(const K: string);
    { the node of the smallest key >= K, or nil }
    function Ceiling(const K: string): TAVLTreeNode;
  end;

  TStrIntMap = specialize TDictionary<string, LongInt>;
  TStrSetMap = specialize TDictionary<string, TStrIntMap>;      { a name -> a set of keys }
  TIntSetMap = specialize TDictionary<LongInt, TStrIntMap>;     { a session -> a set of keys }
  TStrStrMap = specialize TDictionary<string, string>;
  TIntStrMap = specialize TDictionary<LongInt, string>;

  TFileState = class
  public
    Nm: string;
    Store: TMvStore;
    IdxFields: array of LongInt;
    IdxConv: TStringArray;
    { every index of the file in one ordered set, one entry per record and value:
          str( field ) & chr( 0 ) & value & chr( 0 ) & id
      so adding or removing one is one tree operation, however many records share the value.
      A chr( 0 ) inside a value is stored as chr( 1 ) (IndexValue), so the key splits cleanly. }
    Idx: TIndexTree;
    SyncMode: LongInt;
    MaxBytes: LongInt;
    MaxRecs: LongInt;
    { the ids in SelectAll's order (the first NSorted of Sorted); a record added or deleted is
      put in or taken out in place, or (after many such without a SelectAll) sorted again later }
    Sorted: TStringArray;
    NSorted: LongInt;
    SortedOk: Boolean;
    SortedEdits: LongInt;                       { edits in place since the list was last used }
    Joined: string;                             { Sorted, as SelectAll's FM list (when JoinedOk) }
    JoinedOk: Boolean;
    constructor Create;
    destructor Destroy; override;
  end;

  { a transaction's pending write: a record (sharing the caller's string: no copy) or a delete }
  TPending = record
    Del: Boolean;
    Rec: string;
  end;
  TPendMap = specialize TDictionary<string, TPending>;

  TTxn = class
  public
    Keys: TStringArray;                         { file & chr( 0 ) & id, in the order first written }
    NKeys: LongInt;
    Pend: TPendMap;                             { key -> the record to write, or a delete }
    Release: TStringArray;                      { the locks the writes would have released }
    NRelease: LongInt;
    Stamps: TStrStrMap;                         { key -> the stamp a WriteIf expects, checked again at Commit }
    Bytes: Int64;                               { of the pending writes' keys and records }
    constructor Create;
    destructor Destroy; override;
    procedure PushRelease(const K: string);
  end;

  TFileMap = specialize TDictionary<string, TFileState>;
  TTxnMap = specialize TDictionary<LongInt, TTxn>;

  { a watcher's changes not yet taken: a buffer that grows by doubling, appended to in place }
  TChangeQueue = class
  public
    Buf: string;
    Len: SizeInt;
    Over: Boolean;                              { overflowed: holds only the overflow note }
  end;
  TQueueMap = specialize TDictionary<LongInt, TChangeQueue>;

  { opaque pthread objects (glibc x86-64 sizes are 40 and 48 bytes) }
  TPMutex = record Space: array[0..7] of QWord; end;
  TPCond = record Space: array[0..7] of QWord; end;

  TEngine = class
  public
    { the service's and the dispatcher's view of the engine }
    LastMsg: string;
    Mutex: TRTLCriticalSection;                 { Dispatch holds it around each command }
    SyncWrites: Boolean;
    Sessions: LongInt;
    Commands: Int64;
    AuditFile: string;
    Failed: Boolean;                            { fail-stop: every command answers MV_IO }
    FailMsg: string;
    Users: LongInt;
    NextSession: LongInt;
    LiveConns: LongInt;                         { service: connections being served }
    PreAuth: LongInt;                           { service: of those, yet to give a token }
    Started: Double;

    constructor Create;
    destructor Destroy; override;
    function Open(const Dir: string): LongInt;
    procedure Close;

    function CreateFile(const Nm: string): LongInt;
    function DeleteFile(const Nm: string): LongInt;
    function ListFiles(var Result_: string): LongInt;
    function CompactFile(const Nm: string): LongInt;

    function Read(Sid: LongInt; const AFile, Id: string; var Rec: string): LongInt;
    function Write(Sid: LongInt; const AFile, Id, Rec: string; KeepLock: Boolean): LongInt;
    function DeleteRecord(Sid: LongInt; const AFile, Id: string): LongInt;
    function Exists(Sid: LongInt; const AFile, Id: string): LongInt;
    function ReadV(Sid: LongInt; const AFile, Id: string; F: LongInt; var Value: string): LongInt;
    function WriteV(Sid: LongInt; const AFile, Id: string; F: LongInt; const Value: string): LongInt;
    function ReadMany(Sid: LongInt; const AFile: string; const Ids: TStringArray;
                      var Recs: TStringArray; var Found: string): LongInt;
    function WriteMany(Sid: LongInt; const AFile: string; const Ids, Recs: TStringArray): LongInt;
    function ReadStamp(Sid: LongInt; const AFile, Id: string; var Rec, Stamp: string): LongInt;
    function WriteIf(Sid: LongInt; const AFile, Id, Rec, Stamp: string): LongInt;
    function SelectIds(const AFile: string; var Result_: string): LongInt;
    function SelectPage(const AFile, After: string; N: LongInt; var Result_: string): LongInt;
    function CountRecords(const AFile: string; var N: LongInt): LongInt;
    function NextId(const AFile: string; var Id: string): LongInt;

    function BeginTxn(Sid: LongInt): LongInt;
    function CommitTxn(Sid: LongInt): LongInt;
    function RollbackTxn(Sid: LongInt): LongInt;
    function InTxn(Sid: LongInt): Boolean;      { the session has a transaction open }

    function TryLock(Sid: LongInt; const AFile, Id: string): LongInt;
    function TryLockShared(Sid: LongInt; const AFile, Id: string): LongInt;
    function TryLockFile(Sid: LongInt; const AFile: string): LongInt;
    function UnlockFile(Sid: LongInt; const AFile: string): LongInt;
    function Unlock(Sid: LongInt; const AFile, Id: string): LongInt;
    procedure UnlockAll(Sid: LongInt);
    { the lock queues (LOCK QUEUES, in the implementation), for the dispatcher's waits }
    procedure WaitJoin(const Key: string; Sid: LongInt);
    procedure WaitLeave(const Key: string; Sid: LongInt);
    function WaitFirst(const Key: string): LongInt;
    function WaitingSharer(Sid: LongInt; const Key: string): Boolean;
    function HoldsShared(Sid: LongInt; const Key: string): Boolean;

    function CreateIndex(const AFile: string; F: LongInt; const Conv: string): LongInt;
    function DeleteIndex(const AFile: string; F: LongInt): LongInt;
    function ListIndexes(const AFile: string; var Result_, Convs: string): LongInt;
    function Find(const AFile: string; F: LongInt; const Value: string; var Result_: string): LongInt;
    function FindRange(const AFile: string; F: LongInt; const Lo, Hi: string; var Result_: string): LongInt;
    function FindPrefix(const AFile: string; F: LongInt; const Prefix: string; var Result_: string): LongInt;

    function DefineField(const AFile, Nm: string; F: LongInt; const OConv_, IConv_, Desc: string): LongInt;
    function RemoveField(const AFile, Nm: string): LongInt;
    function GetField(const AFile, Nm: string; var Result_: string): LongInt;
    function ListFields(const AFile: string; var Result_: string): LongInt;
    function GetDict(const AFile: string; var Results: TStringArray): LongInt;

    function SetFileSync(const AFile: string; Mode: LongInt): LongInt;
    function SetLimits(const AFile: string; MaxBytes, MaxRecs: LongInt): LongInt;
    function FileInfo(const AFile: string; var Result_: string): LongInt;
    function NextSeq(const Nm: string; var Result_: string): LongInt;
    function SetSeq(const Nm, Value: string): LongInt;
    function SetAudit(const AFile: string): LongInt;
    function Backup(const Folder: string): LongInt;
    function BackupBegin(const Folder: string; Plan: TBackupPlan): LongInt;

    function Watch(Sid: LongInt; const AFile: string): LongInt;
    function Unwatch(Sid: LongInt; const AFile: string): LongInt;
    function TakeChanges(Sid: LongInt): string;
    function Stats(var Result_: string): LongInt;
    procedure EndSession(Sid: LongInt);
    { the service tells the engine who a session is, for the audit }
    procedure SetWho(Sid: LongInt; const Who: string);
    { This engine's own hooks of AFile (or "*"), run before the process's; replaces any it had.
      MV_OK or MV_BAD_NAME.  The caller holds Mutex. }
    function SetHooks(const AFile: string; Before: TMvBeforeWrite; After: TMvAfterWrite): LongInt;
    { Removes this engine's own hooks of AFile.  MV_OK or MV_NOT_FOUND.  The caller holds Mutex. }
    function ClearHooks(const AFile: string): LongInt;

    { GROUP COMMIT (see above); GroupCommit is set holding the engine (or before Open).
      Holding the engine, after a command: 0 when the command needs no flush to be answered,
      else the ticket to pass to WaitDurable. }
    function DurableTicket: Int64;
    { NOT holding the engine: returns when every write made before the ticket was taken is
      on the disk -- MV_OK -- or when a flush failed -- MV_IO and Msg (the engine has stopped).
      Ticket 0: MV_OK at once. }
    function WaitDurable(Ticket: Int64; var Msg: string): LongInt;

  private
    FDir: string;
    FIsOpen: Boolean;
    FReplaying: Boolean;
    FLockFd: LongInt;                           { mvmini.lock, -1 when not open }
    FCatalog: TMvStore;
    FFiles: TFileMap;
    FLocks: TStrIntMap;                         { file & chr( 0 ) & id -> the session holding it }
    FShared: TStrStrMap;                        { file & chr( 0 ) & id -> sessions sharing it, FM between }
    FFileLocks: TStrIntMap;                     { file -> the session holding the whole file }
    FTxns: TTxnMap;
    FWatches: TIntStrMap;                       { session -> the files it watches ("*" every one) }
    FQueues: TQueueMap;                         { session -> changes not yet taken }
    FSessKeys: TIntSetMap;                      { session -> the record locks it holds (FLocks, FShared) }
    FFileKeys: TStrSetMap;                      { file -> its records locked by anyone }
    { GROUP COMMIT }
    FGroupCommit: Boolean;
    FGroupLive: Boolean;                        { open, and done opening }
    FSync: TSyncGroup;                          { the stores with deferred flushes (engine mutex) }
    FFlushMx: TPMutex;                          { guards the next four }
    FFlushCv: TPCond;
    FDurableSeq: Int64;                         { every deferred flush up to this one is made }
    FFlushing: Boolean;                         { a waiter is flushing for everyone }
    FFlushFailed: Boolean;
    FFlushFailMsg: string;
    FWaiting: TStrStrMap;                       { lock key -> the sessions waiting for it, FM between, first first }
    FWho: TIntStrMap;                           { session -> who it is, for the audit (the service sets it) }
    FAuditLost: Int64;                          { audit entries that could not be stored }
    FAuditNext: Int64;
    FHooks: TObject;                            { this engine's own hooks (a THookSet) }

    function Fail(St: LongInt; const Msg: string): LongInt;
    function FailStop(const Why: string): LongInt;
    function SyncFolder: LongInt;
    function FileOf(const Nm: string; out Fsp: TFileState): LongInt;
    function CatGet(const Nm: string; var Rec: string): LongInt;
    function CatPut(const Nm, Rec: string): LongInt;
    function CheckLock(Sid: LongInt; const AFile, Id: string): LongInt;
    function CheckPut(Sid: LongInt; Fsp: TFileState; const Id, Rec: string): LongInt;
    function DoPut(Sid: LongInt; Fsp: TFileState; const Id, Rec: string;
                   OldKnown: Boolean = False; const OldIn: string = ''): LongInt;
    function DoDel(Sid: LongInt; Fsp: TFileState; const Id: string): LongInt;
    function TxnOf(Sid: LongInt): TTxn;
    function TxnRoom(T: TTxn; Writes: LongInt; Bytes: Int64): LongInt;
    procedure TxnAdd(T: TTxn; const Key: string; Del: Boolean; const Rec: string);
    procedure ReleaseLock(Sid: LongInt; const Key: string);
    procedure RemoveShared(Sid: LongInt; const Key: string);
    function SharedByOthers(Sid: LongInt; const Key: string): Boolean;
    procedure ApplySync(Fsp: TFileState);
    procedure IndexRecord(Fsp: TFileState; I: LongInt; const Id, Rec: string; Adding: Boolean);
    procedure IndexAll(Fsp: TFileState; I: LongInt);
    function IndexOf(Fsp: TFileState; F: LongInt): LongInt;
    procedure Audit(Sid: LongInt; const Op, AFile, Id: string);
    procedure Notify(Sid: LongInt; const AFile, Id, Op: string);
    function WriteJournal(T: TTxn; const Finals: array of TPending; const Has: array of Boolean): LongInt;
    function ReplayJournal: LongInt;
    procedure SetGroupCommit(V: Boolean);
    procedure UseGroup(St: TMvStore);
    procedure HoldNote(Sid: LongInt; const AFile, Key: string);
    procedure HoldCheck(Sid: LongInt; const Key: string);
    procedure DropQueue(Sid: LongInt);
    procedure FileKeyGone(const Key: string);
  public
    property GroupCommit: Boolean read FGroupCommit write SetGroupCommit;
  end;

{ BackupCopy (BACKUP, in the implementation): copies a plan's bytes, not holding the engine }
function BackupCopy(Plan: TBackupPlan; var Msg: string): LongInt;

{ the process's hooks, for every database it opens or serves }
function RegisterHook(const AFile: string; Before: TMvBeforeWrite; After: TMvAfterWrite): LongInt;
function RemoveHook(const AFile: string): LongInt;
{ SelectAll's order: numeric ids by number, then the rest }
function IdLess(const A, B: string): Boolean;
{ True for a name Windows keeps for a device, in any case and whatever follows a '.': CON, PRN,
  AUX, NUL, COM1-COM9, LPT1-LPT9 (CON.X too) }
function IsDeviceName(const Nm: string): Boolean;

implementation

{$IFDEF UNIX}
uses BaseUnix, Unix;

{ glibc's pthreads (in libc since 2.34), for GROUP COMMIT's condition variable }
function pthread_mutex_init(M: Pointer; Attr: Pointer): cint; cdecl; external 'c';
function pthread_mutex_destroy(M: Pointer): cint; cdecl; external 'c';
function pthread_mutex_lock(M: Pointer): cint; cdecl; external 'c';
function pthread_mutex_unlock(M: Pointer): cint; cdecl; external 'c';
function pthread_cond_init(C: Pointer; Attr: Pointer): cint; cdecl; external 'c';
function pthread_cond_destroy(C: Pointer): cint; cdecl; external 'c';
function pthread_cond_wait(C: Pointer; M: Pointer): cint; cdecl; external 'c';
function pthread_cond_broadcast(C: Pointer): cint; cdecl; external 'c';
{$ELSE}
uses MvOs;                                     { the same calls, on Win32 }
{$ENDIF}

const
  CAT_INDEXES  = 1;
  CAT_NAMES    = 2;
  CAT_FIELDS   = 3;
  CAT_OCONV    = 4;
  CAT_ICONV    = 5;
  CAT_DESC     = 6;
  CAT_SEQ      = 7;
  CAT_IXCONV   = 8;
  CAT_SYNC     = 9;
  CAT_MAXBYTES = 10;
  CAT_MAXRECS  = 11;
  CAT_HASDATA  = 12;  { "1": the file's .mvf exists (made by CreateFile); a missing one is damage }

  OPTIONS_KEY  = '_options';
  SEQ_KEY      = '_sequences';
  FORMAT_KEY   = '_format';         { the folder's DATA_FORMAT }
  NEXTID_KEY   = '_nextid.';        { & file: NextId's last id }
  OPT_AUDIT    = 1;
  JOURNAL_NAME = '_journal.mvj';
  QUEUE_MAX    = 1024 * 1024;       { a watcher's queue past this becomes one overflow note }

  { A transaction's pending writes are held in memory and copied into the journal at Commit:
    beyond these, a write in it is refused (MV_TOO_LARGE) and the transaction stays as it was. }
  TXN_MAX_WRITES = 100000;
  TXN_MAX_BYTES = Int64(256) * 1024 * 1024;

  { the library's version, and the on-disk format this engine reads and writes }
  VERSION = MVMINI_VERSION;                  { the MV Mini release (MvMini) }
  DATA_FORMAT = 1;

{ ------------------------------------------------------------------ small helpers }

{ a number as the engine reads one: spaces, a sign, digits; 0 if none }
function ValLng(const S: string): Int64;
var
  I: LongInt;
  Neg: Boolean;
  N: QWord;
begin
  I := 1;
  while (I <= Length(S)) and (S[I] in [' ', #9]) do Inc(I);
  Neg := False;
  if (I <= Length(S)) and (S[I] in ['-', '+']) then
  begin
    Neg := S[I] = '-';
    Inc(I);
  end;
  N := 0;
  while (I <= Length(S)) and (S[I] in ['0'..'9']) do
  begin
    N := N * 10 + QWord(Ord(S[I]) - 48);
    Inc(I);
  end;
  if Neg then Result := -Int64(N) else Result := Int64(N);
end;

function ValInt_(const S: string): LongInt;
begin
  Result := LongInt(ValLng(S));
end;

function IStr(N: Int64): string; inline;
begin
  Result := IntToStr(N);
end;

{$IFDEF WINDOWS}
{ WINDOWS FILE NAMES.  NTFS does not tell BOOKS.mvf from Books.mvf, and CON, NUL, AUX, PRN,
  COM1-COM9 and LPT1-LPT9 (with or without something after a dot) are devices, not files.  So on
  Windows such an MV file name is refused when it is made, and a folder (from Linux) whose catalog
  holds one is refused when it is opened.  Linux takes them all, as before. }
{ the catalog's file names (its keys that do not start with _) }
function CatalogFileNames(Cat: TMvStore): TStringArray;
var
  Keys: TStringArray;
  I, N: LongInt;
begin
  Keys := Cat.KeyList;
  Result := nil;
  SetLength(Result, Length(Keys));
  N := 0;
  for I := 0 to High(Keys) do
    if Copy(Keys[I], 1, 1) <> '_' then
    begin
      Result[N] := Keys[I];
      Inc(N);
    end;
  SetLength(Result, N);
end;

{ '' when the folder's file names suit Windows; else what is wrong, naming them }
function WindowsNameProblems(Cat: TMvStore): string;
var
  Names: TStringArray;
  I, J: LongInt;
begin
  Result := '';
  Names := CatalogFileNames(Cat);
  for I := 0 to High(Names) do
  begin
    if IsDeviceName(Names[I]) then
      Result := Result + '; ' + Names[I] + ' is a Windows device name';
    for J := I + 1 to High(Names) do
      if UpperCase(Names[I]) = UpperCase(Names[J]) then
        Result := Result + '; ' + Names[I] + ' and ' + Names[J] + ' differ only in case';
  end;
  if Result <> '' then Result := Copy(Result, 3, MaxInt);
end;
{$ENDIF}

{ seconds, from the wall clock (only differences are used) }
function NowTimer: Double;
var
  Tv: TTimeVal;
begin
  FpGetTimeOfDay(@Tv, nil);
  Result := Tv.tv_sec + Tv.tv_usec / 1e6;
end;

{ byte order (memcmp, then the shorter first) }
function ByteCmp(const A, B: string): LongInt;
var
  LA, LB, L: SizeInt;
begin
  LA := Length(A);
  LB := Length(B);
  if LA < LB then L := LA else L := LB;
  if L > 0 then
  begin
    Result := CompareByte(PByte(A)^, PByte(B)^, L);
    if Result <> 0 then Exit;
  end;
  if LA < LB then Result := -1
  else if LA > LB then Result := 1
  else Result := 0;
end;

function StartsWith(const S, Pre: string): Boolean; inline;
begin
  Result := (Length(S) >= Length(Pre)) and
            ((Length(Pre) = 0) or (CompareByte(PByte(S)^, PByte(Pre)^, Length(Pre)) = 0));
end;

function LockKey(const AFile, Id: string): string; inline;
begin
  Result := AFile + #0 + Id;
end;

procedure SplitKey(const Key: string; var AFile, Id: string);
var
  P: LongInt;
begin
  P := Pos(#0, Key);
  AFile := Copy(Key, 1, P - 1);
  Id := Copy(Key, P + 1, MaxInt);
end;

function IsWholeNumber(const S: string): Boolean;
var
  T: string;
  I: LongInt;
begin
  if Copy(S, 1, 1) = '-' then T := Copy(S, 2, MaxInt) else T := S;
  if (Length(T) = 0) or (Length(T) > 18) then Exit(False);
  for I := 1 to Length(T) do
    if not (T[I] in ['0'..'9']) then Exit(False);
  Result := True;
end;

{ The key an index keeps for one value.  "": the value itself.  "N": whole numbers in
  numeric order (as 16 hex digits of the number with its sign bit flipped), anything else
  after every number.  Any other code: the value through that output conversion (MCU: any case). }
function IndexValueRaw(const Conv, V: string): string;
var
  U: QWord;
  R: string;
begin
  if Length(Conv) = 0 then Exit(V);
  if Conv = 'N' then
  begin
    if IsWholeNumber(V) then
    begin
      U := QWord(ValLng(V)) xor QWord($8000000000000000);
      Exit('0' + IntToHex(Int64(U), 16));
    end;
    Exit('1' + V);
  end;
  if OConv(V, Conv, R) = MV_OK then Exit(R);
  Result := V;
end;

function IndexValue(const Conv, V: string): string;
var
  I: LongInt;
begin
  Result := IndexValueRaw(Conv, V);
  if Pos(#0, Result) = 0 then Exit;
  UniqueString(Result);
  for I := 1 to Length(Result) do
    if Result[I] = #0 then Result[I] := #1;
end;

{ Appends id to an FM list in place (a list built one id at a time stays linear). }
procedure AddId(var List: string; const Id: string);
begin
  if Length(List) > 0 then
    List := List + FM + Id
  else
    List := Id;
end;

{ The record id at the end of an index key whose value starts at byte ValueStart. }
function IdOfIndexKey(const K: string; ValueStart: LongInt): string;
var
  Z: LongInt;
begin
  Z := Pos(#0, K, ValueStart);
  Result := Copy(K, Z + 1, MaxInt);
end;

{ The leaf values of a field -- every value and subvalue, empty ones left out, each once. }
{ (A few values are compared one by one; past HASH_FROM a hash set says which were seen.) }
function LeafValues(const Fld: string): TStringArray;
const
  HASH_FROM = 16;
var
  N, P, Q, L, K: LongInt;
  V: string;
  Seen: Boolean;
  Set_: TStrIntMap;
begin
  Result := nil;
  N := 0;
  L := Length(Fld);
  P := 1;
  Set_ := nil;
  try
    while P <= L + 1 do
    begin
      Q := P;
      while (Q <= L) and (Fld[Q] <> VM) and (Fld[Q] <> SVM) do Inc(Q);
      if Q > P then
      begin
        V := Copy(Fld, P, Q - P);
        Seen := False;
        if Set_ <> nil then
          Seen := Set_.ContainsKey(V)
        else
          for K := 0 to N - 1 do
            if Result[K] = V then
            begin
              Seen := True;
              Break;
            end;
        if not Seen then
        begin
          if N >= Length(Result) then SetLength(Result, N * 2 + 4);
          Result[N] := V;
          Inc(N);
          if Set_ <> nil then
            Set_.Add(V, 0)
          else if N >= HASH_FROM then
          begin
            Set_ := TStrIntMap.Create;
            for K := 0 to N - 1 do Set_.Add(Result[K], 0);
          end;
        end;
      end;
      P := Q + 1;
    end;
  finally
    Set_.Free;
  end;
  SetLength(Result, N);
end;

function AllDigits(const S: string): Boolean;
var
  I: LongInt;
begin
  if Length(S) = 0 then Exit(False);
  for I := 1 to Length(S) do
    if not (S[I] in ['0'..'9']) then Exit(False);
  Result := True;
end;

{ The order SelectAll and ListFiles answer in: numeric ids by their number (2 before 10),
  before every other id; other ids in byte order (UTF-8 byte order is code point order). }
function IdLess(const A, B: string): Boolean;
var
  NA, NB: Boolean;
  PA, PB: PByte;
  LA, LB, IA, IB, K: LongInt;
begin
  NA := AllDigits(A);
  NB := AllDigits(B);
  if NA and NB then
  begin
    { by number: skip leading zeros (keeping one digit), then the longer is larger, then
      digit by digit; equal numbers (7 and 07) fall back to the plain order }
    PA := PByte(A);
    PB := PByte(B);
    LA := Length(A);
    LB := Length(B);
    IA := 0;
    IB := 0;
    while (LA - IA > 1) and (PA[IA] = 48) do Inc(IA);
    while (LB - IB > 1) and (PB[IB] = 48) do Inc(IB);
    if LA - IA <> LB - IB then Exit(LA - IA < LB - IB);
    for K := 0 to LA - IA - 1 do
      if PA[IA + K] <> PB[IB + K] then Exit(PA[IA + K] < PB[IB + K]);
    Exit(ByteCmp(A, B) < 0);
  end;
  if NA <> NB then Exit(NA);
  Result := ByteCmp(A, B) < 0;
end;

{ Sorts A[0..N-1] by IdLess (a merge sort: stable, n log n). }
procedure SortIdArray(var A: TStringArray; N: LongInt);
var
  Tmp: TStringArray;

  procedure MergeSort(Lo, Hi: LongInt);
  var
    Mid, I, J, K: LongInt;
    T: string;
  begin
    if Hi - Lo < 16 then
    begin
      for I := Lo + 1 to Hi do
      begin
        T := A[I];
        J := I - 1;
        while (J >= Lo) and IdLess(T, A[J]) do
        begin
          A[J + 1] := A[J];
          Dec(J);
        end;
        A[J + 1] := T;
      end;
      Exit;
    end;
    Mid := (Lo + Hi) div 2;
    MergeSort(Lo, Mid);
    MergeSort(Mid + 1, Hi);
    if not IdLess(A[Mid + 1], A[Mid]) then Exit;
    for I := Lo to Mid do Tmp[I] := A[I];
    I := Lo;
    J := Mid + 1;
    K := Lo;
    while (I <= Mid) and (J <= Hi) do
    begin
      if IdLess(A[J], Tmp[I]) then
      begin
        A[K] := A[J];
        Inc(J);
      end
      else
      begin
        A[K] := Tmp[I];
        Inc(I);
      end;
      Inc(K);
    end;
    while I <= Mid do
    begin
      A[K] := Tmp[I];
      Inc(I);
      Inc(K);
    end;
  end;

begin
  if N < 2 then Exit;
  Tmp := nil;
  SetLength(Tmp, N);
  MergeSort(0, N - 1);
end;

function UpperA(const S: string): string; inline;
begin
  Result := UpperCase(S);                       { a-z only: other bytes stay }
end;

function IsDeviceName(const Nm: string): Boolean;
var
  S: string;
  I: LongInt;
begin
  S := UpperA(Nm);
  I := Pos('.', S);
  if I > 0 then S := Copy(S, 1, I - 1);
  if (S = 'CON') or (S = 'PRN') or (S = 'AUX') or (S = 'NUL') then Exit(True);
  Result := (Length(S) = 4) and (S[4] in ['1'..'9']) and
            ((Copy(S, 1, 3) = 'COM') or (Copy(S, 1, 3) = 'LPT'));
end;

{ the keys of the maps, copied, so the maps may change while they are walked }
function KeysOfSI(M: TStrIntMap): TStringArray;
var
  K: string;
  I: LongInt;
begin
  Result := nil;
  SetLength(Result, M.Count);
  I := 0;
  for K in M.Keys do
  begin
    Result[I] := K;
    Inc(I);
  end;
end;

function KeysOfSS(M: TStrStrMap): TStringArray;
var
  K: string;
  I: LongInt;
begin
  Result := nil;
  SetLength(Result, M.Count);
  I := 0;
  for K in M.Keys do
  begin
    Result[I] := K;
    Inc(I);
  end;
end;

type
  TIntArray = array of LongInt;

function KeysOfIS(M: TIntStrMap): TIntArray;
var
  K, I: LongInt;
begin
  Result := nil;
  SetLength(Result, M.Count);
  I := 0;
  for K in M.Keys do
  begin
    Result[I] := K;
    Inc(I);
  end;
end;

{ ------------------------------------------------------------------ SelectAll's sorted ids }

const
  { edits in place allowed between two uses of the list; past this the list is dropped and
    sorted again when next used (a bulk load must not cost a shift per record) }
  SORTED_EDITS_MAX = 64;

{ The first of Fsp.Sorted[0..NSorted-1] that Id comes before (IdLess), or NSorted }
function SortedPos(Fsp: TFileState; const Id: string): LongInt; forward;

procedure SortedDrop(Fsp: TFileState);
begin
  Fsp.SortedOk := False;
  Fsp.Sorted := nil;
  Fsp.NSorted := 0;
  Fsp.JoinedOk := False;
  Fsp.Joined := '';
end;

{ A record was added: its id goes into the sorted list in place (a shift, no sort). }
procedure SortedAdd(Fsp: TFileState; const Id: string);
var
  At: LongInt;
begin
  if not Fsp.SortedOk then Exit;
  Inc(Fsp.SortedEdits);
  if Fsp.SortedEdits > SORTED_EDITS_MAX then
  begin
    SortedDrop(Fsp);
    Exit;
  end;
  At := SortedPos(Fsp, Id);
  if Fsp.NSorted >= Length(Fsp.Sorted) then SetLength(Fsp.Sorted, Fsp.NSorted + Fsp.NSorted div 4 + 16);
  { the slots past NSorted are nil: shift the references up one, then fill the gap }
  if At < Fsp.NSorted then
    Move(Fsp.Sorted[At], Fsp.Sorted[At + 1], (Fsp.NSorted - At) * SizeOf(Pointer));
  Pointer(Fsp.Sorted[At]) := nil;
  Fsp.Sorted[At] := Id;
  Inc(Fsp.NSorted);
  Fsp.JoinedOk := False;
  Fsp.Joined := '';
end;

{ A record was deleted: its id comes out of the sorted list in place. }
procedure SortedDel(Fsp: TFileState; const Id: string);
var
  Lo, Hi, M: LongInt;
begin
  if not Fsp.SortedOk then Exit;
  Inc(Fsp.SortedEdits);
  if Fsp.SortedEdits > SORTED_EDITS_MAX then
  begin
    SortedDrop(Fsp);
    Exit;
  end;
  { the first that is not before Id }
  Lo := 0;
  Hi := Fsp.NSorted;
  while Lo < Hi do
  begin
    M := (Lo + Hi) div 2;
    if IdLess(Fsp.Sorted[M], Id) then Lo := M + 1 else Hi := M;
  end;
  if (Lo >= Fsp.NSorted) or (Fsp.Sorted[Lo] <> Id) then
  begin
    SortedDrop(Fsp);                             { not there: cannot happen; sort again }
    Exit;
  end;
  Fsp.Sorted[Lo] := '';
  if Lo < Fsp.NSorted - 1 then
    Move(Fsp.Sorted[Lo + 1], Fsp.Sorted[Lo], (Fsp.NSorted - Lo - 1) * SizeOf(Pointer));
  Pointer(Fsp.Sorted[Fsp.NSorted - 1]) := nil;
  Dec(Fsp.NSorted);
  Fsp.JoinedOk := False;
  Fsp.Joined := '';
end;

{ ------------------------------------------------------------------ hooks }

type
  TBeforeMap = specialize TDictionary<string, TMvBeforeWrite>;
  TAfterMap = specialize TDictionary<string, TMvAfterWrite>;

  { A set of hooks: the process's own (RegisterHook) and one per engine (TEngine.SetHooks).  A
    write runs the engine's hooks first, then the process's; in each, the file's own, then "*". }
  THookSet = class
  public
    Before: TBeforeMap;
    After: TAfterMap;
    constructor Create;
    destructor Destroy; override;
    function Set_(const AFile: string; B: TMvBeforeWrite; A: TMvAfterWrite): LongInt;
    function Remove(const AFile: string): LongInt;
  end;

constructor THookSet.Create;
begin
  inherited Create;
  Before := TBeforeMap.Create;
  After := TAfterMap.Create;
end;

destructor THookSet.Destroy;
begin
  Before.Free;
  After.Free;
  inherited Destroy;
end;

function THookSet.Set_(const AFile: string; B: TMvBeforeWrite; A: TMvAfterWrite): LongInt;
begin
  if (AFile <> '*') and not IsValidName(AFile) then Exit(MV_BAD_NAME);
  Before.Remove(AFile);
  After.Remove(AFile);
  if Assigned(B) then Before.Add(AFile, B);
  if Assigned(A) then After.Add(AFile, A);
  Result := MV_OK;
end;

function THookSet.Remove(const AFile: string): LongInt;
var
  Had: Boolean;
begin
  Had := Before.ContainsKey(AFile) or After.ContainsKey(AFile);
  Before.Remove(AFile);
  After.Remove(AFile);
  if Had then Result := MV_OK else Result := MV_NOT_FOUND;
end;

var
  { the process's hooks (RegisterHook), for every database this program opens or serves }
  ProcessHooks: THookSet;

{ Sets the process's hooks of file (or "*"), replacing any it had.  MV_OK or MV_BAD_NAME.
  Either may be nil. }
function RegisterHook(const AFile: string; Before: TMvBeforeWrite; After: TMvAfterWrite): LongInt;
begin
  Result := ProcessHooks.Set_(AFile, Before, After);
end;

{ Removes the process's hooks of file (or "*").  (MvEmbedded.UnregisterHook calls it.) }
function RemoveHook(const AFile: string): LongInt;
begin
  Result := ProcessHooks.Remove(AFile);
end;

{ Runs one set's before hooks of file: its own, then "*".  MV_OK, or MV_REFUSED with msg. }
function RunBeforeSet(Hs: THookSet; const AFile, Id, OldRec: string; var NewRec: string; Deleting: Boolean;
                      var Msg: string): LongInt;
var
  I, R: LongInt;
  K: string;
  Fn: TMvBeforeWrite;
begin
  Result := MV_OK;
  if Hs.Before.Count = 0 then Exit;
  for I := 0 to 1 do
  begin
    if I = 0 then K := AFile else K := '*';
    if Hs.Before.TryGetValue(K, Fn) then
    begin
      Msg := '';
      { a hook that raises refuses the write, with its message; the caller stores nothing }
      try
        R := Fn(AFile, Id, OldRec, NewRec, Deleting, Msg);
      except
        on E: Exception do
        begin
          R := MV_REFUSED;
          Msg := E.Message;
        end
        else
        begin
          R := MV_REFUSED;
          Msg := '';
        end;
      end;
      if R <> MV_OK then
      begin
        if Length(Msg) = 0 then Msg := 'a hook of ' + AFile + ' refused the write of ' + Id;
        Exit(MV_REFUSED);
      end;
    end;
  end;
end;

{ Runs the before hooks of file: the engine's own (Own), then the process's. }
function RunBeforeHooks(Own: TObject; const AFile, Id, OldRec: string; var NewRec: string; Deleting: Boolean;
                        var Msg: string): LongInt;
begin
  Result := RunBeforeSet(THookSet(Own), AFile, Id, OldRec, NewRec, Deleting, Msg);
  if Result = MV_OK then Result := RunBeforeSet(ProcessHooks, AFile, Id, OldRec, NewRec, Deleting, Msg);
end;

{ Any hook at all, of the engine or the process: when there is none, a write need not read the
  record it replaces just to hand it to them. }
function AnyHooks(Own: TObject): Boolean; inline;
begin
  Result := (THookSet(Own).Before.Count + THookSet(Own).After.Count +
             ProcessHooks.Before.Count + ProcessHooks.After.Count) > 0;
end;

procedure RunAfterSet(Hs: THookSet; const AFile, Id, OldRec, NewRec: string; Deleting: Boolean);
var
  I: LongInt;
  K: string;
  Fn: TMvAfterWrite;
begin
  if Hs.After.Count = 0 then Exit;
  for I := 0 to 1 do
  begin
    if I = 0 then K := AFile else K := '*';
    if Hs.After.TryGetValue(K, Fn) then
      try
        Fn(AFile, Id, OldRec, NewRec, Deleting);
      except
        { the write is stored already: an after hook that raises changes nothing }
      end;
  end;
end;

procedure RunAfterHooks(Own: TObject; const AFile, Id, OldRec, NewRec: string; Deleting: Boolean);
begin
  RunAfterSet(THookSet(Own), AFile, Id, OldRec, NewRec, Deleting);
  RunAfterSet(ProcessHooks, AFile, Id, OldRec, NewRec, Deleting);
end;

{ ------------------------------------------------------------------ TIndexTree }

{ lets go of the reference a node held }
procedure DropRef(P: Pointer);
var
  S: AnsiString;
begin
  S := '';
  Pointer(S) := P;                              { S's end of scope lets it go }
end;

function CompareIndexKeys(Item1, Item2: Pointer): LongInt;
begin
  Result := ByteCmp(AnsiString(Item1), AnsiString(Item2));
end;

function TKeyTree.AddKey(const K: string): Boolean;
var
  N, Parent: TAVLTreeNode;
  C: LongInt;
  P: Pointer;
begin
  { one descent: where it ends is where the new node goes (TAVLTree.Add would descend again) }
  Parent := nil;
  C := 0;
  N := FRoot;
  while N <> nil do
  begin
    C := ByteCmp(K, AnsiString(N.Data));
    if C = 0 then Exit(False);
    Parent := N;
    if C < 0 then N := N.Left else N := N.Right;
  end;
  N := NewNode;
  P := nil;
  AnsiString(P) := K;                           { the node holds a reference }
  N.Data := P;
  N.Left := nil;
  N.Right := nil;
  N.Parent := Parent;
  N.Balance := 0;
  Inc(FCount);
  if Parent = nil then
  begin
    FRoot := N;
    NodeAdded(N);
  end
  else
  begin
    if C < 0 then Parent.Left := N else Parent.Right := N;
    NodeAdded(N);
    BalanceAfterInsert(N);
  end;
  Result := True;
end;

function TKeyTree.FindKey(const K: string): TAVLTreeNode;
var
  C: LongInt;
begin
  Result := FRoot;
  while Result <> nil do
  begin
    C := ByteCmp(K, AnsiString(Result.Data));
    if C = 0 then Exit;
    if C < 0 then Result := Result.Left else Result := Result.Right;
  end;
end;

constructor TIndexTree.Create;
begin
  inherited Create;
  FTree := TKeyTree.Create(@CompareIndexKeys);
  { a node manager of its own, freed with the tree (see TKeyTree) }
  FTree.SetNodeManager(TAVLTreeNodeMemManager.Create, True);
end;

destructor TIndexTree.Destroy;
var
  N: TAVLTreeNode;
begin
  N := FTree.FindLowest;
  while N <> nil do
  begin
    DropRef(N.Data);
    N.Data := nil;
    N := N.Successor;
  end;
  FTree.Clear;
  FTree.Free;
  inherited Destroy;
end;

procedure TIndexTree.Put(const K: string);
begin
  FTree.AddKey(K);
end;

procedure TIndexTree.Remove(const K: string);
var
  N: TAVLTreeNode;
  P: Pointer;
begin
  N := FTree.FindKey(K);
  if N = nil then Exit;
  P := N.Data;
  FTree.Delete(N);
  DropRef(P);
end;

function TIndexTree.Ceiling(const K: string): TAVLTreeNode;
var
  N: TAVLTreeNode;
begin
  Result := nil;
  N := FTree.Root;
  while N <> nil do
    if ByteCmp(AnsiString(N.Data), K) < 0 then
      N := N.Right
    else
    begin
      Result := N;
      N := N.Left;
    end;
end;

function NodeKey(N: TAVLTreeNode): string; inline;
begin
  Result := AnsiString(N.Data);
end;

{ ------------------------------------------------------------------ TFileState, TTxn }

constructor TFileState.Create;
begin
  inherited Create;
  Store := TMvStore.Create;
  Idx := TIndexTree.Create;
end;

destructor TFileState.Destroy;
begin
  Store.Free;
  Idx.Free;
  inherited Destroy;
end;

constructor TTxn.Create;
begin
  inherited Create;
  Pend := TPendMap.Create;
  Stamps := TStrStrMap.Create;
end;

destructor TTxn.Destroy;
begin
  Pend.Free;
  Stamps.Free;
  inherited Destroy;
end;

procedure TTxn.PushRelease(const K: string);
begin
  if NRelease >= Length(Release) then SetLength(Release, NRelease * 2 + 8);
  Release[NRelease] := K;
  Inc(NRelease);
end;

{ ------------------------------------------------------------------ the engine }

constructor TEngine.Create;
begin
  inherited Create;
  InitCriticalSection(Mutex);
  FIsOpen := False;
  FLockFd := -1;
  SyncWrites := True;
  Failed := False;
  Users := 0;
  NextSession := 1;
  FCatalog := TMvStore.Create;
  FFiles := TFileMap.Create;
  FLocks := TStrIntMap.Create;
  FShared := TStrStrMap.Create;
  FFileLocks := TStrIntMap.Create;
  FTxns := TTxnMap.Create;
  FWatches := TIntStrMap.Create;
  FQueues := TQueueMap.Create;
  FWaiting := TStrStrMap.Create;
  FWho := TIntStrMap.Create;
  FSessKeys := TIntSetMap.Create;
  FFileKeys := TStrSetMap.Create;
  FSync := TSyncGroup.Create;
  FHooks := THookSet.Create;
  FillChar(FFlushMx, SizeOf(FFlushMx), 0);
  FillChar(FFlushCv, SizeOf(FFlushCv), 0);
  pthread_mutex_init(@FFlushMx, nil);
  pthread_cond_init(@FFlushCv, nil);
end;

destructor TEngine.Destroy;
begin
  Close;
  FCatalog.Free;
  FFiles.Free;
  FLocks.Free;
  FShared.Free;
  FFileLocks.Free;
  FTxns.Free;
  FWatches.Free;
  FQueues.Free;
  FWaiting.Free;
  FWho.Free;
  FSessKeys.Free;
  FFileKeys.Free;
  FSync.Free;
  FHooks.Free;
  pthread_cond_destroy(@FFlushCv);
  pthread_mutex_destroy(@FFlushMx);
  DoneCriticalSection(Mutex);
  inherited Destroy;
end;

function TEngine.Fail(St: LongInt; const Msg: string): LongInt;
begin
  LastMsg := Msg;
  Result := St;
end;

{ Stops the engine (see FAIL-STOP above): this and every later command answers MV_IO. }
function TEngine.FailStop(const Why: string): LongInt;
begin
  if not Failed then
  begin
    Failed := True;
    FailMsg := 'the database stopped after an I/O error and must be opened again (' + Why + ')';
  end;
  LastMsg := FailMsg;
  Result := MV_IO;
end;

function TEngine.SyncFolder: LongInt;
var
  M: string;
begin
  M := '';
  if SyncDir(FDir, M) <> MV_OK then Exit(Fail(MV_IO, M));
  Result := MV_OK;
end;

function TEngine.Open(const Dir: string): LongInt;
var
  M, Opts, Fmt: string;
  St: LongInt;
begin
  if FIsOpen then Exit(Fail(MV_ALREADY_OPEN, 'already open: ' + FDir));
  M := '';
  if not IsDirPath(Dir) then
    if not CreateDirAll(Dir, PRIVATE_DIR, M) then Exit(Fail(MV_IO, M));
  FDir := Dir;
  Failed := False;
  FailMsg := '';
  FLockFd := FpOpen(Dir + '/mvmini.lock', O_RDWR or O_CREAT or O_CLOEXEC, PRIVATE_FILE);
  if FLockFd < 0 then
  begin
    FLockFd := -1;
    Exit(Fail(MV_IO, FsErrText(fpgeterrno)));
  end;
  if FpFlock(FLockFd, LOCK_EX or LOCK_NB) <> 0 then
  begin
    FpClose(FLockFd);
    FLockFd := -1;
    Exit(Fail(MV_IN_USE, 'the database ' + Dir + ' is open in another program (or the service)'));
  end;
  FCatalog.SyncWrites := SyncWrites;
  St := FCatalog.Open(Dir + '/_catalog.mvf');
  if St <> MV_OK then
  begin
    LastMsg := FCatalog.LastMsg;
    FpFlock(FLockFd, LOCK_UN);
    FpClose(FLockFd);
    FLockFd := -1;
    Exit(St);
  end;
  FIsOpen := True;
  Started := NowTimer;
  Commands := 0;
  Opts := '';
  CatGet(OPTIONS_KEY, Opts);
  AuditFile := Part(Opts, FM, OPT_AUDIT);
  FAuditNext := 0;
  { the folder's format: a newer one is refused before anything in it is read or written }
  Fmt := '';
  if CatGet(FORMAT_KEY, Fmt) <> MV_OK then Fmt := '';
  if ValInt_(Fmt) > DATA_FORMAT then
  begin
    Close;
    Exit(Fail(MV_VERSION, Dir + ' was written by a newer MV Mini (format ' + IStr(ValInt_(Fmt)) +
                          '); this one reads format ' + IStr(DATA_FORMAT) + ' and older'));
  end;
{$IFDEF WINDOWS}
  { names NTFS cannot keep apart: refused before anything in the folder is written }
  M := WindowsNameProblems(FCatalog);
  if M <> '' then
  begin
    Close;
    Exit(Fail(MV_BAD_NAME, Dir + ' cannot be opened on Windows: ' + M + ' (on Linux, give them other names first: see the book, "MV Mini on Windows")'));
  end;
{$ENDIF}
  if ValInt_(Fmt) <> DATA_FORMAT then
  begin
    { a new folder, or one from 0.2.0 (format 1, unmarked): mark it }
    St := CatPut(FORMAT_KEY, IStr(DATA_FORMAT));
    if St <> MV_OK then
    begin
      M := LastMsg;
      Close;
      Exit(Fail(St, M));
    end;
  end;
  St := ReplayJournal;
  if St <> MV_OK then
  begin
    M := LastMsg;
    Close;
    Exit(Fail(St, M));
  end;
  { GROUP COMMIT: from here on (what opening wrote was flushed as it was written) }
  pthread_mutex_lock(@FFlushMx);
  FDurableSeq := FSync.Seq;
  FFlushFailed := False;
  FFlushFailMsg := '';
  pthread_mutex_unlock(@FFlushMx);
  FGroupLive := True;
  SetGroupCommit(FGroupCommit);
  Result := MV_OK;
end;

procedure TEngine.Close;
var
  Fs: TFileState;
  T: TTxn;
  Q: TChangeQueue;
  KS: TStrIntMap;
  Ok: Boolean;
begin
  if not FIsOpen then Exit;
  { deferred flushes are made before the stores close (GROUP COMMIT) }
  Ok := True;
  if FCatalog.Pending and (FCatalog.SyncNow <> MV_OK) then Ok := False;
  for Fs in FFiles.Values do
    if Fs.Store.Pending and (Fs.Store.SyncNow <> MV_OK) then Ok := False;
  pthread_mutex_lock(@FFlushMx);
  if Ok then
    FDurableSeq := FSync.Seq
  else if not FFlushFailed then
  begin
    FFlushFailed := True;
    FFlushFailMsg := 'a flush failed as the database was closed';
  end;
  pthread_cond_broadcast(@FFlushCv);
  pthread_mutex_unlock(@FFlushMx);
  for Fs in FFiles.Values do
  begin
    Fs.Store.Close;
    Fs.Free;
  end;
  FFiles.Clear;
  for T in FTxns.Values do T.Free;
  FTxns.Clear;
  FLocks.Clear;
  FShared.Clear;
  FFileLocks.Clear;
  for KS in FSessKeys.Values do KS.Free;
  FSessKeys.Clear;
  for KS in FFileKeys.Values do KS.Free;
  FFileKeys.Clear;
  FWatches.Clear;
  for Q in FQueues.Values do Q.Free;
  FQueues.Clear;
  FCatalog.Close;
  FCatalog.Group := nil;
  FGroupLive := False;
  if FLockFd >= 0 then
  begin
    FpFlock(FLockFd, LOCK_UN);
    FpClose(FLockFd);
    FLockFd := -1;
  end;
  FIsOpen := False;
end;

{ ---------------------------------------------------------------- GROUP COMMIT }

procedure TEngine.UseGroup(St: TMvStore);
begin
  if FGroupCommit and FGroupLive then St.Group := FSync else St.Group := nil;
end;

procedure TEngine.SetGroupCommit(V: Boolean);
var
  Fs: TFileState;
begin
  FGroupCommit := V;
  if not (FIsOpen and FGroupLive) then Exit;
  if not V then
  begin
    { back to flushing in each write: what is deferred is flushed now }
    if FCatalog.Pending then FCatalog.SyncNow;
    for Fs in FFiles.Values do
      if Fs.Store.Pending then Fs.Store.SyncNow;
  end;
  UseGroup(FCatalog);
  for Fs in FFiles.Values do UseGroup(Fs.Store);
end;

function TEngine.DurableTicket: Int64;
begin
  Result := 0;
  if not FGroupCommit then Exit;
  pthread_mutex_lock(@FFlushMx);
  if FSync.Seq > FDurableSeq then Result := FSync.Seq;
  pthread_mutex_unlock(@FFlushMx);
end;

{ One waiter at a time leads: it notes (holding the engine) every store with deferred writes and
  how far each log goes, flushes them all (not holding it), then records (holding it again) how
  far they are on the disk and wakes the others.  A waiter whose ticket the flush covered is
  done; one whose writes came after the flush began leads the next.  Lock order: the engine's
  mutex before FFlushMx, never the other way; nobody waits for the condition holding the engine. }
function TEngine.WaitDurable(Ticket: Int64; var Msg: string): LongInt;
type
  TJob = record
    St: TMvStore;
    Gen: Int64;
    Fd: cint;
    UpTo: Int64;
    Ok: Boolean;
    Why: string;
  end;
var
  Jobs: array of TJob;
  NJ, I: LongInt;
  Target: Int64;
  AllOk: Boolean;
  FailWhy: string;
  S: TMvStore;
begin
  Result := MV_OK;
  if Ticket <= 0 then Exit;
  Jobs := nil;
  pthread_mutex_lock(@FFlushMx);
  repeat
    if FDurableSeq >= Ticket then Break;
    if FFlushFailed then
    begin
      Msg := FFlushFailMsg;
      Result := MV_IO;
      Break;
    end;
    if FFlushing then
    begin
      pthread_cond_wait(@FFlushCv, @FFlushMx);
      Continue;
    end;
    { lead }
    FFlushing := True;
    pthread_mutex_unlock(@FFlushMx);
    AllOk := True;
    FailWhy := '';
    NJ := 0;
    EnterCriticalSection(Mutex);
    try
      Target := FSync.Seq;
      SetLength(Jobs, FSync.NStores);
      I := 0;
      while I < FSync.NStores do
      begin
        S := FSync.Stores[I];
        if not S.Pending then
        begin
          FSync.Forget(S);                       { flushed in place since: nothing to do }
          Continue;
        end;
        Jobs[NJ].St := S;
        Jobs[NJ].Gen := S.Gen;
        Jobs[NJ].Ok := True;
        Jobs[NJ].Why := '';
        if not S.FlushJob(Jobs[NJ].Fd, Jobs[NJ].UpTo) then
        begin
          { no handle of its own (out of descriptors): flush it here, holding the engine }
          Jobs[NJ].Fd := -1;
          if S.SyncNow <> MV_OK then
          begin
            Jobs[NJ].Ok := False;
            Jobs[NJ].Why := S.LastMsg;
          end;
        end;
        Inc(NJ);
        Inc(I);
      end;
    finally
      LeaveCriticalSection(Mutex);
    end;
    { the flushes, not holding the engine }
    for I := 0 to NJ - 1 do
      if Jobs[I].Fd >= 0 then
      begin
        Jobs[I].Ok := SyncDataFd(Jobs[I].Fd, Jobs[I].Why);
        FpClose(Jobs[I].Fd);
      end;
    for I := 0 to NJ - 1 do
      if not Jobs[I].Ok then
      begin
        AllOk := False;
        if Length(FailWhy) = 0 then FailWhy := Jobs[I].St.Path_ + ': ' + Jobs[I].Why;
      end;
    EnterCriticalSection(Mutex);
    try
      for I := 0 to NJ - 1 do
        if (Jobs[I].Fd >= 0) and FSync.Holds(Jobs[I].St) and (Jobs[I].St.Gen = Jobs[I].Gen) then
        begin
          { (a store closed or swapped since was flushed as it closed) }
          if Jobs[I].Ok then
            Jobs[I].St.FlushDone(Jobs[I].UpTo)
          else
            Jobs[I].St.FlushFailed(Jobs[I].Why);
        end;
      if not AllOk then FailStop('flushing ' + FailWhy);
      pthread_mutex_lock(@FFlushMx);
      if AllOk then
      begin
        if Target > FDurableSeq then FDurableSeq := Target;
      end
      else if not FFlushFailed then
      begin
        FFlushFailed := True;
        FFlushFailMsg := FailMsg;
      end;
      FFlushing := False;
      pthread_cond_broadcast(@FFlushCv);
    finally
      LeaveCriticalSection(Mutex);
    end;
    for I := 0 to NJ - 1 do Jobs[I].Why := '';
    { FFlushMx is held again: look at the ticket once more }
  until False;
  pthread_mutex_unlock(@FFlushMx);
end;

function TEngine.CatGet(const Nm: string; var Rec: string): LongInt;
begin
  Result := FCatalog.Get(Nm, Rec);
  if Result <> MV_OK then Rec := '';
  if Result = MV_IO then LastMsg := FCatalog.LastMsg;
end;

function TEngine.CatPut(const Nm, Rec: string): LongInt;
begin
  Result := FCatalog.Put(Nm, Rec);
  if Result <> MV_OK then LastMsg := FCatalog.LastMsg;
end;

procedure TEngine.ApplySync(Fsp: TFileState);
begin
  case Fsp.SyncMode of
    MV_SYNC_ON:  Fsp.Store.SyncWrites := True;
    MV_SYNC_OFF: Fsp.Store.SyncWrites := False;
  else
    Fsp.Store.SyncWrites := SyncWrites;
  end;
end;

{ The open state of file nm, opening it (and building its indexes) on first use. }
function TEngine.FileOf(const Nm: string; out Fsp: TFileState): LongInt;
var
  Cat, Ix, Rec: string;
  Marked: Boolean;
  St, I, J, NI: LongInt;
  Keys: TStringArray;
begin
  Fsp := nil;
  if not FIsOpen then Exit(Fail(MV_NOT_OPEN, 'database not open'));
  if FFiles.TryGetValue(Nm, Fsp) then Exit(MV_OK);
  Cat := '';
  if (not IsValidName(Nm)) or (FCatalog.Get(Nm, Cat) <> MV_OK) then
    Exit(Fail(MV_NO_FILE, 'no file ' + Nm));
  Fsp := TFileState.Create;
  Fsp.Nm := Nm;
  Fsp.SyncMode := ValInt_(Part(Cat, FM, CAT_SYNC));
  Fsp.MaxBytes := ValInt_(Part(Cat, FM, CAT_MAXBYTES));
  Fsp.MaxRecs := ValInt_(Part(Cat, FM, CAT_MAXRECS));
  ApplySync(Fsp);
  { a file marked as having its .mvf must have it; one from 0.2.0 (made on first use) may not yet }
  Marked := Part(Cat, FM, CAT_HASDATA) = '1';
  St := Fsp.Store.Open(FDir + '/' + Nm + '.mvf', not Marked);
  if St <> MV_OK then
  begin
    LastMsg := Fsp.Store.LastMsg;
    Fsp.Free;
    Fsp := nil;
    Exit(St);
  end;
  if not Marked then FCatalog.Put(Nm, ReplacePart(Cat, FM, CAT_HASDATA, '1'));
  ApplySync(Fsp);
  UseGroup(Fsp.Store);
  Ix := Part(Cat, FM, CAT_INDEXES);
  NI := DCount(Ix, VM);
  SetLength(Fsp.IdxFields, NI);
  SetLength(Fsp.IdxConv, NI);
  for I := 1 to NI do
  begin
    Fsp.IdxFields[I - 1] := ValInt_(Part(Ix, VM, I));
    Fsp.IdxConv[I - 1] := Extract(Cat, CAT_IXCONV, I);
  end;
  { every index in one pass, each record read once }
  if NI > 0 then
  begin
    Keys := Fsp.Store.KeyList;
    Rec := '';
    for J := 0 to High(Keys) do
    begin
      if Fsp.Store.Get(Keys[J], Rec) <> MV_OK then Continue;
      for I := 0 to NI - 1 do
        IndexRecord(Fsp, I, Keys[J], Rec, True);
    end;
  end;
  FFiles.Add(Nm, Fsp);
  Result := MV_OK;
end;

procedure TEngine.IndexRecord(Fsp: TFileState; I: LongInt; const Id, Rec: string; Adding: Boolean);
var
  F, J: LongInt;
  Conv, Pre, Suf: string;
  Vals: TStringArray;
begin
  F := Fsp.IdxFields[I];
  Conv := Fsp.IdxConv[I];
  Vals := LeafValues(Part(Rec, FM, F));
  if Length(Vals) = 0 then Exit;
  Pre := IStr(F) + #0;
  Suf := #0 + Id;
  for J := 0 to High(Vals) do
    if Adding then
      Fsp.Idx.Put(Pre + IndexValue(Conv, Vals[J]) + Suf)
    else
      Fsp.Idx.Remove(Pre + IndexValue(Conv, Vals[J]) + Suf);
end;

procedure TEngine.IndexAll(Fsp: TFileState; I: LongInt);
var
  Keys: TStringArray;
  J: LongInt;
  Rec: string;
begin
  Keys := Fsp.Store.KeyList;
  Rec := '';
  for J := 0 to High(Keys) do
    if Fsp.Store.Get(Keys[J], Rec) = MV_OK then
      IndexRecord(Fsp, I, Keys[J], Rec, True);
end;

function TEngine.IndexOf(Fsp: TFileState; F: LongInt): LongInt;
var
  I: LongInt;
begin
  for I := 0 to High(Fsp.IdxFields) do
    if Fsp.IdxFields[I] = F then Exit(I);
  Result := -1;
end;

{ ---------------------------------------------------------------- files }

function TEngine.CreateFile(const Nm: string): LongInt;
var
  Path, M, Up: string;
  Ms: TMvStore;
  St, I: LongInt;
  Keys: TStringArray;
begin
  if not FIsOpen then Exit(Fail(MV_NOT_OPEN, 'database not open'));
  if not IsValidName(Nm) then
    Exit(Fail(MV_BAD_NAME, 'file names are 1-64 letters, digits, _ . - starting with a letter'));
  if FCatalog.Has(Nm) then Exit(Fail(MV_FILE_EXISTS, 'file ' + Nm + ' exists'));
  { see FILE NAMES.  Not MV_FILE_EXISTS, which programs take to mean that Nm is there; and
    before anything is removed below, which on Windows would be the other file's data }
  if IsDeviceName(Nm) then
    Exit(Fail(MV_BAD_NAME, Nm + ' cannot be a file name: Windows keeps it for a device'));
  Keys := FCatalog.KeyList;
  Up := UpperA(Nm);
  for I := 0 to High(Keys) do
    if (Length(Keys[I]) = Length(Nm)) and (UpperA(Keys[I]) = Up) then
      Exit(Fail(MV_BAD_NAME, 'file ' + Keys[I] + ' exists: names that differ only in case are not allowed'));
  { a data file left behind by a DeleteFile that failed half way is removed first; then the
    new one is made (and its name flushed) before the catalog says it exists }
  Path := FDir + '/' + Nm + '.mvf';
  M := '';
  RemoveFilePath(Path, M);
  Ms := TMvStore.Create;
  try
    St := Ms.Open(Path);
    if St <> MV_OK then Exit(Fail(St, Ms.LastMsg));
    Ms.Close;
  finally
    Ms.Free;
  end;
  Result := CatPut(Nm, ReplacePart('', FM, CAT_HASDATA, '1'));
end;

function TEngine.DeleteFile(const Nm: string): LongInt;
var
  Fsp: TFileState;
  St, I: LongInt;
  Pre, M: string;
  T: TTxn;
  KS: TStrIntMap;
  Busy: Boolean;
begin
  St := FileOf(Nm, Fsp);
  if St <> MV_OK then Exit(St);
  { refuse while any session holds a lock in it, or has a write to it waiting in a transaction }
  Pre := Nm + #0;
  if FFileKeys.TryGetValue(Nm, KS) and (KS.Count > 0) then
    Exit(Fail(MV_LOCKED, 'file ' + Nm + ' has locked records'));
  if FFileLocks.ContainsKey(Nm) then Exit(Fail(MV_LOCKED, 'file ' + Nm + ' is locked'));
  Busy := False;
  for T in FTxns.Values do
    for I := 0 to T.NKeys - 1 do
      if StartsWith(T.Keys[I], Pre) then Busy := True;
  if Busy then Exit(Fail(MV_IN_TRANSACTION, 'a transaction is writing to ' + Nm));
  { the catalog must say the file is gone, on the disk, before its data is: flushed in place
    even with GROUP COMMIT }
  FCatalog.ForceSync := True;
  try
    St := FCatalog.Del(Nm);
    if St <> MV_OK then Exit(Fail(St, FCatalog.LastMsg));
    FCatalog.Del(NEXTID_KEY + Nm);               { a file made again with this name counts from 1 }
  finally
    FCatalog.ForceSync := False;
  end;
  Fsp.Store.Close;
  Fsp.Free;
  FFiles.Remove(Nm);
  if FFileKeys.TryGetValue(Nm, KS) then
  begin
    FFileKeys.Remove(Nm);
    KS.Free;
  end;
  M := '';
  RemoveFilePath(FDir + '/' + Nm + '.mvf', M);
  if Nm = AuditFile then SetAudit('');
  Result := MV_OK;
end;

function TEngine.ListFiles(var Result_: string): LongInt;
var
  Keys: TStringArray;
  I: LongInt;
begin
  if not FIsOpen then Exit(Fail(MV_NOT_OPEN, 'database not open'));
  Keys := FCatalog.KeyList;
  SortIdArray(Keys, Length(Keys));
  Result_ := '';
  for I := 0 to High(Keys) do
    if Copy(Keys[I], 1, 1) <> '_' then AddId(Result_, Keys[I]);
  Result := MV_OK;
end;

function TEngine.CompactFile(const Nm: string): LongInt;
var
  Fsp: TFileState;
begin
  Result := FileOf(Nm, Fsp);
  if Result <> MV_OK then Exit;
  Result := Fsp.Store.Compact;
  if Result <> MV_OK then LastMsg := Fsp.Store.LastMsg;
  ApplySync(Fsp);
end;

{ ---------------------------------------------------------------- records }

function TEngine.TxnOf(Sid: LongInt): TTxn;
begin
  if not FTxns.TryGetValue(Sid, Result) then Result := nil;
end;

function TEngine.InTxn(Sid: LongInt): Boolean;
begin
  Result := TxnOf(Sid) <> nil;
end;

function TEngine.Read(Sid: LongInt; const AFile, Id: string; var Rec: string): LongInt;
var
  Fsp: TFileState;
  St: LongInt;
  T: TTxn;
  P: TPending;
begin
  Rec := '';
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  T := TxnOf(Sid);
  if T <> nil then
    if T.Pend.TryGetValue(LockKey(AFile, Id), P) then
    begin
      if P.Del then Exit(Fail(MV_NOT_FOUND, 'no record ' + Id + ' in ' + AFile));
      Rec := P.Rec;
      Exit(MV_OK);
    end;
  St := Fsp.Store.Get(Id, Rec);
  if St = MV_NOT_FOUND then
  begin
    Rec := '';
    LastMsg := 'no record ' + Id + ' in ' + AFile;
  end
  else if St <> MV_OK then
    LastMsg := Fsp.Store.LastMsg;
  Result := St;
end;

function TEngine.Exists(Sid: LongInt; const AFile, Id: string): LongInt;
var
  Fsp: TFileState;
  St: LongInt;
  T: TTxn;
  P: TPending;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  T := TxnOf(Sid);
  if T <> nil then
    if T.Pend.TryGetValue(LockKey(AFile, Id), P) then
    begin
      if P.Del then Exit(MV_NOT_FOUND);
      Exit(MV_OK);
    end;
  if Fsp.Store.Has(Id) then Exit(MV_OK);
  Result := MV_NOT_FOUND;
end;

function TEngine.SharedByOthers(Sid: LongInt; const Key: string): Boolean;
var
  List: string;
  I: LongInt;
begin
  if not FShared.TryGetValue(Key, List) then Exit(False);
  for I := 1 to DCount(List, FM) do
    if ValInt_(Part(List, FM, I)) <> Sid then Exit(True);
  Result := False;
end;

function TEngine.HoldsShared(Sid: LongInt; const Key: string): Boolean;
var
  List: string;
  I: LongInt;
begin
  if not FShared.TryGetValue(Key, List) then Exit(False);
  for I := 1 to DCount(List, FM) do
    if ValInt_(Part(List, FM, I)) = Sid then Exit(True);
  Result := False;
end;

{ LOCK QUEUES.  A session that waits for a lock joins the lock's queue; while anyone waits, the
  lock goes only to the first in line, so a newcomer (waiting or not) cannot overtake, and a
  stream of shared locks cannot starve an exclusive one. }
procedure TEngine.WaitJoin(const Key: string; Sid: LongInt);
var
  List: string;
begin
  List := '';
  if FWaiting.TryGetValue(Key, List) and (Length(List) > 0) then
    FWaiting.AddOrSetValue(Key, List + FM + IStr(Sid))
  else
    FWaiting.AddOrSetValue(Key, IStr(Sid));
end;

procedure TEngine.WaitLeave(const Key: string; Sid: LongInt);
var
  List, Rest, W: string;
  I: LongInt;
begin
  if not FWaiting.TryGetValue(Key, List) then Exit;
  Rest := '';
  for I := 1 to DCount(List, FM) do
  begin
    W := Part(List, FM, I);
    if ValInt_(W) <> Sid then AddId(Rest, W);
  end;
  if Length(Rest) = 0 then
    FWaiting.Remove(Key)
  else
    FWaiting.AddOrSetValue(Key, Rest);
end;

{ The first session in the lock's queue, or 0. }
function TEngine.WaitFirst(const Key: string): LongInt;
var
  List: string;
begin
  if not FWaiting.TryGetValue(Key, List) then Exit(0);
  Result := ValInt_(Part(List, FM, 1));
end;

{ Another session that shares this record's lock is already waiting to make it exclusive: if
  sid (a sharer too) waited as well, each would wait for the other until the deadline. }
function TEngine.WaitingSharer(Sid: LongInt; const Key: string): Boolean;
var
  List: string;
  I, W: LongInt;
begin
  if not FWaiting.TryGetValue(Key, List) then Exit(False);
  for I := 1 to DCount(List, FM) do
  begin
    W := ValInt_(Part(List, FM, I));
    if (W <> Sid) and HoldsShared(W, Key) then Exit(True);
  end;
  Result := False;
end;

procedure TEngine.RemoveShared(Sid: LongInt; const Key: string);
var
  List: string;
  P: LongInt;
begin
  if not FShared.TryGetValue(Key, List) then Exit;
  if Locate(IStr(Sid), List, 0, 0, P) then
  begin
    List := RemovePart(List, FM, P);
    if Length(List) = 0 then
      FShared.Remove(Key)
    else
      FShared.AddOrSetValue(Key, List);
  end;
end;

{ Takes away sid's own lock on key, exclusive or shared; another session's is left alone. }
procedure TEngine.ReleaseLock(Sid: LongInt; const Key: string);
var
  Owner: LongInt;
begin
  if (FLocks.Count = 0) and (FShared.Count = 0) then Exit;    { no record locks at all }
  if FLocks.TryGetValue(Key, Owner) and (Owner = Sid) then FLocks.Remove(Key);
  RemoveShared(Sid, Key);
  HoldCheck(Sid, Key);
end;

{ The record locks each session holds, and those in each file, so that ending a session, locking
  or deleting a file look only at those, not at every lock: HoldNote when sid has taken key,
  HoldCheck when it may have let go of it. }
procedure TEngine.HoldNote(Sid: LongInt; const AFile, Key: string);
var
  KS: TStrIntMap;
begin
  if not FSessKeys.TryGetValue(Sid, KS) then
  begin
    KS := TStrIntMap.Create;
    FSessKeys.Add(Sid, KS);
  end;
  KS.AddOrSetValue(Key, 0);
  if not FFileKeys.TryGetValue(AFile, KS) then
  begin
    KS := TStrIntMap.Create;
    FFileKeys.Add(AFile, KS);
  end;
  KS.AddOrSetValue(Key, 0);
end;

procedure TEngine.HoldCheck(Sid: LongInt; const Key: string);
var
  KS: TStrIntMap;
  Owner: LongInt;
begin
  { (an emptied set is kept for the next lock: the session's goes when it ends, a file's
    when the file is deleted) }
  if FSessKeys.TryGetValue(Sid, KS) and KS.ContainsKey(Key) then
    if not ((FLocks.TryGetValue(Key, Owner) and (Owner = Sid)) or HoldsShared(Sid, Key)) then
      KS.Remove(Key);
  if FLocks.ContainsKey(Key) or FShared.ContainsKey(Key) then Exit;
  FileKeyGone(Key);
end;

{ nobody holds key any more: out of its file's set }
procedure TEngine.FileKeyGone(const Key: string);
var
  KS: TStrIntMap;
  F: string;
begin
  F := Copy(Key, 1, Pos(#0, Key) - 1);
  if FFileKeys.TryGetValue(F, KS) then KS.Remove(Key);
end;

{ MV_OK when nothing another session holds stops sid writing the record. }
function TEngine.CheckLock(Sid: LongInt; const AFile, Id: string): LongInt;
var
  Owner: LongInt;
  Key: string;
begin
  if (FFileLocks.Count = 0) and (FLocks.Count = 0) and (FShared.Count = 0) then Exit(MV_OK);
  if FFileLocks.TryGetValue(AFile, Owner) and (Owner <> Sid) then
    Exit(Fail(MV_LOCKED, 'file ' + AFile + ' is locked by session ' + IStr(Owner)));
  Key := LockKey(AFile, Id);
  if FLocks.TryGetValue(Key, Owner) and (Owner <> Sid) then
    Exit(Fail(MV_LOCKED, 'record ' + Id + ' in ' + AFile + ' is locked by session ' + IStr(Owner)));
  if SharedByOthers(Sid, Key) then
    Exit(Fail(MV_LOCKED, 'record ' + Id + ' in ' + AFile + ' has a shared lock of another session'));
  Result := MV_OK;
end;

{ Everything a write must pass before it is stored or buffered. }
function TEngine.CheckPut(Sid: LongInt; Fsp: TFileState; const Id, Rec: string): LongInt;
var
  St: LongInt;
begin
  if not IsValidId(Id) then
    Exit(Fail(MV_BAD_NAME, 'a record id is 1-255 bytes of UTF-8 with no marks or control characters'));
  if not IsValidUtf8(Rec) then Exit(Fail(MV_BAD_UTF8, 'record ' + Id + ' is not valid UTF-8'));
  St := CheckLock(Sid, Fsp.Nm, Id);
  if St <> MV_OK then Exit(St);
  if (Fsp.MaxBytes > 0) and (Length(Rec) > Fsp.MaxBytes) then
    Exit(Fail(MV_TOO_LARGE, 'record ' + Id + ' is ' + IStr(Length(Rec)) + ' bytes; ' + Fsp.Nm +
                            ' allows ' + IStr(Fsp.MaxBytes)));
  if (Fsp.MaxRecs > 0) and (Fsp.Store.Count >= Fsp.MaxRecs) and not Fsp.Store.Has(Id) then
    Exit(Fail(MV_FULL, Fsp.Nm + ' holds its limit of ' + IStr(Fsp.MaxRecs) + ' records'));
  Result := MV_OK;
end;

{ Stores a record that passed every check, and keeps the indexes, audit and watchers up to date.
  OldKnown: the caller read the record this replaces already (OldIn, "" if none); otherwise
  it is read here, and only when an index or a hook needs it. }
function TEngine.DoPut(Sid: LongInt; Fsp: TFileState; const Id, Rec: string;
                       OldKnown: Boolean; const OldIn: string): LongInt;
var
  Old: string;
  HadOld: Boolean;
  St, I, F: LongInt;
begin
  Old := '';
  HadOld := Fsp.Store.Has(Id);
  if OldKnown then
    Old := OldIn
  else if HadOld and ((Length(Fsp.IdxFields) > 0) or AnyHooks(FHooks)) then
    if Fsp.Store.Get(Id, Old) <> MV_OK then Old := '';
  St := Fsp.Store.Put(Id, Rec);
  if St <> MV_OK then Exit(Fail(St, Fsp.Store.LastMsg));
  if not HadOld then SortedAdd(Fsp, Id);
  for I := 0 to High(Fsp.IdxFields) do
  begin
    F := Fsp.IdxFields[I];
    if HadOld then
    begin
      if Part(Old, FM, F) = Part(Rec, FM, F) then Continue;   { this index is unchanged }
      IndexRecord(Fsp, I, Id, Old, False);
    end;
    IndexRecord(Fsp, I, Id, Rec, True);
  end;
  if not FReplaying then
  begin
    RunAfterHooks(FHooks, Fsp.Nm, Id, Old, Rec, False);
    Notify(Sid, Fsp.Nm, Id, 'W');
  end;
  Audit(Sid, 'W', Fsp.Nm, Id);                   { a replayed write too: it was never audited }
  Result := MV_OK;
end;

function TEngine.DoDel(Sid: LongInt; Fsp: TFileState; const Id: string): LongInt;
var
  Old: string;
  St, I: LongInt;
begin
  Old := '';
  if Fsp.Store.Get(Id, Old) <> MV_OK then Exit(MV_OK);
  St := Fsp.Store.Del(Id);
  if St <> MV_OK then Exit(Fail(St, Fsp.Store.LastMsg));
  SortedDel(Fsp, Id);
  for I := 0 to High(Fsp.IdxFields) do
    IndexRecord(Fsp, I, Id, Old, False);
  if not FReplaying then
  begin
    RunAfterHooks(FHooks, Fsp.Nm, Id, Old, '', True);
    Notify(Sid, Fsp.Nm, Id, 'D');
  end;
  Audit(Sid, 'D', Fsp.Nm, Id);
  Result := MV_OK;
end;

{ MV_OK if Writes more writes of Bytes fit in the transaction (see TXN_MAX_BYTES). }
function TEngine.TxnRoom(T: TTxn; Writes: LongInt; Bytes: Int64): LongInt;
begin
  if (T.NKeys + Writes > TXN_MAX_WRITES) or (T.Bytes + Bytes > TXN_MAX_BYTES) then
    Exit(Fail(MV_TOO_LARGE, 'a transaction holds at most ' + IStr(TXN_MAX_WRITES) + ' writes and ' +
                            IStr(TXN_MAX_BYTES div 1048576) + ' MB: commit it in parts'));
  Result := MV_OK;
end;

{ (Bytes counts a write as its key, a byte and its record, as when the pending value was
  "P" & record or "D".) }
procedure TEngine.TxnAdd(T: TTxn; const Key: string; Del: Boolean; const Rec: string);
var
  Prev, V: TPending;
begin
  if T.Pend.TryGetValue(Key, Prev) then
    T.Bytes := T.Bytes - (Length(Key) + 1 + Length(Prev.Rec))
  else
  begin
    if T.NKeys >= Length(T.Keys) then SetLength(T.Keys, T.NKeys * 2 + 8);
    T.Keys[T.NKeys] := Key;
    Inc(T.NKeys);
  end;
  V.Del := Del;
  if Del then V.Rec := '' else V.Rec := Rec;    { shared with the caller's string, not copied }
  T.Bytes := T.Bytes + Length(Key) + 1 + Length(V.Rec);
  T.Pend.AddOrSetValue(Key, V);
end;

function TEngine.Write(Sid: LongInt; const AFile, Id, Rec: string; KeepLock: Boolean): LongInt;
var
  Fsp: TFileState;
  St: LongInt;
  Key, Old, NRec, M: string;
  T: TTxn;
  Hooked: Boolean;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  St := CheckPut(Sid, Fsp, Id, Rec);
  if St <> MV_OK then Exit(St);
  Key := LockKey(AFile, Id);
  T := TxnOf(Sid);
  if T <> nil then
  begin
    St := TxnRoom(T, 1, Length(Key) + Length(Rec) + 1);
    if St <> MV_OK then Exit(St);
    TxnAdd(T, Key, False, Rec);
    if not KeepLock then T.PushRelease(Key);
    Exit(MV_OK);
  end;
  Old := '';
  NRec := Rec;
  M := '';
  Hooked := AnyHooks(FHooks);
  if Hooked then
  begin
    if Fsp.Store.Get(Id, Old) <> MV_OK then Old := '';
    St := RunBeforeHooks(FHooks, AFile, Id, Old, NRec, False, M);
    if St <> MV_OK then Exit(Fail(St, M));
    if NRec <> Rec then
    begin
      St := CheckPut(Sid, Fsp, Id, NRec);
      if St <> MV_OK then Exit(St);
    end;
  end;
  St := DoPut(Sid, Fsp, Id, NRec, Hooked, Old);
  if St <> MV_OK then Exit(St);
  if not KeepLock then ReleaseLock(Sid, Key);
  Result := MV_OK;
end;

function TEngine.DeleteRecord(Sid: LongInt; const AFile, Id: string): LongInt;
var
  Fsp: TFileState;
  St, Room: LongInt;
  Key, Old, None, M: string;
  T: TTxn;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  St := CheckLock(Sid, AFile, Id);
  if St <> MV_OK then Exit(St);
  Key := LockKey(AFile, Id);
  T := TxnOf(Sid);
  if Exists(Sid, AFile, Id) <> MV_OK then
  begin
    if T = nil then ReleaseLock(Sid, Key);
    Exit(Fail(MV_NOT_FOUND, 'no record ' + Id + ' in ' + AFile));
  end;
  if T <> nil then
  begin
    Room := TxnRoom(T, 1, Length(Key) + 1);
    if Room <> MV_OK then Exit(Room);
    TxnAdd(T, Key, True, '');
    T.PushRelease(Key);
    Exit(MV_OK);
  end;
  Old := '';
  None := '';
  M := '';
  Fsp.Store.Get(Id, Old);
  St := RunBeforeHooks(FHooks, AFile, Id, Old, None, True, M);
  if St <> MV_OK then Exit(Fail(St, M));
  St := DoDel(Sid, Fsp, Id);
  if St <> MV_OK then Exit(St);
  ReleaseLock(Sid, Key);
  Result := MV_OK;
end;

function TEngine.ReadV(Sid: LongInt; const AFile, Id: string; F: LongInt; var Value: string): LongInt;
var
  Rec: string;
  St: LongInt;
begin
  Rec := '';
  St := Read(Sid, AFile, Id, Rec);
  Value := '';
  if St <> MV_OK then Exit(St);
  Value := Part(Rec, FM, F);
  Result := MV_OK;
end;

{ Replaces one field.  A record that does not exist is created.  The lock is left as it was. }
function TEngine.WriteV(Sid: LongInt; const AFile, Id: string; F: LongInt; const Value: string): LongInt;
var
  Rec: string;
  St: LongInt;
begin
  if F < 1 then Exit(Fail(MV_BAD_ARGUMENT, 'field numbers start at 1'));
  Rec := '';
  St := Read(Sid, AFile, Id, Rec);
  if (St <> MV_OK) and (St <> MV_NOT_FOUND) then Exit(St);
  Result := Write(Sid, AFile, Id, ReplacePart(Rec, FM, F, Value), True);
end;

{ found: one character per id, "1" or "0".  MV_OK when every record was there, else MV_NOT_FOUND. }
function TEngine.ReadMany(Sid: LongInt; const AFile: string; const Ids: TStringArray;
                          var Recs: TStringArray; var Found: string): LongInt;
var
  Fsp: TFileState;
  St, I, Missing: LongInt;
  T: TTxn;
  Rec: string;
  P: TPending;
begin
  Recs := nil;
  Found := '';
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  { as Read, for each id, with the file and the transaction looked up once }
  T := TxnOf(Sid);
  Missing := 0;
  Found := StringOfChar('1', Length(Ids));
  SetLength(Recs, Length(Ids));
  for I := 0 to High(Ids) do
  begin
    Rec := '';
    if (T <> nil) and T.Pend.TryGetValue(LockKey(AFile, Ids[I]), P) then
    begin
      if P.Del then St := MV_NOT_FOUND else St := MV_OK;
      if St = MV_OK then Rec := P.Rec;
    end
    else
      St := Fsp.Store.Get(Ids[I], Rec);
    if St = MV_NOT_FOUND then
    begin
      Found[I + 1] := '0';
      Inc(Missing);
      Rec := '';
    end
    else if St <> MV_OK then
    begin
      SetLength(Recs, I);
      Exit(Fail(St, Fsp.Store.LastMsg));
    end;
    Recs[I] := Rec;
  end;
  if Missing > 0 then
    Exit(Fail(MV_NOT_FOUND, IStr(Missing) + ' of ' + IStr(Length(Ids)) + ' records not in ' + AFile));
  Result := MV_OK;
end;

{ Every record is checked first; then all are written as one transaction (or added to the
  session's own).  Each write releases this session's lock on its record, as Write does. }
function TEngine.WriteMany(Sid: LongInt; const AFile: string; const Ids, Recs: TStringArray): LongInt;
var
  Fsp: TFileState;
  St, I, Room: LongInt;
  T: TTxn;
  Own: Boolean;
  Total: Int64;
  M, Key: string;
begin
  if Length(Ids) <> Length(Recs) then
    Exit(Fail(MV_BAD_ARGUMENT, 'WriteMany needs as many records as ids'));
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  for I := 0 to High(Ids) do
  begin
    St := CheckPut(Sid, Fsp, Ids[I], Recs[I]);
    if St <> MV_OK then Exit(St);
  end;
  T := TxnOf(Sid);
  Own := T = nil;
  if Own then
  begin
    BeginTxn(Sid);
    T := TxnOf(Sid);
  end;
  Total := 0;
  for I := 0 to High(Ids) do
    Total := Total + Length(AFile) + Length(Ids[I]) + Length(Recs[I]) + 2;
  Room := TxnRoom(T, Length(Ids), Total);
  if Room <> MV_OK then
  begin
    if Own then
    begin
      M := LastMsg;
      RollbackTxn(Sid);
      LastMsg := M;
    end;
    Exit(Room);
  end;
  for I := 0 to High(Ids) do
  begin
    Key := LockKey(AFile, Ids[I]);
    TxnAdd(T, Key, False, Recs[I]);
    T.PushRelease(Key);
  end;
  if Own then Exit(CommitTxn(Sid));
  Result := MV_OK;
end;

{ stamp: changes whenever the stored record does ("0": no record). }
function TEngine.ReadStamp(Sid: LongInt; const AFile, Id: string; var Rec, Stamp: string): LongInt;
var
  Fsp: TFileState;
begin
  Result := Read(Sid, AFile, Id, Rec);
  Stamp := '0';
  if FileOf(AFile, Fsp) = MV_OK then Stamp := Fsp.Store.Stamp(Id);
end;

function TEngine.WriteIf(Sid: LongInt; const AFile, Id, Rec, Stamp: string): LongInt;
var
  Fsp: TFileState;
  St: LongInt;
  T: TTxn;
  Key: string;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  if Fsp.Store.Stamp(Id) <> Stamp then
    Exit(Fail(MV_CHANGED, 'record ' + Id + ' in ' + AFile + ' was changed since it was read'));
  { in a transaction the record may still change before Commit: Commit checks the stamp again }
  T := TxnOf(Sid);
  if T <> nil then
  begin
    Key := LockKey(AFile, Id);
    if not T.Stamps.ContainsKey(Key) then T.Stamps.Add(Key, Stamp);
  end;
  Result := Write(Sid, AFile, Id, Rec, False);
end;

function SortedPos(Fsp: TFileState; const Id: string): LongInt;
var
  Lo, Hi, M: LongInt;
begin
  Lo := 0;
  Hi := Fsp.NSorted;
  while Lo < Hi do
  begin
    M := (Lo + Hi) div 2;
    if IdLess(Id, Fsp.Sorted[M]) then Hi := M else Lo := M + 1;
  end;
  Result := Lo;
end;

procedure SortedIds(Fsp: TFileState);
begin
  Fsp.SortedEdits := 0;
  if Fsp.SortedOk then Exit;
  Fsp.Sorted := Fsp.Store.KeyList;
  Fsp.NSorted := Length(Fsp.Sorted);
  SortIdArray(Fsp.Sorted, Fsp.NSorted);
  Fsp.SortedOk := True;
  Fsp.JoinedOk := False;
  Fsp.Joined := '';
end;

function TEngine.SelectIds(const AFile: string; var Result_: string): LongInt;
var
  Fsp: TFileState;
  St, I, N: LongInt;
  Total, At: Int64;
  P: PChar;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  SortedIds(Fsp);
  if not Fsp.JoinedOk then
  begin
    { joined once, in one allocation, and kept until a record is added or deleted }
    Total := 0;
    for I := 0 to Fsp.NSorted - 1 do
      Total := Total + Length(Fsp.Sorted[I]) + 1;
    if Total > 0 then Total := Total - 1;
    Fsp.Joined := '';
    SetLength(Fsp.Joined, Total);
    P := PChar(Fsp.Joined);
    At := 0;
    for I := 0 to Fsp.NSorted - 1 do
    begin
      if I > 0 then
      begin
        P[At] := FM;
        Inc(At);
      end;
      N := Length(Fsp.Sorted[I]);
      if N > 0 then Move(PChar(Fsp.Sorted[I])^, P[At], N);
      Inc(At, N);
    end;
    Fsp.JoinedOk := True;
  end;
  Result_ := Fsp.Joined;
  Result := MV_OK;
end;

{ Up to n ids that come after `after` in SelectAll's order ("" : from the start). }
function TEngine.SelectPage(const AFile, After: string; N: LongInt; var Result_: string): LongInt;
var
  Fsp: TFileState;
  St, Lo, Hi, M, Last_, I: LongInt;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  if N < 1 then Exit(Fail(MV_BAD_ARGUMENT, 'a page holds at least 1 id'));
  SortedIds(Fsp);
  Result_ := '';
  { the first id after `after`: a binary search of the sorted list }
  Lo := 0;
  Hi := Fsp.NSorted;
  if Length(After) > 0 then
    while Lo < Hi do
    begin
      M := (Lo + Hi) div 2;
      if IdLess(After, Fsp.Sorted[M]) then
        Hi := M
      else
        Lo := M + 1;
    end;
  Last_ := LongInt(Int64(Lo) + N - 1);
  if (Int64(Lo) + N - 1 > Fsp.NSorted - 1) then Last_ := Fsp.NSorted - 1;
  for I := Lo to Last_ do
    AddId(Result_, Fsp.Sorted[I]);
  Result := MV_OK;
end;

function TEngine.CountRecords(const AFile: string; var N: LongInt): LongInt;
var
  Fsp: TFileState;
begin
  Result := FileOf(AFile, Fsp);
  if Result <> MV_OK then Exit;
  N := Fsp.Store.Count;
end;

{ The next sequential id: one more than the last one given, skipping ids already in use. }
function TEngine.NextId(const AFile: string; var Id: string): LongInt;
var
  Fsp: TFileState;
  St: LongInt;
  Cat, Last_, Ck: string;
  N: Int64;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  { the counter has a small catalog record of its own, so each call stores a number, not the
    file's whole dictionary; 0.2.0 kept it in the dictionary record, which still counts }
  Cat := '';
  Last_ := '';
  Ck := NEXTID_KEY + AFile;
  CatGet(Ck, Last_);
  N := ValLng(Last_);
  if Length(Last_) = 0 then
  begin
    CatGet(AFile, Cat);
    N := ValLng(Part(Cat, FM, CAT_SEQ));
  end;
  repeat
    Inc(N);
  until not Fsp.Store.Has(IStr(N));
  St := CatPut(Ck, IStr(N));
  if St <> MV_OK then Exit(St);
  Id := IStr(N);
  Result := MV_OK;
end;

{ ---------------------------------------------------------------- transactions }

function TEngine.BeginTxn(Sid: LongInt): LongInt;
begin
  if not FIsOpen then Exit(Fail(MV_NOT_OPEN, 'database not open'));
  if TxnOf(Sid) <> nil then Exit(Fail(MV_IN_TRANSACTION, 'a transaction has begun already'));
  FTxns.Add(Sid, TTxn.Create);
  Result := MV_OK;
end;

function TEngine.RollbackTxn(Sid: LongInt): LongInt;
var
  T: TTxn;
  I: LongInt;
begin
  T := TxnOf(Sid);
  if T = nil then Exit(Fail(MV_NO_TRANSACTION, 'no transaction has begun'));
  FTxns.Remove(Sid);
  { the transaction's writes would have released these locks; rolled back, they go too }
  for I := 0 to T.NRelease - 1 do
    ReleaseLock(Sid, T.Release[I]);
  T.Free;
  Result := MV_OK;
end;

{ Stores every buffered write, or none.  The transaction is over either way.
  MEMORY.  A record is held once: the transaction's pending write, the write as it will be
  stored (Finals) and the store's append all share one string (a hook that changes a record
  makes its own copy), the journal is written from the records where they are, and each record
  is let go as soon as it is stored. }
function TEngine.CommitTxn(Sid: LongInt): LongInt;
var
  T: TTxn;
  St, I, J, N, NA: LongInt;
  Finals: array of TPending;                     { each write as it will be stored }
  Has: array of Boolean;                         { False: nothing to do (a delete of no record) }
  Flush: TStringArray;
  NFlush: LongInt;
  AFile, Id, Want, Old, M, NRec, None, Only_: string;
  V: TPending;
  Added: TStrIntMap;
  Fsp, Gfs: TFileState;
  OneFile, Listed, Sw: Boolean;
begin
  T := TxnOf(Sid);
  if T = nil then Exit(Fail(MV_NO_TRANSACTION, 'no transaction has begun'));
  FTxns.Remove(Sid);
  Added := TStrIntMap.Create;                    { file -> records the transaction adds (SetLimits counts them all) }
  try
    St := MV_OK;
    Finals := nil;
    Has := nil;
    SetLength(Finals, T.NKeys);
    SetLength(Has, T.NKeys);
    AFile := '';
    Id := '';
    { pass 1: every check and every before hook, before anything is stored }
    for I := 0 to T.NKeys - 1 do
    begin
      SplitKey(T.Keys[I], AFile, Id);
      St := FileOf(AFile, Fsp);
      if St <> MV_OK then Break;
      St := CheckLock(Sid, AFile, Id);
      if St <> MV_OK then Break;
      if T.Stamps.TryGetValue(T.Keys[I], Want) then
        if Fsp.Store.Stamp(Id) <> Want then
        begin
          St := Fail(MV_CHANGED, 'record ' + Id + ' in ' + AFile + ' was changed since it was read');
          Break;
        end;
      Old := '';
      M := '';
      if not T.Pend.TryGetValue(T.Keys[I], V) then
      begin
        V.Del := True;                           { (cannot happen: every key has its write) }
        V.Rec := '';
      end;
      if AnyHooks(FHooks) then                   { the hooks are given the record it replaces }
        if Fsp.Store.Get(Id, Old) <> MV_OK then Old := '';
      if not V.Del then
      begin
        NRec := V.Rec;
        St := RunBeforeHooks(FHooks, AFile, Id, Old, NRec, False, M);
        if St <> MV_OK then
        begin
          LastMsg := M;
          Break;
        end;
        St := CheckPut(Sid, Fsp, Id, NRec);
        if St <> MV_OK then Break;
        if (Fsp.MaxRecs > 0) and not Fsp.Store.Has(Id) then
        begin
          NA := 0;
          Added.TryGetValue(AFile, NA);
          Inc(NA);
          Added.AddOrSetValue(AFile, NA);
          if Fsp.Store.Count + NA > Fsp.MaxRecs then
          begin
            St := Fail(MV_FULL, AFile + ' holds its limit of ' + IStr(Fsp.MaxRecs) + ' records');
            Break;
          end;
        end;
        Finals[I].Del := False;
        Finals[I].Rec := NRec;
        Has[I] := True;
      end
      else if Fsp.Store.Has(Id) then
      begin
        None := '';
        St := RunBeforeHooks(FHooks, AFile, Id, Old, None, True, M);
        if St <> MV_OK then
        begin
          LastMsg := M;
          Break;
        end;
        Finals[I].Del := True;
        Has[I] := True;
      end
      else
        Has[I] := False;
    end;
    V.Rec := '';
    NRec := '';
    Old := '';
    if St <> MV_OK then
    begin
      { nothing was stored: as a Rollback, the locks the writes would have released go }
      for I := 0 to T.NRelease - 1 do
        ReleaseLock(Sid, T.Release[I]);
      Exit(St);
    end;
    T.Pend.Clear;                                { Finals holds the records now }
    N := 0;
    for I := 0 to T.NKeys - 1 do
      if Has[I] then Inc(N);
    { pass 2, when every write is to one file: one group in it (see GROUPS in mvstore.pas),
      flushed once, all or nothing after a crash -- no journal needed }
    Only_ := '';
    OneFile := N > 1;
    for I := 0 to T.NKeys - 1 do
    begin
      if not Has[I] then Continue;
      SplitKey(T.Keys[I], AFile, Id);
      if Length(Only_) = 0 then Only_ := AFile;
      if AFile <> Only_ then OneFile := False;
    end;
    if OneFile then
    begin
      FileOf(Only_, Gfs);
      St := Gfs.Store.BeginGroup;
      if St <> MV_OK then Exit(Fail(St, Gfs.Store.LastMsg));
      for I := 0 to T.NKeys - 1 do
      begin
        if not Has[I] then Continue;
        SplitKey(T.Keys[I], AFile, Id);
        if not Finals[I].Del then
          St := DoPut(Sid, Gfs, Id, Finals[I].Rec)
        else
          St := DoDel(Sid, Gfs, Id);
        Finals[I].Rec := '';
        if St <> MV_OK then
        begin
          { the group has no closing marker, so none of it survives a reopen: stop until then }
          Gfs.Store.Grouping := False;
          Exit(FailStop('commit: ' + LastMsg));
        end;
      end;
      St := Gfs.Store.EndGroup;
      if St <> MV_OK then Exit(FailStop('commit: ' + Gfs.Store.LastMsg));
      for I := 0 to T.NRelease - 1 do
        ReleaseLock(Sid, T.Release[I]);
      Exit(MV_OK);
    end;
    { pass 2 across files: the journal, then the writes }
    if N > 1 then
    begin
      St := WriteJournal(T, Finals, Has);
      if St <> MV_OK then Exit(St);
    end;
    { from here on a failure leaves part of the transaction stored: with a journal the engine
      stops, so that opening the folder again finishes it }
    Flush := nil;                                { files to flush once at the end }
    NFlush := 0;
    for I := 0 to T.NKeys - 1 do
    begin
      if not Has[I] then Continue;
      SplitKey(T.Keys[I], AFile, Id);
      FileOf(AFile, Fsp);
      Sw := Fsp.Store.SyncWrites;
      if N > 1 then Fsp.Store.SyncWrites := False;
      if not Finals[I].Del then
        St := DoPut(Sid, Fsp, Id, Finals[I].Rec)
      else
        St := DoDel(Sid, Fsp, Id);
      Finals[I].Rec := '';
      Fsp.Store.SyncWrites := Sw;
      if St <> MV_OK then
      begin
        if N > 1 then Exit(FailStop('commit: ' + LastMsg));
        Exit(St);
      end;
      { every file the transaction touched is flushed before the journal goes, even one that
        is not flushed write by write: otherwise a crash could keep half the transaction }
      if N > 1 then
      begin
        Listed := False;
        for J := 0 to NFlush - 1 do
          if Flush[J] = AFile then Listed := True;
        if not Listed then
        begin
          SetLength(Flush, NFlush + 1);
          Flush[NFlush] := AFile;
          Inc(NFlush);
        end;
      end;
    end;
    for J := 0 to NFlush - 1 do
    begin
      FileOf(Flush[J], Fsp);
      St := Fsp.Store.SyncNow;
      if St <> MV_OK then Exit(FailStop('commit: ' + Fsp.Store.LastMsg));
    end;
    if N > 1 then
    begin
      { the journal must be gone for good before anything else is written, or a crash could
        replay it over newer writes }
      M := '';
      if not RemoveFilePath(FDir + '/' + JOURNAL_NAME, M) then
        Exit(FailStop('commit: removing the journal: ' + M));
      if SyncFolder <> MV_OK then Exit(FailStop('commit: ' + LastMsg));
    end;
    for I := 0 to T.NRelease - 1 do
      ReleaseLock(Sid, T.Release[I]);
    Result := MV_OK;
  finally
    Added.Free;
    T.Free;
  end;
end;

{ _journal.mvj:  "MVJ1"  bodyLen(4)  crc32(4)  body
    body:  count(4)  ( op(1)  fileLen(4) file  idLen(4) id  recLen(4) rec ) * count
  Written as it is read, in two passes over the writes -- the first for the body's length and
  CRC, the second to the file through a 1 MB buffer, a large record straight from its string --
  so the journal costs no copy of the transaction in memory. }
function TEngine.WriteJournal(T: TTxn; const Finals: array of TPending; const Has: array of Boolean): LongInt;
const
  PIECE = 1024 * 1024;
  DIRECT = 64 * 1024;                            { a record this large is written from where it is }
var
  AFile, Id, Path, M, Buf, Head: string;
  I, N, Pass, BufN: LongInt;
  Total: Int64;
  Crc: LongWord;
  JF: cint;
  Ok: Boolean;
  OpB: Byte;
  Four: array[0..3] of Byte;

  procedure FlushBuf;
  begin
    if Ok and (BufN > 0) then Ok := WriteAllFd(JF, PByte(Buf), BufN, M);
    BufN := 0;
  end;

  procedure Emit(P: Pointer; Len: LongInt);
  begin
    if Len <= 0 then Exit;
    if Pass = 0 then
    begin
      Crc := Crc32(Crc, P, Len);
      Total := Total + Len;
      Exit;
    end;
    if not Ok then Exit;
    if Len >= DIRECT then
    begin
      FlushBuf;
      if Ok then Ok := WriteAllFd(JF, P, Len, M);
      Exit;
    end;
    if BufN + Len > PIECE then FlushBuf;
    Move(P^, PByte(Buf)[BufN], Len);
    Inc(BufN, Len);
  end;

  procedure EmitL(V: LongInt);
  var
    U: LongWord;
  begin
    U := LongWord(V);
    Four[0] := U and $FF;
    Four[1] := (U shr 8) and $FF;
    Four[2] := (U shr 16) and $FF;
    Four[3] := (U shr 24) and $FF;
    Emit(@Four[0], 4);
  end;

  procedure EmitBody;
  var
    K: LongInt;
  begin
    EmitL(N);
    for K := 0 to T.NKeys - 1 do
    begin
      if not Has[K] then Continue;
      SplitKey(T.Keys[K], AFile, Id);
      if Finals[K].Del then OpB := 2 else OpB := 1;
      Emit(@OpB, 1);
      EmitL(Length(AFile));
      Emit(PChar(AFile), Length(AFile));
      EmitL(Length(Id));
      Emit(PChar(Id), Length(Id));
      EmitL(Length(Finals[K].Rec));
      Emit(PChar(Finals[K].Rec), Length(Finals[K].Rec));
    end;
  end;

begin
  AFile := '';
  Id := '';
  M := '';
  N := 0;
  for I := 0 to T.NKeys - 1 do
    if Has[I] then Inc(N);
  Path := FDir + '/' + JOURNAL_NAME;
  if IsFilePath(Path) then
    { a journal no commit finished: never overwrite it (FailStop keeps this from happening) }
    Exit(FailStop('a journal from an unfinished commit is still in ' + FDir));
  { pass 0: the body's length and CRC }
  Pass := 0;
  Total := 0;
  Crc := 0;
  Ok := True;
  BufN := 0;
  EmitBody;
  { pass 1: the file }
  Ok := CreatePrivate(Path, JF, M);
  if Ok then
  begin
    Head := 'MVJ1' + MkL(LongInt(Total)) + MkL(LongInt(Crc));
    Ok := WriteAllFd(JF, PByte(Head), Length(Head), M);
  end;
  if Ok then
  begin
    Buf := '';
    SetLength(Buf, PIECE);
    Pass := 1;
    EmitBody;
    FlushBuf;
    Buf := '';
  end;
  if Ok then Ok := SyncFd(JF, M);
  if not Ok then
  begin
    LastMsg := 'journal: ' + M;
    if JF >= 0 then FpClose(JF);
    FpUnlink(Path);
    Exit(MV_IO);
  end;
  FpClose(JF);
  { the journal's name in the folder must be durable before any write it covers is made }
  if SyncFolder <> MV_OK then
  begin
    M := LastMsg;
    FpUnlink(Path);
    Exit(Fail(MV_IO, 'journal: ' + M));
  end;
  Result := MV_OK;
end;

{ A journal whose CRC is good is replayed only when every entry it counts lies inside its body
  (no length below 0 or past the end): checked for all of them before any is replayed.  One that
  fails the check is a bad journal, as one with a bad CRC: removed, nothing replayed. }
function TEngine.ReplayJournal: LongInt;
type
  TJEntry = record
    Op: LongInt;
    FAt, FLen, IAt, ILen, RAt, RLen: Int64;      { 1-based positions in Whole, and lengths }
  end;
var
  Path, Whole, AFile, Id, Rec, M: string;
  JF: cint;
  StB: Stat;
  Size, Got, R, P: Int64;
  Good: Boolean;
  BLen, N, I, St, NE: LongInt;
  Es: array of TJEntry;
  Fsp: TFileState;

  { the next field: a length (4 bytes) and that many bytes, inside Whole }
  function Field(out At, Len: Int64): Boolean;
  var
    L: LongInt;
  begin
    Result := False;
    if P + 3 > Size then Exit;
    L := CvL(Whole, P);
    P := P + 4;
    if (L < 0) or (P + L - 1 > Size) then Exit;
    At := P;
    Len := L;
    P := P + L;
    Result := True;
  end;

begin
  Path := FDir + '/' + JOURNAL_NAME;
  if not IsFilePath(Path) then Exit(MV_OK);
  JF := FpOpen(Path, O_RDONLY or O_CLOEXEC);
  if JF < 0 then Exit(Fail(MV_IO, 'journal: ' + FsErrText(fpgeterrno)));
  Size := 0;
  FillChar(StB, SizeOf(StB), 0);
  if FpFStat(JF, StB) = 0 then Size := StB.st_size;
  Whole := '';
  SetLength(Whole, Size);
  Got := 0;
  while Got < Size do
  begin
    R := FpPRead(JF, PChar(Whole) + Got, Size - Got, Got);
    if R <= 0 then Break;
    Got := Got + R;
  end;
  FpClose(JF);
  Good := (Got = Size) and (Size >= 12) and (Copy(Whole, 1, 4) = 'MVJ1');
  if Good then
  begin
    BLen := CvL(Whole, 5);
    Good := (Int64(BLen) = Size - 12) and (BLen >= 4);
    if Good then Good := Crc32(0, PByte(Whole) + 12, BLen) = LongWord(CvL(Whole, 9));
  end;
  Es := nil;
  NE := 0;
  if Good then
  begin
    N := CvL(Whole, 13);
    Good := N >= 0;
    P := 17;
    I := 0;
    while Good and (I < N) do
    begin
      if NE >= Length(Es) then SetLength(Es, NE * 2 + 16);
      if P > Size then
      begin
        Good := False;
        Break;
      end;
      Es[NE].Op := Ord(Whole[P]);
      P := P + 1;
      Good := Field(Es[NE].FAt, Es[NE].FLen) and Field(Es[NE].IAt, Es[NE].ILen) and
              Field(Es[NE].RAt, Es[NE].RLen);
      Inc(NE);
      Inc(I);
    end;
  end;
  if Good then
  begin
    { a whole journal: its Commit stored some of the writes, or none -- store them all again }
    FReplaying := True;
    St := MV_OK;
    for I := 0 to NE - 1 do
    begin
      AFile := Copy(Whole, Es[I].FAt, Es[I].FLen);
      Id := Copy(Whole, Es[I].IAt, Es[I].ILen);
      Rec := Copy(Whole, Es[I].RAt, Es[I].RLen);
      St := FileOf(AFile, Fsp);
      if St = MV_NO_FILE then
      begin
        St := MV_OK;
        Continue;                                { the file was deleted since }
      end;
      if St <> MV_OK then
      begin
        LastMsg := 'journal: ' + AFile + ': ' + LastMsg;
        Break;
      end;
      if Es[I].Op = 1 then
        St := DoPut(0, Fsp, Id, Rec)
      else
        St := DoDel(0, Fsp, Id);
      if St <> MV_OK then Break;
      St := Fsp.Store.SyncNow;
      if St <> MV_OK then
      begin
        LastMsg := 'journal: ' + Fsp.Store.LastMsg;
        Break;
      end;
    end;
    FReplaying := False;
    if St <> MV_OK then Exit(St);                { the journal stays for the next try }
  end;
  M := '';
  if not RemoveFilePath(Path, M) then Exit(Fail(MV_IO, 'journal: ' + M));
  Result := SyncFolder;
end;

{ ---------------------------------------------------------------- locks }

function TEngine.TryLock(Sid: LongInt; const AFile, Id: string): LongInt;
var
  Fsp: TFileState;
  St: LongInt;
  Key: string;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  if not IsValidId(Id) then Exit(Fail(MV_BAD_NAME, 'bad record id'));
  St := CheckLock(Sid, AFile, Id);
  if St <> MV_OK then Exit(St);
  Key := LockKey(AFile, Id);
  RemoveShared(Sid, Key);                        { a shared lock of its own becomes exclusive }
  FLocks.AddOrSetValue(Key, Sid);
  HoldNote(Sid, AFile, Key);
  Result := MV_OK;
end;

{ Many sessions may share a record's lock; while any does, no other session can lock it
  exclusively or write it. }
function TEngine.TryLockShared(Sid: LongInt; const AFile, Id: string): LongInt;
var
  Fsp: TFileState;
  St, Owner, P: LongInt;
  Key, List: string;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  if not IsValidId(Id) then Exit(Fail(MV_BAD_NAME, 'bad record id'));
  if FFileLocks.TryGetValue(AFile, Owner) and (Owner <> Sid) then
    Exit(Fail(MV_LOCKED, 'file ' + AFile + ' is locked by session ' + IStr(Owner)));
  Key := LockKey(AFile, Id);
  if FLocks.TryGetValue(Key, Owner) then
  begin
    if Owner <> Sid then
      Exit(Fail(MV_LOCKED, 'record ' + Id + ' in ' + AFile + ' is locked by session ' + IStr(Owner)));
    Exit(MV_OK);                                 { it holds the record exclusively already }
  end;
  List := '';
  FShared.TryGetValue(Key, List);
  if not Locate(IStr(Sid), List, 0, 0, P) then
  begin
    FShared.AddOrSetValue(Key, ReplacePart(List, FM, -1, IStr(Sid)));
    HoldNote(Sid, AFile, Key);
  end;
  Result := MV_OK;
end;

{ Locks a whole file: refused while another session holds any lock in it. }
function TEngine.TryLockFile(Sid: LongInt; const AFile: string): LongInt;
var
  Fsp: TFileState;
  St, Owner: LongInt;
  K: string;
  KS: TStrIntMap;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  if FFileLocks.TryGetValue(AFile, Owner) and (Owner <> Sid) then
    Exit(Fail(MV_LOCKED, 'file ' + AFile + ' is locked by session ' + IStr(Owner)));
  { only this file's locked records (FFileKeys), not every lock }
  if FFileKeys.TryGetValue(AFile, KS) then
  begin
    for K in KS.Keys do
      if FLocks.TryGetValue(K, Owner) and (Owner <> Sid) then
        Exit(Fail(MV_LOCKED, 'session ' + IStr(Owner) + ' holds a record lock in ' + AFile));
    for K in KS.Keys do
      if SharedByOthers(Sid, K) then
        Exit(Fail(MV_LOCKED, 'another session holds a shared lock in ' + AFile));
  end;
  FFileLocks.AddOrSetValue(AFile, Sid);
  Result := MV_OK;
end;

function TEngine.UnlockFile(Sid: LongInt; const AFile: string): LongInt;
var
  Owner: LongInt;
begin
  if (not FFileLocks.TryGetValue(AFile, Owner)) or (Owner <> Sid) then
    Exit(Fail(MV_NOT_LOCKED, 'file ' + AFile + ' is not locked by this session'));
  FFileLocks.Remove(AFile);
  Result := MV_OK;
end;

function TEngine.Unlock(Sid: LongInt; const AFile, Id: string): LongInt;
var
  Owner, P: LongInt;
  Key, List: string;
  Had: Boolean;
begin
  Key := LockKey(AFile, Id);
  Had := False;
  if FLocks.TryGetValue(Key, Owner) and (Owner = Sid) then
  begin
    FLocks.Remove(Key);
    Had := True;
  end;
  if FShared.TryGetValue(Key, List) then
    if Locate(IStr(Sid), List, 0, 0, P) then
    begin
      RemoveShared(Sid, Key);
      Had := True;
    end;
  if not Had then
    Exit(Fail(MV_NOT_LOCKED, 'record ' + Id + ' in ' + AFile + ' is not locked by this session'));
  HoldCheck(Sid, Key);
  Result := MV_OK;
end;

procedure TEngine.UnlockAll(Sid: LongInt);
var
  K: string;
  Owner: LongInt;
  KS: TStrIntMap;
begin
  { only the session's own record locks (FSessKeys), not every lock }
  if FSessKeys.TryGetValue(Sid, KS) then
  begin
    FSessKeys.Remove(Sid);
    for K in KS.Keys do
    begin
      if FLocks.TryGetValue(K, Owner) and (Owner = Sid) then FLocks.Remove(K);
      if FShared.Count > 0 then
      begin
        RemoveShared(Sid, K);
        if FShared.ContainsKey(K) then Continue;
      end;
      if not FLocks.ContainsKey(K) then FileKeyGone(K);
    end;
    KS.Free;
  end;
  if FFileLocks.Count > 0 then
    for K in KeysOfSI(FFileLocks) do
    if FFileLocks.TryGetValue(K, Owner) and (Owner = Sid) then FFileLocks.Remove(K);
end;

{ ---------------------------------------------------------------- indexes }

function TEngine.CreateIndex(const AFile: string; F: LongInt; const Conv: string): LongInt;
var
  Fsp: TFileState;
  St, N: LongInt;
  Cat: string;
begin
  if F < 1 then Exit(Fail(MV_BAD_ARGUMENT, 'field numbers start at 1'));
  if (Conv <> 'N') and not IsValidConversion(Conv) then
    Exit(Fail(MV_BAD_CONVERSION, 'an index''s conversion is "", "N" or a conversion code, not ' + Conv));
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  if IndexOf(Fsp, F) >= 0 then
    Exit(Fail(MV_INDEX_EXISTS, 'field ' + IStr(F) + ' of ' + AFile + ' is indexed already'));
  Cat := '';
  CatGet(AFile, Cat);
  Cat := Replace(Cat, CAT_INDEXES, -1, 0, IStr(F));
  Cat := Replace(Cat, CAT_IXCONV, DCount(Part(Cat, FM, CAT_INDEXES), VM), 0, Conv);
  St := CatPut(AFile, Cat);
  if St <> MV_OK then Exit(St);
  N := Length(Fsp.IdxFields);
  SetLength(Fsp.IdxFields, N + 1);
  SetLength(Fsp.IdxConv, N + 1);
  Fsp.IdxFields[N] := F;
  Fsp.IdxConv[N] := Conv;
  IndexAll(Fsp, N);
  Result := MV_OK;
end;

function TEngine.DeleteIndex(const AFile: string; F: LongInt): LongInt;
var
  Fsp: TFileState;
  St, At, P, I: LongInt;
  Cat, Pre: string;
  Keys: TStringArray;
  NK: LongInt;
  Node: TAVLTreeNode;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  At := IndexOf(Fsp, F);
  if At < 0 then Exit(Fail(MV_NO_INDEX, 'field ' + IStr(F) + ' of ' + AFile + ' has no index'));
  Cat := '';
  CatGet(AFile, Cat);
  if Locate(IStr(F), Cat, CAT_INDEXES, 0, P) then
  begin
    Cat := Remove(Cat, CAT_INDEXES, P);
    Cat := Remove(Cat, CAT_IXCONV, P);
    St := CatPut(AFile, Cat);
    if St <> MV_OK then Exit(St);
  end;
  for I := At to High(Fsp.IdxFields) - 1 do
  begin
    Fsp.IdxFields[I] := Fsp.IdxFields[I + 1];
    Fsp.IdxConv[I] := Fsp.IdxConv[I + 1];
  end;
  SetLength(Fsp.IdxFields, Length(Fsp.IdxFields) - 1);
  SetLength(Fsp.IdxConv, Length(Fsp.IdxConv) - 1);
  { drop the index's entries }
  Pre := IStr(F) + #0;
  Keys := nil;
  NK := 0;
  Node := Fsp.Idx.Ceiling(Pre);
  while (Node <> nil) and StartsWith(NodeKey(Node), Pre) do
  begin
    if NK >= Length(Keys) then SetLength(Keys, NK * 2 + 16);
    Keys[NK] := NodeKey(Node);
    Inc(NK);
    Node := Node.Successor;
  end;
  for I := 0 to NK - 1 do
    Fsp.Idx.Remove(Keys[I]);
  Result := MV_OK;
end;

function TEngine.ListIndexes(const AFile: string; var Result_, Convs: string): LongInt;
var
  Fsp: TFileState;
  St, I: LongInt;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Result_ := '';
  Convs := '';
  for I := 0 to High(Fsp.IdxFields) do
  begin
    Result_ := ReplacePart(Result_, FM, -1, IStr(Fsp.IdxFields[I]));
    if I > 0 then Convs := Convs + FM;
    Convs := Convs + Fsp.IdxConv[I];
  end;
  Result := MV_OK;
end;

function TEngine.Find(const AFile: string; F: LongInt; const Value: string; var Result_: string): LongInt;
var
  Fsp: TFileState;
  St, I, N: LongInt;
  Pfx, K: string;
  Ids: TStringArray;
  Node: TAVLTreeNode;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Result_ := '';
  I := IndexOf(Fsp, F);
  if I < 0 then Exit(Fail(MV_NO_INDEX, 'field ' + IStr(F) + ' of ' + AFile + ' has no index'));
  Pfx := IStr(F) + #0 + IndexValue(Fsp.IdxConv[I], Value) + #0;
  Ids := nil;
  N := 0;
  Node := Fsp.Idx.Ceiling(Pfx);
  while Node <> nil do
  begin
    K := NodeKey(Node);
    if not StartsWith(K, Pfx) then Break;
    if N >= Length(Ids) then SetLength(Ids, N * 2 + 8);
    Ids[N] := Copy(K, Length(Pfx) + 1, MaxInt);
    Inc(N);
    Node := Node.Successor;                      { the smallest key after K }
  end;
  if N = 0 then
    Exit(Fail(MV_NOT_FOUND, 'no record in ' + AFile + ' has that value in field ' + IStr(F)));
  SortIdArray(Ids, N);                           { SelectAll's order, the same every time }
  for I := 0 to N - 1 do
    AddId(Result_, Ids[I]);
  Result := MV_OK;
end;

{ Every record with a value from lo to hi (both included; "" leaves that end open), in the
  index's order: text by bytes; an "N" index by number.  Each id once. }
function TEngine.FindRange(const AFile: string; F: LongInt; const Lo, Hi: string; var Result_: string): LongInt;
var
  Fsp: TFileState;
  St, I, Z: LongInt;
  Conv, Pfx, Top, K, NK, Id: string;
  Seen: TStrIntMap;
  Node: TAVLTreeNode;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Result_ := '';
  I := IndexOf(Fsp, F);
  if I < 0 then Exit(Fail(MV_NO_INDEX, 'field ' + IStr(F) + ' of ' + AFile + ' has no index'));
  Conv := Fsp.IdxConv[I];
  Pfx := IStr(F) + #0;
  Top := '';
  if Length(Hi) > 0 then Top := IndexValue(Conv, Hi);
  K := Pfx;
  if Length(Lo) > 0 then K := Pfx + IndexValue(Conv, Lo) + #0;
  Seen := TStrIntMap.Create;
  try
    Node := Fsp.Idx.Ceiling(K);
    while Node <> nil do
    begin
      NK := NodeKey(Node);
      if not StartsWith(NK, Pfx) then Break;
      Z := Pos(#0, NK, Length(Pfx) + 1);
      if (Length(Top) > 0) and (ByteCmp(Copy(NK, Length(Pfx) + 1, Z - Length(Pfx) - 1), Top) > 0) then Break;
      Id := Copy(NK, Z + 1, MaxInt);
      if not Seen.ContainsKey(Id) then
      begin
        Seen.Add(Id, 1);
        AddId(Result_, Id);
      end;
      Node := Node.Successor;                    { the smallest key after NK }
    end;
  finally
    Seen.Free;
  end;
  if Length(Result_) = 0 then
    Exit(Fail(MV_NOT_FOUND, 'no record in ' + AFile + ' has a value in that range in field ' + IStr(F)));
  Result := MV_OK;
end;

{ Every record with a value that starts with prefix (through the index's conversion). }
function TEngine.FindPrefix(const AFile: string; F: LongInt; const Prefix: string; var Result_: string): LongInt;
var
  Fsp: TFileState;
  St, I, VStart: LongInt;
  Pfx, NK, Id: string;
  Seen: TStrIntMap;
  Node: TAVLTreeNode;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Result_ := '';
  I := IndexOf(Fsp, F);
  if I < 0 then Exit(Fail(MV_NO_INDEX, 'field ' + IStr(F) + ' of ' + AFile + ' has no index'));
  if Fsp.IdxConv[I] = 'N' then Exit(Fail(MV_BAD_ARGUMENT, 'a numeric index has no prefixes: use FindRange'));
  Pfx := IStr(F) + #0 + IndexValue(Fsp.IdxConv[I], Prefix);
  VStart := Length(IStr(F)) + 2;
  Seen := TStrIntMap.Create;
  try
    Node := Fsp.Idx.Ceiling(Pfx);
    while Node <> nil do
    begin
      NK := NodeKey(Node);
      if not StartsWith(NK, Pfx) then Break;
      Id := IdOfIndexKey(NK, VStart);
      if not Seen.ContainsKey(Id) then
      begin
        Seen.Add(Id, 1);
        AddId(Result_, Id);
      end;
      Node := Node.Successor;
    end;
  finally
    Seen.Free;
  end;
  if Length(Result_) = 0 then
    Exit(Fail(MV_NOT_FOUND, 'no record in ' + AFile + ' has a value starting ' + Prefix + ' in field ' + IStr(F)));
  Result := MV_OK;
end;

{ ---------------------------------------------------------------- the dictionary }

function TEngine.DefineField(const AFile, Nm: string; F: LongInt; const OConv_, IConv_, Desc: string): LongInt;
var
  Fsp: TFileState;
  St, P, I: LongInt;
  Cat, Up, Names: string;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  if not IsValidName(Nm) then
    Exit(Fail(MV_BAD_NAME, 'field names are 1-64 letters, digits, _ . - starting with a letter'));
  if F < 1 then Exit(Fail(MV_BAD_ARGUMENT, 'field numbers start at 1'));
  if not IsValidConversion(OConv_) then Exit(Fail(MV_BAD_CONVERSION, 'unknown conversion ' + OConv_));
  if not IsValidConversion(IConv_) then Exit(Fail(MV_BAD_CONVERSION, 'unknown conversion ' + IConv_));
  if (not IsValidUtf8(Desc)) or (Pos(FM, Desc) > 0) or (Pos(VM, Desc) > 0) then
    Exit(Fail(MV_BAD_ARGUMENT, 'a description is UTF-8 text with no field or value marks'));
  Cat := '';
  CatGet(AFile, Cat);
  Up := UpperA(Nm);
  Names := Part(Cat, FM, CAT_NAMES);
  P := DCount(Names, VM) + 1;
  for I := 1 to DCount(Names, VM) do
    if UpperA(Part(Names, VM, I)) = Up then
    begin
      P := I;
      Break;
    end;
  if Length(Names) = 0 then P := 1;
  Cat := Replace(Cat, CAT_NAMES, P, 0, Nm);
  Cat := Replace(Cat, CAT_FIELDS, P, 0, IStr(F));
  Cat := Replace(Cat, CAT_OCONV, P, 0, OConv_);
  Cat := Replace(Cat, CAT_ICONV, P, 0, IConv_);
  Cat := Replace(Cat, CAT_DESC, P, 0, Desc);
  Result := CatPut(AFile, Cat);
end;

{ Field names are matched without regard to case. }
function FindName(const Cat, Nm: string): LongInt;
var
  Names, Up: string;
  I: LongInt;
begin
  Names := Part(Cat, FM, CAT_NAMES);
  Up := UpperA(Nm);
  for I := 1 to DCount(Names, VM) do
    if UpperA(Part(Names, VM, I)) = Up then Exit(I);
  Result := 0;
end;

function TEngine.RemoveField(const AFile, Nm: string): LongInt;
var
  Fsp: TFileState;
  St, P, A: LongInt;
  Cat: string;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Cat := '';
  CatGet(AFile, Cat);
  P := FindName(Cat, Nm);
  if P = 0 then Exit(Fail(MV_NOT_FOUND, 'no field ' + Nm + ' in the dictionary of ' + AFile));
  for A := CAT_NAMES to CAT_DESC do
    Cat := Remove(Cat, A, P);
  Result := CatPut(AFile, Cat);
end;

{ result: field number FM output conversion FM input conversion FM description FM name }
function TEngine.GetField(const AFile, Nm: string; var Result_: string): LongInt;
var
  Fsp: TFileState;
  St, P: LongInt;
  Cat: string;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Cat := '';
  CatGet(AFile, Cat);
  P := FindName(Cat, Nm);
  if P = 0 then Exit(Fail(MV_NOT_FOUND, 'no field ' + Nm + ' in the dictionary of ' + AFile));
  Result_ := Extract(Cat, CAT_FIELDS, P) + FM + Extract(Cat, CAT_OCONV, P) + FM +
             Extract(Cat, CAT_ICONV, P) + FM + Extract(Cat, CAT_DESC, P) + FM + Extract(Cat, CAT_NAMES, P);
  Result := MV_OK;
end;

function TEngine.ListFields(const AFile: string; var Result_: string): LongInt;
var
  Fsp: TFileState;
  St, I: LongInt;
  Cat, Names: string;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Cat := '';
  CatGet(AFile, Cat);
  Names := Part(Cat, FM, CAT_NAMES);
  Result_ := '';
  for I := 1 to DCount(Names, VM) do
    Result_ := ReplacePart(Result_, FM, -1, Part(Names, VM, I));
  Result := MV_OK;
end;

{ The whole dictionary in one answer: names, numbers, output and input conversions,
  descriptions -- five lists with FM between their entries, entry n of each together. }
function TEngine.GetDict(const AFile: string; var Results: TStringArray): LongInt;
var
  Fsp: TFileState;
  St, N, A, I: LongInt;
  Cat, List: string;
begin
  Results := nil;
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Cat := '';
  CatGet(AFile, Cat);
  N := DCount(Part(Cat, FM, CAT_NAMES), VM);
  SetLength(Results, CAT_DESC - CAT_NAMES + 1);
  for A := CAT_NAMES to CAT_DESC do
  begin
    List := '';
    for I := 1 to N do
    begin
      if I > 1 then List := List + FM;
      List := List + Extract(Cat, A, I);
    end;
    Results[A - CAT_NAMES] := List;
  end;
  Result := MV_OK;
end;

{ ---------------------------------------------------------------- file settings, sequences, audit, backup }

function TEngine.SetFileSync(const AFile: string; Mode: LongInt): LongInt;
var
  Fsp: TFileState;
  St: LongInt;
  Cat, V: string;
begin
  if (Mode < MV_SYNC_DEFAULT) or (Mode > MV_SYNC_OFF) then Exit(Fail(MV_BAD_ARGUMENT, 'sync mode is 0, 1 or 2'));
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Cat := '';
  CatGet(AFile, Cat);
  if Mode = 0 then V := '' else V := IStr(Mode);
  St := CatPut(AFile, ReplacePart(Cat, FM, CAT_SYNC, V));
  if St <> MV_OK then Exit(St);
  Fsp.SyncMode := Mode;
  ApplySync(Fsp);
  Result := MV_OK;
end;

function TEngine.SetLimits(const AFile: string; MaxBytes, MaxRecs: LongInt): LongInt;
var
  Fsp: TFileState;
  St: LongInt;
  Cat, V: string;
begin
  if (MaxBytes < 0) or (MaxRecs < 0) then Exit(Fail(MV_BAD_ARGUMENT, 'limits are 0 (none) or more'));
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Cat := '';
  CatGet(AFile, Cat);
  if MaxBytes = 0 then V := '' else V := IStr(MaxBytes);
  Cat := ReplacePart(Cat, FM, CAT_MAXBYTES, V);
  if MaxRecs = 0 then V := '' else V := IStr(MaxRecs);
  Cat := ReplacePart(Cat, FM, CAT_MAXRECS, V);
  St := CatPut(AFile, Cat);
  if St <> MV_OK then Exit(St);
  Fsp.MaxBytes := MaxBytes;
  Fsp.MaxRecs := MaxRecs;
  Result := MV_OK;
end;

{ 1 records  2 bytes on disk  3 live bytes  4 sync mode  5 record size limit  6 record count
  limit  7 indexed fields (VM between)  8 their conversions (VM between) }
function TEngine.FileInfo(const AFile: string; var Result_: string): LongInt;
var
  Fsp: TFileState;
  St, I: LongInt;
  Ix, Cv: string;
begin
  St := FileOf(AFile, Fsp);
  if St <> MV_OK then Exit(St);
  Ix := '';
  Cv := '';
  for I := 0 to High(Fsp.IdxFields) do
  begin
    if I > 0 then
    begin
      Ix := Ix + VM;
      Cv := Cv + VM;
    end;
    Ix := Ix + IStr(Fsp.IdxFields[I]);
    Cv := Cv + Fsp.IdxConv[I];
  end;
  Result_ := IStr(Fsp.Store.Count) + FM + IStr(Fsp.Store.SizeOnDisk) + FM + IStr(Fsp.Store.LiveSize) + FM +
             IStr(Fsp.SyncMode) + FM + IStr(Fsp.MaxBytes) + FM + IStr(Fsp.MaxRecs) + FM + Ix + FM + Cv;
  Result := MV_OK;
end;

{ Named counters, kept in the catalog: 1, 2, 3 ...  No record and no lock needed. }
function TEngine.NextSeq(const Nm: string; var Result_: string): LongInt;
var
  Rec: string;
  P, St: LongInt;
  V: Int64;
begin
  if not FIsOpen then Exit(Fail(MV_NOT_OPEN, 'database not open'));
  if not IsValidName(Nm) then Exit(Fail(MV_BAD_NAME, 'sequence names are like file names'));
  Rec := '';
  CatGet(SEQ_KEY, Rec);
  if not Locate(Nm, Rec, 1, 0, P) then Rec := Replace(Rec, 1, P, 0, Nm);
  V := ValLng(Extract(Rec, 2, P)) + 1;
  St := CatPut(SEQ_KEY, Replace(Rec, 2, P, 0, IStr(V)));
  if St <> MV_OK then Exit(St);
  Result_ := IStr(V);
  Result := MV_OK;
end;

function TEngine.SetSeq(const Nm, Value: string): LongInt;
var
  Rec: string;
  P: LongInt;
begin
  if not FIsOpen then Exit(Fail(MV_NOT_OPEN, 'database not open'));
  if not IsValidName(Nm) then Exit(Fail(MV_BAD_NAME, 'sequence names are like file names'));
  if not IsWholeNumber(Value) then Exit(Fail(MV_BAD_ARGUMENT, 'a sequence holds a whole number'));
  Rec := '';
  CatGet(SEQ_KEY, Rec);
  if not Locate(Nm, Rec, 1, 0, P) then Rec := Replace(Rec, 1, P, 0, Nm);
  Result := CatPut(SEQ_KEY, Replace(Rec, 2, P, 0, IStr(ValLng(Value))));
end;

{ Records every later write and delete (of any other file) in file: "" turns it off. }
function TEngine.SetAudit(const AFile: string): LongInt;
var
  Fsp: TFileState;
  St: LongInt;
  Opts: string;
begin
  if Length(AFile) > 0 then
  begin
    St := FileOf(AFile, Fsp);
    if St <> MV_OK then Exit(St);
  end;
  Opts := '';
  CatGet(OPTIONS_KEY, Opts);
  St := CatPut(OPTIONS_KEY, ReplacePart(Opts, FM, OPT_AUDIT, AFile));
  if St <> MV_OK then Exit(St);
  AuditFile := AFile;
  FAuditNext := 0;
  Result := MV_OK;
end;

{ An audit record: 1 date  2 time  3 session  4 W or D  5 file  6 id  7 who }
procedure TEngine.Audit(Sid: LongInt; const Op, AFile, Id: string);
var
  Afsp: TFileState;
  Keys: TStringArray;
  I: LongInt;
  W, Rec, Keep: string;
begin
  if (Length(AuditFile) = 0) or (AFile = AuditFile) then Exit;
  if FileOf(AuditFile, Afsp) <> MV_OK then Exit;
  if FAuditNext = 0 then
  begin
    FAuditNext := 1;
    Keys := Afsp.Store.KeyList;
    for I := 0 to High(Keys) do
      if AllDigits(Keys[I]) and (ValLng(Keys[I]) >= FAuditNext) then FAuditNext := ValLng(Keys[I]) + 1;
  end;
  { 7: who -- the service's note of the session (address and token), "embedded", or the replay }
  W := '';
  if FReplaying then
    W := 'journal replay'
  else if not FWho.TryGetValue(Sid, W) then
    W := 'embedded';
  Rec := IStr(Today) + FM + IStr(TimeNow) + FM + IStr(Sid) + FM + Op + FM + AFile + FM + Id + FM + W;
  Keep := LastMsg;
  if DoPut(Sid, Afsp, IStr(FAuditNext), Rec) <> MV_OK then Inc(FAuditLost);   { Stats field 14 }
  LastMsg := Keep;
  Inc(FAuditNext);
end;

{ BACKUP, in two steps so the engine is held only for the first.  The files are append-only
  logs, so a consistent copy is each file's first N bytes at one moment: BackupBegin (holding the
  engine, between commands, so no commit is half done) opens every file and notes its length.
  BackupCopy (not holding it) copies those bytes from the open handles -- which keep reading the
  same file even if a compaction swaps a new one in, or the file is deleted -- into
  folder.partial, flushes it all, then renames it to folder.  A failed backup leaves no folder. }
destructor TBackupPlan.Destroy;
var
  I: LongInt;
begin
  for I := 0 to High(Files) do
    if Files[I] >= 0 then FpClose(Files[I]);
  Files := nil;
  inherited Destroy;
end;

function TEngine.BackupBegin(const Folder: string; Plan: TBackupPlan): LongInt;
var
  Names, Keys: TStringArray;
  NN, I, K: LongInt;
  Src, Cat: string;
  F: cint;
  N: Int64;
  Fsp: TFileState;
  StB: Stat;
begin
  if not FIsOpen then Exit(Fail(MV_NOT_OPEN, 'database not open'));
  if PathExists(Folder) or PathExists(Folder + '.partial') then
    Exit(Fail(MV_FILE_EXISTS, Folder + ' exists: a backup goes into a new folder'));
  Plan.Folder := Folder;
  Keys := FCatalog.KeyList;
  Names := nil;
  SetLength(Names, Length(Keys) + 1);
  Names[0] := '_catalog';
  NN := 1;
  for I := 0 to High(Keys) do
    if Copy(Keys[I], 1, 1) <> '_' then
    begin
      Names[NN] := Keys[I];
      Inc(NN);
    end;
  for I := 0 to NN - 1 do
  begin
    Src := FDir + '/' + Names[I] + '.mvf';
    if not IsFilePath(Src) then
    begin
      Cat := '';
      if (I > 0) and (CatGet(Names[I], Cat) = MV_OK) and (Part(Cat, FM, CAT_HASDATA) = '1') then
        Exit(Fail(MV_CORRUPT, Src + ' is missing: the backup would not be whole'));
      Continue;                                  { a file from 0.2.0 never written has no data yet }
    end;
    FillChar(StB, SizeOf(StB), 0);
    F := FpOpen(Src, O_RDONLY or O_CLOEXEC);
    if F < 0 then Exit(Fail(MV_IO, Names[I] + ': ' + FsErrText(fpgeterrno)));
    N := 0;
    if I = 0 then
      N := FCatalog.SizeOnDisk
    else if FFiles.TryGetValue(Names[I], Fsp) then
      N := Fsp.Store.SizeOnDisk
    else if FpFStat(F, StB) = 0 then
      N := StB.st_size;
    K := Length(Plan.Names);
    SetLength(Plan.Names, K + 1);
    SetLength(Plan.Files, K + 1);
    SetLength(Plan.Lengths, K + 1);
    Plan.Names[K] := Names[I];
    Plan.Files[K] := F;
    Plan.Lengths[K] := N;
  end;
  Result := MV_OK;
end;

{ Not holding the engine: may take as long as the disk does.  MV_OK, or MV_IO with msg. }
function BackupCopy(Plan: TBackupPlan; var Msg: string): LongInt;
const
  PIECE = 4 * 1024 * 1024;
var
  PartDir, Buf, M: string;
  St, I: LongInt;
  Dst: cint;
  At, Want, Got: Int64;
  Ok: Boolean;
begin
  PartDir := Plan.Folder + '.partial';
  M := '';
  if not CreateDirAll(PartDir, PRIVATE_DIR, M) then
  begin
    Msg := M;
    Exit(MV_IO);
  end;
  Buf := '';
  SetLength(Buf, PIECE);
  St := MV_OK;
  for I := 0 to High(Plan.Names) do
  begin
    Ok := CreatePrivate(PartDir + '/' + Plan.Names[I] + '.mvf', Dst, M);
    At := 0;
    while Ok and (At < Plan.Lengths[I]) do
    begin
      Want := Plan.Lengths[I] - At;
      if Want > PIECE then Want := PIECE;
      Got := FpPRead(Plan.Files[I], PChar(Buf), Want, At);
      if Got < 0 then
      begin
        Msg := Plan.Names[I] + ': ' + FsErrText(fpgeterrno);
        St := MV_IO;
        Break;
      end;
      if Got = 0 then
      begin
        Msg := Plan.Names[I] + ': the file is shorter than it was';
        St := MV_IO;
        Break;
      end;
      Ok := WriteAllFd(Dst, PByte(Buf), Got, M);
      At := At + Got;
    end;
    if Ok and (St = MV_OK) then Ok := SyncFd(Dst, M);
    if (not Ok) and (St = MV_OK) then
    begin
      Msg := Plan.Names[I] + ': ' + M;
      St := MV_IO;
    end;
    if Dst >= 0 then FpClose(Dst);
    if St <> MV_OK then Break;
  end;
  if St = MV_OK then St := SyncDir(PartDir, Msg);
  if St = MV_OK then
    if not RenamePath(PartDir, Plan.Folder) then
    begin
      Msg := 'renaming ' + PartDir + ' to ' + Plan.Folder + ' failed';
      St := MV_IO;
    end;
  if St = MV_OK then St := SyncDir(FolderOf(Plan.Folder), Msg);
  if St <> MV_OK then RemoveDirAll(PartDir);
  Result := St;
end;

{ The whole backup in one call, for callers that hold the engine anyway. }
function TEngine.Backup(const Folder: string): LongInt;
var
  Plan: TBackupPlan;
  M: string;
begin
  Plan := TBackupPlan.Create;
  try
    Result := BackupBegin(Folder, Plan);
    if Result <> MV_OK then Exit;
    M := '';
    Result := BackupCopy(Plan, M);
    if Result <> MV_OK then LastMsg := M;
  finally
    Plan.Free;
  end;
end;

{ ---------------------------------------------------------------- change notification }

function TEngine.Watch(Sid: LongInt; const AFile: string): LongInt;
var
  F, List: string;
  Fsp: TFileState;
  St, P: LongInt;
begin
  F := AFile;
  if (Length(F) = 0) or (F = '*') then F := '*';
  if F <> '*' then
  begin
    St := FileOf(F, Fsp);
    if St <> MV_OK then Exit(St);
  end;
  List := '';
  FWatches.TryGetValue(Sid, List);
  if not Locate(F, List, 0, 0, P) then FWatches.AddOrSetValue(Sid, ReplacePart(List, FM, -1, F));
  Result := MV_OK;
end;

function TEngine.Unwatch(Sid: LongInt; const AFile: string): LongInt;
var
  List: string;
  P: LongInt;
begin
  Result := MV_OK;
  if not FWatches.TryGetValue(Sid, List) then Exit;
  if Length(AFile) = 0 then
  begin
    FWatches.Remove(Sid);
    DropQueue(Sid);
    Exit;
  end;
  if Locate(AFile, List, 0, 0, P) then List := RemovePart(List, FM, P);
  if Length(List) = 0 then
  begin
    FWatches.Remove(Sid);
    DropQueue(Sid);
  end
  else
    FWatches.AddOrSetValue(Sid, List);
end;

procedure TEngine.DropQueue(Sid: LongInt);
var
  Q: TChangeQueue;
begin
  if FQueues.TryGetValue(Sid, Q) then
  begin
    FQueues.Remove(Sid);
    Q.Free;
  end;
end;

{ The changes waiting for sid (FM between them; each file VM id VM W|D), now taken. }
function TEngine.TakeChanges(Sid: LongInt): string;
var
  Q: TChangeQueue;
begin
  Result := '';
  if FQueues.TryGetValue(Sid, Q) then
  begin
    Result := Copy(Q.Buf, 1, Q.Len);
    DropQueue(Sid);
  end;
end;

{ Each watcher's queue is a buffer appended to in place (TChangeQueue), so a write costs the
  length of its change per watcher, not the length of the queue. }
procedure TEngine.Notify(Sid: LongInt; const AFile, Id, Op: string);
const
  OVERFLOW_NOTE = '*' + VM + '*' + VM + 'OVERFLOW';
var
  Pair: specialize TPair<LongInt, string>;
  P, N, L: LongInt;
  NewLen, Cap: SizeInt;
  Q: TChangeQueue;
  D: PChar;
begin
  if FWatches.Count = 0 then Exit;
  for Pair in FWatches do
  begin
    if Pair.Key = Sid then Continue;             { a session is not told of its own writes }
    if (not Locate('*', Pair.Value, 0, 0, P)) and (not Locate(AFile, Pair.Value, 0, 0, P)) then Continue;
    if not FQueues.TryGetValue(Pair.Key, Q) then
    begin
      Q := TChangeQueue.Create;
      FQueues.Add(Pair.Key, Q);
    end;
    if Q.Over then Continue;                     { overflowed: the watcher must look at everything }
    N := Length(AFile) + Length(Id) + Length(Op) + 2;
    if Q.Len > 0 then NewLen := Q.Len + 1 + N else NewLen := N;
    if NewLen > QUEUE_MAX then
    begin
      Q.Buf := OVERFLOW_NOTE;
      Q.Len := Length(Q.Buf);
      Q.Over := True;
      Continue;
    end;
    if NewLen > Length(Q.Buf) then
    begin
      Cap := Length(Q.Buf) * 2;
      if Cap < 256 then Cap := 256;
      if Cap < NewLen then Cap := NewLen;
      SetLength(Q.Buf, Cap);
    end;
    D := PChar(Q.Buf);                           { the buffer is the queue's alone (never shared) }
    L := Q.Len;
    if L > 0 then
    begin
      D[L] := FM;
      Inc(L);
    end;
    if Length(AFile) > 0 then Move(PChar(AFile)^, D[L], Length(AFile));
    Inc(L, Length(AFile));
    D[L] := VM;
    Inc(L);
    if Length(Id) > 0 then Move(PChar(Id)^, D[L], Length(Id));
    Inc(L, Length(Id));
    D[L] := VM;
    Inc(L);
    if Length(Op) > 0 then Move(PChar(Op)^, D[L], Length(Op));
    Inc(L, Length(Op));
    Q.Len := L;
  end;
end;

{ ---------------------------------------------------------------- statistics and sessions }

{ 1 version  2 sessions  3 commands run  4 records locked  5 records share-locked  6 files
  locked  7 open transactions  8 watching sessions  9 seconds up  10 open files (VM between)
  11 their records  12 their bytes on disk  13 their live bytes  14 audit entries lost }
function TEngine.Stats(var Result_: string): LongInt;
var
  Nm, Recs, Bytes, Live, Sep: string;
  Names: TStringArray;
  I: LongInt;
  Fsp: TFileState;
  K: string;
begin
  if not FIsOpen then Exit(Fail(MV_NOT_OPEN, 'database not open'));
  Nm := '';
  Recs := '';
  Bytes := '';
  Live := '';
  Names := nil;
  SetLength(Names, FFiles.Count);
  I := 0;
  for K in FFiles.Keys do
  begin
    Names[I] := K;
    Inc(I);
  end;
  SortIdArray(Names, Length(Names));
  for I := 0 to High(Names) do
    if FFiles.TryGetValue(Names[I], Fsp) then
    begin
      if Length(Nm) > 0 then Sep := VM else Sep := '';
      Nm := Nm + Sep + Names[I];
      Recs := Recs + Sep + IStr(Fsp.Store.Count);
      Bytes := Bytes + Sep + IStr(Fsp.Store.SizeOnDisk);
      Live := Live + Sep + IStr(Fsp.Store.LiveSize);
    end;
  Result_ := VERSION + FM + IStr(Sessions) + FM + IStr(Commands) + FM + IStr(FLocks.Count) + FM +
             IStr(FShared.Count) + FM + IStr(FFileLocks.Count) + FM + IStr(FTxns.Count) + FM +
             IStr(FWatches.Count) + FM + IStr(Trunc(NowTimer - Started)) + FM + Nm + FM + Recs + FM +
             Bytes + FM + Live + FM + IStr(FAuditLost);
  Result := MV_OK;
end;

{ A session is over: its locks, transaction and watches go with it. }
procedure TEngine.EndSession(Sid: LongInt);
begin
  UnlockAll(Sid);
  if TxnOf(Sid) <> nil then RollbackTxn(Sid);
  Unwatch(Sid, '');
  FWho.Remove(Sid);
  if Sessions > 0 then Dec(Sessions);
end;

procedure TEngine.SetWho(Sid: LongInt; const Who: string);
begin
  FWho.AddOrSetValue(Sid, Who);
end;

function TEngine.SetHooks(const AFile: string; Before: TMvBeforeWrite; After: TMvAfterWrite): LongInt;
begin
  Result := THookSet(FHooks).Set_(AFile, Before, After);
end;

function TEngine.ClearHooks(const AFile: string): LongInt;
begin
  Result := THookSet(FHooks).Remove(AFile);
end;

initialization
  ProcessHooks := THookSet.Create;
finalization
  ProcessHooks.Free;
end.
