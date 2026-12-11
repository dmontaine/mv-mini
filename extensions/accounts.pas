{ accounts -- an example MV Mini extension: ACCOUNTS.TRANSFER moves money between two
  accounts on the server, in one round trip, as one transaction.

      args     from account  FM  to account  FM  amount (whole cents)  FM  note
      result   the new LEDGER entry's id
      status   MV_OK; INSUFFICIENT (MV_USER + 1) when the from account has too little;
               MV_NOT_FOUND for an unknown account; MV_LOCKED when another session holds
               an account for more than two seconds

  Files: ACCOUNTS (1 balance in cents, 2 number of transfers in, 3 number out) and LEDGER
  (1 from, 2 to, 3 amount, 4 note, 5 date, 6 time) -- the layout mvbank uses, so
  `mvbank --server-side` runs its transfers through this command.

  What it shows: locking two records in a fixed order (the lower id first, so two transfers
  the other way round can never wait for each other), and a transaction, so the ledger entry
  and both balances are stored together or not at all -- even if the server stops half way.
  Called inside the caller's transaction it works in that one, and leaves the commit (or the
  rollback) to the caller; a failure undoes only what the transfer did. }
unit Accounts;

{$mode objfpc}{$H+}

interface

uses SysUtils, MvMini, MvEngine, MvExt, ExtUtil;

const
  INSUFFICIENT = MV_USER + 1;

function Transfer(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
{ Registers ACCOUNTS.TRANSFER.  Call once at startup, before Serve. }
procedure Register;

implementation

{ A failed transfer undoes only its own work: the writes it made inside the caller's
  transaction (written back as they were), its own transaction (rolled back), and the two
  account locks.  The caller's transaction and its other locks are left as they were. }
function Fail(Db: TMvDatabase; var Msg: string; St: LongInt; const Why: string; Own: Boolean;
              const A, B, OldA, OldB: string; WroteA, WroteB: Boolean): LongInt;
begin
  if Own then
  begin
    if Db.InTransaction then Db.Rollback;
  end
  else
  begin
    if WroteB then Db.Write('ACCOUNTS', B, OldB);
    if WroteA then Db.Write('ACCOUNTS', A, OldA);
  end;
  Db.Unlock('ACCOUNTS', A);
  Db.Unlock('ACCOUNTS', B);
  Msg := Why;
  Result := St;
end;

function Transfer(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
var
  A, B, Note, First_, Second_, Ra, Rb, OldA, OldB, Entry, Tmp: string;
  Amount, Balance: Int64;
  St: LongInt;
  Own, WroteA, WroteB: Boolean;
begin
  A := Extract(Args, 1);
  B := Extract(Args, 2);
  Amount := ValLng(Extract(Args, 3));
  Note := Extract(Args, 4);
  if (A = '') or (B = '') or (A = B) or (Amount < 1) then
  begin
    Msg := 'ACCOUNTS.TRANSFER takes two different accounts and an amount of at least 1';
    Exit(MV_BAD_ARGUMENT);
  end;
  { inside the caller's transaction, when it has one: then the caller commits or rolls back }
  Own := not Db.InTransaction;
  WroteA := False;
  WroteB := False;
  Ra := '';
  Rb := '';

  { lock both, the lower id first }
  First_ := A; Second_ := B;
  if IdLess(B, A) then begin Tmp := First_; First_ := Second_; Second_ := Tmp; end;
  St := Db.Lock('ACCOUNTS', First_, 2000);
  if St = MV_OK then St := Db.Lock('ACCOUNTS', Second_, 2000);
  if St <> MV_OK then Exit(Fail(Db, Msg, St, Db.LastError, Own, A, B, Ra, Rb, WroteA, WroteB));

  St := Db.Read('ACCOUNTS', A, Ra);
  if St = MV_OK then St := Db.Read('ACCOUNTS', B, Rb);
  if St <> MV_OK then Exit(Fail(Db, Msg, St, Db.LastError, Own, A, B, Ra, Rb, WroteA, WroteB));
  OldA := Ra;
  OldB := Rb;
  Balance := ValLng(Extract(Ra, 1));
  if Balance < Amount then
    Exit(Fail(Db, Msg, INSUFFICIENT, 'account ' + A + ' holds ' + IntToStr(Balance) + ', not ' + IntToStr(Amount),
              Own, A, B, OldA, OldB, WroteA, WroteB));

  St := Db.NextId('LEDGER', Entry);
  if St <> MV_OK then Exit(Fail(Db, Msg, St, Db.LastError, Own, A, B, OldA, OldB, WroteA, WroteB));
  Ra := Replace(Ra, 1, 0, 0, IntToStr(Balance - Amount));
  Ra := Replace(Ra, 3, 0, 0, IntToStr(ValLng(Extract(Ra, 3)) + 1));
  Rb := Replace(Rb, 1, 0, 0, IntToStr(ValLng(Extract(Rb, 1)) + Amount));
  Rb := Replace(Rb, 2, 0, 0, IntToStr(ValLng(Extract(Rb, 2)) + 1));

  { three writes, one transaction; each Write releases its lock when Commit stores it }
  St := MV_OK;
  if Own then St := Db.BeginTransaction;
  if St = MV_OK then
  begin
    St := Db.Write('ACCOUNTS', A, Ra);
    WroteA := St = MV_OK;
  end;
  if St = MV_OK then
  begin
    St := Db.Write('ACCOUNTS', B, Rb);
    WroteB := St = MV_OK;
  end;
  if St = MV_OK then
    St := Db.Write('LEDGER', Entry, A + FM + B + FM + IntToStr(Amount) + FM + Note + FM +
                   IntToStr(Today) + FM + IntToStr(TimeNow div 60 * 60));    { the time to the minute, as MT reads HH:MM }
  if (St = MV_OK) and Own then St := Db.Commit;
  if St <> MV_OK then Exit(Fail(Db, Msg, St, Db.LastError, Own, A, B, OldA, OldB, WroteA, WroteB));
  Result_ := Entry;
  Result := MV_OK;
end;

procedure Register;
begin
  RegisterExtension('ACCOUNTS.TRANSFER', @Transfer);
end;

end.
