{ An ordered set of byte strings in a B+tree of packed pages: the engine's indexes (TIndexTree
  in mvengine.pas).

  LEAF PAGES hold up to LEAF_MAX keys in one block of memory: each key as len(4) and its bytes,
  appended in the order they came, and an array of offsets into the block in key order.  A
  removed key leaves a hole, reclaimed when the block is next grown or the page is split.  A
  page also splits when its keys pass LEAF_BYTES (a page with one very long key is simply
  large).  The leaves are linked in key order, so a cursor walks them without the tree.

  INNER PAGES hold up to INNER_MAX children and the separators between them.  Seps[i] is a
  string with every key under Kids[i] < Seps[i] <= every key under Kids[i + 1]: the shortest
  such string, so separators stay short even when keys share long prefixes.  Cnt[i] is how many
  keys are under Kids[i], so Rank (how many keys are below K) is one descent, and a count of
  the keys in a range two.

  REMOVING never leaves an empty page below the root.  A page under a quarter full is merged
  with a sibling when the two fit in three quarters of a page; otherwise it stays as it is
  (every leaf is still at the same depth, and lookups don't care how full a page is).

  About 15 bytes per key beside the key's own bytes, few allocations, and neighbouring keys
  next to each other in memory.

  Not thread-safe alone: the engine's mutex covers it.  A cursor is good until the tree is
  next changed. }
unit MvBTree;

{$mode objfpc}{$H+}
{$modeswitch advancedrecords}
{$Q-}{$R-}

interface

uses SysUtils;

const
  LEAF_MAX = 256;
  LEAF_BYTES = 16384;
  INNER_MAX = 128;

