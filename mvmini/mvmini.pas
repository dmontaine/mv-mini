{ MvMini -- a Free Pascal / Lazarus client for mvmini-server.

    uses MvMini;
    var
      Db: TMvDatabase;
      Rec: string;
    begin
      Db := TMvDatabase.Create;
      if Db.ConnectTo('127.0.0.1:7171', GetEnvironmentVariable('MVMINI_TOKEN')) <> MV_OK then
        Halt(1);
      Db.CreateFile('CUSTOMERS');
      Db.Write('CUSTOMERS', '1', 'Ann Lee' + FM + 'Paris');
      if Db.Read('CUSTOMERS', '1', Rec) = MV_OK then WriteLn(Extract(Rec, 2));   // Paris
      Db.Free;
    end.

  TMvDatabase is a database: every call returns a status (MV_OK, MV_NOT_FOUND ...; LastError
  says what went wrong); the clients in other languages have the same calls, named in their
  own styles.  This class talks to mvmini-server: WHERE is "HOST:PORT", "tls:HOST:PORT" or
  "unix:/PATH".  The embedded database -- a folder opened in the program's own process, with
  no server -- is TMvEmbeddedDb (unit MvEmbedded): this class with Open added.  OpenWhere
  there takes either kind of WHERE, a folder or a server.

  The record functions are here too: Extract, Replace,
  MvInsert (Insert is Pascal's own), Remove, Locate, DCount, OConv / IConv and the other
  conversions, CSV and JSON, TMvRecord, TSelectList, SortIds, FilterIds and the dictionary
  tools.  Strings are bytes (UTF-8): Length counts bytes, CharCount counts characters.

  A TMvDatabase is for one thread at a time; give each thread its own connection (and put
  cthreads first in the program's uses on Unix).  The rest of the unit is safe from any
  thread: loading OpenSSL and looking up host names are done under a lock.  The unit
  ignores SIGPIPE (in a program, not in a library), so a connection the server closed is an
  error (MV_NETWORK), not the end of the program. }
unit MvMini;

{$mode objfpc}{$H+}
{$modeswitch advancedrecords}

interface

uses SysUtils, MvTls;

const
  MVMINI_VERSION = '0.3.2';      { the MV Mini release: the one place it is set }
  CLIENT_VERSION = MVMINI_VERSION;
  PROTOCOL = 2;                  { the wire protocol it speaks }
  MIN_PROTOCOL = 1;              { the oldest server protocol it works with }
  MAX_FRAME = 300 * 1024 * 1024;

  IM  = #28;     { item mark: separates records in a list }
  FM  = #29;     { field mark }
  VM  = #30;     { value mark }
  SVM = #31;     { subvalue mark }
  TM  = #26;     { text mark }

  MV_OK = 0;               MV_NOT_FOUND = 1;        MV_LOCKED = 2;
  MV_NOT_LOCKED = 3;       MV_NO_FILE = 4;          MV_FILE_EXISTS = 5;
  MV_BAD_NAME = 6;         MV_BAD_UTF8 = 7;         MV_NO_INDEX = 8;
  MV_INDEX_EXISTS = 9;     MV_NOT_OPEN = 10;        MV_ALREADY_OPEN = 11;
  MV_IN_USE = 12;          MV_IO = 13;              MV_CORRUPT = 14;
  MV_PROTOCOL = 15;        MV_NETWORK = 16;         MV_DENIED = 17;
  MV_BAD_ARGUMENT = 18;    MV_BAD_CONVERSION = 19;  MV_NO_EXTENSION = 20;
  MV_EXTENSION_FAILED = 21; MV_CHANGED = 22;        MV_TOO_LARGE = 23;
  MV_FULL = 24;            MV_NO_TRANSACTION = 25;  MV_IN_TRANSACTION = 26;
  MV_REFUSED = 27;         MV_VERSION = 28;
  MV_USER = 1000;          { an extension's own statuses start here }

  MV_SYNC_DEFAULT = 0;  MV_SYNC_ON = 1;  MV_SYNC_OFF = 2;

  { the command numbers of the wire protocol (MvProto dispatches them) }
  CMD_HELLO = 1;       CMD_CREATEFILE = 2;  CMD_DELETEFILE = 3;   CMD_LISTFILES = 4;
  CMD_COMPACT = 5;     CMD_READ = 6;        CMD_READU = 7;        CMD_WRITE = 8;
  CMD_WRITEU = 9;      CMD_DELETE = 10;     CMD_EXISTS = 11;      CMD_READV = 12;
  CMD_WRITEV = 13;     CMD_SELECT = 14;     CMD_COUNT = 15;       CMD_NEXTID = 16;
  CMD_LOCK = 17;       CMD_UNLOCK = 18;     CMD_UNLOCKALL = 19;   CMD_CREATEINDEX = 20;
  CMD_DELETEINDEX = 21; CMD_LISTINDEXES = 22; CMD_FIND = 23;      CMD_DEFINEFIELD = 24;
  CMD_REMOVEFIELD = 25; CMD_GETFIELD = 26;  CMD_LISTFIELDS = 27;  CMD_CALL = 28;
  CMD_LISTEXT = 29;    CMD_PING = 30;       CMD_READMANY = 31;    CMD_WRITEMANY = 32;
  CMD_READSTAMP = 33;  CMD_WRITEIF = 34;    CMD_SELECTPAGE = 35;  CMD_FINDRANGE = 36;
  CMD_FINDPREFIX = 37; CMD_BEGIN = 38;      CMD_COMMIT = 39;      CMD_ROLLBACK = 40;
  CMD_INTXN = 41;      CMD_LOCKSHARED = 42; CMD_LOCKFILE = 43;    CMD_UNLOCKFILE = 44;
  CMD_WATCH = 45;      CMD_UNWATCH = 46;    CMD_WAITCHANGE = 47;  CMD_STATS = 48;
  CMD_SETFILESYNC = 49; CMD_SETLIMITS = 50; CMD_FILEINFO = 51;    CMD_NEXTSEQ = 52;
  CMD_SETSEQ = 53;     CMD_GETDICT = 54;    CMD_BACKUP = 55;      CMD_SETAUDIT = 56;
  CMD_GETAUDIT = 57;   CMD_FINDCOUNT = 58;

type
  TStringArray = SysUtils.TStringArray;

{ ------------------------------------------------------------------ statuses }

{ A status number in words ("not found"). }
function StatusText(St: LongInt): string;
{ Its MV_ name ("MV_NOT_FOUND"), or '' for an extension's own. }
function StatusName(St: LongInt): string;

{ ------------------------------------------------------------------ dynamic arrays
  F, V and S count from 1.  V = 0 means the whole field, S = 0 the whole value.  In Replace
  and MvInsert, -1 at the deepest level given means "append a new one at the end". }

function Part(const S, Mark: string; N: LongInt): string;
function DCount(const Text, Mark: string): LongInt;
function ReplacePart(const S, Mark: string; N: LongInt; const NewPart: string): string;
function InsertPart(const S, Mark: string; N: LongInt; const NewPart: string): string;
function RemovePart(const S, Mark: string; N: LongInt): string;
function Extract(const Rec: string; F: LongInt; V: LongInt = 0; S: LongInt = 0): string;
function Replace(const Rec: string; F, V, S: LongInt; const Text: string): string;
function MvInsert(const Rec: string; F, V, S: LongInt; const Text: string): string;
function Remove(const Rec: string; F: LongInt; V: LongInt = 0; S: LongInt = 0): string;
{ Finds Needle among the fields (F = 0), the values of field F (V = 0), or the subvalues of
  value V of field F.  True with Pos its place; False with Pos where a new one would go. }
function Locate(const Needle, Rec: string; F, V: LongInt; out Pos_: LongInt): Boolean;
{ Parts joined by a mark (FM by default): Join(['Ann', 'Paris']). }
function Join(const Parts: array of string; const Mark: string = FM): string;
{ The parts of S split on a mark (none for ''). }
function SplitMarks(const S: string; const Mark: string = FM): TStringArray;

function IsValidUtf8(const S: string): Boolean;
function IsValidId(const Id: string): Boolean;
function IsValidName(const Nm: string): Boolean;
{ The marks made visible: FM ^, VM ], SVM \, IM _, and TM as an opening brace }
function ShowMarks(const Text: string): string;
function CharCount(const Text: string): LongInt;
{ UTF-8 text cut or padded with spaces to exactly Cols characters. }
function PadText(const Text: string; Cols: LongInt): string;
{ One line of a table: Cells (FM between) each padded or cut to its width, by characters.
  Widths: commas between; a negative width aligns to the right. }
function Columns(const Cells, Widths: string; const Gap: string = ' '): string;

{ Associated fields: value N of each field in FieldList ("6,7") belongs together. }
function AssocCount(const Rec, FieldList: string): LongInt;
procedure AssocAppend(var Rec: string; const FieldList, Values: string);
function AssocGet(const Rec, FieldList: string; N: LongInt): string;
procedure AssocSet(var Rec: string; const FieldList: string; N: LongInt; const Values: string);
procedure AssocRemove(var Rec: string; const FieldList: string; N: LongInt);
function AssocFind(const Rec: string; KeyField: LongInt; const Value: string): LongInt;

{ ------------------------------------------------------------------ conversions
  D D4/ D4/E D2/ D4- DISO, MT MTS, MDn MDn, MDn,$ (MRn), MCU MCL MCT, Ln Rn, Gsdn, Tn Ts,n, MX
  -- see the book, chapter 9.  MV_OK, or MV_BAD_CONVERSION with the result ''. }

function OConv(const Internal, Code: string; out External: string): LongInt;
function IConv(const External, Code: string; out Internal: string): LongInt;
function IsValidConversion(const Code: string): Boolean;
{ Today as an internal date (days since 31 Dec 1967), and the time as seconds since midnight. }
function Today: LongInt;
function TimeNow: LongInt;

{ ------------------------------------------------------------------ CSV and JSON }

{ CSV text as rows; each row holds its cells with IM between.  False on an unclosed quote. }
function ParseCsv(const Text: string; out Rows: TStringArray): Boolean;
function CsvCell(const S: string): string;
function CsvLine(const Cells: string): string;             { cells: FM between }
function JsonString(const S: string): string;
function JsonField(const F: string): string;
{ A record as a JSON object; Names: FM between, one per field ('' uses the number). }
function RecordToJson(const Id, Rec: string; const Names: string = ''): string;

{ ------------------------------------------------------------------ the client }

type
  TMvDatabase = class
  private
    FSock: LongInt;
    FTls: TMvTls;
    FUseTls: Boolean;
    FCaFile, FTlsName: string;
    FHost, FToken: string;
    FPort, FTimeout: LongInt;
    FServerVersion: string;
    FRes: TStringArray;          { the results of the last command }
    FLastMsg: string;
    FLastSt: LongInt;
    FCacheDict: Boolean;
    FDictFiles, FDictData: TStringArray;
    function Exec(const Args: array of string): LongInt;
    function Run(Cmd: LongInt; const Args: array of string): LongInt;
    function First: string;
    function SendAll(P: PByte; N: LongInt): Boolean;
    function RecvAll(P: PByte; N: LongInt): Boolean;
    procedure DropConnection;
    function DictInfo(const AFile, FieldName: string; out FieldNum: LongInt; out OConvCode, IConvCode: string): LongInt;
    procedure Forget(const AFile: string);
  protected
    { Sets LastStatus and LastError (Msg, or St's StatusText when Msg is ''); returns St. }
    function Note(St: LongInt; const Msg: string): LongInt;
    { The extension point for a database that runs commands without a socket (mvmini-server's
      TSessionDb, bound to a session of the engine it serves).  Exec calls it first with the
      command (its number, then its arguments); True means it ran the command, with its
      status in St, its message in Msg and its results in Results.  This class's own answers
      False: the command goes to the connection.  A subclass that answers True also overrides
      IsOpen (and Close, IsRemote) to match. }
    function LocalExec(const Args: array of string; var Results: TStringArray; var Msg: string;
                       var St: LongInt): Boolean; virtual;
  public
    constructor Create;
    destructor Destroy; override;

    { connecting }
    function Connect(const Host: string; Port: LongInt = 7171; const Token: string = '';
                     TimeoutMs: LongInt = 5000): LongInt;
    function ConnectTo(const Where: string; const Token: string = ''; const CaFile: string = '';
                       TimeoutMs: LongInt = 5000): LongInt;
    { Where, else $MVMINI_WHERE, else 127.0.0.1:7171; the token from $MVMINI_TOKEN
      (on Windows, else the one saved for it: MvSaved); extra TLS roots from $MVMINI_TLS_CA --
      as the MV Mini tools connect. }
    function ConnectEnv(const Where: string = ''): LongInt;
    function UseTls(const CaFile: string = ''; const ServerName: string = ''): LongInt;
    function Reconnect: LongInt;
    function Ping: LongInt;
    procedure Close; virtual;
    function IsOpen: Boolean; virtual;
    function IsRemote: Boolean; virtual;
    function ServerVersion: string; virtual;     { the server's MVMINI_VERSION (embedded: this library's) }
    function LastError: string;
    function LastStatus: LongInt;

    { files }
    function CreateFile(const AFile: string): LongInt;
    function DeleteFile(const AFile: string): LongInt;
    function ListFiles(out Names: string): LongInt;
    function Compact(const AFile: string): LongInt;
    function SetFileSync(const AFile: string; Mode: LongInt): LongInt;
    function SetLimits(const AFile: string; MaxBytes, MaxRecords: LongInt): LongInt;
    function FileInfo(const AFile: string; out Info: string): LongInt;

    { records }
    function Read(const AFile, Id: string; out Rec: string): LongInt;
    function ReadU(const AFile, Id: string; out Rec: string; WaitMs: LongInt = 0): LongInt;
    function Write(const AFile, Id, Rec: string): LongInt;
    function WriteU(const AFile, Id, Rec: string): LongInt;
    function DeleteRecord(const AFile, Id: string): LongInt;
    function Exists(const AFile, Id: string): LongInt;
    function ReadV(const AFile, Id: string; FieldNum: LongInt; out Value: string): LongInt;
    function WriteV(const AFile, Id: string; FieldNum: LongInt; const Value: string): LongInt;
    function ReadArray(const AFile, Id: string; out Fields: TStringArray): LongInt;
    function WriteArray(const AFile, Id: string; const Fields: array of string): LongInt;
    { Ids: FM between.  Recs: one per id, '' for a missing one; Missing: those ids, FM between. }
    function ReadMany(const AFile, Ids: string; out Recs: TStringArray; out Missing: string): LongInt;
    function WriteMany(const AFile, Ids: string; const Recs: array of string): LongInt;
    function ReadStamp(const AFile, Id: string; out Rec, Stamp: string): LongInt;
    function WriteIf(const AFile, Id, Rec, Stamp: string): LongInt;
    function SelectAll(const AFile: string; out Ids: string): LongInt;
    function SelectPage(const AFile, After: string; N: LongInt; out Ids: string): LongInt;
    function Count(const AFile: string; out N: LongInt): LongInt;
    function NextId(const AFile: string; out Id: string): LongInt;
    function NextSeq(const SeqName: string; out Value: string): LongInt;
    function SetSeq(const SeqName, Value: string): LongInt;

    { transactions }
    function BeginTransaction: LongInt;
    function Commit: LongInt;
    function Rollback: LongInt;
    function InTransaction: Boolean;

    { locks }
    function Lock(const AFile, Id: string; WaitMs: LongInt = 0): LongInt;
    function LockShared(const AFile, Id: string; WaitMs: LongInt = 0): LongInt;
    function Unlock(const AFile, Id: string): LongInt;
    function LockFile(const AFile: string; WaitMs: LongInt = 0): LongInt;
    function UnlockFile(const AFile: string): LongInt;
    function UnlockAll: LongInt;

    { indexes }
    function CreateIndex(const AFile: string; FieldNum: LongInt; const Conv: string = ''): LongInt;
    function DeleteIndex(const AFile: string; FieldNum: LongInt): LongInt;
    function ListIndexes(const AFile: string; out Fields: string): LongInt;
    function IndexConversion(const AFile: string; FieldNum: LongInt; out Conv: string): LongInt;
    function Find(const AFile: string; FieldNum: LongInt; const Value: string; out Ids: string): LongInt;
    function FindRange(const AFile: string; FieldNum: LongInt; const Lo, Hi: string; out Ids: string): LongInt;
    function FindPrefix(const AFile: string; FieldNum: LongInt; const Prefix: string; out Ids: string): LongInt;
    { how many records Find, FindRange and FindPrefix would list, without listing them (0: none) }
    function CountFind(const AFile: string; FieldNum: LongInt; const Value: string; out N: LongInt): LongInt;
    function CountRange(const AFile: string; FieldNum: LongInt; const Lo, Hi: string; out N: LongInt): LongInt;
    function CountPrefix(const AFile: string; FieldNum: LongInt; const Prefix: string; out N: LongInt): LongInt;

    { the dictionary }
    function DefineField(const AFile, FieldName: string; FieldNum: LongInt; const OConvCode: string = '';
                         const IConvCode: string = ''; const Description: string = ''): LongInt;
    function RemoveField(const AFile, FieldName: string): LongInt;
    function ListFields(const AFile: string; out Names: string): LongInt;
    function GetField(const AFile, FieldName: string; out FieldNum: LongInt;
                      out OConvCode, IConvCode, Description: string): LongInt;
    function GetDictionary(const AFile: string; out Names, Fields, OConvs, IConvs, Descriptions: string): LongInt;
    function FieldNo(const AFile, FieldName: string): LongInt;
    function ReadNamed(const AFile, Id, FieldName: string; out Value: string; Convert: Boolean = True): LongInt;
    function WriteNamed(const AFile, Id, FieldName, Value: string; Convert: Boolean = True): LongInt;
    function FindNamed(const AFile, FieldName, Value: string; out Ids: string; Convert: Boolean = True): LongInt;
    function RenameField(const AFile, OldName, NewName: string): LongInt;
    function SetFieldConversions(const AFile, FieldName, OConvCode, IConvCode: string): LongInt;
    function SetFieldDescription(const AFile, FieldName, Description: string): LongInt;
    function ClearDictionary(const AFile: string): LongInt;
    function CopyDictionary(const FromFile, ToFile: string; ReplaceAll: Boolean = False): LongInt;
    function ExportDictionary(const AFile: string; out Text: string): LongInt;
    function ImportDictionary(const AFile, Text: string; ReplaceAll: Boolean = False): LongInt;
    function FieldNames(const AFile: string; FieldNum: LongInt; out Names: string): LongInt;
    function CheckRecord(const AFile, Rec: string; out Problems: string): LongInt;
    procedure CacheDictionary(Yes: Boolean);

    { changes, extensions, operations }
    function Watch(const AFile: string = ''): LongInt;
    function Unwatch(const AFile: string = ''): LongInt;
    function WaitChange(WaitMs: LongInt; out Changes: string): LongInt;
    function Stats(out Info: string): LongInt;
    function Backup(const Folder: string): LongInt;
    function SetAudit(const AFile: string): LongInt;
    function GetAudit(out AFile: string): LongInt;
    function CallExtension(const Command, Args: string; out Result_: string): LongInt;
    function ListExtensions(out Names: string): LongInt;
  end;

{ ------------------------------------------------------------------ client-side helpers }

type
  { A record held as a dynamic array, with named operations. }
  TMvRecord = record
    Text: string;
    function F(FieldNum: LongInt): string;
    function V(FieldNum, ValueNum: LongInt): string;
    function SV(FieldNum, ValueNum, SubNum: LongInt): string;
    procedure SetF(FieldNum: LongInt; const Value: string);
    procedure SetV(FieldNum, ValueNum: LongInt; const Value: string);
    procedure SetSV(FieldNum, ValueNum, SubNum: LongInt; const Value: string);
    procedure Append(FieldNum: LongInt; const Value: string);
    procedure InsertV(FieldNum, ValueNum: LongInt; const Value: string);
    procedure RemoveF(FieldNum: LongInt);
    procedure RemoveV(FieldNum, ValueNum: LongInt);
    function Fields: LongInt;
    function Values(FieldNum: LongInt): LongInt;
    function Subvalues(FieldNum, ValueNum: LongInt): LongInt;
    function Find(FieldNum: LongInt; const Value: string): LongInt;
  end;

  { A list of ids to go through one at a time. }
  TSelectList = record
  private
    FItems: TStringArray;
    FAt: LongInt;
  public
    procedure Load(const Ids: string);
    function SelectAll(Db: TMvDatabase; const AFile: string): LongInt;
    function ReadNext(out Id: string): Boolean;
    procedure Reset;
    function Count: LongInt;
    function ToList: string;
  end;

  { A filter's test: True keeps the record. }
  TMvFilter = function(const Id, Rec: string; Ctx: Pointer): Boolean;

function MvRecord(const Rec: string = ''): TMvRecord;
{ Sorts Ids (FM between) by the first value of a field of their records, as text or numbers. }
function SortIds(Db: TMvDatabase; const AFile: string; var Ids: string; FieldNum: LongInt;
                 Numeric: Boolean = False; Descending: Boolean = False): LongInt;
{ Keeps the ids whose records Keep accepts, in their order; reads 500 records a round trip. }
function FilterIds(Db: TMvDatabase; const AFile: string; var Ids: string; Keep: TMvFilter;
                   Ctx: Pointer = nil): LongInt;

{ For the wire: a list of strings packed as length-prefixed parts, and back. }
function PackList(const Items: array of string): string;
function UnpackList(const S: string; out Items: TStringArray): Boolean;

implementation

{$IFDEF UNIX}
uses BaseUnix, Unix, UnixType, Sockets, NetDB, MvSaved;
{$ELSE}
uses Windows, WinSock2, Sockets, ctypes, MvSaved;
{$ENDIF}

{ ------------------------------------------------------------------ small helpers }

function UpperAscii(const S: string): string;
begin
  Result := UpperCase(S);      { SysUtils' UpperCase changes a-z only: other bytes stay }
end;

function LowerAscii(const S: string): string;
begin
  Result := LowerCase(S);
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

function RTrimSpaces(const S: string): string;
var
  B: LongInt;
begin
  B := Length(S);
  while (B > 0) and (S[B] = ' ') do Dec(B);
  Result := Copy(S, 1, B);
end;

function LTrimSpaces(const S: string): string;
var
  A: LongInt;
begin
  A := 1;
  while (A <= Length(S)) and (S[A] = ' ') do Inc(A);
  Result := Copy(S, A, MaxInt);
end;

{ the number at the start of S: spaces, a sign, digits; 0 if none }
function ValInt(const S: string): LongInt;
var
  I: LongInt;
  Neg: Boolean;
  N: Int64;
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
    N := (N * 10 + Ord(S[I]) - 48) and $FFFFFFFF;
    Inc(I);
  end;
  if Neg then N := -N;
  Result := LongInt(N);
end;

function Str_(N: Int64): string; inline;
begin
  Result := IntToStr(N);
end;

function StatusText(St: LongInt): string;
const
  T: array[0..28] of string = ('ok', 'not found', 'locked by another session',
    'not locked by this session', 'no such file', 'file already exists', 'name not allowed',
    'not valid UTF-8', 'no index on that field', 'index already exists', 'database not open',
    'database already open', 'database in use by another program', 'input/output error',
    'data file damaged', 'protocol error', 'network error', 'access denied', 'bad argument',
    'bad conversion', 'no such extension command', 'extension command failed',
    'record changed since it was read', 'too large', 'file full', 'no transaction',
    'in a transaction', 'refused by a hook', 'version mismatch');
begin
  if (St >= 0) and (St <= High(T)) then Exit(T[St]);
  if St >= MV_USER then Exit('extension status ' + Str_(St));
  Result := 'unknown status ' + Str_(St);
end;

function StatusName(St: LongInt): string;
const
  N: array[0..28] of string = ('MV_OK', 'MV_NOT_FOUND', 'MV_LOCKED', 'MV_NOT_LOCKED',
    'MV_NO_FILE', 'MV_FILE_EXISTS', 'MV_BAD_NAME', 'MV_BAD_UTF8', 'MV_NO_INDEX',
    'MV_INDEX_EXISTS', 'MV_NOT_OPEN', 'MV_ALREADY_OPEN', 'MV_IN_USE', 'MV_IO', 'MV_CORRUPT',
    'MV_PROTOCOL', 'MV_NETWORK', 'MV_DENIED', 'MV_BAD_ARGUMENT', 'MV_BAD_CONVERSION',
    'MV_NO_EXTENSION', 'MV_EXTENSION_FAILED', 'MV_CHANGED', 'MV_TOO_LARGE', 'MV_FULL',
    'MV_NO_TRANSACTION', 'MV_IN_TRANSACTION', 'MV_REFUSED', 'MV_VERSION');
begin
  if (St >= 0) and (St <= High(N)) then Result := N[St] else Result := '';
end;

{ ------------------------------------------------------------------ dynamic arrays }

{ Part N (from 1) of S split on the one-byte Mark.  True: St (from 1) and Ln are its place and
  length.  False: S has fewer parts, and Cnt says how many. }
function FindPart(const S, Mark: string; N: LongInt; out St, Ln, Cnt: LongInt): Boolean;
var
  P, I, Q: LongInt;
begin
  St := 0; Ln := 0; Cnt := 0;
  P := 1;
  I := 1;
  repeat
    Q := Pos(Mark, S, P);
    if I = N then
    begin
      St := P;
      if Q = 0 then Ln := Length(S) - P + 1 else Ln := Q - P;
      Exit(True);
    end;
    if Q = 0 then
    begin
      Cnt := I;
      Exit(False);
    end;
    P := Q + 1;
    Inc(I);
  until False;
end;

function Part(const S, Mark: string; N: LongInt): string;
var
  St, Ln, Cnt: LongInt;
begin
  Result := '';
  if N < 1 then Exit;
  if FindPart(S, Mark, N, St, Ln, Cnt) then Result := Copy(S, St, Ln);
end;

function DCount(const Text, Mark: string): LongInt;
var
  P: LongInt;
begin
  if Text = '' then Exit(0);
  Result := 1;
  P := Pos(Mark, Text);
  while P > 0 do
  begin
    Inc(Result);
    P := Pos(Mark, Text, P + 1);
  end;
end;

function ReplacePart(const S, Mark: string; N: LongInt; const NewPart: string): string;
var
  St, Ln, Cnt: LongInt;
begin
  if N = -1 then
  begin
    if S = '' then Exit(NewPart);
    Exit(S + Mark + NewPart);
  end;
  if N < 1 then Exit(S);
  if FindPart(S, Mark, N, St, Ln, Cnt) then
    Exit(Copy(S, 1, St - 1) + NewPart + Copy(S, St + Ln, MaxInt));
  Result := S + StringOfChar(Mark[1], N - Cnt) + NewPart;
end;

function InsertPart(const S, Mark: string; N: LongInt; const NewPart: string): string;
var
  St, Ln, Cnt: LongInt;
begin
  if N = -1 then Exit(ReplacePart(S, Mark, -1, NewPart));
  if N < 1 then Exit(S);
  if S = '' then Exit(ReplacePart(S, Mark, N, NewPart));
  if FindPart(S, Mark, N, St, Ln, Cnt) then
    Exit(Copy(S, 1, St - 1) + NewPart + Mark + Copy(S, St, MaxInt));
  Result := S + StringOfChar(Mark[1], N - Cnt) + NewPart;
end;

function RemovePart(const S, Mark: string; N: LongInt): string;
var
  St, Ln, Cnt: LongInt;
begin
  if N < 1 then Exit(S);
  if not FindPart(S, Mark, N, St, Ln, Cnt) then Exit(S);
  if St + Ln > Length(S) then
  begin
    if St = 1 then Exit('');
    Exit(Copy(S, 1, St - 2));
  end;
  Result := Copy(S, 1, St - 1) + Copy(S, St + Ln + 1, MaxInt);
end;

function Extract(const Rec: string; F: LongInt; V: LongInt; S: LongInt): string;
var
  Fld, Vl: string;
begin
  if F < 1 then Exit(Rec);
  Fld := Part(Rec, FM, F);
  if V < 1 then Exit(Fld);
  Vl := Part(Fld, VM, V);
  if S < 1 then Exit(Vl);
  Result := Part(Vl, SVM, S);
end;

function Replace(const Rec: string; F, V, S: LongInt; const Text: string): string;
var
  Fld, NewFld: string;
begin
  if F = 0 then Exit(Text);
  if V = 0 then Exit(ReplacePart(Rec, FM, F, Text));
  Fld := Part(Rec, FM, F);
  if S = 0 then
    NewFld := ReplacePart(Fld, VM, V, Text)
  else
    NewFld := ReplacePart(Fld, VM, V, ReplacePart(Part(Fld, VM, V), SVM, S, Text));
  Result := ReplacePart(Rec, FM, F, NewFld);
end;

function MvInsert(const Rec: string; F, V, S: LongInt; const Text: string): string;
var
  Fld, NewFld: string;
begin
  if F = 0 then Exit(Rec);
  if V = 0 then Exit(InsertPart(Rec, FM, F, Text));
  Fld := Part(Rec, FM, F);
  if S = 0 then
    NewFld := InsertPart(Fld, VM, V, Text)
  else
    NewFld := ReplacePart(Fld, VM, V, InsertPart(Part(Fld, VM, V), SVM, S, Text));
  Result := ReplacePart(Rec, FM, F, NewFld);
end;

function Remove(const Rec: string; F: LongInt; V: LongInt; S: LongInt): string;
var
  St, Ln, Cnt: LongInt;
  Fld, NewFld: string;
begin
  if F < 1 then Exit(Rec);
  if V < 1 then Exit(RemovePart(Rec, FM, F));
  if not FindPart(Rec, FM, F, St, Ln, Cnt) then Exit(Rec);
  Fld := Copy(Rec, St, Ln);
  if S < 1 then
    NewFld := RemovePart(Fld, VM, V)
  else
  begin
    if not FindPart(Fld, VM, V, St, Ln, Cnt) then Exit(Rec);
    NewFld := ReplacePart(Fld, VM, V, RemovePart(Part(Fld, VM, V), SVM, S));
  end;
  Result := ReplacePart(Rec, FM, F, NewFld);
end;

function Locate(const Needle, Rec: string; F, V: LongInt; out Pos_: LongInt): Boolean;
var
  Area, D: string;
  N, I: LongInt;
begin
  if F < 1 then
  begin
    Area := Rec; D := FM;
  end
  else if V < 1 then
  begin
    Area := Part(Rec, FM, F); D := VM;
  end
  else
  begin
    Area := Extract(Rec, F, V); D := SVM;
  end;
  N := DCount(Area, D);
  for I := 1 to N do
    if Part(Area, D, I) = Needle then
    begin
      Pos_ := I;
      Exit(True);
    end;
  Pos_ := N + 1;
  Result := False;
end;

function Join(const Parts: array of string; const Mark: string): string;
var
  I: LongInt;
begin
  Result := '';
  for I := 0 to High(Parts) do
  begin
    if I > 0 then Result := Result + Mark;
    Result := Result + Parts[I];
  end;
end;

function SplitMarks(const S: string; const Mark: string): TStringArray;
var
  N, I, P, Q: LongInt;
begin
  Result := nil;
  N := DCount(S, Mark);
  SetLength(Result, N);
  P := 1;
  for I := 0 to N - 1 do
  begin
    Q := Pos(Mark, S, P);
    if Q = 0 then Q := Length(S) + 1;
    Result[I] := Copy(S, P, Q - P);
    P := Q + 1;
  end;
end;

function IsValidUtf8(const S: string): Boolean;
var
  N, I, Need, K: LongInt;
  C, Cp, MinCp, CC: LongWord;
begin
  N := Length(S);
  I := 1;
  while I <= N do
  begin
    C := Ord(S[I]);
    if C < $80 then
      Inc(I)
    else
    begin
      if (C and $E0) = $C0 then
      begin
        Need := 1; Cp := C and $1F; MinCp := $80;
      end
      else if (C and $F0) = $E0 then
      begin
        Need := 2; Cp := C and $0F; MinCp := $800;
      end
      else if (C and $F8) = $F0 then
      begin
        Need := 3; Cp := C and $07; MinCp := $10000;
      end
      else
        Exit(False);
      if I + Need > N then Exit(False);
      for K := 1 to Need do
      begin
        CC := Ord(S[I + K]);
        if (CC and $C0) <> $80 then Exit(False);
        Cp := (Cp shl 6) or (CC and $3F);
      end;
      if (Cp < MinCp) or (Cp > $10FFFF) or ((Cp >= $D800) and (Cp <= $DFFF)) then Exit(False);
      Inc(I, Need + 1);
    end;
  end;
  Result := True;
end;

function IsValidId(const Id: string): Boolean;
var
  I: LongInt;
begin
  if (Length(Id) = 0) or (Length(Id) > 255) then Exit(False);
  for I := 1 to Length(Id) do
    if (Ord(Id[I]) < 32) or (Ord(Id[I]) = 127) then Exit(False);
  Result := IsValidUtf8(Id);
end;

function IsValidName(const Nm: string): Boolean;
var
  I: LongInt;
  C: Char;
  Ok: Boolean;
begin
  if (Length(Nm) = 0) or (Length(Nm) > 64) then Exit(False);
  for I := 1 to Length(Nm) do
  begin
    C := Nm[I];
    Ok := C in ['A'..'Z', 'a'..'z'];
    if I > 1 then Ok := Ok or (C in ['0'..'9', '_', '.', '-']);
    if not Ok then Exit(False);
  end;
  Result := True;
end;

function ShowMarks(const Text: string): string;
var
  I: LongInt;
begin
  Result := Text;
  for I := 1 to Length(Result) do
    case Result[I] of
      #29: Result[I] := '^';
      #30: Result[I] := ']';
      #31: Result[I] := '\';
      #26: Result[I] := '{';
      #28: Result[I] := '_';
    end;
end;

function CharCount(const Text: string): LongInt;
var
  I: LongInt;
begin
  Result := 0;
  for I := 1 to Length(Text) do
    if (Ord(Text[I]) and $C0) <> $80 then Inc(Result);
end;

function PadText(const Text: string; Cols: LongInt): string;
var
  I, Chars: LongInt;
begin
  if Cols <= 0 then Exit('');
  Chars := 0;
  for I := 1 to Length(Text) do
    if (Ord(Text[I]) and $C0) <> $80 then
    begin
      if Chars = Cols then Exit(Copy(Text, 1, I - 1));
      Inc(Chars);
    end;
  Result := Text + StringOfChar(' ', Cols - Chars);
end;

function Columns(const Cells, Widths: string; const Gap: string): string;
var
  I, W, N: LongInt;
  C: string;
begin
  Result := '';
  for I := 1 to DCount(Widths, ',') do
  begin
    W := ValInt(Part(Widths, ',', I));
    C := Part(Cells, FM, I);
    if I > 1 then Result := Result + Gap;
    if W < 0 then
    begin
      C := RTrimSpaces(PadText(C, -W));
      N := CharCount(C);
      Result := Result + StringOfChar(' ', -W - N) + C;
    end
    else
      Result := Result + PadText(C, W);
  end;
end;

function AssocField(const FieldList: string; I: LongInt): LongInt;
begin
  Result := ValInt(Part(FieldList, ',', I));
end;

function AssocCount(const Rec, FieldList: string): LongInt;
var
  I, C: LongInt;
begin
  Result := 0;
  for I := 1 to DCount(FieldList, ',') do
  begin
    C := DCount(Extract(Rec, AssocField(FieldList, I)), VM);
    if C > Result then Result := C;
  end;
end;

procedure AssocAppend(var Rec: string; const FieldList, Values: string);
var
  At, I: LongInt;
begin
  At := AssocCount(Rec, FieldList) + 1;
  for I := 1 to DCount(FieldList, ',') do
    Rec := Replace(Rec, AssocField(FieldList, I), At, 0, Part(Values, FM, I));
end;

function AssocGet(const Rec, FieldList: string; N: LongInt): string;
var
  I: LongInt;
begin
  Result := '';
  for I := 1 to DCount(FieldList, ',') do
  begin
    if I > 1 then Result := Result + FM;
    Result := Result + Extract(Rec, AssocField(FieldList, I), N);
  end;
end;

procedure AssocSet(var Rec: string; const FieldList: string; N: LongInt; const Values: string);
var
  I: LongInt;
begin
  for I := 1 to DCount(FieldList, ',') do
    Rec := Replace(Rec, AssocField(FieldList, I), N, 0, Part(Values, FM, I));
end;

procedure AssocRemove(var Rec: string; const FieldList: string; N: LongInt);
var
  I, F: LongInt;
begin
  for I := 1 to DCount(FieldList, ',') do
  begin
    F := AssocField(FieldList, I);
    if N <= DCount(Extract(Rec, F), VM) then Rec := Remove(Rec, F, N);
  end;
end;

function AssocFind(const Rec: string; KeyField: LongInt; const Value: string): LongInt;
var
  P: LongInt;
begin
  if Locate(Value, Rec, KeyField, 0, P) then Result := P else Result := 0;
end;

{ ------------------------------------------------------------------ conversions }

function DaysFromCivil(Y, M, D: LongInt): LongInt;
var
  Era, Yoe, Mm, Doy, Doe: LongInt;
begin
  if M <= 2 then Dec(Y);
  if Y >= 0 then Era := Y div 400 else Era := (Y - 399) div 400;
  Yoe := Y - Era * 400;
  if M > 2 then Mm := M - 3 else Mm := M + 9;
  Doy := (153 * Mm + 2) div 5 + D - 1;
  Doe := Yoe * 365 + Yoe div 4 - Yoe div 100 + Doy;
  Result := Era * 146097 + Doe - 719468;
end;

procedure CivilFromDays(Z: LongInt; out Y, M, D: LongInt);
var
  Era, Doe, Yoe, Doy, Mp: LongInt;
begin
  Z := Z + 719468;
  if Z >= 0 then Era := Z div 146097 else Era := (Z - 146096) div 146097;
  Doe := Z - Era * 146097;
  Yoe := (Doe - Doe div 1460 + Doe div 36524 - Doe div 146096) div 365;
  Y := Yoe + Era * 400;
  Doy := Doe - (365 * Yoe + Yoe div 4 - Yoe div 100);
  Mp := (5 * Doy + 2) div 153;
  D := Doy - (153 * Mp + 2) div 5 + 1;
  if Mp < 10 then M := Mp + 3 else M := Mp - 9;
  if M <= 2 then Inc(Y);
end;

function PickEpoch: LongInt;
begin
  Result := DaysFromCivil(1967, 12, 31);
end;

function Pad2(N: LongInt): string;
begin
  Result := Copy('0' + Str_(N), Length('0' + Str_(N)) - 1, 2);
end;

function IsDigits(const S: string): Boolean;
var
  I: LongInt;
begin
  if S = '' then Exit(False);
  for I := 1 to Length(S) do
    if not (S[I] in ['0'..'9']) then Exit(False);
  Result := True;
end;

function Fits(const S: string; MaxLen: LongInt): Boolean;
begin
  Result := IsDigits(S) and (Length(S) <= MaxLen);
end;

function IsInteger(const S: string): Boolean;
begin
  if Copy(S, 1, 1) = '-' then Exit(IsDigits(Copy(S, 2, MaxInt)));
  Result := IsDigits(S);
end;

function MonthName(M: LongInt): string;
begin
  Result := Copy('JANFEBMARAPRMAYJUNJULAUGSEPOCTNOVDEC', (M - 1) * 3 + 1, 3);
end;

function ValidDate(Y, M, D: LongInt): Boolean;
var
  YY, MM, DD: LongInt;
begin
  if (Y < 1) or (Y > 9999) or (M < 1) or (M > 12) or (D < 1) then Exit(False);
  CivilFromDays(DaysFromCivil(Y, M, D), YY, MM, DD);
  Result := (YY = Y) and (MM = M) and (DD = D);
end;

function ConvOne(const S, Code: string; Outward: Boolean; out Res: string): Boolean;
var
  C, Hh, Mi, Ss, Hx, Pair, Cut, T, D, Cnt, A, B, Rest, Digits, Ip, Fp, G, Ip2, Fp2, Clean,
    Body, Sep, Ys, U, CC: string;
  StartWord, Secs, Dollar, Commas, Neg, Euro, Iso, Plain: Boolean;
  I, K, W, Skip, N, First_, Chars, StartB, EndB, Yd, Y, M, Dd, Mp, Ch: LongInt;
  Tm: Int64;
  Vv: Int64;
begin
  Res := '';
  if S = '' then Exit(True);
  C := UpperAscii(Code);

  if C = 'MCU' then begin Res := UpperAscii(S); Exit(True); end;
  if C = 'MCL' then begin Res := LowerAscii(S); Exit(True); end;
  if C = 'MCT' then
  begin
    Res := LowerAscii(S);
    StartWord := True;
    for I := 1 to Length(Res) do
    begin
      Ch := Ord(Res[I]);
      if StartWord and (Ch >= 97) and (Ch <= 122) then Res[I] := Chr(Ch - 32);
      StartWord := (Ch = 32) or (Ch = 45);
    end;
    Exit(True);
  end;

  if Copy(C, 1, 2) = 'MT' then
  begin
    Secs := C = 'MTS';
    if (C <> 'MT') and not Secs then Exit(False);
    if Outward then
    begin
      if not Fits(S, 18) then Exit(False);
      Tm := StrToInt64(S) mod 86400;
      Res := Pad2(Tm div 3600) + ':' + Pad2((Tm mod 3600) div 60);
      if Secs then Res := Res + ':' + Pad2(Tm mod 60);
      Exit(True);
    end;
    Hh := Part(S, ':', 1); Mi := Part(S, ':', 2); Ss := Part(S, ':', 3);
    if Ss = '' then Ss := '0';
    if not (Fits(Hh, 9) and Fits(Mi, 9) and Fits(Ss, 9)) then Exit(False);
    if (ValInt(Hh) > 23) or (ValInt(Mi) > 59) or (ValInt(Ss) > 59) then Exit(False);
    Res := Str_(ValInt(Hh) * 3600 + ValInt(Mi) * 60 + ValInt(Ss));
    Exit(True);
  end;

  if C = 'MX' then
  begin
    if Outward then
    begin
      for I := 1 to Length(S) do Res := Res + IntToHex(Ord(S[I]), 2);
      Exit(True);
    end;
    if Length(S) mod 2 <> 0 then Exit(False);
    Hx := UpperAscii(S);
    I := 1;
    while I <= Length(Hx) do
    begin
      Pair := Copy(Hx, I, 2);
      if (Pos(Pair[1], '0123456789ABCDEF') = 0) or (Pos(Pair[2], '0123456789ABCDEF') = 0) then Exit(False);
      Res := Res + Chr(StrToInt('$' + Pair));
      Inc(I, 2);
    end;
    Exit(True);
  end;

  if ((Copy(C, 1, 1) = 'L') or (Copy(C, 1, 1) = 'R')) and IsDigits(Copy(C, 2, MaxInt)) then
  begin
    if not Fits(Copy(C, 2, MaxInt), 4) then Exit(False);
    W := ValInt(Copy(C, 2, MaxInt));
    if W < 1 then Exit(False);
    if not Outward then
    begin
      Res := TrimSpaces(S);
      Exit(True);
    end;
    Cut := PadText(S, W);
    if C[1] = 'L' then
      Res := Cut
    else
    begin
      T := RTrimSpaces(Cut);
      Res := StringOfChar(' ', W - CharCount(T)) + T;
    end;
    Exit(True);
  end;

  if Copy(C, 1, 1) = 'G' then
  begin
    I := 2;
    while (I <= Length(Code)) and (Code[I] in ['0'..'9']) do Inc(I);
    if (I > Length(Code)) or (I - 2 > 9) then Exit(False);
    Skip := ValInt(Copy(Code, 2, I - 2));
    D := Copy(Code, I, 1);
    Cnt := Copy(Code, I + 1, MaxInt);
    if not Fits(Cnt, 9) then Exit(False);
    if not Outward then
    begin
      Res := S;
      Exit(True);
    end;
    N := ValInt(Cnt);
    for K := Skip + 1 to Skip + N do
    begin
      if K > DCount(S, D) then Break;
      if K > Skip + 1 then Res := Res + D;
      Res := Res + Part(S, D, K);
    end;
    Exit(True);
  end;

  if Copy(C, 1, 1) = 'T' then
  begin
    A := Part(Copy(C, 2, MaxInt), ',', 1);
    B := Part(Copy(C, 2, MaxInt), ',', 2);
    First_ := 1;
    if DCount(Copy(C, 2, MaxInt), ',') = 2 then
    begin
      if not (Fits(A, 9) and Fits(B, 9)) then Exit(False);
      First_ := ValInt(A);
      N := ValInt(B);
    end
    else
    begin
      if not Fits(A, 9) then Exit(False);
      N := ValInt(A);
    end;
    if First_ < 1 then Exit(False);
    if not Outward then
    begin
      Res := S;
      Exit(True);
    end;
    Chars := 0; StartB := 0; EndB := Length(S) + 1;
    for K := 1 to Length(S) do
      if (Ord(S[K]) and $C0) <> $80 then
      begin
        Inc(Chars);
        if Chars = First_ then StartB := K;
        if Chars = First_ + N then
        begin
          EndB := K;
          Break;
        end;
      end;
    if StartB > 0 then Res := Copy(S, StartB, EndB - StartB);
    Exit(True);
  end;

  if (Copy(C, 1, 2) = 'MD') or (Copy(C, 1, 2) = 'MR') then
  begin
    Rest := Copy(C, 3, MaxInt);
    Dollar := Pos('$', Rest) > 0;
    if Dollar then Rest := Copy(Rest, 1, Pos('$', Rest) - 1) + Copy(Rest, Pos('$', Rest) + 1, MaxInt);
    Commas := Copy(Rest, Length(Rest), 1) = ',';
    if Commas then Rest := Copy(Rest, 1, Length(Rest) - 1);
    if Rest = '' then Rest := '0';
    if not Fits(Rest, 1) then Exit(False);
    N := ValInt(Rest);
    if Outward then
    begin
      if not IsInteger(S) then Exit(False);
      Neg := S[1] = '-';
      if Neg then Digits := Copy(S, 2, MaxInt) else Digits := S;
      while (Length(Digits) > 1) and (Digits[1] = '0') do Digits := Copy(Digits, 2, MaxInt);
      if Length(Digits) < N + 1 then Digits := StringOfChar('0', N + 1 - Length(Digits)) + Digits;
      Ip := Copy(Digits, 1, Length(Digits) - N);
      Fp := Copy(Digits, Length(Digits) - N + 1, N);
      if Commas then
      begin
        G := '';
        while Length(Ip) > 3 do
        begin
          G := ',' + Copy(Ip, Length(Ip) - 2, 3) + G;
          Ip := Copy(Ip, 1, Length(Ip) - 3);
        end;
        Ip := Ip + G;
      end;
      Res := '';
      if Neg then Res := '-';
      if Dollar then Res := Res + '$';
      Res := Res + Ip;
      if N > 0 then Res := Res + '.' + Fp;
      Exit(True);
    end;
    T := S;
    Neg := Copy(T, 1, 1) = '-';
    if Neg then T := Copy(T, 2, MaxInt);
    if Copy(T, 1, 1) = '$' then T := Copy(T, 2, MaxInt);
    Ip2 := Part(T, '.', 1); Fp2 := Part(T, '.', 2);
    if DCount(T, '.') > 2 then Exit(False);
    Clean := '';
    for I := 1 to Length(Ip2) do
      if Ip2[I] <> ',' then Clean := Clean + Ip2[I];
    if Clean = '' then Clean := '0';
    if not IsDigits(Clean) or ((Fp2 <> '') and not IsDigits(Fp2)) then Exit(False);
    if Length(Clean) + N > 18 then Exit(False);
    Vv := StrToInt64(Clean);
    for I := 1 to N do
      if I <= Length(Fp2) then Vv := Vv * 10 + Ord(Fp2[I]) - 48 else Vv := Vv * 10;
    if (Length(Fp2) > N) and (Ord(Fp2[N + 1]) >= 53) then Inc(Vv);
    Res := '';
    if Neg and (Vv <> 0) then Res := '-';
    Res := Res + IntToStr(Vv);
    Exit(True);
  end;

  if Copy(C, 1, 1) = 'D' then
  begin
    Sep := '/';
    Yd := 4;
    Euro := False; Iso := False; Plain := False;
    if C = 'D' then
      Plain := True
    else if C = 'DISO' then
      Iso := True
    else
    begin
      Body := Copy(C, 2, MaxInt);
      if Copy(Body, Length(Body), 1) = 'E' then
      begin
        Euro := True;
        Body := Copy(Body, 1, Length(Body) - 1);
      end;
      if (Length(Body) <> 2) or (Pos(Body[1], '24') = 0) or (Pos(Body[2], '/-.') = 0) then Exit(False);
      Yd := ValInt(Body[1]);
      Sep := Body[2];
    end;
    if Outward then
    begin
      if not IsInteger(S) then Exit(False);
      if S[1] = '-' then K := 10 else K := 9;
      if Length(S) > K then Exit(False);
      CivilFromDays(ValInt(S) + PickEpoch, Y, M, Dd);
      if (Y < 1) or (Y > 9999) then Exit(False);
      if Yd = 2 then Ys := Pad2(Y mod 100) else Ys := Copy('000' + Str_(Y), Length('000' + Str_(Y)) - 3, 4);
      if Plain then Res := Pad2(Dd) + ' ' + MonthName(M) + ' ' + Ys
      else if Iso then Res := Ys + '-' + Pad2(M) + '-' + Pad2(Dd)
      else if Euro then Res := Pad2(Dd) + Sep + Pad2(M) + Sep + Ys
      else Res := Pad2(M) + Sep + Pad2(Dd) + Sep + Ys;
      Exit(True);
    end;
    T := UpperAscii(TrimSpaces(S));
    if (Length(T) = 10) and (T[5] = '-') and (T[8] = '-') then
    begin
      Y := ValInt(Copy(T, 1, 4)); M := ValInt(Copy(T, 6, 2)); Dd := ValInt(Copy(T, 9, 2));
      if not IsDigits(Copy(T, 1, 4) + Copy(T, 6, 2) + Copy(T, 9, 2)) then Exit(False);
    end
    else if DCount(T, ' ') = 3 then
    begin
      if not (Fits(Part(T, ' ', 1), 2) and Fits(Part(T, ' ', 3), 4)) then Exit(False);
      Dd := ValInt(Part(T, ' ', 1));
      Mp := Pos(Part(T, ' ', 2), 'JANFEBMARAPRMAYJUNJULAUGSEPOCTNOVDEC');
      if (Length(Part(T, ' ', 2)) <> 3) or (Mp = 0) or ((Mp - 1) mod 3 <> 0) then Exit(False);
      M := (Mp - 1) div 3 + 1;
      Y := ValInt(Part(T, ' ', 3));
      if Length(Part(T, ' ', 3)) <= 2 then
        if Y < 68 then Inc(Y, 2000) else Inc(Y, 1900);
    end
    else
    begin
      U := T;
      for I := 1 to Length(U) do
        if U[I] in ['/', '-', '.'] then U[I] := '/';
      if DCount(U, '/') <> 3 then Exit(False);
      A := Part(U, '/', 1); B := Part(U, '/', 2); CC := Part(U, '/', 3);
      if not (Fits(A, 2) and Fits(B, 2) and Fits(CC, 4)) then Exit(False);
      if Euro then
      begin
        Dd := ValInt(A); M := ValInt(B);
      end
      else
      begin
        M := ValInt(A); Dd := ValInt(B);
      end;
      Y := ValInt(CC);
      if Length(CC) <= 2 then
        if Y < 68 then Inc(Y, 2000) else Inc(Y, 1900);
    end;
    if not ValidDate(Y, M, Dd) then Exit(False);
    Res := Str_(DaysFromCivil(Y, M, Dd) - PickEpoch);
    Exit(True);
  end;

  Result := False;
end;

function ConvAll(const S, Code: string; Outward: Boolean; out Res: string): LongInt;
var
  P, N, I, Ch: LongInt;
  Conv: string;
begin
  Res := '';
  if Code = '' then
  begin
    Res := S;
    Exit(MV_OK);
  end;
  P := 1;
  N := Length(S);
  for I := 1 to N + 1 do
  begin
    if I <= N then Ch := Ord(S[I]) else Ch := -1;
    if (Ch = -1) or (Ch = 26) or (Ch = 28) or (Ch = 29) or (Ch = 30) or (Ch = 31) then
    begin
      if not ConvOne(Copy(S, P, I - P), Code, Outward, Conv) then
      begin
        Res := '';
        Exit(MV_BAD_CONVERSION);
      end;
      Res := Res + Conv;
      if Ch <> -1 then Res := Res + Chr(Ch);
      P := I + 1;
    end;
  end;
  Result := MV_OK;
end;

function OConv(const Internal, Code: string; out External: string): LongInt;
begin
  Result := ConvAll(Internal, Code, True, External);
end;

function IConv(const External, Code: string; out Internal: string): LongInt;
begin
  Result := ConvAll(External, Code, False, Internal);
end;

function IsValidConversion(const Code: string): Boolean;
var
  C, R, Probe: string;
begin
  if Code = '' then Exit(True);
  C := UpperAscii(Code);
  Probe := '0';
  if Copy(C, 1, 1) = 'D' then Probe := '2000-01-01'
  else if Copy(C, 1, 2) = 'MT' then Probe := '00:00'
  else if C = 'MX' then Probe := '30';
  Result := ConvOne('0', Code, True, R) and ConvOne(Probe, Code, False, R);
end;

{ The local date and time from the C library: it reads TZ
  in every form (TZ=Europe/Berlin, :Europe/Berlin, EST5EDT ...) and follows daylight-saving
  changes while the program runs.  FPC's Date and Now honour only some TZ forms and keep the
  offset they found at start. }
type
  TCTm = record
    tm_sec, tm_min, tm_hour, tm_mday, tm_mon, tm_year, tm_wday, tm_yday, tm_isdst: cint;
    tm_gmtoff: clong;
    tm_zone: PChar;
  end;

{$IFDEF UNIX}
function c_time(T: Pointer): Int64; cdecl; external 'c' name 'time';
function c_localtime_r(const T: PInt64; Res: Pointer): Pointer; cdecl; external 'c' name 'localtime_r';
procedure c_tzset; cdecl; external 'c' name 'tzset';

procedure LocalNow(out Tm: TCTm);
var
  T: Int64;
begin
  FillChar(Tm, SizeOf(Tm), 0);
  T := c_time(nil);
  c_tzset;                                    { localtime_r alone need not look at TZ again }
  c_localtime_r(@T, @Tm);
end;
{$ELSE}
{ Windows: the system's own time zone (the TZ variable is not consulted), daylight saving
  followed while the program runs, as GetLocalTime gives it at each call }
procedure LocalNow(out Tm: TCTm);
var
  T: SYSTEMTIME;
begin
  FillChar(Tm, SizeOf(Tm), 0);
  GetLocalTime(T);
  Tm.tm_year := T.wYear - 1900;
  Tm.tm_mon := T.wMonth - 1;
  Tm.tm_mday := T.wDay;
  Tm.tm_hour := T.wHour;
  Tm.tm_min := T.wMinute;
  Tm.tm_sec := T.wSecond;
  Tm.tm_wday := T.wDayOfWeek;
end;
{$ENDIF}

function Today: LongInt;
var
  Tm: TCTm;
begin
  LocalNow(Tm);
  Result := DaysFromCivil(Tm.tm_year + 1900, Tm.tm_mon + 1, Tm.tm_mday) - PickEpoch;
end;

function TimeNow: LongInt;
var
  Tm: TCTm;
begin
  LocalNow(Tm);
  Result := Tm.tm_hour * 3600 + Tm.tm_min * 60 + Tm.tm_sec;
end;

{ ------------------------------------------------------------------ CSV and JSON }

function ParseCsv(const Text: string; out Rows: TStringArray): Boolean;
var
  Cell, Row: string;
  InQ, Any: Boolean;
  N, I, Cnt: LongInt;
  C: Char;

  procedure Push(const S: string);
  begin
    if Cnt = Length(Rows) then SetLength(Rows, Cnt * 2 + 16);
    Rows[Cnt] := S;
    Inc(Cnt);
  end;

begin
  Rows := nil;
  Cnt := 0;
  Cell := ''; Row := '';
  InQ := False; Any := False;
  N := Length(Text);
  I := 1;
  if Copy(Text, 1, 3) = #$EF#$BB#$BF then I := 4;
  while I <= N do
  begin
    C := Text[I];
    if InQ then
    begin
      if C = '"' then
      begin
        if (I < N) and (Text[I + 1] = '"') then
        begin
          Cell := Cell + '"';
          Inc(I);
        end
        else
          InQ := False;
      end
      else
        Cell := Cell + C;
    end
    else
      case C of
        '"': begin InQ := True; Any := True; end;
        ',': begin Row := Row + Cell + IM; Cell := ''; Any := True; end;
        #13: ;
        #10:
          begin
            if Any or (Cell <> '') then Push(Row + Cell);
            Row := ''; Cell := ''; Any := False;
          end;
      else
        Cell := Cell + C;
        Any := True;
      end;
    Inc(I);
  end;
  if Any or (Cell <> '') then if not InQ then Push(Row + Cell);
  SetLength(Rows, Cnt);
  Result := not InQ;
end;

function CsvCell(const S: string): string;
var
  I: LongInt;
begin
  if (Pos(',', S) = 0) and (Pos('"', S) = 0) and (Pos(#10, S) = 0) and (Pos(#13, S) = 0) then Exit(S);
  Result := '"';
  for I := 1 to Length(S) do
  begin
    if S[I] = '"' then Result := Result + '"';
    Result := Result + S[I];
  end;
  Result := Result + '"';
end;

function CsvLine(const Cells: string): string;
var
  I: LongInt;
begin
  Result := '';
  for I := 1 to DCount(Cells, FM) do
  begin
    if I > 1 then Result := Result + ',';
    Result := Result + CsvCell(Part(Cells, FM, I));
  end;
end;

function JsonString(const S: string): string;
var
  I: LongInt;
  C: Char;
begin
  Result := '"';
  for I := 1 to Length(S) do
  begin
    C := S[I];
    case C of
      '"': Result := Result + '\"';
      '\': Result := Result + '\\';
      #10: Result := Result + '\n';
      #13: Result := Result + '\r';
      #9: Result := Result + '\t';
      #0..#8, #11, #12, #14..#31: Result := Result + '\u00' + LowerCase(IntToHex(Ord(C), 2));
    else
      Result := Result + C;
    end;
  end;
  Result := Result + '"';
end;

function JsonField(const F: string): string;
var
  V, S: LongInt;
  Vl: string;
begin
  if (Pos(VM, F) = 0) and (Pos(SVM, F) = 0) then Exit(JsonString(F));
  Result := '[';
  for V := 1 to DCount(F, VM) do
  begin
    Vl := Part(F, VM, V);
    if V > 1 then Result := Result + ',';
    if Pos(SVM, Vl) = 0 then
      Result := Result + JsonString(Vl)
    else
    begin
      Result := Result + '[';
      for S := 1 to DCount(Vl, SVM) do
      begin
        if S > 1 then Result := Result + ',';
        Result := Result + JsonString(Part(Vl, SVM, S));
      end;
      Result := Result + ']';
    end;
  end;
  Result := Result + ']';
end;

function RecordToJson(const Id, Rec: string; const Names: string): string;
var
  F: LongInt;
  V, Nm: string;
begin
  Result := '{"_id":' + JsonString(Id);
  for F := 1 to DCount(Rec, FM) do
  begin
    V := Part(Rec, FM, F);
    if V = '' then Continue;
    Nm := Part(Names, FM, F);
    if Nm = '' then Nm := Str_(F);
    Result := Result + ',' + JsonString(Nm) + ':' + JsonField(V);
  end;
  Result := Result + '}';
end;

{ ------------------------------------------------------------------ frames }

procedure PutU32(var S: string; At: LongInt; N: LongWord);
begin
  S[At] := Chr(N and $FF);
  S[At + 1] := Chr((N shr 8) and $FF);
  S[At + 2] := Chr((N shr 16) and $FF);
  S[At + 3] := Chr((N shr 24) and $FF);
end;

function GetU32(const S: string; At: LongInt): LongInt;
begin
  Result := LongInt(LongWord(Ord(S[At])) or (LongWord(Ord(S[At + 1])) shl 8) or
            (LongWord(Ord(S[At + 2])) shl 16) or (LongWord(Ord(S[At + 3])) shl 24));
end;

function PackList(const Items: array of string): string;
var
  I, Total, P: LongInt;
begin
  Total := 0;
  for I := 0 to High(Items) do Inc(Total, 4 + Length(Items[I]));
  SetLength(Result, Total);
  P := 1;
  for I := 0 to High(Items) do
  begin
    PutU32(Result, P, Length(Items[I]));
    Inc(P, 4);
    if Items[I] <> '' then Move(Items[I][1], Result[P], Length(Items[I]));
    Inc(P, Length(Items[I]));
  end;
end;

function UnpackList(const S: string; out Items: TStringArray): Boolean;
var
  P, N, Cnt: LongInt;
begin
  Items := nil;
  Cnt := 0;
  P := 1;
  while P <= Length(S) do
  begin
    if P + 3 > Length(S) then Exit(False);
    N := GetU32(S, P);
    Inc(P, 4);
    if (N < 0) or (P + N - 1 > Length(S)) then Exit(False);
    if Cnt = Length(Items) then SetLength(Items, Cnt * 2 + 16);
    Items[Cnt] := Copy(S, P, N);
    Inc(Cnt);
    Inc(P, N);
  end;
  SetLength(Items, Cnt);
  Result := True;
end;

{ ------------------------------------------------------------------ TMvDatabase: the wire }

constructor TMvDatabase.Create;
begin
  inherited Create;
  FSock := -1;
  FTimeout := 5000;
end;

destructor TMvDatabase.Destroy;
begin
  DropConnection;
  inherited Destroy;
end;

function TMvDatabase.Note(St: LongInt; const Msg: string): LongInt;
begin
  FLastSt := St;
  if St = MV_OK then FLastMsg := ''
  else if Msg <> '' then FLastMsg := Msg
  else FLastMsg := StatusText(St);
  Result := St;
end;

procedure TMvDatabase.DropConnection;
begin
  if FTls <> nil then
  begin
    FTls.Free;
    FTls := nil;
  end;
  if FSock >= 0 then CloseSocket(FSock);
  FSock := -1;
end;

const
  MSG_NOSIGNAL_ = $4000;

function TMvDatabase.SendAll(P: PByte; N: LongInt): Boolean;
var
  K: LongInt;
begin
  while N > 0 do
  begin
    if FTls <> nil then
      K := FTls.Send(P, N)
    else
    begin
{$IFDEF UNIX}
      K := fpSend(FSock, P, N, MSG_NOSIGNAL_);
      if (K < 0) and (fpgeterrno = ESysEINTR) then Continue;
{$ELSE}
      K := fpSend(FSock, P, N, 0);              { Windows raises no SIGPIPE }
{$ENDIF}
    end;
    if K <= 0 then Exit(False);
    Inc(P, K);
    Dec(N, K);
  end;
  Result := True;
end;

function TMvDatabase.RecvAll(P: PByte; N: LongInt): Boolean;
var
  K: LongInt;
begin
  while N > 0 do
  begin
    if FTls <> nil then
      K := FTls.Recv(P, N)
    else
    begin
      K := fpRecv(FSock, P, N, 0);
{$IFDEF UNIX}
      if (K < 0) and (fpgeterrno = ESysEINTR) then Continue;
{$ENDIF}
    end;
    if K <= 0 then Exit(False);
    Inc(P, K);
    Dec(N, K);
  end;
  Result := True;
end;

function TMvDatabase.LocalExec(const Args: array of string; var Results: TStringArray; var Msg: string;
                               var St: LongInt): Boolean;
begin
  Result := False;
end;

function TMvDatabase.Exec(const Args: array of string): LongInt;
var
  Total, I, P, Cnt, N: LongInt;
  Frame, Body, LMsg: string;
  Head: array[0..3] of Byte;
  Reply: TStringArray;
  Ok: Boolean;
begin
  FRes := nil;
  LMsg := '';
  N := MV_OK;
  if LocalExec(Args, FRes, LMsg, N) then Exit(Note(N, LMsg));
  if FSock < 0 then Exit(Note(MV_NOT_OPEN, ''));
  Total := 4;
  for I := 0 to High(Args) do Inc(Total, 4 + Length(Args[I]));
  if Total > MAX_FRAME then
    Exit(Note(MV_TOO_LARGE, 'the request is larger than the service takes at once (300 MB): send less at a time'));
  SetLength(Frame, Total + 4);
  PutU32(Frame, 1, Total);
  PutU32(Frame, 5, Length(Args));
  P := 9;
  for I := 0 to High(Args) do
  begin
    PutU32(Frame, P, Length(Args[I]));
    Inc(P, 4);
    if Args[I] <> '' then Move(Args[I][1], Frame[P], Length(Args[I]));
    Inc(P, Length(Args[I]));
  end;
  Reply := nil;
  Ok := False;
  if SendAll(@Frame[1], Length(Frame)) and RecvAll(@Head[0], 4) then
  begin
    Total := LongInt(LongWord(Head[0]) or (LongWord(Head[1]) shl 8) or (LongWord(Head[2]) shl 16) or
                     (LongWord(Head[3]) shl 24));
    if (Total >= 4) and (Total <= MAX_FRAME) then
    begin
      SetLength(Body, Total);
      if RecvAll(@Body[1], Total) then
      begin
        Cnt := GetU32(Body, 1);
        P := 5;
        Ok := (Cnt >= 0) and (Cnt <= Total div 4);
        if Ok then
        begin
          SetLength(Reply, Cnt);
          for I := 0 to Cnt - 1 do
          begin
            if P + 3 > Total then begin Ok := False; Break; end;
            N := GetU32(Body, P);
            Inc(P, 4);
            if (N < 0) or (P + N - 1 > Total) then begin Ok := False; Break; end;
            Reply[I] := Copy(Body, P, N);
            Inc(P, N);
          end;
        end;
      end;
    end;
  end;
  if not Ok then
  begin
    DropConnection;
    Exit(Note(MV_NETWORK, 'the connection to mvmini-server was lost'));
  end;
  if Length(Reply) < 2 then Exit(Note(MV_PROTOCOL, 'short reply from mvmini-server'));
  SetLength(FRes, Length(Reply) - 2);
  for I := 2 to High(Reply) do FRes[I - 2] := Reply[I];
  Result := Note(ValInt(Reply[0]), Reply[1]);
end;

function TMvDatabase.Run(Cmd: LongInt; const Args: array of string): LongInt;
var
  A: array of string;
  I: LongInt;
begin
  SetLength(A, Length(Args) + 1);
  A[0] := Str_(Cmd);
  for I := 0 to High(Args) do A[I + 1] := Args[I];
  Result := Exec(A);
end;

function TMvDatabase.First: string;
begin
  if Length(FRes) > 0 then Result := FRes[0] else Result := '';
end;

{ ------------------------------------------------------------------ connecting }

function SysMessage(Err: LongInt): string;
begin
  Result := LowerCase(SysErrorMessage(Err));
end;

{ a connected socket, or -1 with Why }
var
  ResolveLock: TRTLCriticalSection;
{$IFDEF WINDOWS}
  ConsoleCpWas: UINT = 0;                        { the console's output code page at start }

{ Ctrl+C, Ctrl+Break or a closed window ends a program without its finalization: put the code page
  back first.  Called only when every handler set later (the server's) has passed the event on,
  so it is the program's end; FALSE passes it on to Windows' own handler, which ends it }
function RestoreConsoleCp(Event: DWORD): LongBool; stdcall;
begin
  if ConsoleCpWas <> 0 then SetConsoleOutputCP(ConsoleCpWas);
  Result := False;
end;
{$ENDIF}

{$IFDEF UNIX}
function OpenSocket(const Host: string; Port, TimeoutMs: LongInt; out Why: string): LongInt;
var
  Un: TUnixSockAddr;
  A4: TInetSockAddr;
  A6: TInetSockAddr6;
  He: THostEntry;
  Addr: Pointer;
  AddrLen: TSockLen;
  Fam, Fl, R, Err: LongInt;
  ErrLen: TSockLen;
  WSet: TFDSet;
  Tv: TTimeVal;
  Path: string;
  Found: Boolean;
begin
  Result := -1;
  Why := '';
  if LowerCase(Copy(Host, 1, 5)) = 'unix:' then
  begin
    Path := Copy(Host, 6, MaxInt);
    if Length(Path) >= SizeOf(Un.Path) then
    begin
      Why := 'the socket path is too long';
      Exit;
    end;
    FillChar(Un, SizeOf(Un), 0);
    Un.Family := AF_UNIX;
    Move(Path[1], Un.Path[0], Length(Path));
    Fam := AF_UNIX;
    Addr := @Un;
    AddrLen := SizeOf(Un);
  end
  else if Pos(':', Host) > 0 then
  begin
    FillChar(A6, SizeOf(A6), 0);
    A6.sin6_family := AF_INET6;
    A6.sin6_port := htons(Port);
    A6.sin6_addr := StrToHostAddr6(Host);
    Fam := AF_INET6;
    Addr := @A6;
    AddrLen := SizeOf(A6);
  end
  else
  begin
    FillChar(A4, SizeOf(A4), 0);
    A4.sin_family := AF_INET;
    A4.sin_port := htons(Port);
    A4.sin_addr := StrToNetAddr(Host);
    if (A4.sin_addr.s_addr = 0) and (Host <> '0.0.0.0') then
    begin
      EnterCriticalSection(ResolveLock);      { NetDB's lookups share global state }
      try
        Found := ResolveHostByName(Host, He);
      finally
        LeaveCriticalSection(ResolveLock);
      end;
      if not Found then
      begin
        Why := 'cannot find the host ' + Host;
        Exit;
      end;
      A4.sin_addr := He.Addr;               { NetDB gives it in network order }
    end;
    Fam := AF_INET;
    Addr := @A4;
    AddrLen := SizeOf(A4);
  end;
  Result := fpSocket(Fam, SOCK_STREAM, 0);
  if Result < 0 then
  begin
    Why := SysMessage(fpgeterrno);
    Exit;
  end;
  { connect within TimeoutMs: non-blocking, then wait for it to be writable }
  Fl := fpFcntl(Result, F_GETFL, 0);
  fpFcntl(Result, F_SETFL, Fl or O_NONBLOCK);
  R := fpConnect(Result, Addr, AddrLen);
  if R < 0 then
  begin
    Err := fpgeterrno;
    if (Err = ESysEINPROGRESS) or (Err = ESysEAGAIN) then
    begin
      fpFD_ZERO(WSet);
      fpFD_SET(Result, WSet);
      if TimeoutMs <= 0 then TimeoutMs := 5000;
      Tv.tv_sec := TimeoutMs div 1000;
      Tv.tv_usec := (TimeoutMs mod 1000) * 1000;
      repeat
        R := fpSelect(Result + 1, nil, @WSet, nil, @Tv);
      until (R >= 0) or (fpgeterrno <> ESysEINTR);
      if R = 0 then
        Err := ESysETIMEDOUT
      else
      begin
        Err := 0;
        ErrLen := SizeOf(Err);
        fpGetSockOpt(Result, SOL_SOCKET, SO_ERROR, @Err, @ErrLen);
      end;
    end;
    if Err <> 0 then
    begin
      Why := SysMessage(Err);
      CloseSocket(Result);
      Result := -1;
      Exit;
    end;
  end;
  fpFcntl(Result, F_SETFL, Fl);
end;

procedure TuneTcp(Fd: LongInt);
var
  One, Idle, Intvl, Cnt: LongInt;
begin
  One := 1; Idle := 60; Intvl := 10; Cnt := 3;
  fpSetSockOpt(Fd, IPPROTO_TCP, 1 { TCP_NODELAY }, @One, SizeOf(One));
  fpSetSockOpt(Fd, SOL_SOCKET, SO_KEEPALIVE, @One, SizeOf(One));
  fpSetSockOpt(Fd, IPPROTO_TCP, 4 { TCP_KEEPIDLE }, @Idle, SizeOf(Idle));     { a server whose }
  fpSetSockOpt(Fd, IPPROTO_TCP, 5 { TCP_KEEPINTVL }, @Intvl, SizeOf(Intvl));  { machine went   }
  fpSetSockOpt(Fd, IPPROTO_TCP, 6 { TCP_KEEPCNT }, @Cnt, SizeOf(Cnt));        { away: ~90 s    }
end;

procedure SetRecvTimeout(Fd, Ms: LongInt);
var
  Tv: TTimeVal;
begin
  Tv.tv_sec := Ms div 1000;
  Tv.tv_usec := (Ms mod 1000) * 1000;
  fpSetSockOpt(Fd, SOL_SOCKET, SO_RCVTIMEO, @Tv, SizeOf(Tv));
  fpSetSockOpt(Fd, SOL_SOCKET, SO_SNDTIMEO, @Tv, SizeOf(Tv));
end;

{$ELSE}
function OpenSocket(const Host: string; Port, TimeoutMs: LongInt; out Why: string): LongInt;
var
  A4: TInetSockAddr;
  A6: TInetSockAddr6;
  He: PHostEnt;
  Addr: Pointer;
  AddrLen: TSockLen;
  Fam, R, Err: LongInt;
  ErrLen: TSockLen;
  WSet, ESet: TFDSet;
  Tv: TTimeVal;
  NB: u_long;
begin
  Result := -1;
  Why := '';
  if LowerCase(Copy(Host, 1, 5)) = 'unix:' then
  begin
    Why := 'unix: sockets are not available on Windows: connect over TCP (127.0.0.1:PORT) with a token';
    Exit;
  end
  else if Pos(':', Host) > 0 then
  begin
    FillChar(A6, SizeOf(A6), 0);
    A6.sin6_family := AF_INET6;
    A6.sin6_port := htons(Port);
    A6.sin6_addr := StrToHostAddr6(Host);
    Fam := AF_INET6;
    Addr := @A6;
    AddrLen := SizeOf(A6);
  end
  else
  begin
    FillChar(A4, SizeOf(A4), 0);
    A4.sin_family := AF_INET;
    A4.sin_port := htons(Port);
    A4.sin_addr := StrToNetAddr(Host);
    if (A4.sin_addr.s_addr = 0) and (Host <> '0.0.0.0') then
    begin
      EnterCriticalSection(ResolveLock);
      try
        He := gethostbyname(PChar(Host));
        if (He <> nil) and (He^.h_addrtype = AF_INET) and (He^.h_addr_list <> nil) and
           (He^.h_addr_list[0] <> nil) then
          Move(He^.h_addr_list[0]^, A4.sin_addr, 4)  { in network order }
        else
          He := nil;
      finally
        LeaveCriticalSection(ResolveLock);
      end;
      if He = nil then
      begin
        Why := 'cannot find the host ' + Host;
        Exit;
      end;
    end;
    Fam := AF_INET;
    Addr := @A4;
    AddrLen := SizeOf(A4);
  end;
  Result := fpSocket(Fam, SOCK_STREAM, 0);
  if Result < 0 then
  begin
    Result := -1;
    Why := SysMessage(socketerror);
    Exit;
  end;
  { connect within TimeoutMs: non-blocking, then wait for it to be writable (or to fail) }
  NB := 1;
  ioctlsocket(TSocket(Result), LongInt(FIONBIO), NB);
  R := fpConnect(Result, Addr, AddrLen);
  if R < 0 then
  begin
    Err := socketerror;
    if Err = WSAEWOULDBLOCK then
    begin
      FD_ZERO(WSet);
      FD_SET(TSocket(Result), WSet);
      FD_ZERO(ESet);
      FD_SET(TSocket(Result), ESet);
      if TimeoutMs <= 0 then TimeoutMs := 5000;
      Tv.tv_sec := TimeoutMs div 1000;
      Tv.tv_usec := (TimeoutMs mod 1000) * 1000;
      R := select(0, nil, @WSet, @ESet, @Tv);
      if R = 0 then
        Err := WSAETIMEDOUT
      else if R < 0 then
        Err := socketerror
      else
      begin
        Err := 0;
        ErrLen := SizeOf(Err);
        fpGetSockOpt(Result, SOL_SOCKET, SO_ERROR, @Err, @ErrLen);
      end;
    end;
    if Err <> 0 then
    begin
      Why := SysMessage(Err);
      CloseSocket(Result);
      Result := -1;
      Exit;
    end;
  end;
  NB := 0;
  ioctlsocket(TSocket(Result), LongInt(FIONBIO), NB);
end;

procedure TuneTcp(Fd: LongInt);
var
  One, Idle, Intvl, Cnt: DWORD;
begin
  One := 1; Idle := 60; Intvl := 10; Cnt := 3;
  fpSetSockOpt(Fd, IPPROTO_TCP, 1 { TCP_NODELAY }, @One, SizeOf(One));
  fpSetSockOpt(Fd, SOL_SOCKET, SO_KEEPALIVE, @One, SizeOf(One));
  { Windows 10 1709+: TCP_KEEPALIVE (the idle time) 3, TCP_KEEPCNT 16, TCP_KEEPINTVL 17 }
  fpSetSockOpt(Fd, IPPROTO_TCP, 3, @Idle, SizeOf(Idle));
  fpSetSockOpt(Fd, IPPROTO_TCP, 17, @Intvl, SizeOf(Intvl));
  fpSetSockOpt(Fd, IPPROTO_TCP, 16, @Cnt, SizeOf(Cnt));
end;

{ Windows takes the time in milliseconds, as a DWORD (0: none) }
procedure SetRecvTimeout(Fd, Ms: LongInt);
var
  T: DWORD;
begin
  T := Ms;
  fpSetSockOpt(Fd, SOL_SOCKET, SO_RCVTIMEO, @T, SizeOf(T));
  fpSetSockOpt(Fd, SOL_SOCKET, SO_SNDTIMEO, @T, SizeOf(T));
end;

{$ENDIF}

function TMvDatabase.Connect(const Host: string; Port: LongInt; const Token: string; TimeoutMs: LongInt): LongInt;
var
  Why, Name, M: string;
  St, Theirs: LongInt;
  IsUnix: Boolean;
begin
  if IsOpen then Exit(Note(MV_ALREADY_OPEN, ''));
  FHost := Host;
  FPort := Port;
  FToken := Token;
  FTimeout := TimeoutMs;
  IsUnix := LowerCase(Copy(Host, 1, 5)) = 'unix:';
  if not IsUnix and ((Port < 1) or (Port > 65535)) then Exit(Note(MV_BAD_ARGUMENT, 'bad port ' + Str_(Port)));
  FSock := OpenSocket(Host, Port, TimeoutMs, Why);
  if FSock < 0 then Exit(Note(MV_NETWORK, Why));
  if not IsUnix then
  begin
    TuneTcp(FSock);
    if FUseTls then
    begin
      Why := TlsAvailable;
      if Why <> '' then
      begin
        DropConnection;
        Exit(Note(MV_BAD_ARGUMENT, Why));
      end;
      if FTlsName <> '' then Name := FTlsName else Name := Host;
      FTls := TMvTls.Create;
      if TimeoutMs > 0 then SetRecvTimeout(FSock, TimeoutMs);  { the handshake: within the time }
      Why := FTls.Connect(FSock, Name, FCaFile);
      SetRecvTimeout(FSock, 0);
      if Why <> '' then
      begin
        DropConnection;
        Exit(Note(MV_NETWORK, 'TLS: ' + Why));
      end;
    end;
  end;
  { the HELLO says which protocol this client speaks; the answer says the server's }
  if TimeoutMs > 0 then SetRecvTimeout(FSock, TimeoutMs);
  St := Run(CMD_HELLO, [Token, 'p' + Str_(PROTOCOL) + ' ' + CLIENT_VERSION]);
  if FSock >= 0 then SetRecvTimeout(FSock, 0);
  if St <> MV_OK then
  begin
    M := FLastMsg;
    DropConnection;
    Exit(Note(St, M));
  end;
  Theirs := 1;
  FServerVersion := '0.2.0';
  if Length(FRes) >= 2 then
  begin
    FServerVersion := FRes[0];
    Theirs := ValInt(FRes[1]);
  end;
  if Theirs < MIN_PROTOCOL then
  begin
    DropConnection;
    Exit(Note(MV_VERSION, 'mvmini-server ' + FServerVersion + ' speaks protocol ' + Str_(Theirs) +
                          '; this program needs ' + Str_(MIN_PROTOCOL) + ' or later'));
  end;
  Result := Note(MV_OK, '');
end;

function TMvDatabase.UseTls(const CaFile: string; const ServerName: string): LongInt;
begin
  if IsOpen then Exit(Note(MV_ALREADY_OPEN, 'call UseTls before Connect'));
  FUseTls := True;
  FCaFile := CaFile;
  FTlsName := ServerName;
  Result := Note(MV_OK, '');
end;

function TMvDatabase.ConnectTo(const Where: string; const Token: string; const CaFile: string;
  TimeoutMs: LongInt): LongInt;
var
  Hp, H: string;
  C, St: LongInt;
begin
  if LowerCase(Copy(Where, 1, 5)) = 'unix:' then Exit(Connect(Where, 0, Token, TimeoutMs));
  Hp := Where;
  if LowerCase(Copy(Hp, 1, 4)) = 'tls:' then
  begin
    Hp := Copy(Hp, 5, MaxInt);
    St := UseTls(CaFile);
    if St <> MV_OK then Exit(St);
  end;
  C := Length(Hp);
  while (C > 0) and (Hp[C] <> ':') do Dec(C);
  if C < 2 then
    Exit(Note(MV_BAD_ARGUMENT, 'expected HOST:PORT, tls:HOST:PORT or unix:PATH, not ' + Where));
  H := Copy(Hp, 1, C - 1);
  if (Copy(H, 1, 1) = '[') and (Copy(H, Length(H), 1) = ']') then H := Copy(H, 2, Length(H) - 2);
  Result := Connect(H, ValInt(Copy(Hp, C + 1, MaxInt)), Token, TimeoutMs);
end;

function TMvDatabase.ConnectEnv(const Where: string): LongInt;
var
  W: string;
begin
  W := Where;
  if W = '' then W := SysUtils.GetEnvironmentVariable('MVMINI_WHERE');
  if W = '' then W := '127.0.0.1:7171';
  Result := ConnectTo(W, EnvToken(W), SysUtils.GetEnvironmentVariable('MVMINI_TLS_CA'));
end;

function TMvDatabase.Reconnect: LongInt;
begin
  if FHost = '' then Exit(Note(MV_NOT_OPEN, 'Reconnect needs an earlier Connect'));
  DropConnection;
  FDictFiles := nil;
  FDictData := nil;
  Result := Connect(FHost, FPort, FToken, FTimeout);
end;

function TMvDatabase.Ping: LongInt;
begin
  Result := Run(CMD_PING, []);
end;

procedure TMvDatabase.Close;
begin
  if FTls <> nil then FTls.Shutdown;
  DropConnection;
end;

function TMvDatabase.IsOpen: Boolean;
begin
  Result := FSock >= 0;
end;

function TMvDatabase.IsRemote: Boolean;
begin
  Result := True;
end;

function TMvDatabase.ServerVersion: string;
begin
  Result := FServerVersion;
end;

function TMvDatabase.LastError: string;
begin
  Result := FLastMsg;
end;

function TMvDatabase.LastStatus: LongInt;
begin
  Result := FLastSt;
end;

{ ------------------------------------------------------------------ files and records }

function TMvDatabase.CreateFile(const AFile: string): LongInt;
begin
  Result := Run(CMD_CREATEFILE, [AFile]);
end;

function TMvDatabase.DeleteFile(const AFile: string): LongInt;
begin
  Forget(AFile);
  Result := Run(CMD_DELETEFILE, [AFile]);
end;

function TMvDatabase.ListFiles(out Names: string): LongInt;
begin
  Result := Run(CMD_LISTFILES, []);
  Names := First;
end;

function TMvDatabase.Compact(const AFile: string): LongInt;
begin
  Result := Run(CMD_COMPACT, [AFile]);
end;

function TMvDatabase.SetFileSync(const AFile: string; Mode: LongInt): LongInt;
begin
  Result := Run(CMD_SETFILESYNC, [AFile, Str_(Mode)]);
end;

function TMvDatabase.SetLimits(const AFile: string; MaxBytes, MaxRecords: LongInt): LongInt;
begin
  Result := Run(CMD_SETLIMITS, [AFile, Str_(MaxBytes), Str_(MaxRecords)]);
end;

function TMvDatabase.FileInfo(const AFile: string; out Info: string): LongInt;
begin
  Result := Run(CMD_FILEINFO, [AFile]);
  Info := First;
end;

function TMvDatabase.Read(const AFile, Id: string; out Rec: string): LongInt;
begin
  Result := Run(CMD_READ, [AFile, Id]);
  Rec := First;
end;

function TMvDatabase.ReadU(const AFile, Id: string; out Rec: string; WaitMs: LongInt): LongInt;
begin
  Result := Run(CMD_READU, [AFile, Id, Str_(WaitMs)]);
  Rec := First;
end;

function TMvDatabase.Write(const AFile, Id, Rec: string): LongInt;
begin
  Result := Run(CMD_WRITE, [AFile, Id, Rec]);
end;

function TMvDatabase.WriteU(const AFile, Id, Rec: string): LongInt;
begin
  Result := Run(CMD_WRITEU, [AFile, Id, Rec]);
end;

function TMvDatabase.DeleteRecord(const AFile, Id: string): LongInt;
begin
  Result := Run(CMD_DELETE, [AFile, Id]);
end;

function TMvDatabase.Exists(const AFile, Id: string): LongInt;
begin
  Result := Run(CMD_EXISTS, [AFile, Id]);
end;

function TMvDatabase.ReadV(const AFile, Id: string; FieldNum: LongInt; out Value: string): LongInt;
begin
  Result := Run(CMD_READV, [AFile, Id, Str_(FieldNum)]);
  Value := First;
end;

function TMvDatabase.WriteV(const AFile, Id: string; FieldNum: LongInt; const Value: string): LongInt;
begin
  Result := Run(CMD_WRITEV, [AFile, Id, Str_(FieldNum), Value]);
end;

function TMvDatabase.ReadArray(const AFile, Id: string; out Fields: TStringArray): LongInt;
var
  Rec: string;
begin
  Fields := nil;
  Result := Read(AFile, Id, Rec);
  if Result = MV_OK then Fields := SplitMarks(Rec, FM);
end;

function TMvDatabase.WriteArray(const AFile, Id: string; const Fields: array of string): LongInt;
begin
  Result := Write(AFile, Id, Join(Fields, FM));
end;

function TMvDatabase.ReadMany(const AFile, Ids: string; out Recs: TStringArray; out Missing: string): LongInt;
var
  Idl: TStringArray;
  Found: string;
  I: LongInt;
begin
  Recs := nil;
  Missing := '';
  Idl := SplitMarks(Ids, FM);
  Result := Run(CMD_READMANY, [AFile, PackList(Idl)]);
  if ((Result = MV_OK) or (Result = MV_NOT_FOUND)) and (Length(FRes) = 2) then
  begin
    Found := FRes[1];
    UnpackList(FRes[0], Recs);
    if Length(Recs) < Length(Idl) then SetLength(Recs, Length(Idl));
    for I := 1 to Length(Idl) do
      if (I > Length(Found)) or (Found[I] <> '1') then     { no flag counts as missing }
      begin
        if Missing <> '' then Missing := Missing + FM;
        Missing := Missing + Idl[I - 1];
      end;
  end;
end;

function TMvDatabase.WriteMany(const AFile, Ids: string; const Recs: array of string): LongInt;
begin
  Result := Run(CMD_WRITEMANY, [AFile, PackList(SplitMarks(Ids, FM)), PackList(Recs)]);
end;

function TMvDatabase.ReadStamp(const AFile, Id: string; out Rec, Stamp: string): LongInt;
begin
  Result := Run(CMD_READSTAMP, [AFile, Id]);
  Rec := First;
  if Length(FRes) > 1 then Stamp := FRes[1] else Stamp := '0';
end;

function TMvDatabase.WriteIf(const AFile, Id, Rec, Stamp: string): LongInt;
begin
  Result := Run(CMD_WRITEIF, [AFile, Id, Rec, Stamp]);
end;

function TMvDatabase.SelectAll(const AFile: string; out Ids: string): LongInt;
begin
  Result := Run(CMD_SELECT, [AFile]);
  Ids := First;
end;

function TMvDatabase.SelectPage(const AFile, After: string; N: LongInt; out Ids: string): LongInt;
begin
  Result := Run(CMD_SELECTPAGE, [AFile, After, Str_(N)]);
  Ids := First;
end;

function TMvDatabase.Count(const AFile: string; out N: LongInt): LongInt;
begin
  Result := Run(CMD_COUNT, [AFile]);
  N := ValInt(First);
end;

function TMvDatabase.NextId(const AFile: string; out Id: string): LongInt;
begin
  Result := Run(CMD_NEXTID, [AFile]);
  Id := First;
end;

function TMvDatabase.NextSeq(const SeqName: string; out Value: string): LongInt;
begin
  Result := Run(CMD_NEXTSEQ, [SeqName]);
  Value := First;
end;

function TMvDatabase.SetSeq(const SeqName, Value: string): LongInt;
begin
  Result := Run(CMD_SETSEQ, [SeqName, Value]);
end;

{ ------------------------------------------------------------------ transactions and locks }

function TMvDatabase.BeginTransaction: LongInt;
begin
  Result := Run(CMD_BEGIN, []);
end;

function TMvDatabase.Commit: LongInt;
begin
  Result := Run(CMD_COMMIT, []);
end;

function TMvDatabase.Rollback: LongInt;
begin
  Result := Run(CMD_ROLLBACK, []);
end;

function TMvDatabase.InTransaction: Boolean;
begin
  Result := (Run(CMD_INTXN, []) = MV_OK) and (First = '1');
end;

function TMvDatabase.Lock(const AFile, Id: string; WaitMs: LongInt): LongInt;
begin
  Result := Run(CMD_LOCK, [AFile, Id, Str_(WaitMs)]);
end;

function TMvDatabase.LockShared(const AFile, Id: string; WaitMs: LongInt): LongInt;
begin
  Result := Run(CMD_LOCKSHARED, [AFile, Id, Str_(WaitMs)]);
end;

function TMvDatabase.Unlock(const AFile, Id: string): LongInt;
begin
  Result := Run(CMD_UNLOCK, [AFile, Id]);
end;

function TMvDatabase.LockFile(const AFile: string; WaitMs: LongInt): LongInt;
begin
  Result := Run(CMD_LOCKFILE, [AFile, Str_(WaitMs)]);
end;

function TMvDatabase.UnlockFile(const AFile: string): LongInt;
begin
  Result := Run(CMD_UNLOCKFILE, [AFile]);
end;

function TMvDatabase.UnlockAll: LongInt;
begin
  Result := Run(CMD_UNLOCKALL, []);
end;

{ ------------------------------------------------------------------ indexes }

function TMvDatabase.CreateIndex(const AFile: string; FieldNum: LongInt; const Conv: string): LongInt;
begin
  Result := Run(CMD_CREATEINDEX, [AFile, Str_(FieldNum), Conv]);
end;

function TMvDatabase.DeleteIndex(const AFile: string; FieldNum: LongInt): LongInt;
begin
  Result := Run(CMD_DELETEINDEX, [AFile, Str_(FieldNum)]);
end;

function TMvDatabase.ListIndexes(const AFile: string; out Fields: string): LongInt;
begin
  Result := Run(CMD_LISTINDEXES, [AFile]);
  Fields := First;
end;

function TMvDatabase.IndexConversion(const AFile: string; FieldNum: LongInt; out Conv: string): LongInt;
var
  Fields, Convs: string;
  I: LongInt;
begin
  Conv := '';
  Result := Run(CMD_LISTINDEXES, [AFile]);
  if Result <> MV_OK then Exit;
  Fields := First;
  if Length(FRes) > 1 then Convs := FRes[1] else Convs := '';
  for I := 1 to DCount(Fields, FM) do
    if ValInt(Part(Fields, FM, I)) = FieldNum then
    begin
      Conv := Part(Convs, FM, I);
      Exit(MV_OK);
    end;
  Result := Note(MV_NO_INDEX, 'field ' + Str_(FieldNum) + ' of ' + AFile + ' has no index');
end;

function TMvDatabase.Find(const AFile: string; FieldNum: LongInt; const Value: string; out Ids: string): LongInt;
begin
  Result := Run(CMD_FIND, [AFile, Str_(FieldNum), Value]);
  Ids := First;
end;

function TMvDatabase.FindRange(const AFile: string; FieldNum: LongInt; const Lo, Hi: string; out Ids: string): LongInt;
begin
  Result := Run(CMD_FINDRANGE, [AFile, Str_(FieldNum), Lo, Hi]);
  Ids := First;
end;

function TMvDatabase.FindPrefix(const AFile: string; FieldNum: LongInt; const Prefix: string; out Ids: string): LongInt;
begin
  Result := Run(CMD_FINDPREFIX, [AFile, Str_(FieldNum), Prefix]);
  Ids := First;
end;

function TMvDatabase.CountFind(const AFile: string; FieldNum: LongInt; const Value: string; out N: LongInt): LongInt;
begin
  Result := Run(CMD_FINDCOUNT, [AFile, Str_(FieldNum), 'V', Value, '']);
  N := ValInt(First);
end;

function TMvDatabase.CountRange(const AFile: string; FieldNum: LongInt; const Lo, Hi: string; out N: LongInt): LongInt;
begin
  Result := Run(CMD_FINDCOUNT, [AFile, Str_(FieldNum), 'R', Lo, Hi]);
  N := ValInt(First);
end;

function TMvDatabase.CountPrefix(const AFile: string; FieldNum: LongInt; const Prefix: string; out N: LongInt): LongInt;
begin
  Result := Run(CMD_FINDCOUNT, [AFile, Str_(FieldNum), 'P', Prefix, '']);
  N := ValInt(First);
end;

{ ------------------------------------------------------------------ the dictionary }

procedure TMvDatabase.Forget(const AFile: string);
var
  I: LongInt;
begin
  for I := 0 to High(FDictFiles) do
    if FDictFiles[I] = AFile then FDictFiles[I] := #0;
end;

procedure TMvDatabase.CacheDictionary(Yes: Boolean);
begin
  FCacheDict := Yes;
  FDictFiles := nil;
  FDictData := nil;
end;

function TMvDatabase.DefineField(const AFile, FieldName: string; FieldNum: LongInt; const OConvCode: string;
  const IConvCode: string; const Description: string): LongInt;
begin
  Forget(AFile);
  Result := Run(CMD_DEFINEFIELD, [AFile, FieldName, Str_(FieldNum), OConvCode, IConvCode, Description]);
end;

function TMvDatabase.RemoveField(const AFile, FieldName: string): LongInt;
begin
  Forget(AFile);
  Result := Run(CMD_REMOVEFIELD, [AFile, FieldName]);
end;

function TMvDatabase.ListFields(const AFile: string; out Names: string): LongInt;
begin
  Result := Run(CMD_LISTFIELDS, [AFile]);
  Names := First;
end;

function TMvDatabase.GetField(const AFile, FieldName: string; out FieldNum: LongInt;
  out OConvCode, IConvCode, Description: string): LongInt;
var
  Info: string;
begin
  Result := Run(CMD_GETFIELD, [AFile, FieldName]);
  Info := First;
  FieldNum := ValInt(Part(Info, FM, 1));
  OConvCode := Part(Info, FM, 2);
  IConvCode := Part(Info, FM, 3);
  Description := Part(Info, FM, 4);
end;

function TMvDatabase.GetDictionary(const AFile: string; out Names, Fields, OConvs, IConvs, Descriptions: string): LongInt;
var
  Got: Boolean;
begin
  Result := Run(CMD_GETDICT, [AFile]);
  Got := (Result = MV_OK) and (Length(FRes) = 5);
  Names := ''; Fields := ''; OConvs := ''; IConvs := ''; Descriptions := '';
  if Got then
  begin
    Names := FRes[0]; Fields := FRes[1]; OConvs := FRes[2]; IConvs := FRes[3]; Descriptions := FRes[4];
  end;
end;

function TMvDatabase.DictInfo(const AFile, FieldName: string; out FieldNum: LongInt;
  out OConvCode, IConvCode: string): LongInt;
var
  D, Pk, N, F, O, I, Names, Up: string;
  K, J: LongInt;
begin
  FieldNum := 0; OConvCode := ''; IConvCode := '';
  if not FCacheDict then Exit(GetField(AFile, FieldName, FieldNum, OConvCode, IConvCode, D));
  Pk := '';
  K := -1;
  for J := 0 to High(FDictFiles) do
    if FDictFiles[J] = AFile then K := J;
  if K >= 0 then
    Pk := FDictData[K]
  else
  begin
    Result := GetDictionary(AFile, N, F, O, I, D);
    if Result <> MV_OK then Exit;
    Pk := N + IM + F + IM + O + IM + I;
    SetLength(FDictFiles, Length(FDictFiles) + 1);
    SetLength(FDictData, Length(FDictData) + 1);
    FDictFiles[High(FDictFiles)] := AFile;
    FDictData[High(FDictData)] := Pk;
  end;
  Names := Part(Pk, IM, 1);
  Up := UpperAscii(FieldName);
  for J := 1 to DCount(Names, FM) do
    if UpperAscii(Part(Names, FM, J)) = Up then
    begin
      FieldNum := ValInt(Part(Part(Pk, IM, 2), FM, J));
      OConvCode := Part(Part(Pk, IM, 3), FM, J);
      IConvCode := Part(Part(Pk, IM, 4), FM, J);
      Exit(Note(MV_OK, ''));
    end;
  Result := Note(MV_NOT_FOUND, 'no field ' + FieldName + ' in the dictionary of ' + AFile);
end;

function TMvDatabase.FieldNo(const AFile, FieldName: string): LongInt;
var
  F: LongInt;
  O, I: string;
begin
  if DictInfo(AFile, FieldName, F, O, I) <> MV_OK then Exit(0);
  Result := F;
end;

function TMvDatabase.ReadNamed(const AFile, Id, FieldName: string; out Value: string; Convert: Boolean): LongInt;
var
  F: LongInt;
  O, I, Raw: string;
begin
  Value := '';
  Result := DictInfo(AFile, FieldName, F, O, I);
  if Result <> MV_OK then Exit;
  Result := ReadV(AFile, Id, F, Raw);
  if Result <> MV_OK then Exit;
  if not Convert then
  begin
    Value := Raw;
    Exit(MV_OK);
  end;
  Result := OConv(Raw, O, Value);
  if Result <> MV_OK then
    Result := Note(Result, 'field ' + FieldName + ' of ' + Id + ' does not convert with ' + O);
end;

function TMvDatabase.WriteNamed(const AFile, Id, FieldName, Value: string; Convert: Boolean): LongInt;
var
  F: LongInt;
  O, I, Internal: string;
begin
  Result := DictInfo(AFile, FieldName, F, O, I);
  if Result <> MV_OK then Exit;
  Internal := Value;
  if Convert then
  begin
    Result := IConv(Value, I, Internal);
    if Result <> MV_OK then
      Exit(Note(Result, '''' + Value + ''' does not convert with ' + I + ' for ' + FieldName));
  end;
  Result := WriteV(AFile, Id, F, Internal);
end;

function TMvDatabase.FindNamed(const AFile, FieldName, Value: string; out Ids: string; Convert: Boolean): LongInt;
var
  F: LongInt;
  O, I, Internal: string;
begin
  Ids := '';
  Result := DictInfo(AFile, FieldName, F, O, I);
  if Result <> MV_OK then Exit;
  Internal := Value;
  if Convert then
  begin
    Result := IConv(Value, I, Internal);
    if Result <> MV_OK then
      Exit(Note(Result, '''' + Value + ''' does not convert with ' + I + ' for ' + FieldName));
  end;
  Result := Find(AFile, F, Internal, Ids);
end;

function TMvDatabase.RenameField(const AFile, OldName, NewName: string): LongInt;
var
  F, F2: LongInt;
  O, I, D, O2, I2, D2: string;
begin
  Result := GetField(AFile, OldName, F, O, I, D);
  if Result <> MV_OK then Exit;
  if UpperAscii(OldName) <> UpperAscii(NewName) then
    if GetField(AFile, NewName, F2, O2, I2, D2) = MV_OK then
      Exit(Note(MV_BAD_ARGUMENT, 'the dictionary of ' + AFile + ' has a field ' + NewName + ' already'));
  Result := DefineField(AFile, NewName, F, O, I, D);
  if Result <> MV_OK then Exit;
  if UpperAscii(OldName) = UpperAscii(NewName) then Exit(MV_OK);
  Result := RemoveField(AFile, OldName);
end;

function TMvDatabase.SetFieldConversions(const AFile, FieldName, OConvCode, IConvCode: string): LongInt;
var
  F: LongInt;
  O, I, D: string;
begin
  Result := GetField(AFile, FieldName, F, O, I, D);
  if Result <> MV_OK then Exit;
  Result := DefineField(AFile, FieldName, F, OConvCode, IConvCode, D);
end;

function TMvDatabase.SetFieldDescription(const AFile, FieldName, Description: string): LongInt;
var
  F: LongInt;
  O, I, D: string;
begin
  Result := GetField(AFile, FieldName, F, O, I, D);
  if Result <> MV_OK then Exit;
  Result := DefineField(AFile, FieldName, F, O, I, Description);
end;

function TMvDatabase.ClearDictionary(const AFile: string): LongInt;
var
  Names: string;
  I: LongInt;
begin
  Result := ListFields(AFile, Names);
  if Result <> MV_OK then Exit;
  for I := 1 to DCount(Names, FM) do
  begin
    Result := RemoveField(AFile, Part(Names, FM, I));
    if Result <> MV_OK then Exit;
  end;
  Result := MV_OK;
end;

function TMvDatabase.CopyDictionary(const FromFile, ToFile: string; ReplaceAll: Boolean): LongInt;
var
  Text: string;
begin
  Result := ExportDictionary(FromFile, Text);
  if Result <> MV_OK then Exit;
  Result := ImportDictionary(ToFile, Text, ReplaceAll);
end;

function TMvDatabase.ExportDictionary(const AFile: string; out Text: string): LongInt;
var
  N, F, O, I, D: string;
  K: LongInt;
begin
  Text := '';
  Result := GetDictionary(AFile, N, F, O, I, D);
  if Result <> MV_OK then Exit;
  for K := 1 to DCount(N, FM) do
    Text := Text + Part(N, FM, K) + #9 + Part(F, FM, K) + #9 + Part(O, FM, K) + #9 +
            Part(I, FM, K) + #9 + Part(D, FM, K) + #10;
end;

function TMvDatabase.ImportDictionary(const AFile, Text: string; ReplaceAll: Boolean): LongInt;
var
  Lines: TStringArray;
  Cnt, P, Q, K: LongInt;
  Ln, Have, Nm, Num, Desc: string;

  function Skip(const L: string): Boolean;
  begin
    Result := (TrimSpaces(L) = '') or (Copy(LTrimSpaces(L), 1, 1) = '#');
  end;

  { digits only, 1 to 2147483647: the same in every client }
  function IsFieldNumber(const S: string): Boolean;
  var
    C: Char;
    N: Int64;
  begin
    N := 0;
    for C in S do
    begin
      if not (C in ['0'..'9']) then Exit(False);
      N := N * 10 + Ord(C) - Ord('0');
      if N > High(LongInt) then Exit(False);
    end;
    Result := N >= 1;
  end;

begin
  Lines := nil;
  Cnt := 0;
  P := 1;
  while P <= Length(Text) do
  begin
    Q := Pos(#10, Text, P);
    if Q = 0 then Q := Length(Text) + 1;
    Ln := Copy(Text, P, Q - P);
    if Copy(Ln, Length(Ln), 1) = #13 then Ln := Copy(Ln, 1, Length(Ln) - 1);
    SetLength(Lines, Cnt + 1);
    Lines[Cnt] := Ln;
    Inc(Cnt);
    P := Q + 1;
  end;
  Result := ListFields(AFile, Have);                  { the file must exist }
  if Result <> MV_OK then Exit;
  for K := 0 to Cnt - 1 do
  begin
    Ln := Lines[K];
    if Skip(Ln) then Continue;
    Nm := Part(Ln, #9, 1);
    Num := Part(Ln, #9, 2);
    if not IsValidName(Nm) then
      Exit(Note(MV_BAD_NAME, 'line ' + Str_(K + 1) + ': bad field name ''' + Nm + ''''));
    if not IsFieldNumber(Num) then
      Exit(Note(MV_BAD_ARGUMENT, 'line ' + Str_(K + 1) + ': bad field number ''' + Num + ''''));
    if not IsValidConversion(Part(Ln, #9, 3)) then
      Exit(Note(MV_BAD_CONVERSION, 'line ' + Str_(K + 1) + ': unknown conversion ' + Part(Ln, #9, 3)));
    if not IsValidConversion(Part(Ln, #9, 4)) then
      Exit(Note(MV_BAD_CONVERSION, 'line ' + Str_(K + 1) + ': unknown conversion ' + Part(Ln, #9, 4)));
    { (as the engine asks: a line it refused below would leave the dictionary half changed) }
    Desc := Part(Ln, #9, 5);
    if (not IsValidUtf8(Desc)) or (Pos(FM, Desc) > 0) or (Pos(VM, Desc) > 0) then
      Exit(Note(MV_BAD_ARGUMENT, 'line ' + Str_(K + 1) + ': a description is UTF-8 text with no field or value marks'));
  end;
  if ReplaceAll then
  begin
    Result := ClearDictionary(AFile);
    if Result <> MV_OK then Exit;
  end;
  for K := 0 to Cnt - 1 do
  begin
    Ln := Lines[K];
    if Skip(Ln) then Continue;
    Result := DefineField(AFile, Part(Ln, #9, 1), ValInt(Part(Ln, #9, 2)), Part(Ln, #9, 3),
                          Part(Ln, #9, 4), Part(Ln, #9, 5));
    if Result <> MV_OK then Exit(Note(Result, 'line ' + Str_(K + 1) + ': ' + LastError));
  end;
  Result := MV_OK;
end;

function TMvDatabase.FieldNames(const AFile: string; FieldNum: LongInt; out Names: string): LongInt;
var
  N, F, O, I, D: string;
  K: LongInt;
begin
  Names := '';
  Result := GetDictionary(AFile, N, F, O, I, D);
  if Result <> MV_OK then Exit;
  for K := 1 to DCount(N, FM) do
    if ValInt(Part(F, FM, K)) = FieldNum then Names := ReplacePart(Names, FM, -1, Part(N, FM, K));
  if Names = '' then
    Exit(Note(MV_NOT_FOUND, 'the dictionary of ' + AFile + ' names no field ' + Str_(FieldNum)));
  Result := MV_OK;
end;

function TMvDatabase.CheckRecord(const AFile, Rec: string; out Problems: string): LongInt;
var
  N, F, O, I, D, Conv, Fld, Val_, One, Shown: string;
  K, V, S: LongInt;
begin
  Problems := '';
  Result := GetDictionary(AFile, N, F, O, I, D);
  if Result <> MV_OK then Exit;
  for K := 1 to DCount(N, FM) do
  begin
    Conv := Part(O, FM, K);
    if Conv = '' then Continue;
    Fld := Extract(Rec, ValInt(Part(F, FM, K)));
    for V := 1 to DCount(Fld, VM) do
    begin
      Val_ := Part(Fld, VM, V);
      for S := 1 to DCount(Val_, SVM) do
      begin
        One := Part(Val_, SVM, S);
        if One = '' then Continue;
        if OConv(One, Conv, Shown) <> MV_OK then
          Problems := ReplacePart(Problems, FM, -1, Part(N, FM, K) + VM + Str_(V) + VM + One);
      end;
    end;
  end;
  if Problems <> '' then
    Exit(Note(MV_BAD_CONVERSION, Str_(DCount(Problems, FM)) + ' value(s) do not fit the dictionary'));
  Result := Note(MV_OK, '');
end;

{ ------------------------------------------------------------------ changes, extensions }

function TMvDatabase.Watch(const AFile: string): LongInt;
begin
  Result := Run(CMD_WATCH, [AFile]);
end;

function TMvDatabase.Unwatch(const AFile: string): LongInt;
begin
  Result := Run(CMD_UNWATCH, [AFile]);
end;

function TMvDatabase.WaitChange(WaitMs: LongInt; out Changes: string): LongInt;
begin
  Result := Run(CMD_WAITCHANGE, [Str_(WaitMs)]);
  Changes := First;
end;

function TMvDatabase.Stats(out Info: string): LongInt;
begin
  Result := Run(CMD_STATS, []);
  Info := First;
end;

function TMvDatabase.Backup(const Folder: string): LongInt;
begin
  Result := Run(CMD_BACKUP, [Folder]);
end;

function TMvDatabase.SetAudit(const AFile: string): LongInt;
begin
  Result := Run(CMD_SETAUDIT, [AFile]);
end;

function TMvDatabase.GetAudit(out AFile: string): LongInt;
begin
  Result := Run(CMD_GETAUDIT, []);
  AFile := First;
end;

function TMvDatabase.CallExtension(const Command, Args: string; out Result_: string): LongInt;
begin
  Result := Run(CMD_CALL, [Command, Args]);
  Result_ := First;
end;

function TMvDatabase.ListExtensions(out Names: string): LongInt;
begin
  Result := Run(CMD_LISTEXT, []);
  Names := First;
end;

{ ------------------------------------------------------------------ TMvRecord, TSelectList }

function MvRecord(const Rec: string): TMvRecord;
begin
  Result.Text := Rec;
end;

function TMvRecord.F(FieldNum: LongInt): string;
begin
  Result := Extract(Text, FieldNum);
end;

function TMvRecord.V(FieldNum, ValueNum: LongInt): string;
begin
  Result := Extract(Text, FieldNum, ValueNum);
end;

function TMvRecord.SV(FieldNum, ValueNum, SubNum: LongInt): string;
begin
  Result := Extract(Text, FieldNum, ValueNum, SubNum);
end;

procedure TMvRecord.SetF(FieldNum: LongInt; const Value: string);
begin
  Text := Replace(Text, FieldNum, 0, 0, Value);
end;

procedure TMvRecord.SetV(FieldNum, ValueNum: LongInt; const Value: string);
begin
  Text := Replace(Text, FieldNum, ValueNum, 0, Value);
end;

procedure TMvRecord.SetSV(FieldNum, ValueNum, SubNum: LongInt; const Value: string);
begin
  Text := Replace(Text, FieldNum, ValueNum, SubNum, Value);
end;

procedure TMvRecord.Append(FieldNum: LongInt; const Value: string);
begin
  if Extract(Text, FieldNum) = '' then Text := Replace(Text, FieldNum, 0, 0, Value)
  else Text := Replace(Text, FieldNum, -1, 0, Value);
end;

procedure TMvRecord.InsertV(FieldNum, ValueNum: LongInt; const Value: string);
begin
  Text := MvInsert(Text, FieldNum, ValueNum, 0, Value);
end;

procedure TMvRecord.RemoveF(FieldNum: LongInt);
begin
  Text := Remove(Text, FieldNum);
end;

procedure TMvRecord.RemoveV(FieldNum, ValueNum: LongInt);
begin
  Text := Remove(Text, FieldNum, ValueNum);
end;

function TMvRecord.Fields: LongInt;
begin
  Result := DCount(Text, FM);
end;

function TMvRecord.Values(FieldNum: LongInt): LongInt;
begin
  Result := DCount(Extract(Text, FieldNum), VM);
end;

function TMvRecord.Subvalues(FieldNum, ValueNum: LongInt): LongInt;
begin
  Result := DCount(Extract(Text, FieldNum, ValueNum), SVM);
end;

function TMvRecord.Find(FieldNum: LongInt; const Value: string): LongInt;
var
  P: LongInt;
begin
  if Locate(Value, Text, FieldNum, 0, P) then Result := P else Result := 0;
end;

procedure TSelectList.Load(const Ids: string);
begin
  FItems := SplitMarks(Ids, FM);
  FAt := 0;
end;

function TSelectList.SelectAll(Db: TMvDatabase; const AFile: string): LongInt;
var
  Ids: string;
begin
  Result := Db.SelectAll(AFile, Ids);
  if Result <> MV_OK then Ids := '';
  Load(Ids);
end;

function TSelectList.ReadNext(out Id: string): Boolean;
begin
  if FAt >= Length(FItems) then
  begin
    Id := '';
    Exit(False);
  end;
  Id := FItems[FAt];
  Inc(FAt);
  Result := True;
end;

procedure TSelectList.Reset;
begin
  FAt := 0;
end;

function TSelectList.Count: LongInt;
begin
  Result := Length(FItems);
end;

function TSelectList.ToList: string;
begin
  Result := Join(FItems, FM);
end;

{ ------------------------------------------------------------------ sorting and filtering }

{ A key that sorts as the number it holds: the double's bits, flipped so byte order is
  numeric order.  Anything not a number sorts after every number, as text. }
function NumberKey(const S: string): string;
var
  T, Num: string;
  IsNum, SeenDot: Boolean;
  Digits, I, Code: LongInt;
  D: Double;
  Bits: QWord;
begin
  T := TrimSpaces(S);
  IsNum := T <> '';
  Digits := 0;
  for I := 1 to Length(T) do
    if T[I] in ['0'..'9'] then Inc(Digits)
    else if (T[I] in ['-', '+']) and (I = 1) then
    else if T[I] = '.' then
    else IsNum := False;
  if not IsNum or (Digits = 0) then Exit('1' + S);
  { the value of the longest number at the start (one sign, digits, one point) }
  Num := '';
  SeenDot := False;
  for I := 1 to Length(T) do
  begin
    if T[I] = '.' then
    begin
      if SeenDot then Break;
      SeenDot := True;
    end;
    Num := Num + T[I];
  end;
  if (Num <> '') and (Num[Length(Num)] = '.') then Num := Copy(Num, 1, Length(Num) - 1);
  if (Num = '') or (Num = '-') or (Num = '+') or (Num = '-.') then Num := '0';
  if Num[1] = '+' then Num := Copy(Num, 2, MaxInt);
  if Copy(Num, 1, 1) = '.' then Num := '0' + Num;
  if Copy(Num, 1, 2) = '-.' then Num := '-0' + Copy(Num, 2, MaxInt);
  Val(Num, D, Code);
  if Code <> 0 then D := 0;
  Move(D, Bits, 8);
  if (Bits and QWord($8000000000000000)) <> 0 then Bits := not Bits
  else Bits := Bits xor QWord($8000000000000000);
  Result := '0' + IntToHex(Bits, 16);
end;

procedure SortStrings(var A: TStringArray; Lo, Hi: LongInt);
var
  I, J: LongInt;
  P, T: string;
begin
  while Lo < Hi do
  begin
    I := Lo; J := Hi;
    P := A[(Lo + Hi) div 2];
    repeat
      while CompareStr(A[I], P) < 0 do Inc(I);
      while CompareStr(A[J], P) > 0 do Dec(J);
      if I <= J then
      begin
        T := A[I]; A[I] := A[J]; A[J] := T;
        Inc(I); Dec(J);
      end;
    until I > J;
    if J - Lo < Hi - I then
    begin
      SortStrings(A, Lo, J);
      Lo := I;
    end
    else
    begin
      SortStrings(A, I, Hi);
      Hi := J;
    end;
  end;
end;

function SortIds(Db: TMvDatabase; const AFile: string; var Ids: string; FieldNum: LongInt;
  Numeric: Boolean; Descending: Boolean): LongInt;
var
  Recs, Idl, Keyed: TStringArray;
  Missing, V, K, R: string;
  I, J: LongInt;
begin
  if Ids = '' then Exit(MV_OK);
  Result := Db.ReadMany(AFile, Ids, Recs, Missing);
  if (Result <> MV_OK) and (Result <> MV_NOT_FOUND) then Exit;
  Idl := SplitMarks(Ids, FM);
  SetLength(Keyed, Length(Recs));
  for I := 0 to High(Recs) do
  begin
    V := Extract(Recs[I], FieldNum, 1);
    if Numeric then K := NumberKey(V) else K := V;
    if I <= High(Idl) then Keyed[I] := K + #0 + Idl[I] else Keyed[I] := K + #0;
  end;
  if Length(Keyed) > 1 then SortStrings(Keyed, 0, High(Keyed));
  R := '';
  for I := 0 to High(Keyed) do
  begin
    if Descending then J := High(Keyed) - I else J := I;
    if I > 0 then R := R + FM;
    R := R + Copy(Keyed[J], LastDelimiter(#0, Keyed[J]) + 1, MaxInt);
  end;
  Ids := R;
  Result := MV_OK;
end;

function FilterIds(Db: TMvDatabase; const AFile: string; var Ids: string; Keep: TMvFilter; Ctx: Pointer): LongInt;
var
  All: TSelectList;
  R, Id, Chunk, Missing, Cid: string;
  N, I, P: LongInt;
  More: Boolean;
  Recs: TStringArray;
begin
  All.Load(Ids);
  R := ''; Chunk := '';
  N := 0;
  More := True;
  while More do
  begin
    More := All.ReadNext(Id);
    if More then
    begin
      if N > 0 then Chunk := Chunk + FM;
      Chunk := Chunk + Id;
      Inc(N);
    end;
    if (N = 500) or (not More and (N > 0)) then
    begin
      Result := Db.ReadMany(AFile, Chunk, Recs, Missing);
      if (Result <> MV_OK) and (Result <> MV_NOT_FOUND) then Exit;
      for I := 0 to High(Recs) do
      begin
        Cid := Part(Chunk, FM, I + 1);
        if Locate(Cid, Missing, 0, 0, P) then Continue;
        if Keep(Cid, Recs[I], Ctx) then
        begin
          if R <> '' then R := R + FM;
          R := R + Cid;
        end;
      end;
      Chunk := '';
      N := 0;
    end;
  end;
  Ids := R;
  Result := MV_OK;
end;

initialization
  InitCriticalSection(ResolveLock);
  { a program ignores SIGPIPE; a library (libmvmini.so) leaves the host's choice alone, since it
    uses no socket }
{$IFDEF UNIX}
  if not IsLibrary then fpSignal(SIGPIPE, SignalHandler(SIG_IGN));
{$ELSE}
  { Windows: a program writes UTF-8, as on Linux, so its console shows UTF-8 while it runs (put
    back as it was when it ends); a library leaves the host's console alone }
  if not IsLibrary then
  begin
    { what it writes: the RTL gave these the console's code page as they opened, and would turn every other character
      into ?, in a redirected file too }
    SetTextCodePage(Output, CP_UTF8);
    SetTextCodePage(StdOut, CP_UTF8);
    SetTextCodePage(ErrOutput, CP_UTF8);
    SetTextCodePage(StdErr, CP_UTF8);
    ConsoleCpWas := GetConsoleOutputCP;
    if ConsoleCpWas <> 0 then
    begin
      SetConsoleOutputCP(CP_UTF8);
      SetConsoleCtrlHandler(@RestoreConsoleCp, True);
    end;
  end;
{$ENDIF}
finalization
{$IFDEF WINDOWS}
  if (not IsLibrary) and (ConsoleCpWas <> 0) then SetConsoleOutputCP(ConsoleCpWas);
{$ENDIF}
  DoneCriticalSection(ResolveLock);
end.
