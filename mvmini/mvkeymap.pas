{ The store's key map: each live key of a file, where its latest entry is in the log, and its
  value's length (TEntryLoc).  A hash table packed for size, since a file has one entry here
  per record and they are all in memory.

  THE ARENA holds the entries one after another, each 4-byte aligned:

      at(8)  vLen(4)  keyLen(1)  live(1)  key            padded to a multiple of 4

  live is 0 for a removed entry, 1 for a live one, 2 for a live one whose entry in the log has
  not had its CRC checked since the file was opened (TEntryLoc.Unchecked).

  A removed entry is marked dead and its bytes are counted; when more than half of a large
  arena is dead it is written again with only the live entries (Repack).

  THE TABLE is open addressing with linear probing over 4-byte slots: 0 empty, 1 removed
  (a tombstone), else 2 + the entry's offset / 4 (so the arena may grow to 16 GB).  It is kept
  at most 3/4 full, tombstones included, and doubled (or rebuilt at its size, to clear
  tombstones) when it would pass that.

  About 14 bytes + the key per entry in the arena and 5-11 in the table.

  A key of 1 to 255 bytes (every id the engine makes) is packed as above.  The log allows any
  length, and a journal replay can write an empty or longer key, so any other key is kept in a
  small dictionary beside the table (FOdd).

  Not thread-safe alone: the store is used holding the engine. }
unit MvKeyMap;

{$mode objfpc}{$H+}
{$Q-}{$R-}

interface

uses SysUtils, Generics.Collections;