type
  { A position in the tree: a key, or past the last one (not Valid). }
  TBtCursor = record
    Leaf: Pointer;
    I: LongInt;
    function Valid: Boolean; inline;
    function Key: string;
    function HasPrefix(const P: string): Boolean;
    procedure Next;
    { without copying the whole key (positions 1-based, as Copy's): its bytes from From on; the
      position of the first chr( 0 ) at or after From (0: none); and its bytes From .. From +
      Len - 1 compared with S as ByteCmp would }
    function Tail(From: LongInt): string;
    { Tail without a copy: where those bytes are, and N their count; good until the tree is
      next changed }
    function Bytes(From: LongInt; out N: LongInt): PByte;
    function ZeroAt(From: LongInt): LongInt;
    function CmpPart(From, Len: LongInt; const S: string): LongInt;
  end;

  TPackedTree = class
  private
    FRoot: Pointer;
    FCount: SizeInt;
    FFirst: Pointer;                             { the leftmost leaf }
    procedure FreeNode(P: Pointer);
    procedure FreeAll(P: Pointer);
    procedure RemoveChild(Parent: Pointer; Ci: LongInt; DropSep: Boolean);
  public
    constructor Create;
    destructor Destroy; override;
    function Add(const K: string): Boolean;      { False: K was there already }
    function Remove(const K: string): Boolean;   { False: K was not there }
    { the same, for the N bytes at P (no string needed).  P must not point into the tree's own
      pages: adding may move them before the bytes are copied. }
    function AddRaw(P: PByte; N: LongInt): Boolean;
    function RemoveRaw(P: PByte; N: LongInt): Boolean;
    function Contains(const K: string): Boolean;
    function Rank(const K: string): SizeInt;     { how many keys are < K }
    function Ceiling(const K: string): TBtCursor;   { the smallest key >= K }
    function First: TBtCursor;
    procedure Clear;
    { the tree made again from Keys[0..N-1], which must be in strictly increasing order }
    procedure BuildSorted(const Keys: array of string; N: SizeInt);
    property Count: SizeInt read FCount;
    function MemoryUsed: Int64;                  { the pages and separators, in bytes }
    function CheckTree: string;                  { '' when every invariant holds (for tests) }
  end;

implementation

type
  PLeaf = ^TLeaf;
  TLeaf = record
    IsLeaf: Boolean;                             { (the same first two fields as TInner) }
    N: LongInt;
    Used, Dead, Cap: LongInt;                    { bytes of Buf written, of them in holes, allocated }
    Buf: PByte;
    Next, Prev: PLeaf;
    Off: array[0..LEAF_MAX] of LongInt;          { one more than LEAF_MAX: a page splits after the insert }
  end;

  PInner = ^TInner;
  TInner = record
    IsLeaf: Boolean;
    N: LongInt;                                  { children; N - 1 separators }
    Seps: array[0..INNER_MAX] of Pointer;        { AnsiString references, counted by hand }
    Kids: array[0..INNER_MAX + 1] of Pointer;
    Cnt: array[0..INNER_MAX + 1] of SizeInt;     { the keys under each child }
  end;

const
  MAX_DEPTH = 40;

function IsLeafP(P: Pointer): Boolean; inline;
begin
  Result := PLeaf(P)^.IsLeaf;
end;

function NodeN(P: Pointer): LongInt; inline;
begin
  Result := PLeaf(P)^.N;
end;

{ the keys under a page }
function NodeCount(P: Pointer): SizeInt;
var
  I: LongInt;
begin
  if IsLeafP(P) then Exit(PLeaf(P)^.N);
  Result := 0;
  for I := 0 to PInner(P)^.N - 1 do Result := Result + PInner(P)^.Cnt[I];
end;

{ ---- strings held by hand (as separators) }

function NewRef(const S: string): Pointer;
begin
  Result := nil;
  AnsiString(Result) := S;
end;

procedure DropRef(P: Pointer);
var
  S: AnsiString;
begin
  S := '';
  Pointer(S) := P;                               { S's end of scope lets it go }
end;

function RefStr(P: Pointer): string; inline;
begin
  Result := AnsiString(P);
end;

{ ---- comparing }

function CmpRaw(A: PByte; LA: SizeInt; B: PByte; LB: SizeInt): LongInt; inline;
var
  L: SizeInt;
begin
  if LA < LB then L := LA else L := LB;
  if L > 0 then
  begin
    Result := CompareByte(A^, B^, L);
    if Result <> 0 then Exit;
  end;
  if LA < LB then Result := -1
  else if LA > LB then Result := 1
  else Result := 0;
end;

function CmpStr(const A, B: string): LongInt; inline;
begin
  Result := CmpRaw(PByte(A), Length(A), PByte(B), Length(B));
end;

{ ---- leaf entries }

function ELen(L: PLeaf; I: LongInt): LongInt; inline;
begin
  Result := PLongInt(L^.Buf + L^.Off[I])^;
end;

function EPtr(L: PLeaf; I: LongInt): PByte; inline;
begin
  Result := L^.Buf + L^.Off[I] + 4;
end;

function EStr(L: PLeaf; I: LongInt): string;
begin
  Result := '';
  SetString(Result, PChar(EPtr(L, I)), ELen(L, I));
end;

function CmpEntry(L: PLeaf; I: LongInt; const K: string): LongInt; inline;
begin
  Result := CmpRaw(EPtr(L, I), ELen(L, I), PByte(K), Length(K));
end;

function NewLeaf: PLeaf;
begin
  New(Result);
  Result^.IsLeaf := True;
  Result^.N := 0;
  Result^.Used := 0;
  Result^.Dead := 0;
  Result^.Cap := 0;
  Result^.Buf := nil;
  Result^.Next := nil;
  Result^.Prev := nil;
end;

function NewInner: PInner;
begin
  New(Result);
  Result^.IsLeaf := False;
  Result^.N := 0;
end;

{ the first entry >= the key of KN bytes at K (N when none) }
function LeafLowerRaw(L: PLeaf; K: PByte; KN: LongInt): LongInt;
var
  Lo, Hi, Mid: LongInt;
begin
  Lo := 0;
  Hi := L^.N;
  while Lo < Hi do
  begin
    Mid := (Lo + Hi) shr 1;
    if CmpRaw(EPtr(L, Mid), ELen(L, Mid), K, KN) < 0 then Lo := Mid + 1 else Hi := Mid;
  end;
  Result := Lo;
end;

function LeafLower(L: PLeaf; const K: string): LongInt; inline;
begin
  Result := LeafLowerRaw(L, PByte(K), Length(K));
end;

{ the child of an inner page that the key belongs under: how many separators are <= it }
function ChildForRaw(P: PInner; K: PByte; KN: LongInt): LongInt;
var
  Lo, Hi, Mid: LongInt;
  S: Pointer;
begin
  Lo := 0;
  Hi := P^.N - 1;
  while Lo < Hi do
  begin
    Mid := (Lo + Hi) shr 1;
    S := P^.Seps[Mid];                           { an AnsiString's data (never nil: a separator has a byte) }
    if CmpRaw(PByte(S), Length(AnsiString(S)), K, KN) <= 0 then Lo := Mid + 1 else Hi := Mid;
  end;
  Result := Lo;
end;

function ChildFor(P: PInner; const K: string): LongInt; inline;
begin
  Result := ChildForRaw(P, PByte(K), Length(K));
end;

{ rewrites the block with only the live entries, in key order, with room for Extra more bytes }
procedure LeafCompact(L: PLeaf; Extra: LongInt);
var
  NewBuf: PByte;
  NewCap, At, I, Len: LongInt;
begin
  NewCap := L^.Used - L^.Dead + Extra;
  if NewCap < 64 then NewCap := 64;
  NewBuf := GetMem(NewCap);
  At := 0;
  for I := 0 to L^.N - 1 do
  begin
    Len := 4 + ELen(L, I);
    Move((L^.Buf + L^.Off[I])^, NewBuf[At], Len);
    L^.Off[I] := At;
    At := At + Len;
  end;
  if L^.Buf <> nil then FreeMem(L^.Buf);
  L^.Buf := NewBuf;
  L^.Cap := NewCap;
  L^.Used := At;
  L^.Dead := 0;
end;

procedure LeafRoom(L: PLeaf; Need: LongInt);
var
  NewCap: LongInt;
begin
  if L^.Used + Need <= L^.Cap then Exit;
  if L^.Dead * 2 > L^.Used then
  begin
    LeafCompact(L, Need + (L^.Used - L^.Dead) div 2);
    Exit;
  end;
  NewCap := L^.Cap * 2;
  if NewCap < L^.Used + Need then NewCap := L^.Used + Need;
  if NewCap < 256 then NewCap := 256;
  ReallocMem(L^.Buf, NewCap);
  L^.Cap := NewCap;
end;

procedure LeafInsertRaw(L: PLeaf; I: LongInt; P: PByte; Len: LongInt);
var
  At: LongInt;
begin
  LeafRoom(L, 4 + Len);
  At := L^.Used;
  PLongInt(L^.Buf + At)^ := Len;
  if Len > 0 then Move(P^, L^.Buf[At + 4], Len);
  L^.Used := At + 4 + Len;
  if I < L^.N then Move(L^.Off[I], L^.Off[I + 1], (L^.N - I) * SizeOf(LongInt));
  L^.Off[I] := At;
  Inc(L^.N);
end;

procedure LeafDeleteAt(L: PLeaf; I: LongInt);
begin
  L^.Dead := L^.Dead + 4 + ELen(L, I);
  if I < L^.N - 1 then Move(L^.Off[I + 1], L^.Off[I], (L^.N - 1 - I) * SizeOf(LongInt));
  Dec(L^.N);
  if L^.N = 0 then
  begin
    L^.Used := 0;
    L^.Dead := 0;
  end;
end;

function LeafLive(L: PLeaf): LongInt; inline;
begin
  Result := L^.Used - L^.Dead;
end;

{ the shortest string S with A < S <= B (A < B) }
function ShortSep(const A, B: string): string;
var
  C, LA, LB: SizeInt;
begin
  LA := Length(A);
  LB := Length(B);
  C := 0;
  while (C < LA) and (C < LB) and (A[C + 1] = B[C + 1]) do Inc(C);
  Result := Copy(B, 1, C + 1);
end;

{ ------------------------------------------------------------------ the cursor }

function TBtCursor.Valid: Boolean;
begin
  Result := Leaf <> nil;
end;

function TBtCursor.Key: string;
begin
  Result := EStr(PLeaf(Leaf), I);
end;

function TBtCursor.HasPrefix(const P: string): Boolean;
var
  L: PLeaf;
begin
  L := PLeaf(Leaf);
  Result := (ELen(L, I) >= Length(P)) and
            ((Length(P) = 0) or (CompareByte(EPtr(L, I)^, PByte(P)^, Length(P)) = 0));
end;

function TBtCursor.Tail(From: LongInt): string;
var
  L: PLeaf;
  N: LongInt;
begin
  L := PLeaf(Leaf);
  N := ELen(L, I) - From + 1;
  Result := '';
  if N > 0 then SetString(Result, PChar(EPtr(L, I) + From - 1), N);
end;

function TBtCursor.Bytes(From: LongInt; out N: LongInt): PByte;
var
  L: PLeaf;
begin
  L := PLeaf(Leaf);
  N := ELen(L, I) - From + 1;
  if N < 0 then N := 0;
  Result := EPtr(L, I) + From - 1;
end;

function TBtCursor.ZeroAt(From: LongInt): LongInt;
var
  L: PLeaf;
  N: LongInt;
  Z: SizeInt;
begin
  L := PLeaf(Leaf);
  N := ELen(L, I) - From + 1;
  if (From < 1) or (N <= 0) then Exit(0);
  Z := IndexByte((EPtr(L, I) + From - 1)^, N, 0);
  if Z < 0 then Result := 0 else Result := From + Z;
end;

function TBtCursor.CmpPart(From, Len: LongInt; const S: string): LongInt;
begin
  Result := CmpRaw(EPtr(PLeaf(Leaf), I) + From - 1, Len, PByte(S), Length(S));
end;

procedure TBtCursor.Next;
begin
  Inc(I);
  if I >= PLeaf(Leaf)^.N then
  begin
    Leaf := PLeaf(Leaf)^.Next;
    I := 0;
  end;
end;

{ ------------------------------------------------------------------ the tree }

constructor TPackedTree.Create;
begin
  inherited Create;
  FRoot := nil;
  FFirst := nil;
  FCount := 0;
end;

destructor TPackedTree.Destroy;
begin
  Clear;
  inherited Destroy;
end;

procedure TPackedTree.FreeNode(P: Pointer);
var
  L: PLeaf;
  I: LongInt;
begin
  if IsLeafP(P) then
  begin
    L := PLeaf(P);
    if L^.Prev <> nil then L^.Prev^.Next := L^.Next else FFirst := L^.Next;
    if L^.Next <> nil then L^.Next^.Prev := L^.Prev;
    if L^.Buf <> nil then FreeMem(L^.Buf);
    Dispose(L);
  end
  else
  begin
    for I := 0 to PInner(P)^.N - 2 do DropRef(PInner(P)^.Seps[I]);
    Dispose(PInner(P));
  end;
end;

procedure TPackedTree.FreeAll(P: Pointer);
var
  I: LongInt;
begin
  if P = nil then Exit;
  if not IsLeafP(P) then
    for I := 0 to PInner(P)^.N - 1 do FreeAll(PInner(P)^.Kids[I]);
  FreeNode(P);
end;

procedure TPackedTree.Clear;
begin
  FreeAll(FRoot);
  FRoot := nil;
  FFirst := nil;
  FCount := 0;
end;

function TPackedTree.Contains(const K: string): Boolean;
var
  P: Pointer;
  I: LongInt;
begin
  P := FRoot;
  if P = nil then Exit(False);
  while not IsLeafP(P) do P := PInner(P)^.Kids[ChildFor(PInner(P), K)];
  I := LeafLower(PLeaf(P), K);
  Result := (I < PLeaf(P)^.N) and (CmpEntry(PLeaf(P), I, K) = 0);
end;

function TPackedTree.Rank(const K: string): SizeInt;
var
  P: Pointer;
  C, I: LongInt;
begin
  Result := 0;
  P := FRoot;
  if P = nil then Exit;
  while not IsLeafP(P) do
  begin
    C := ChildFor(PInner(P), K);
    for I := 0 to C - 1 do Result := Result + PInner(P)^.Cnt[I];
    P := PInner(P)^.Kids[C];
  end;
  Result := Result + LeafLower(PLeaf(P), K);
end;

function TPackedTree.Ceiling(const K: string): TBtCursor;
var
  P: Pointer;
  I: LongInt;
begin
  Result.Leaf := nil;
  Result.I := 0;
  P := FRoot;
  if P = nil then Exit;
  while not IsLeafP(P) do P := PInner(P)^.Kids[ChildFor(PInner(P), K)];
  I := LeafLower(PLeaf(P), K);
  if I < PLeaf(P)^.N then
  begin
    Result.Leaf := P;
    Result.I := I;
  end
  else
    Result.Leaf := PLeaf(P)^.Next;              { (never an empty page: see REMOVING) }
end;

function TPackedTree.First: TBtCursor;
begin
  Result.Leaf := FFirst;
  Result.I := 0;
  if (FFirst <> nil) and (PLeaf(FFirst)^.N = 0) then Result.Leaf := nil;
end;

function TPackedTree.Add(const K: string): Boolean;
begin
  Result := AddRaw(PByte(K), Length(K));
end;

function TPackedTree.Remove(const K: string): Boolean;
begin
  Result := RemoveRaw(PByte(K), Length(K));
end;

function TPackedTree.AddRaw(P: PByte; N: LongInt): Boolean;
var
  Path: array[0..MAX_DEPTH] of PInner;
  PIdx: array[0..MAX_DEPTH] of LongInt;
  D, I, Mid, J: LongInt;
  Nd: Pointer;
  L, R: PLeaf;
  Sep: Pointer;
  NewNode: Pointer;
  In_, In2, Root: PInner;
begin
  if FRoot = nil then
  begin
    FRoot := NewLeaf;
    FFirst := FRoot;
  end;
  D := 0;
  Nd := FRoot;
  while not IsLeafP(Nd) do
  begin
    Path[D] := PInner(Nd);
    PIdx[D] := ChildForRaw(PInner(Nd), P, N);
    Nd := PInner(Nd)^.Kids[PIdx[D]];
    Inc(D);
  end;
  L := PLeaf(Nd);
  I := LeafLowerRaw(L, P, N);
  if (I < L^.N) and (CmpRaw(EPtr(L, I), ELen(L, I), P, N) = 0) then Exit(False);
  LeafInsertRaw(L, I, P, N);
  Inc(FCount);
  Result := True;
  for J := 0 to D - 1 do Inc(Path[J]^.Cnt[PIdx[J]]);
  if (L^.N <= LEAF_MAX) and ((LeafLive(L) <= LEAF_BYTES) or (L^.N < 2)) then Exit;
  { split the leaf: the upper half to a new page }
  Mid := L^.N div 2;
  R := NewLeaf;
  for J := Mid to L^.N - 1 do LeafInsertRaw(R, R^.N, EPtr(L, J), ELen(L, J));
  for J := L^.N - 1 downto Mid do LeafDeleteAt(L, J);
  LeafCompact(L, 0);
  R^.Next := L^.Next;
  if L^.Next <> nil then L^.Next^.Prev := R;
  L^.Next := R;
  R^.Prev := L;
  Sep := NewRef(ShortSep(EStr(L, L^.N - 1), EStr(R, 0)));
  NewNode := R;
  { put the new page in its parent, splitting inner pages up the path as needed }
  while D > 0 do
  begin
    Dec(D);
    In_ := Path[D];
    I := PIdx[D];
    if I < In_^.N - 1 then
      Move(In_^.Seps[I], In_^.Seps[I + 1], (In_^.N - 1 - I) * SizeOf(Pointer));
    Move(In_^.Kids[I + 1], In_^.Kids[I + 2], (In_^.N - 1 - I) * SizeOf(Pointer));
    Move(In_^.Cnt[I + 1], In_^.Cnt[I + 2], (In_^.N - 1 - I) * SizeOf(SizeInt));
    In_^.Seps[I] := Sep;
    In_^.Kids[I + 1] := NewNode;
    In_^.Cnt[I] := NodeCount(In_^.Kids[I]);      { the page that split, and its new right half }
    In_^.Cnt[I + 1] := NodeCount(NewNode);
    Inc(In_^.N);
    if In_^.N <= INNER_MAX then Exit;
    { split it: children [0, Mid) stay, [Mid, N) go; Seps[Mid - 1] goes up }
    Mid := In_^.N div 2;
    In2 := NewInner;
    In2^.N := In_^.N - Mid;
    Move(In_^.Kids[Mid], In2^.Kids[0], In2^.N * SizeOf(Pointer));
    Move(In_^.Cnt[Mid], In2^.Cnt[0], In2^.N * SizeOf(SizeInt));
    Move(In_^.Seps[Mid], In2^.Seps[0], (In2^.N - 1) * SizeOf(Pointer));
    Sep := In_^.Seps[Mid - 1];
    In_^.N := Mid;
    NewNode := In2;
  end;
  { the root split: a new root above it }
  Root := NewInner;
  Root^.N := 2;
  Root^.Kids[0] := FRoot;
  Root^.Kids[1] := NewNode;
  Root^.Seps[0] := Sep;
  Root^.Cnt[0] := NodeCount(FRoot);
  Root^.Cnt[1] := NodeCount(NewNode);
  FRoot := Root;
end;

{ Takes child Ci out of Parent and frees it.  DropSep: its separator is let go (else it was
  moved elsewhere, as an inner merge does). }
procedure TPackedTree.RemoveChild(Parent: Pointer; Ci: LongInt; DropSep: Boolean);
var
  P: PInner;
  S: LongInt;
begin
  P := PInner(Parent);
  FreeNode(P^.Kids[Ci]);
  if P^.N > 1 then
  begin
    if Ci > 0 then S := Ci - 1 else S := 0;
    if DropSep then DropRef(P^.Seps[S]);
    if S < P^.N - 2 then Move(P^.Seps[S + 1], P^.Seps[S], (P^.N - 2 - S) * SizeOf(Pointer));
  end;
  if Ci < P^.N - 1 then
  begin
    Move(P^.Kids[Ci + 1], P^.Kids[Ci], (P^.N - 1 - Ci) * SizeOf(Pointer));
    Move(P^.Cnt[Ci + 1], P^.Cnt[Ci], (P^.N - 1 - Ci) * SizeOf(SizeInt));
  end;
  Dec(P^.N);
end;

function TPackedTree.RemoveRaw(P: PByte; N: LongInt): Boolean;
var
  Path: array[0..MAX_DEPTH] of PInner;
  PIdx: array[0..MAX_DEPTH] of LongInt;
  D, I, Ci, J: LongInt;
  Nd, Node, Sib: Pointer;
  L, A, B: PLeaf;
  Par, IA, IB: PInner;
  Merged: Boolean;
begin
  Nd := FRoot;
  if Nd = nil then Exit(False);
  D := 0;
  while not IsLeafP(Nd) do
  begin
    Path[D] := PInner(Nd);
    PIdx[D] := ChildForRaw(PInner(Nd), P, N);
    Nd := PInner(Nd)^.Kids[PIdx[D]];
    Inc(D);
  end;
  L := PLeaf(Nd);
  I := LeafLowerRaw(L, P, N);
  if (I >= L^.N) or (CmpRaw(EPtr(L, I), ELen(L, I), P, N) <> 0) then Exit(False);
  LeafDeleteAt(L, I);
  Dec(FCount);
  Result := True;
  for J := 0 to D - 1 do Dec(Path[J]^.Cnt[PIdx[J]]);
  { up the path: empty pages go, small ones merge with a sibling }
  Node := L;
  while D > 0 do
  begin
    Par := Path[D - 1];
    Ci := PIdx[D - 1];
    if NodeN(Node) = 0 then
      RemoveChild(Par, Ci, True)
    else
    begin
      Merged := False;
      if IsLeafP(Node) then
      begin
        if NodeN(Node) < LEAF_MAX div 4 then
        begin
          A := nil;
          B := nil;
          if Ci + 1 < Par^.N then
          begin
            Sib := Par^.Kids[Ci + 1];
            if (PLeaf(Node)^.N + PLeaf(Sib)^.N <= LEAF_MAX * 3 div 4) and
               (LeafLive(PLeaf(Node)) + LeafLive(PLeaf(Sib)) <= LEAF_BYTES * 3 div 4) then
            begin
              A := PLeaf(Node);
              B := PLeaf(Sib);
              Ci := Ci + 1;                      { B is the child that goes }
            end;
          end;
          if (A = nil) and (Ci > 0) then
          begin
            Sib := Par^.Kids[Ci - 1];
            if (PLeaf(Node)^.N + PLeaf(Sib)^.N <= LEAF_MAX * 3 div 4) and
               (LeafLive(PLeaf(Node)) + LeafLive(PLeaf(Sib)) <= LEAF_BYTES * 3 div 4) then
            begin
              A := PLeaf(Sib);
              B := PLeaf(Node);
            end;
          end;
          if A <> nil then
          begin
            for J := 0 to B^.N - 1 do LeafInsertRaw(A, A^.N, EPtr(B, J), ELen(B, J));
            Par^.Cnt[Ci - 1] := Par^.Cnt[Ci - 1] + Par^.Cnt[Ci];   { A is child Ci - 1, B child Ci }
            RemoveChild(Par, Ci, True);
            Merged := True;
          end;
        end;
      end
      else if NodeN(Node) < INNER_MAX div 4 then
      begin
        IA := nil;
        IB := nil;
        if (Ci + 1 < Par^.N) and (NodeN(Node) + NodeN(Par^.Kids[Ci + 1]) <= INNER_MAX * 3 div 4) then
        begin
          IA := PInner(Node);
          IB := PInner(Par^.Kids[Ci + 1]);
          Ci := Ci + 1;
        end
        else if (Ci > 0) and (NodeN(Node) + NodeN(Par^.Kids[Ci - 1]) <= INNER_MAX * 3 div 4) then
        begin
          IA := PInner(Par^.Kids[Ci - 1]);
          IB := PInner(Node);
        end;
        if IA <> nil then
        begin
          { IA's children, the parent's separator between them, then IB's children }
          IA^.Seps[IA^.N - 1] := Par^.Seps[Ci - 1];
          Move(IB^.Seps[0], IA^.Seps[IA^.N], (IB^.N - 1) * SizeOf(Pointer));
          Move(IB^.Kids[0], IA^.Kids[IA^.N], IB^.N * SizeOf(Pointer));
          Move(IB^.Cnt[0], IA^.Cnt[IA^.N], IB^.N * SizeOf(SizeInt));
          IA^.N := IA^.N + IB^.N;
          Par^.Cnt[Ci - 1] := Par^.Cnt[Ci - 1] + Par^.Cnt[Ci];
          IB^.N := 0;                            { nothing of its own left to free }
          RemoveChild(Par, Ci, False);
          Merged := True;
        end;
      end;
      if not Merged then Break;
    end;
    Node := Par;
    Dec(D);
  end;
  { the root: an empty leaf goes; an inner root of one child gives way to it }
  while (FRoot <> nil) and not IsLeafP(FRoot) and (PInner(FRoot)^.N = 1) do
  begin
    Nd := PInner(FRoot)^.Kids[0];
    PInner(FRoot)^.N := 0;
    Dispose(PInner(FRoot));
    FRoot := Nd;
  end;
  if (FRoot <> nil) and (NodeN(FRoot) = 0) then
  begin
    FreeNode(FRoot);
    FRoot := nil;
    FFirst := nil;
  end;
end;

procedure TPackedTree.BuildSorted(const Keys: array of string; N: SizeInt);
var
  Nodes, Up: array of Pointer;
  Lows, UpLows: array of Pointer;               { Lows[i]: the separator before Nodes[i] (i > 0) }
  NN, NU, I, G, Fill: SizeInt;
  L, Prev: PLeaf;
  In_: PInner;
  Bytes: LongInt;
begin
  Clear;
  if N <= 0 then Exit;
  { the leaves, filled to 7/8 }
  Nodes := nil;
  Lows := nil;
  SetLength(Nodes, N div (LEAF_MAX * 7 div 8) + 2);
  SetLength(Lows, Length(Nodes));
  NN := 0;
  L := nil;
  Prev := nil;
  Bytes := 0;
  for I := 0 to N - 1 do
  begin
    if (L = nil) or (L^.N >= LEAF_MAX * 7 div 8) or
       ((Bytes + 4 + Length(Keys[I]) > LEAF_BYTES * 7 div 8) and (L^.N > 0)) then
    begin
      L := NewLeaf;
      if NN >= Length(Nodes) then
      begin
        SetLength(Nodes, NN * 2);
        SetLength(Lows, NN * 2);
      end;
      Nodes[NN] := L;
      Lows[NN] := nil;
      if Prev <> nil then
      begin
        Prev^.Next := L;
        L^.Prev := Prev;
        Lows[NN] := NewRef(ShortSep(Keys[I - 1], Keys[I]));
      end
      else
        FFirst := L;
      Inc(NN);
      Prev := L;
      Bytes := 0;
    end;
    LeafInsertRaw(L, L^.N, PByte(Keys[I]), Length(Keys[I]));
    Bytes := Bytes + 4 + Length(Keys[I]);
  end;
  for I := 0 to NN - 1 do LeafCompact(PLeaf(Nodes[I]), 0);
  { the inner levels, each child count 7/8 of INNER_MAX }
  Fill := INNER_MAX * 7 div 8;
  while NN > 1 do
  begin
    Up := nil;
    UpLows := nil;
    SetLength(Up, NN div Fill + 1);
    SetLength(UpLows, Length(Up));
    NU := 0;
    I := 0;
    while I < NN do
    begin
      In_ := NewInner;
      Up[NU] := In_;
      UpLows[NU] := Lows[I];                     { the group's first separator goes up }
      G := 0;
      while (G < Fill) and (I < NN) do
      begin
        In_^.Kids[G] := Nodes[I];
        In_^.Cnt[G] := NodeCount(Nodes[I]);
        if G > 0 then In_^.Seps[G - 1] := Lows[I];
        Inc(G);
        Inc(I);
      end;
      In_^.N := G;
      Inc(NU);
    end;
    Nodes := Up;
    Lows := UpLows;
    NN := NU;
  end;
  FRoot := Nodes[0];
  FCount := N;
end;

function TPackedTree.MemoryUsed: Int64;

  function Walk(P: Pointer): Int64;
  var
    I: LongInt;
  begin
    if IsLeafP(P) then Exit(SizeOf(TLeaf) + PLeaf(P)^.Cap);
    Result := SizeOf(TInner);
    for I := 0 to PInner(P)^.N - 2 do Result := Result + 24 + Length(RefStr(PInner(P)^.Seps[I]));
    for I := 0 to PInner(P)^.N - 1 do Result := Result + Walk(PInner(P)^.Kids[I]);
  end;

begin
  if FRoot = nil then Exit(0);
  Result := Walk(FRoot);
end;

function TPackedTree.CheckTree: string;
var
  LeafDepth: LongInt;
  Seen: SizeInt;
  LastLeaf: PLeaf;

  function Walk(P: Pointer; Depth: LongInt; HasLo: Boolean; const Lo: string;
                HasHi: Boolean; const Hi: string): string;
  var
    I: LongInt;
    L: PLeaf;
    In_: PInner;
    Live: LongInt;
    Before: SizeInt;
  begin
    Result := '';
    if IsLeafP(P) then
    begin
      L := PLeaf(P);
      if LeafDepth < 0 then LeafDepth := Depth
      else if Depth <> LeafDepth then Exit('leaves at different depths');
      if (L^.N = 0) and (P <> FRoot) then Exit('an empty leaf below the root');
      if L^.N > LEAF_MAX then Exit('a leaf over LEAF_MAX');
      if L^.Prev <> LastLeaf then Exit('the leaf list is out of order');
      if (LastLeaf = nil) and (FFirst <> P) then Exit('FFirst is not the leftmost leaf');
      LastLeaf := L;
      Live := 0;
      for I := 0 to L^.N - 1 do
      begin
        if (L^.Off[I] < 0) or (L^.Off[I] + 4 + ELen(L, I) > L^.Used) then Exit('an entry outside its page');
        Live := Live + 4 + ELen(L, I);
        if (I > 0) and (CmpRaw(EPtr(L, I - 1), ELen(L, I - 1), EPtr(L, I), ELen(L, I)) >= 0) then
          Exit('keys out of order in a leaf');
        if HasLo and (CmpRaw(PByte(Lo), Length(Lo), EPtr(L, I), ELen(L, I)) > 0) then
          Exit('a key below its separator');
        if HasHi and (CmpRaw(EPtr(L, I), ELen(L, I), PByte(Hi), Length(Hi)) >= 0) then
          Exit('a key at or above its separator');
      end;
      if Live <> L^.Used - L^.Dead then Exit('a leaf''s byte count is wrong');
      if L^.Used > L^.Cap then Exit('a leaf past its block');
      Seen := Seen + L^.N;
      Exit;
    end;
    In_ := PInner(P);
    if In_^.N < 1 then Exit('an inner page with no children');
    if (In_^.N = 1) and (P = FRoot) then Exit('an inner root with one child');
    if In_^.N > INNER_MAX then Exit('an inner page over INNER_MAX');
    for I := 1 to In_^.N - 2 do
      if CmpStr(RefStr(In_^.Seps[I - 1]), RefStr(In_^.Seps[I])) >= 0 then Exit('separators out of order');
    for I := 0 to In_^.N - 1 do
    begin
      Before := Seen;
      if I = 0 then
      begin
        if In_^.N = 1 then
          Result := Walk(In_^.Kids[0], Depth + 1, HasLo, Lo, HasHi, Hi)
        else
          Result := Walk(In_^.Kids[0], Depth + 1, HasLo, Lo, True, RefStr(In_^.Seps[0]));
      end
      else if I = In_^.N - 1 then
        Result := Walk(In_^.Kids[I], Depth + 1, True, RefStr(In_^.Seps[I - 1]), HasHi, Hi)
      else
        Result := Walk(In_^.Kids[I], Depth + 1, True, RefStr(In_^.Seps[I - 1]), True, RefStr(In_^.Seps[I]));
      if Result <> '' then Exit;
      if Seen - Before <> In_^.Cnt[I] then
        Exit('an inner page counts ' + IntToStr(In_^.Cnt[I]) + ' keys under a child that holds ' +
             IntToStr(Seen - Before));
    end;
  end;

begin
  LeafDepth := -1;
  Seen := 0;
  LastLeaf := nil;
  if FRoot = nil then
  begin
    if (FCount <> 0) or (FFirst <> nil) then Exit('an empty tree with a count or a first leaf');
    Exit('');
  end;
  Result := Walk(FRoot, 0, False, '', False, '');
  if Result <> '' then Exit;
  if LastLeaf^.Next <> nil then Exit('the last leaf has a next');
  if Seen <> FCount then Exit('Count is ' + IntToStr(FCount) + ', the leaves hold ' + IntToStr(Seen));
end;

end.
