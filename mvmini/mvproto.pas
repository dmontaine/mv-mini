{ MvProto -- the commands, the one dispatcher, and the wire format of mvmini-server (and of
  the embedded database, which runs the same dispatcher with no wire).

  Every Database call becomes a COMMAND: a list of strings, the first the command's number
  (the CMD_ numbers of unit MvMini).  A connection thread hands each request to Dispatch, and
  so does an extension handler's TSessionDb (unit MvExt), so both behave the same.

  THE WIRE (TCP or a Unix socket): each message is a FRAME
      total(4)  count(4)  ( len(4) bytes ) * count        little-endian, total = what follows it
  A request's parts are the command and its arguments; a reply's are the status, the message
  (LastError text, '' on success) and the results.  The first request of a connection is
  HELLO( token, version ); anything else first is refused and the connection closed. }
unit MvProto;

{$mode objfpc}{$H+}
{$modeswitch advancedrecords}

interface

uses SysUtils, MvMini, MvEngine;

const
  VERSION = MVMINI_VERSION;                  { the MV Mini release (MvMini) }
  SERVER_PROTOCOL = 2;                       { the wire protocol it speaks ... }
  SERVER_MIN_PROTOCOL = 1;                   { ... and the oldest it still serves }
  HELLO_FRAME = 64 * 1024;                   { the most a client may send before its token is accepted }
  MAX_PARTS = 64;                            { the most parts a frame may have }

{ A list of strings as one string -- len(4) bytes, len(4) bytes ... -- for the commands that
  carry many records in one argument (ReadMany, WriteMany).  Any bytes at all may be inside. }
function PackList(const Items: TStringArray): string;
function UnpackList(const S: string; var Items: TStringArray): Boolean;

{ Numbers, read as the protocol defines them: after spaces, '&H' hex, '&O' or '&' octal, '&B'
  binary digits, wrapping at 64 bits; else C's strtoull (white space, a sign, decimal digits,
  ULLONG_MAX on overflow whatever the sign).  0 for none.  ValInt keeps the low 32 bits.  The one parser of numbers for the server, its options and its extensions. }