type
  { Where a live entry is, and its value's length: enough to read the value with one read. }
  TEntryLoc = record
    At: Int64;
    VLen: LongInt;
    Unchecked: Boolean;                          { the entry's CRC is still to be checked }
  end;

  TOddMap = specialize TDictionary<string, TEntryLoc>;

  TKeyMap = class
  private
    FOdd: TOddMap;                               { keys of 0 or more than 255 bytes, if any }
    FOddKeys: array of string;                   { FOdd's keys for Next, made when first walked }
    FArena: PByte;
    FUsed, FCap, FDead: Int64;                   { arena bytes: written, allocated, in dead entries }
    FSlots: PLongWord;
    FSize: LongWord;                             { slots (a power of 2, or 0) }
    FCount: SizeInt;                             { live keys in the table (FOdd's not counted) }
    FFilled: SizeInt;                            { slots not empty: live keys and tombstones }
    function Probe(P: PByte; L: LongInt; H: LongWord; out Slot: LongWord): Boolean;
    procedure Rehash(NewSize: LongWord);
    procedure Repack;
    procedure ArenaRoom(Need: Int64);
  public
    constructor Create;
    destructor Destroy; override;
    function TryGet(const K: string; out Loc: TEntryLoc): Boolean;
    function Has(const K: string): Boolean;
    procedure Put(const K: string; const Loc: TEntryLoc);      { adds K, or sets its Loc }
    function Remove(const K: string): Boolean;                 { False: K was not there }
    procedure Clear;
    procedure Reserve(N: SizeInt);               { room for N keys without the table growing }
    function Count: SizeInt;
    { every key, in no particular order: Cur starts at 0; False after the last.  Good until the
      map is next changed. }
    function Next(var Cur: Int64; out K: string; out Loc: TEntryLoc): Boolean;
    function MemoryUsed: Int64;                  { the arena and the table as allocated, in bytes }
    function CheckMap: string;                   { '' when every invariant holds (for tests) }
  end;

implementation

const
  E_HEAD = 14;                                   { at, vLen, keyLen, live }
  MAX_SLOTS = LongWord(1) shl 30;                { the table's limit: 3/4 of it is 805 million keys }
  S_EMPTY = 0;
  S_GONE = 1;

function EntrySize(KLen: LongInt): LongInt; inline;
begin
  Result := (E_HEAD + KLen + 3) and not 3;
end;

{ FNV-1a, then a finishing mix so that keys differing only at the end spread well }
function HashKey(P: PByte; L: LongInt): LongWord; inline;
var
  I: LongInt;
begin
  Result := 2166136261;
  for I := 0 to L - 1 do Result := (Result xor P[I]) * 16777619;
  Result := Result xor (Result shr 16);
  Result := Result * $85EBCA6B;
  Result := Result xor (Result shr 13);
  Result := Result * $C2B2AE35;
  Result := Result xor (Result shr 16);
end;

constructor TKeyMap.Create;
begin
  inherited Create;
end;

destructor TKeyMap.Destroy;
begin
  Clear;
  inherited Destroy;
end;

function IsOdd(const K: string): Boolean; inline;
begin
  Result := (Length(K) = 0) or (Length(K) > 255);
end;

function TKeyMap.Count: SizeInt;
begin
  Result := FCount;
  if FOdd <> nil then Result := Result + FOdd.Count;
end;

procedure TKeyMap.Clear;
begin
  FreeAndNil(FOdd);
  FOddKeys := nil;
  if FArena <> nil then FreeMem(FArena);
  if FSlots <> nil then FreeMem(FSlots);
  FArena := nil;
  FSlots := nil;
  FUsed := 0;
  FCap := 0;
  FDead := 0;
  FSize := 0;
  FCount := 0;
  FFilled := 0;
end;

{ True: the key at P (L bytes) is in slot Slot.  False: it is not there, and Slot is where it
  would go (the first tombstone on its probe path, else the empty slot that ended it). }
function TKeyMap.Probe(P: PByte; L: LongInt; H: LongWord; out Slot: LongWord): Boolean;
var
  I, S, Tomb: LongWord;
  E: PByte;
  HaveTomb: Boolean;
begin
  I := H and (FSize - 1);
  HaveTomb := False;
  Tomb := 0;
  repeat
    S := FSlots[I];
    if S = S_EMPTY then
    begin
      if HaveTomb then Slot := Tomb else Slot := I;
      Exit(False);
    end;
    if S = S_GONE then
    begin
      if not HaveTomb then
      begin
        HaveTomb := True;
        Tomb := I;
      end;
    end
    else
    begin
      E := FArena + Int64(S - 2) * 4;
      if (E[12] = L) and (CompareByte(E[E_HEAD], P^, L) = 0) then
      begin
        Slot := I;
        Exit(True);
      end;
    end;
    I := (I + 1) and (FSize - 1);
  until False;
end;

procedure TKeyMap.Rehash(NewSize: LongWord);
var
  NewSlots: PLongWord;
  At: Int64;
  E: PByte;
  I: LongWord;
begin
  NewSlots := GetMem(SizeInt(NewSize) * SizeOf(LongWord));
  FillChar(NewSlots^, SizeInt(NewSize) * SizeOf(LongWord), 0);
  if FSlots <> nil then FreeMem(FSlots);
  FSlots := NewSlots;
  FSize := NewSize;
  At := 0;
  while At < FUsed do
  begin
    E := FArena + At;
    if E[13] <> 0 then
    begin
      I := HashKey(@E[E_HEAD], E[12]) and (FSize - 1);
      while FSlots[I] <> S_EMPTY do I := (I + 1) and (FSize - 1);
      FSlots[I] := LongWord(At div 4) + 2;
    end;
    At := At + EntrySize(E[12]);
  end;
  FFilled := FCount;
end;

{ the arena again with only its live entries, then the table to match }
procedure TKeyMap.Repack;
var
  NewArena, E: PByte;
  NewCap, At, To_: Int64;
  Sz: LongInt;
begin
  NewCap := (FUsed - FDead) + (FUsed - FDead) div 4 + 64;
  NewArena := GetMem(NewCap);
  At := 0;
  To_ := 0;
  while At < FUsed do
  begin
    E := FArena + At;
    Sz := EntrySize(E[12]);
    if E[13] <> 0 then
    begin
      Move(E^, NewArena[To_], Sz);
      To_ := To_ + Sz;
    end;
    At := At + Sz;
  end;
  FreeMem(FArena);
  FArena := NewArena;
  FCap := NewCap;
  FUsed := To_;
  FDead := 0;
  Rehash(FSize);
end;

procedure TKeyMap.ArenaRoom(Need: Int64);
var
  NewCap: Int64;
begin
  if FUsed + Need <= FCap then Exit;
  if (FUsed + Need) div 4 + 2 > High(LongWord) then
    raise Exception.Create('MvKeyMap: more than 16 GB of keys in one file');
  NewCap := FCap * 2;
  if NewCap < FUsed + Need then NewCap := FUsed + Need;
  if NewCap < 1024 then NewCap := 1024;
  if NewCap div 4 + 2 > High(LongWord) then NewCap := (Int64(High(LongWord)) - 2) * 4;
  ReallocMem(FArena, NewCap);
  FCap := NewCap;
end;

procedure TKeyMap.Reserve(N: SizeInt);
var
  Want: LongWord;
begin
  if N <= 0 then Exit;
  if Int64(N) * 4 + 4 > Int64(MAX_SLOTS) * 3 then
    raise Exception.Create('MvKeyMap: more keys than one file can hold');
  Want := 16;
  while Int64(Want) * 3 < Int64(N) * 4 + 4 do Want := Want * 2;
  if Want > FSize then Rehash(Want);
end;

function TKeyMap.TryGet(const K: string; out Loc: TEntryLoc): Boolean;
var
  Slot: LongWord;
  E: PByte;
begin
  Loc.At := 0;
  Loc.VLen := 0;
  Loc.Unchecked := False;
  if IsOdd(K) then Exit((FOdd <> nil) and FOdd.TryGetValue(K, Loc));
  if FCount = 0 then Exit(False);
  Result := Probe(PByte(K), Length(K), HashKey(PByte(K), Length(K)), Slot);
  if Result then
  begin
    E := FArena + Int64(FSlots[Slot] - 2) * 4;
    Loc.At := PInt64(E)^;
    Loc.VLen := PLongInt(E + 8)^;
    Loc.Unchecked := E[13] = 2;
  end;
end;

function TKeyMap.Has(const K: string): Boolean;
var
  Slot: LongWord;
begin
  if IsOdd(K) then Exit((FOdd <> nil) and FOdd.ContainsKey(K));
  if FCount = 0 then Exit(False);
  Result := Probe(PByte(K), Length(K), HashKey(PByte(K), Length(K)), Slot);
end;

procedure TKeyMap.Put(const K: string; const Loc: TEntryLoc);
var
  Slot: LongWord;
  H: LongWord;
  E: PByte;
  L, Sz: LongInt;
begin
  if IsOdd(K) then
  begin
    if FOdd = nil then FOdd := TOddMap.Create;
    if not FOdd.ContainsKey(K) then FOddKeys := nil;
    FOdd.AddOrSetValue(K, Loc);
    Exit;
  end;
  L := Length(K);
  if FSize = 0 then Rehash(16);
  H := HashKey(PByte(K), L);
  if Probe(PByte(K), L, H, Slot) then
  begin
    E := FArena + Int64(FSlots[Slot] - 2) * 4;
    PInt64(E)^ := Loc.At;
    PLongInt(E + 8)^ := Loc.VLen;
    if Loc.Unchecked then E[13] := 2 else E[13] := 1;
    Exit;
  end;
  { a new key: past 3/4 full, grow (or clear tombstones) first }
  if (FFilled + 1) * 4 > Int64(FSize) * 3 then
  begin
    if (FCount + 1) * 2 > Int64(FSize) then
    begin
      if FSize >= MAX_SLOTS then raise Exception.Create('MvKeyMap: more keys than one file can hold');
      Rehash(FSize * 2);
    end
    else
      Rehash(FSize);
    Probe(PByte(K), L, H, Slot);
  end;
  Sz := EntrySize(L);
  ArenaRoom(Sz);
  E := FArena + FUsed;
  PInt64(E)^ := Loc.At;
  PLongInt(E + 8)^ := Loc.VLen;
  E[12] := L;
  if Loc.Unchecked then E[13] := 2 else E[13] := 1;
  Move(PByte(K)^, E[E_HEAD], L);
  FillChar(E[E_HEAD + L], Sz - E_HEAD - L, 0);
  if FSlots[Slot] = S_EMPTY then Inc(FFilled);
  FSlots[Slot] := LongWord(FUsed div 4) + 2;
  FUsed := FUsed + Sz;
  Inc(FCount);
end;

function TKeyMap.Remove(const K: string): Boolean;
var
  Slot: LongWord;
  E: PByte;
begin
  if IsOdd(K) then
  begin
    Result := (FOdd <> nil) and FOdd.ContainsKey(K);
    if Result then
    begin
      FOdd.Remove(K);
      FOddKeys := nil;
      if FOdd.Count = 0 then FreeAndNil(FOdd);
    end;
    Exit;
  end;
  if FCount = 0 then Exit(False);
  if not Probe(PByte(K), Length(K), HashKey(PByte(K), Length(K)), Slot) then Exit(False);
  E := FArena + Int64(FSlots[Slot] - 2) * 4;
  E[13] := 0;
  FDead := FDead + EntrySize(E[12]);
  FSlots[Slot] := S_GONE;
  Dec(FCount);
  Result := True;
  if FCount = 0 then
  begin
    FreeMem(FArena);
    FreeMem(FSlots);
    FArena := nil;
    FSlots := nil;
    FUsed := 0;
    FCap := 0;
    FDead := 0;
    FSize := 0;
    FFilled := 0;
  end
  else if (FUsed > 1024 * 1024) and (FDead * 2 > FUsed) then
    Repack;
end;

function TKeyMap.Next(var Cur: Int64; out K: string; out Loc: TEntryLoc): Boolean;
var
  E: PByte;
begin
  K := '';
  Loc.At := 0;
  Loc.VLen := 0;
  Loc.Unchecked := False;
  while Cur < FUsed do
  begin
    E := FArena + Cur;
    Cur := Cur + EntrySize(E[12]);
    if E[13] <> 0 then
    begin
      SetString(K, PChar(@E[E_HEAD]), E[12]);
      Loc.At := PInt64(E)^;
      Loc.VLen := PLongInt(E + 8)^;
      Loc.Unchecked := E[13] = 2;
      Exit(True);
    end;
  end;
  { then the odd keys: Cur counts on past the arena }
  if FOdd = nil then Exit(False);
  if FOddKeys = nil then FOddKeys := FOdd.Keys.ToArray;
  if Cur - FUsed >= Length(FOddKeys) then Exit(False);
  K := FOddKeys[Cur - FUsed];
  FOdd.TryGetValue(K, Loc);
  Inc(Cur);
  Result := True;
end;

function TKeyMap.MemoryUsed: Int64;
begin
  Result := FCap + Int64(FSize) * SizeOf(LongWord);
  if FOdd <> nil then Result := Result + FOdd.Count * 64;   { roughly: these are rare }
end;

function TKeyMap.CheckMap: string;
var
  At, Live, Dead: Int64;
  E: PByte;
  I, Filled, Pointing: SizeInt;
  S, Slot: LongWord;
begin
  { the arena: sizes add up, every live entry is found where its slot says }
  At := 0;
  Live := 0;
  Dead := 0;
  while At < FUsed do
  begin
    E := FArena + At;
    if (E[12] < 1) or (At + EntrySize(E[12]) > FUsed) then Exit('an entry runs past the arena');
    if E[13] > 2 then Exit('an entry''s live byte is ' + IntToStr(E[13]));
    if E[13] <> 0 then
    begin
      Inc(Live);
      if not Probe(@E[E_HEAD], E[12], HashKey(@E[E_HEAD], E[12]), Slot) then Exit('a live key is not found');
      if FSlots[Slot] <> LongWord(At div 4) + 2 then Exit('a live key''s slot points elsewhere');
    end
    else
      Dead := Dead + EntrySize(E[12]);
    At := At + EntrySize(E[12]);
  end;
  if Live <> FCount then Exit('Count is ' + IntToStr(FCount) + ', the arena holds ' + IntToStr(Live));
  if Dead <> FDead then Exit('the dead bytes are miscounted');
  if FUsed > FCap then Exit('the arena is past its block');
  { the table: every pointing slot points at a live entry; the fill is counted right }
  Filled := 0;
  Pointing := 0;
  for I := 0 to SizeInt(FSize) - 1 do
  begin
    S := FSlots[I];
    if S = S_EMPTY then Continue;
    Inc(Filled);
    if S = S_GONE then Continue;
    Inc(Pointing);
    if (Int64(S - 2) * 4 >= FUsed) or (FArena[Int64(S - 2) * 4 + 13] = 0) then Exit('a slot points at a dead entry');
  end;
  if Pointing <> FCount then Exit('slots point at ' + IntToStr(Pointing) + ' keys, Count is ' + IntToStr(FCount));
  if Filled <> FFilled then Exit('the filled slots are miscounted');
  if (FSize > 0) and (FFilled * 4 > Int64(FSize) * 3) then Exit('the table is over 3/4 full');
  Result := '';
end;

end.