function ValLng(const S: string): Int64;
function ValInt(const S: string): LongInt;
{ False when S is a whole number (spaces, a sign, digits) too large for a LongInt. }
function FitsLong(const S: string): Boolean;
{ Which arguments of a command are numbers: their places, or #0 for the last argument. }
function NumberArgs(Cmd: LongInt): string;

{ Runs one command for session Sid.  Thread-safe: it holds the engine's mutex around the
  work, and lets go of it while waiting for a lock or for changes.  Admin: the session may run
  the commands that change how the database is kept; BackupRoot: when set, Backup takes a
  plain folder name inside it.  Args may be changed (Backup's folder). }
function Dispatch(E: TEngine; Sid: LongInt; var Args: TStringArray; var Results: TStringArray;
                  var Msg: string; Admin: Boolean = True; const BackupRoot: string = ''): LongInt;

{ Wakes the sessions waiting for a lock or for changes in E, to look again.  The caller holds
  E.Mutex.  Dispatch calls it after every command that may let go of a lock or change a record;
  the service calls it when a session ends and when it stops. }
procedure WakeWaiters(E: TEngine);
{ E is about to be freed: its waiting room goes back to the pool.  No session may be waiting. }
procedure ForgetEngine(E: TEngine);

{ ---- frames }

{ The size of parts as one frame's body: what a reader checks against MAX_FRAME. }
function FrameSize(const Parts: TStringArray): Int64;
{ A whole frame, header included. }
function EncodeFrame(const Parts: TStringArray): string;
{ Splits a frame's body (everything after total) into its parts. }
function DecodeBody(P: PByte; Len: LongInt; var Parts: TStringArray): Boolean;

type
  { A frame built in place, in a buffer kept from one reply to the next. }
  TFrameOut = record
    Buf: array of Byte;
    Len: LongInt;
    Count: LongInt;
    procedure Start;
    procedure Add(const S: string);
    procedure Finish;                         { writes total and count }
    function Size: Int64;                     { the body's size so far, as FrameSize counts it }
    procedure Trim;                           { gives back a large buffer after a large reply }
  end;

implementation

uses MvExt;

function PutLE(P: PByte; V: LongWord): PByte; inline;
begin
  P[0] := V and $FF;
  P[1] := (V shr 8) and $FF;
  P[2] := (V shr 16) and $FF;
  P[3] := (V shr 24) and $FF;
  Result := P + 4;
end;

function GetLE(P: PByte): LongInt; inline;
begin
  Result := LongInt(LongWord(P[0]) or (LongWord(P[1]) shl 8) or (LongWord(P[2]) shl 16) or
                    (LongWord(P[3]) shl 24));
end;

procedure Push(var A: TStringArray; const S: string); inline;
var
  N: SizeInt;
begin
  N := Length(A);
  SetLength(A, N + 1);
  A[N] := S;
end;

function PackList(const Items: TStringArray): string;
var
  I, N: SizeInt;
  P: PByte;
begin
  N := 0;
  for I := 0 to High(Items) do Inc(N, 4 + Length(Items[I]));
  SetLength(Result, N);
  if N = 0 then Exit;
  P := PByte(@Result[1]);
  for I := 0 to High(Items) do
  begin
    P := PutLE(P, Length(Items[I]));
    if Items[I] <> '' then Move(Items[I][1], P^, Length(Items[I]));
    Inc(P, Length(Items[I]));
  end;
end;

function UnpackList(const S: string; var Items: TStringArray): Boolean;
var
  P, Ln, N: LongInt;
begin
  Items := nil;
  N := 0;
  P := 1;
  while P <= Length(S) do
  begin
    if P + 3 > Length(S) then Exit(False);
    Ln := GetLE(PByte(@S[P]));
    Inc(P, 4);
    if (Ln < 0) or (Ln > Length(S) - P + 1) then Exit(False);   { never P + Ln: it can overflow }
    if N >= Length(Items) then SetLength(Items, 2 * N + 8);
    Items[N] := Copy(S, P, Ln);
    Inc(N);
    Inc(P, Ln);
  end;
  SetLength(Items, N);
  Result := True;
end;

function ValLng(const S: string): Int64;
var
  I, N, Base, D: LongInt;
  Neg, Over: Boolean;
  V: QWord;
  C: Char;
begin
  N := Length(S);
  I := 1;
  while (I <= N) and (S[I] = ' ') do Inc(I);
  V := 0;
  if (I <= N) and (S[I] = '&') then
  begin
    { &H.. &O.. &B.., or & and octal digits }
    Inc(I);
    Base := 0;
    if I <= N then
      case S[I] of
        'h', 'H': begin Base := 16; Inc(I); end;
        'o', 'O': begin Base := 8; Inc(I); end;
        'b', 'B': begin Base := 2; Inc(I); end;
        '0'..'7': Base := 8;
      end;
    if Base = 0 then Exit(0);
    while I <= N do
    begin
      C := S[I];
      case C of
        '0'..'9': D := Ord(C) - 48;
        'a'..'f': D := Ord(C) - 87;
        'A'..'F': D := Ord(C) - 55;
      else
        Break;
      end;
      if D >= Base then Break;
      {$PUSH}{$Q-}{$R-}
      V := V * QWord(Base) + QWord(D);
      {$POP}
      Inc(I);
    end;
    Exit(Int64(V));
  end;
  { strtoull( s, 10 ) }
  while (I <= N) and (S[I] in [#9..#13, ' ']) do Inc(I);
  Neg := False;
  if (I <= N) and (S[I] in ['+', '-']) then
  begin
    Neg := S[I] = '-';
    Inc(I);
  end;
  Over := False;
  while (I <= N) and (S[I] in ['0'..'9']) do
  begin
    D := Ord(S[I]) - 48;
    if (V > QWord($1999999999999999)) or ((V = QWord($1999999999999999)) and (D > 5)) then Over := True
    else V := V * 10 + QWord(D);
    Inc(I);
  end;
  if Over then Exit(-1);                    { ULLONG_MAX }
  {$PUSH}{$Q-}{$R-}
  if Neg then V := QWord(0) - V;
  {$POP}
  Result := Int64(V);
end;

function ValInt(const S: string): LongInt;
begin
  {$PUSH}{$Q-}{$R-}
  Result := LongInt(LongWord(QWord(ValLng(S)) and $FFFFFFFF));
  {$POP}
end;

function FitsLong(const S: string): Boolean;
var
  I, J, N: LongInt;
  Negative: Boolean;
  Digits: string;
begin
  I := 1;
  N := Length(S);
  while (I <= N) and ((S[I] = ' ') or (S[I] = #9)) do Inc(I);
  Negative := False;
  if (I <= N) and ((S[I] = '-') or (S[I] = '+')) then
  begin
    Negative := S[I] = '-';
    Inc(I);
  end;
  while (I < N) and (S[I] = '0') do Inc(I);
  J := I;
  while (J <= N) and (S[J] >= '0') and (S[J] <= '9') do Inc(J);
  Digits := Copy(S, I, J - I);
  if Length(Digits) < 10 then Exit(True);
  if Length(Digits) > 10 then Exit(False);
  if Negative then Exit(Digits <= '2147483648');
  Result := Digits <= '2147483647';
end;

function NumberArgs(Cmd: LongInt): string;
begin
  case Cmd of
    CMD_READV, CMD_WRITEV, CMD_SELECTPAGE, CMD_DEFINEFIELD: Result := #3;
    CMD_CREATEINDEX, CMD_DELETEINDEX, CMD_FIND, CMD_FINDRANGE, CMD_FINDPREFIX, CMD_FINDCOUNT,
    CMD_SETFILESYNC: Result := #2;
    CMD_SETLIMITS: Result := #2#3;
    CMD_LOCK, CMD_READU, CMD_LOCKSHARED, CMD_LOCKFILE, CMD_WAITCHANGE: Result := #0;
  else
    Result := '';
  end;
end;

{ The commands that change how the database is kept, rather than what is in it: with an admin
  token set on the server, only its sessions may run them. }
function IsAdminCommand(Cmd: LongInt): Boolean;
begin
  Result := Cmd in [CMD_DELETEFILE, CMD_SETFILESYNC, CMD_SETLIMITS, CMD_BACKUP, CMD_SETAUDIT];
end;

{ A write to the audit file itself: nobody's, so the trail says only what MV Mini wrote.
  Deleting old entries (pruning the trail) is an admin's: with no admin token, any session's. }
function IsAuditWrite(E: TEngine; Cmd: LongInt; const Args: TStringArray; Admin: Boolean): Boolean;
begin
  case Cmd of
    CMD_WRITE, CMD_WRITEU, CMD_WRITEV, CMD_WRITEMANY, CMD_WRITEIF: ;
    CMD_DELETE, CMD_DELETEFILE:
      if Admin then Exit(False);
  else
    Exit(False);
  end;
  EnterCriticalSection(E.Mutex);
  try
    Result := (Length(E.AuditFile) > 0) and (Args[1] = E.AuditFile);
  finally
    LeaveCriticalSection(E.Mutex);
  end;
end;

function NowMs: Int64; inline;
begin
  Result := Int64(GetTickCount64);
end;

{ ---------------------------------------------------------------- waiting for a lock

  A session that waits for a lock (or for changes) sleeps on its engine's condition variable,
  with the engine's mutex, and is woken by every command that may let go of a lock or make a
  change (WakeWaiters), and at the latest every WAIT_CAP_MS.  Each engine gets a "room": the
  condition variable and the count of sessions sleeping on it. }

const
  CLOCK_MONOTONIC_ = 1;
  WAIT_CAP_MS = 1000;
  MAX_ROOMS = 64;

type
  TTimeSpec_ = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  PWaitRoom = ^TWaitRoom;
  TWaitRoom = record
    E: TEngine;                              { nil: free for another engine }
    Waiters: LongInt;                        { under E.Mutex }
    Cond: array[0..15] of Int64;             { pthread_cond_t: 48 bytes }
  end;

{$IFDEF UNIX}
function c_clock_gettime(Clk: LongInt; Tp: Pointer): LongInt; cdecl; external 'c' name 'clock_gettime';
function c_pthread_condattr_init(A: Pointer): LongInt; cdecl; external 'c' name 'pthread_condattr_init';
function c_pthread_condattr_setclock(A: Pointer; Clk: LongInt): LongInt; cdecl; external 'c' name 'pthread_condattr_setclock';
function c_pthread_condattr_destroy(A: Pointer): LongInt; cdecl; external 'c' name 'pthread_condattr_destroy';
function c_pthread_cond_init(C, A: Pointer): LongInt; cdecl; external 'c' name 'pthread_cond_init';
function c_pthread_cond_timedwait(C, M, T: Pointer): LongInt; cdecl; external 'c' name 'pthread_cond_timedwait';
function c_pthread_cond_broadcast(C: Pointer): LongInt; cdecl; external 'c' name 'pthread_cond_broadcast';
{$ELSE}
{ Windows: a condition variable that sleeps on the engine's critical section (FPC's
  TRTLCriticalSection is Win32's CRITICAL_SECTION), and the monotonic clock as GetTickCount64 }
procedure InitializeConditionVariable(C: Pointer); stdcall; external 'kernel32';
function SleepConditionVariableCS(C, CS: Pointer; Ms: LongWord): LongBool; stdcall; external 'kernel32';
procedure WakeAllConditionVariable(C: Pointer); stdcall; external 'kernel32';

function c_clock_gettime(Clk: LongInt; Tp: Pointer): LongInt;
var
  T: QWord;
begin
  T := GetTickCount64;
  TTimeSpec_(Tp^).tv_sec := T div 1000;
  TTimeSpec_(Tp^).tv_nsec := (T mod 1000) * 1000000;
  Result := 0;
end;

function c_pthread_condattr_init(A: Pointer): LongInt;
begin
  Result := 0;
end;

function c_pthread_condattr_setclock(A: Pointer; Clk: LongInt): LongInt;
begin
  Result := 0;
end;

function c_pthread_condattr_destroy(A: Pointer): LongInt;
begin
  Result := 0;
end;

function c_pthread_cond_init(C, A: Pointer): LongInt;
begin
  InitializeConditionVariable(C);
  Result := 0;
end;

{ until the absolute time T on c_clock_gettime's clock }
function c_pthread_cond_timedwait(C, M, T: Pointer): LongInt;
var
  Until_, Now_: Int64;
  Ms: LongWord;
begin
  Until_ := TTimeSpec_(T^).tv_sec * 1000 + TTimeSpec_(T^).tv_nsec div 1000000;
  Now_ := Int64(GetTickCount64);
  if Until_ <= Now_ then Ms := 0 else Ms := Until_ - Now_;
  SleepConditionVariableCS(C, M, Ms);
  Result := 0;
end;

function c_pthread_cond_broadcast(C: Pointer): LongInt;
begin
  WakeAllConditionVariable(C);
  Result := 0;
end;
{$ENDIF}

threadvar
  InExtension: LongInt;                      { extension commands running on this thread }

var
  Rooms: array[0..MAX_ROOMS - 1] of PWaitRoom;
  RoomCount: LongInt = 0;
  RoomLock: TRTLCriticalSection;

{ E's room, or nil when it has none (Make: give it one; nil only when every room is taken) }
function RoomOf(E: TEngine; Make: Boolean): PWaitRoom;
var
  I, N: LongInt;
  R: PWaitRoom;
  Attr: array[0..1] of Int64;
begin
  N := RoomCount;
  ReadBarrier;
  for I := 0 to N - 1 do
    if Rooms[I]^.E = E then Exit(Rooms[I]);
  if not Make then Exit(nil);
  EnterCriticalSection(RoomLock);
  try
    for I := 0 to RoomCount - 1 do
      if Rooms[I]^.E = E then Exit(Rooms[I]);
    for I := 0 to RoomCount - 1 do
      if Rooms[I]^.E = nil then
      begin
        Rooms[I]^.Waiters := 0;
        Rooms[I]^.E := E;
        Exit(Rooms[I]);
      end;
    if RoomCount >= MAX_ROOMS then Exit(nil);
    New(R);
    FillChar(R^, SizeOf(R^), 0);
    c_pthread_condattr_init(@Attr[0]);
    c_pthread_condattr_setclock(@Attr[0], CLOCK_MONOTONIC_);
    c_pthread_cond_init(@R^.Cond[0], @Attr[0]);
    c_pthread_condattr_destroy(@Attr[0]);
    R^.E := E;
    Rooms[RoomCount] := R;
    WriteBarrier;
    Inc(RoomCount);
    Result := R;
  finally
    LeaveCriticalSection(RoomLock);
  end;
end;

procedure WakeWaiters(E: TEngine);
var
  R: PWaitRoom;
begin
  R := RoomOf(E, False);
  if (R <> nil) and (R^.Waiters > 0) then c_pthread_cond_broadcast(@R^.Cond[0]);
end;

procedure ForgetEngine(E: TEngine);
var
  R: PWaitRoom;
begin
  R := RoomOf(E, False);
  if R <> nil then
  begin
    EnterCriticalSection(RoomLock);
    R^.E := nil;
    LeaveCriticalSection(RoomLock);
  end;
end;

{ Sleeps, holding E.Mutex on entry and on return, until woken, Deadline (NowMs's clock) or
  WAIT_CAP_MS from now.  R nil (no room): lets go of the mutex and sleeps Pause ms. }
procedure WaitAWhile(E: TEngine; R: PWaitRoom; Deadline: Int64; var Pause: LongInt);
var
  Ms: Int64;
  Ts: TTimeSpec_;
begin
  if R = nil then
  begin
    LeaveCriticalSection(E.Mutex);
    try
      Sleep(Pause);                     { 1, 2, 4, 8, 16, 16 ... ms }
      if Pause < 16 then Pause := Pause * 2;
    finally
      EnterCriticalSection(E.Mutex);
    end;
    Exit;
  end;
  Ms := Deadline - NowMs;
  if Ms > WAIT_CAP_MS then Ms := WAIT_CAP_MS;
  if Ms < 1 then Ms := 1;
  c_clock_gettime(CLOCK_MONOTONIC_, @Ts);
  Inc(Ts.tv_sec, Ms div 1000);
  Inc(Ts.tv_nsec, (Ms mod 1000) * 1000000);
  if Ts.tv_nsec >= 1000000000 then
  begin
    Inc(Ts.tv_sec);
    Dec(Ts.tv_nsec, 1000000000);
  end;
  Inc(R^.Waiters);
  c_pthread_cond_timedwait(@R^.Cond[0], @E.Mutex, @Ts);   { EINTR is not returned; a spurious wake is fine }
  Dec(R^.Waiters);
end;

{ The commands that neither let go of a lock nor change a record: no waiter need look again
  after them. }
function LeavesLocks(Cmd: LongInt): Boolean;
begin
  case Cmd of
    CMD_PING, CMD_LISTFILES, CMD_READ, CMD_EXISTS, CMD_READV, CMD_SELECT, CMD_SELECTPAGE,
    CMD_COUNT, CMD_READMANY, CMD_READSTAMP, CMD_INTXN, CMD_LISTINDEXES, CMD_FIND, CMD_FINDRANGE,
    CMD_FINDPREFIX, CMD_FINDCOUNT, CMD_GETFIELD, CMD_LISTFIELDS, CMD_GETDICT, CMD_STATS,
    CMD_FILEINFO, CMD_GETAUDIT:
      Result := True;
  else
    Result := False;
  end;
end;

{ ---------------------------------------------------------------- the dispatcher }

{ a backup holds the engine only while it notes what to copy (see BACKUP in MvEngine) }
function RunBackup(E: TEngine; var Args: TStringArray; var Msg: string): LongInt;
var
  Plan: TBackupPlan;
  St: LongInt;
  Ticket: Int64;
  M: string;
begin
  Ticket := 0;
  Plan := TBackupPlan.Create;
  try
    EnterCriticalSection(E.Mutex);
    try
      Inc(E.Commands);
      E.LastMsg := '';
      St := MV_IO;
      if E.Failed then
        Msg := E.FailMsg
      else
      begin
        St := E.BackupBegin(Args[1], Plan);
        if St <> MV_OK then Msg := E.LastMsg;
      end;
    finally
      Ticket := E.DurableTicket;
      LeaveCriticalSection(E.Mutex);
    end;
    { what the copy takes is on the disk first (GROUP COMMIT in mvengine.pas) }
    if (St = MV_OK) and (Ticket <> 0) and (InExtension = 0) then
    begin
      M := '';
      if E.WaitDurable(Ticket, M) <> MV_OK then
      begin
        Msg := M;
        St := MV_IO;
      end;
    end;
    if St = MV_OK then St := BackupCopy(Plan, Msg);
  finally
    Plan.Free;
  end;
  Result := St;
end;

{ commands that may wait: try; sleep on the engine's condition variable; try again until the
  deadline }
function RunWaiting(E: TEngine; Sid, Cmd, N: LongInt; var Args, Results: TStringArray; var Msg: string;
                    out Ticket: Int64): LongInt;
var
  St, First_, Pause: LongInt;
  QKey, Rec, Q: string;
  Deadline: Int64;
  Queued, Done_: Boolean;
  R: PWaitRoom;
begin
  Ticket := 0;
  Deadline := NowMs + Int64(ValInt(Args[N]));
  St := MV_OK;
  { the lock's queue (see LOCK QUEUES in MvEngine): a record's lock, or the whole file's }
  QKey := '';
  if Cmd = CMD_LOCKFILE then
    QKey := #1 + Args[1]
  else if Cmd <> CMD_WAITCHANGE then
    QKey := Args[1] + #0 + Args[2];
  Queued := False;
  Pause := 1;
  R := RoomOf(E, True);
  EnterCriticalSection(E.Mutex);
  try
    repeat
      Results := nil;
      Inc(E.Commands);
      E.LastMsg := '';
      if E.Failed then
      begin
        if Queued then
        begin
          E.WaitLeave(QKey, Sid);
          WakeWaiters(E);
        end;
        Msg := E.FailMsg;
        Exit(MV_IO);
      end;
      First_ := 0;
      if Length(QKey) > 0 then First_ := E.WaitFirst(QKey);
      if (First_ <> 0) and (First_ <> Sid) then
      begin
        { someone is ahead in line }
        St := MV_LOCKED;
        E.LastMsg := 'another session is waiting for this lock first';
        if ((Cmd = CMD_LOCK) or (Cmd = CMD_READU)) and E.HoldsShared(Sid, QKey) and
           E.WaitingSharer(Sid, QKey) then
        begin
          { two sharers each waiting for the other: refuse now rather than at the deadline }
          if Queued then
          begin
            E.WaitLeave(QKey, Sid);
            WakeWaiters(E);
          end;
          Msg := 'record ' + Args[2] + ' in ' + Args[1] + ': another session that shares its lock is ' +
                 'waiting to lock it too, so waiting would never end; let go of the shared lock first';
          Exit(MV_LOCKED);
        end;
      end
      else
        case Cmd of
          CMD_LOCK: St := E.TryLock(Sid, Args[1], Args[2]);
          CMD_LOCKSHARED: St := E.TryLockShared(Sid, Args[1], Args[2]);
          CMD_LOCKFILE: St := E.TryLockFile(Sid, Args[1]);
          CMD_READU:
            begin
              St := E.TryLock(Sid, Args[1], Args[2]);
              if St = MV_OK then
              begin
                Rec := '';
                St := E.Read(Sid, Args[1], Args[2], Rec);
                Push(Results, Rec);
              end;
            end;
          CMD_WAITCHANGE:
            begin
              Q := E.TakeChanges(Sid);
              Push(Results, Q);
              if Length(Q) > 0 then St := MV_OK else St := MV_LOCKED;   { MV_LOCKED here: "nothing yet" }
            end;
        end;
      Done_ := (St <> MV_LOCKED) or (NowMs >= Deadline);
      if Length(QKey) > 0 then
      begin
        if Done_ then
        begin
          if Queued then
          begin
            E.WaitLeave(QKey, Sid);
            WakeWaiters(E);                 { the next in line may go now (or share) }
          end;
        end
        else if not Queued then
        begin
          E.WaitJoin(QKey, Sid);
          Queued := True;
        end;
      end;
      if St <> MV_OK then Msg := E.LastMsg;
      if Done_ then Break;
      WaitAWhile(E, R, Deadline, Pause);
    until False;
  finally
    Ticket := E.DurableTicket;
    LeaveCriticalSection(E.Mutex);
  end;
  if Cmd = CMD_WAITCHANGE then
  begin
    Msg := '';
    Exit(MV_OK);                          { no changes before the deadline: an empty list }
  end;
  Result := St;
end;

{ every other command: one hold of the mutex.  (A group commit would go here.) }
function RunCommand(E: TEngine; Sid, Cmd: LongInt; var Args, Results: TStringArray; var Msg: string;
                    out Ticket: Int64): LongInt;
var
  St, Cnt, I: LongInt;
  R, R2: string;
  L1, L2: TStringArray;
begin
  St := MV_OK;
  R := '';
  R2 := '';
  Cnt := 0;
  L1 := nil;
  L2 := nil;
  Ticket := 0;
  EnterCriticalSection(E.Mutex);
  try
    Inc(E.Commands);
    E.LastMsg := '';                      { never another session's message }
    if E.Failed and (Cmd <> CMD_STATS) then
    begin
      Msg := E.FailMsg;
      Exit(MV_IO);
    end;
    try
      case Cmd of
        CMD_PING: begin St := MV_OK; Push(Results, VERSION); end;
        CMD_CREATEFILE: St := E.CreateFile(Args[1]);
        CMD_DELETEFILE: St := E.DeleteFile(Args[1]);
        CMD_LISTFILES: begin St := E.ListFiles(R); Push(Results, R); end;
        CMD_COMPACT: St := E.CompactFile(Args[1]);
        CMD_READ: begin St := E.Read(Sid, Args[1], Args[2], R); Push(Results, R); end;
        CMD_WRITE: St := E.Write(Sid, Args[1], Args[2], Args[3], False);
        CMD_WRITEU: St := E.Write(Sid, Args[1], Args[2], Args[3], True);
        CMD_DELETE: St := E.DeleteRecord(Sid, Args[1], Args[2]);
        CMD_EXISTS: St := E.Exists(Sid, Args[1], Args[2]);
        CMD_READV: begin St := E.ReadV(Sid, Args[1], Args[2], ValInt(Args[3]), R); Push(Results, R); end;
        CMD_WRITEV: St := E.WriteV(Sid, Args[1], Args[2], ValInt(Args[3]), Args[4]);
        CMD_SELECT: begin St := E.SelectIds(Args[1], R); Push(Results, R); end;
        CMD_SELECTPAGE: begin St := E.SelectPage(Args[1], Args[2], ValInt(Args[3]), R); Push(Results, R); end;
        CMD_COUNT: begin St := E.CountRecords(Args[1], Cnt); Push(Results, IntToStr(Cnt)); end;
        CMD_NEXTID: begin St := E.NextId(Args[1], R); Push(Results, R); end;
        CMD_READMANY:
          if not UnpackList(Args[2], L1) then
          begin
            St := MV_PROTOCOL;
            E.LastMsg := 'bad id list';
          end
          else
          begin
            St := E.ReadMany(Sid, Args[1], L1, L2, R);
            Push(Results, PackList(L2));
            Push(Results, R);
          end;
        CMD_WRITEMANY:
          if (not UnpackList(Args[2], L1)) or (not UnpackList(Args[3], L2)) then
          begin
            St := MV_PROTOCOL;
            E.LastMsg := 'bad record list';
          end
          else
            St := E.WriteMany(Sid, Args[1], L1, L2);
        CMD_READSTAMP: begin St := E.ReadStamp(Sid, Args[1], Args[2], R, R2); Push(Results, R); Push(Results, R2); end;
        CMD_WRITEIF: St := E.WriteIf(Sid, Args[1], Args[2], Args[3], Args[4]);
        CMD_BEGIN: St := E.BeginTxn(Sid);
        CMD_COMMIT: St := E.CommitTxn(Sid);
        CMD_ROLLBACK: St := E.RollbackTxn(Sid);
        CMD_INTXN:
          begin
            St := MV_OK;
            if E.InTxn(Sid) then Push(Results, '1') else Push(Results, '0');
          end;
        CMD_UNLOCK: St := E.Unlock(Sid, Args[1], Args[2]);
        CMD_UNLOCKFILE: St := E.UnlockFile(Sid, Args[1]);
        CMD_UNLOCKALL: begin E.UnlockAll(Sid); St := MV_OK; end;
        CMD_CREATEINDEX: St := E.CreateIndex(Args[1], ValInt(Args[2]), Args[3]);
        CMD_DELETEINDEX: St := E.DeleteIndex(Args[1], ValInt(Args[2]));
        CMD_LISTINDEXES: begin St := E.ListIndexes(Args[1], R, R2); Push(Results, R); Push(Results, R2); end;
        CMD_FIND: begin St := E.Find(Args[1], ValInt(Args[2]), Args[3], R); Push(Results, R); end;
        CMD_FINDRANGE: begin St := E.FindRange(Args[1], ValInt(Args[2]), Args[3], Args[4], R); Push(Results, R); end;
        CMD_FINDPREFIX: begin St := E.FindPrefix(Args[1], ValInt(Args[2]), Args[3], R); Push(Results, R); end;
        CMD_FINDCOUNT:
          begin
            St := E.FindCount(Args[1], ValInt(Args[2]), Args[3], Args[4], Args[5], Cnt);
            Push(Results, IntToStr(Cnt));
          end;
        CMD_DEFINEFIELD: St := E.DefineField(Args[1], Args[2], ValInt(Args[3]), Args[4], Args[5], Args[6]);
        CMD_REMOVEFIELD: St := E.RemoveField(Args[1], Args[2]);
        CMD_GETFIELD: begin St := E.GetField(Args[1], Args[2], R); Push(Results, R); end;
        CMD_LISTFIELDS: begin St := E.ListFields(Args[1], R); Push(Results, R); end;
        CMD_GETDICT:
          begin
            St := E.GetDict(Args[1], L1);
            for I := 0 to High(L1) do Push(Results, L1[I]);
          end;
        CMD_WATCH: St := E.Watch(Sid, Args[1]);
        CMD_UNWATCH: St := E.Unwatch(Sid, Args[1]);
        CMD_STATS: begin St := E.Stats(R); Push(Results, R); end;
        CMD_SETFILESYNC: St := E.SetFileSync(Args[1], ValInt(Args[2]));
        CMD_SETLIMITS: St := E.SetLimits(Args[1], ValInt(Args[2]), ValInt(Args[3]));
        CMD_FILEINFO: begin St := E.FileInfo(Args[1], R); Push(Results, R); end;
        CMD_NEXTSEQ: begin St := E.NextSeq(Args[1], R); Push(Results, R); end;
        CMD_SETSEQ: St := E.SetSeq(Args[1], Args[2]);
        CMD_SETAUDIT: St := E.SetAudit(Args[1]);
        CMD_GETAUDIT: begin St := MV_OK; Push(Results, E.AuditFile); end;
      end;
      if St <> MV_OK then Msg := E.LastMsg;
    finally
      { whatever happened, a session waiting for a lock this one let go of looks again }
      if not LeavesLocks(Cmd) then WakeWaiters(E);
    end;
  finally
    Ticket := E.DurableTicket;            { reads too: no client sees what a crash could take away }
    LeaveCriticalSection(E.Mutex);
  end;
  Result := St;
end;

{ GROUP COMMIT (see mvengine.pas): the answer waits until every write made before the command
  ended is on the disk; a failed flush answers MV_IO instead.  Inside an extension command the
  calls do not wait one by one: the command waits once, at its end. }
procedure AwaitDurable(E: TEngine; Ticket: Int64; var St: LongInt; var Results: TStringArray; var Msg: string);
var
  M: string;
begin
  if (Ticket = 0) or (InExtension > 0) then Exit;
  M := '';
  if E.WaitDurable(Ticket, M) <> MV_OK then
  begin
    St := MV_IO;
    Msg := M;
    Results := nil;
  end;
end;

function Dispatch(E: TEngine; Sid: LongInt; var Args: TStringArray; var Results: TStringArray;
                  var Msg: string; Admin: Boolean; const BackupRoot: string): LongInt;
var
  Cmd, N, Need, K, At, St: LongInt;
  Numbers, Res1: string;
  Ticket: Int64;
begin
  Results := nil;
  Msg := '';
  if Length(Args) < 1 then
  begin
    Msg := 'empty command';
    Exit(MV_PROTOCOL);
  end;
  Cmd := ValInt(Args[0]);
  N := Length(Args) - 1;
  case Cmd of
    CMD_LISTFILES, CMD_UNLOCKALL, CMD_LISTEXT, CMD_PING, CMD_BEGIN, CMD_COMMIT, CMD_ROLLBACK,
    CMD_INTXN, CMD_STATS, CMD_GETAUDIT:
      Need := 0;
    CMD_CREATEFILE, CMD_DELETEFILE, CMD_COMPACT, CMD_SELECT, CMD_COUNT, CMD_NEXTID,
    CMD_LISTINDEXES, CMD_LISTFIELDS, CMD_UNLOCKFILE, CMD_WATCH, CMD_UNWATCH, CMD_WAITCHANGE,
    CMD_FILEINFO, CMD_NEXTSEQ, CMD_GETDICT, CMD_BACKUP, CMD_SETAUDIT:
      Need := 1;
    CMD_READ, CMD_DELETE, CMD_EXISTS, CMD_UNLOCK, CMD_DELETEINDEX, CMD_REMOVEFIELD, CMD_GETFIELD,
    CMD_CALL, CMD_READMANY, CMD_READSTAMP, CMD_LOCKFILE, CMD_SETFILESYNC, CMD_SETSEQ:
      Need := 2;
    CMD_READU, CMD_WRITE, CMD_WRITEU, CMD_READV, CMD_LOCK, CMD_FIND, CMD_CREATEINDEX, CMD_WRITEMANY,
    CMD_SELECTPAGE, CMD_FINDPREFIX, CMD_LOCKSHARED, CMD_SETLIMITS:
      Need := 3;
    CMD_WRITEV, CMD_WRITEIF, CMD_FINDRANGE:
      Need := 4;
    CMD_FINDCOUNT:
      Need := 5;
    CMD_DEFINEFIELD:
      Need := 6;
  else
    Msg := 'unknown command ' + IntToStr(Cmd);
    Exit(MV_PROTOCOL);
  end;
  if N <> Need then
  begin
    Msg := 'command ' + IntToStr(Cmd) + ' takes ' + IntToStr(Need) + ' arguments, not ' + IntToStr(N);
    Exit(MV_PROTOCOL);
  end;
  Numbers := NumberArgs(Cmd);
  for K := 1 to Length(Numbers) do
  begin
    At := Ord(Numbers[K]);
    if At = 0 then At := N;
    if not FitsLong(Args[At]) then
    begin
      Msg := 'the number ' + Args[At] + ' is out of range (at most 2147483647)';
      Exit(MV_BAD_ARGUMENT);
    end;
  end;

  if (not Admin) and IsAdminCommand(Cmd) then
  begin
    Msg := 'this command needs the server''s admin token';
    Exit(MV_DENIED);
  end;
  if (Cmd = CMD_BACKUP) and (Length(BackupRoot) > 0) then
  begin
    if not IsValidName(Args[1]) then
    begin
      Msg := 'a backup through the service is a plain folder name, made inside the server''s backup folder';
      Exit(MV_BAD_NAME);
    end;
{$IFDEF WINDOWS}
    if MvEngine.IsDeviceName(Args[1]) then
    begin
      Msg := Args[1] + ' is a Windows device name, not a folder name';
      Exit(MV_BAD_NAME);
    end;
    if Args[1][Length(Args[1])] = '.' then
    begin
      Msg := 'on Windows a folder name may not end in a dot (' + Args[1] + ' would be made without it)';
      Exit(MV_BAD_NAME);
    end;
{$ENDIF}
    Args[1] := BackupRoot + '/' + Args[1];
  end;
  if IsAuditWrite(E, Cmd, Args, Admin) then
  begin
    Msg := 'the audit file is written by MV Mini alone; only an admin session may delete from it';
    Exit(MV_DENIED);
  end;

  case Cmd of
    CMD_BACKUP:
      Result := RunBackup(E, Args, Msg);
    CMD_CALL:
      begin
        { an extension command: its handler runs as this session, outside the mutex -- every
          Database call it makes takes the mutex for itself, as a client's call would; the
          command waits for the disk once, at its end }
        Res1 := '';
        Inc(InExtension);
        try
          St := RunExtension(E, Sid, Args[1], Args[2], Res1, Msg);
        finally
          Dec(InExtension);
        end;
        Push(Results, Res1);
        if InExtension = 0 then
        begin
          EnterCriticalSection(E.Mutex);
          try
            Ticket := E.DurableTicket;
          finally
            LeaveCriticalSection(E.Mutex);
          end;
          AwaitDurable(E, Ticket, St, Results, Msg);
        end;
        Result := St;
      end;
    CMD_LISTEXT:
      begin
        Push(Results, ExtensionNames);
        Result := MV_OK;
      end;
    CMD_LOCK, CMD_READU, CMD_LOCKSHARED, CMD_LOCKFILE, CMD_WAITCHANGE:
      begin
        St := RunWaiting(E, Sid, Cmd, N, Args, Results, Msg, Ticket);
        AwaitDurable(E, Ticket, St, Results, Msg);
        Result := St;
      end;
  else
    St := RunCommand(E, Sid, Cmd, Args, Results, Msg, Ticket);
    AwaitDurable(E, Ticket, St, Results, Msg);
    Result := St;
  end;
end;

{ ---------------------------------------------------------------- frames }

function FrameSize(const Parts: TStringArray): Int64;
var
  I: SizeInt;
begin
  Result := 4;
  for I := 0 to High(Parts) do Inc(Result, 4 + Length(Parts[I]));
end;

function EncodeFrame(const Parts: TStringArray): string;
var
  I: SizeInt;
  P: PByte;
  Total: Int64;
begin
  Total := FrameSize(Parts);
  SetLength(Result, Total + 4);
  P := PByte(@Result[1]);
  P := PutLE(P, LongWord(Total));
  P := PutLE(P, Length(Parts));
  for I := 0 to High(Parts) do
  begin
    P := PutLE(P, Length(Parts[I]));
    if Parts[I] <> '' then Move(Parts[I][1], P^, Length(Parts[I]));
    Inc(P, Length(Parts[I]));
  end;
end;

function DecodeBody(P: PByte; Len: LongInt; var Parts: TStringArray): Boolean;
var
  Cnt, I, Q, Ln: LongInt;
begin
  if Len < 4 then
  begin
    Parts := nil;
    Exit(False);
  end;
  Cnt := GetLE(P);
  if (Cnt < 0) or (Cnt > MAX_PARTS) then
  begin
    Parts := nil;
    Exit(False);
  end;
  if Length(Parts) <> Cnt then SetLength(Parts, Cnt);
  Q := 4;                                  { offset of the next length }
  for I := 0 to Cnt - 1 do
  begin
    if Q + 4 > Len then begin SetLength(Parts, I); Exit(False); end;
    Ln := GetLE(P + Q);
    Inc(Q, 4);
    if (Ln < 0) or (Ln > Len - Q) then begin SetLength(Parts, I); Exit(False); end;  { never Q + Ln: it can overflow }
    SetString(Parts[I], PChar(P + Q), Ln);
    Inc(Q, Ln);
  end;
  Result := Q = Len;
end;

procedure TFrameOut.Start;
begin
  if Length(Buf) < 4096 then SetLength(Buf, 4096);
  Len := 8;
  Count := 0;
end;

procedure TFrameOut.Add(const S: string);
var
  Need, Cap: Int64;
begin
  Need := Int64(Len) + 4 + Length(S);
  if Need > Length(Buf) then
  begin
    Cap := 2 * Int64(Length(Buf));
    if Cap < Need then Cap := Need;
    if Cap > MAX_FRAME + 4 then Cap := Need;   { a reply that large is refused anyway: no slack }
    SetLength(Buf, Cap);
  end;
  PutLE(@Buf[Len], Length(S));
  if S <> '' then Move(S[1], Buf[Len + 4], Length(S));
  Inc(Len, 4 + Length(S));
  Inc(Count);
end;

procedure TFrameOut.Finish;
begin
  PutLE(@Buf[0], LongWord(Len - 4));
  PutLE(@Buf[4], LongWord(Count));
end;

function TFrameOut.Size: Int64;
begin
  Result := Int64(Len) - 4;
end;

procedure TFrameOut.Trim;
begin
  if Length(Buf) > 1024 * 1024 then SetLength(Buf, 64 * 1024);
end;

initialization
  InitCriticalSection(RoomLock);
end.
