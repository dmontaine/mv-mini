# The MV Mini units

MV Mini is a set of Free Pascal units (FPC 3.2, `{$mode objfpc}{$H+}`). A program uses one or
two of them, `MvMini` and `MvEmbedded`; the others are their implementation. The comment at the
top of each unit describes it in full, and the book (`book/Using-MV-Mini.pdf`) documents the API.

| Unit | What it is | You use it for |
|---|---|---|
| `MvMini` (`mvmini.pas`) | `TMvDatabase`: every call, as a client of `mvmini-server` over TCP, TLS or a Unix socket. The record functions (`Extract`, `Replace`, `MvInsert`, `Remove`, `Locate`, `DCount`, `Part`, `SplitMarks`, `Join`, the `Assoc…` group), `TMvRecord`, `TSelectList`, `SortIds`, `FilterIds`, `OConv`/`IConv`, `Today`/`TimeNow`, CSV and JSON, the marks, the `MV_` statuses and `CMD_` numbers, `MVMINI_VERSION` | every program |
| `MvTls` (`mvtls.pas`) | the client side of TLS, on the system's OpenSSL 3 (`libssl.so.3`), loaded the first time a program connects with `tls:` | used by `MvMini` |
| `MvEmbedded` (`mvembedded.pas`) | `TMvEmbeddedDb`: a `TMvDatabase` with `Open`, `OpenSession`, `RegisterHook` and `UnregisterHook`, answered by the engine in your process. `TMvService`: a server run from a thread of your program. `OpenWhere`/`OpenWhereEnv`: a folder or a server from one argument. The process's `RegisterHook`, and `EnableLua` | embedded programs, and your own server |
| `MvExt` (`mvext.pas`) | `RegisterExtension`: extension commands written in Pascal, run as the calling session; `TSessionDb` | writing extensions |
| `MvServe` (`mvserve.pas`) | `Serve`: the service itself (TCP and Unix sockets, tokens, sessions, limits, stopping), `StopServe`, `NewToken`, `ServeGroupCommit` | a server program that calls `Serve` itself, as `server/custom_server.pas` does |
| `MvTlsServer` (`mvtlsserver.pas`) | the server side of TLS, on OpenSSL 3 | used by `MvServe` |
| `MvLua` (`mvlua.pas`) | Lua commands (`--lua-dir`): a Lua 5.4 state per session, the step and memory limits, the sandbox; Lua is loaded with `dlopen` only when enabled | used through `EnableLua` |
| `MvProto` (`mvproto.pas`) | the commands, the one dispatcher every call goes through, lock and change waits, and the wire format | used by the rest |
| `MvEngine` (`mvengine.pas`) | one open database folder: the catalog, locks and their queues, transactions and the journal, indexes, the dictionary, watches, audit, backup, hooks, group commit | used by the rest; the type of a write hook (`TMvBeforeWrite`, `TMvAfterWrite`) |
| `MvStore` (`mvstore.pas`) | one file's append-only log: CRC-32 entries, recovery after a crash, growing ahead, compaction, deferred flushes, the saved id map (`NAME.mvx`) | used by `MvEngine` |
| `MvKeyMap` (`mvkeymap.pas`) | a file's id map: where each record's latest entry is, packed in one block | used by `MvStore` |
| `MvCheck` (`mvcheck.pas`) | `CheckFolder`: reads and checks every entry of a folder without opening it (`mvmini-server --check`) | checking a folder or a backup |
| `MvBTree` (`mvbtree.pas`) | the indexes: a B+tree of packed pages, with counts for `Count*` | used by `MvEngine` |
| `mvmini_client.pas`, `mvmini_client.lpk` | the Lazarus package of the units; Lazarus writes the `.pas` | Lazarus projects |

The units depend on each other in one direction only: `MvMini` ← `MvEngine` ← `MvProto`,
`MvExt`, `MvServe`, `MvLua` ← `MvEmbedded`.

## In your own program

Put this folder on the unit path. After `install.sh` it is `~/.local/lib/mvmini-pascal/mvmini`;
in the source tree it is this folder.

```bash
fpc -O2 -Fu$HOME/.local/lib/mvmini-pascal/mvmini myprog.pas
```

**A client** (through `mvmini-server`):

```pascal
uses MvMini;
var
  Db: TMvDatabase;
  Rec: string;
begin
  Db := TMvDatabase.Create;
  if Db.ConnectTo('127.0.0.1:7171', GetEnvironmentVariable('MVMINI_TOKEN')) <> MV_OK then
  begin
    WriteLn(Db.LastError);
    Halt(1);
  end;
  if Db.Read('CUSTOMERS', '1', Rec) = MV_OK then WriteLn(Extract(Rec, 2));
  Db.Free;
end.
```

**Embedded** (the program owns the folder; no server):

```pascal
uses cthreads, MvMini, MvEmbedded;
var
  Db: TMvEmbeddedDb;
begin
  Db := TMvEmbeddedDb.Create;
  if Db.Open('./data') <> MV_OK then ...
```

**Either, from the command line**, as the example programs do: `OpenWhereEnv(ParamStr(1), Db)`
opens a folder, or connects to `HOST:PORT`, `tls:HOST:PORT` or `unix:/PATH` with the token from
`$MVMINI_TOKEN`. It always makes `Db` (a `TMvDatabase`), so read `Db.LastError` when it fails, and
free it.

**A server of your own**, with your extensions and hooks: register them, then either run
`TMvService.Create(Folder, Host, Port, Token).Start(ErrMsg)` from your program, or call `Serve`
(unit `MvServe`) as the whole program, as `server/custom_server.pas` does.

Rules:

* Every call returns a status (`MV_OK` or the reason); `LastError` says why. Nothing raises.
* Answers are `out` parameters, which Pascal empties on the way in: don't pass the same
  variable as input and answer (`OConv(S, Code, S)` gives `''`).
* One `TMvDatabase` is one session, for one thread at a time. Give each thread its own
  (for an embedded database, `OpenSession`), and put `cthreads` first in the program's `uses`.
  A server should add `cmem` after it: the C library's memory manager shares one heap
  between threads.
* Hooks and extensions run where the writes are stored: in an embedded program, or in the
  server. On a connected database, `RegisterHook` answers `MV_BAD_ARGUMENT`.

## In Lazarus

Open `mvmini_client.lpk` once (Package, Open Package File, then Compile), and add it to a
project (Project Inspector, Add, New Requirement, `mvmini_client`). Then `uses MvMini;` works.
The package holds every unit, so `uses MvEmbedded;` works too, for a folder opened in the
program itself or served from it (a Lazarus project already puts `cthreads` first in its uses
on Unix, which embedded mode needs).

`lazarus/mvbrowser` is an example: a window that finds records, edits their fields and values
by their dictionary names and saves under the record's lock, keeping what others changed.  What it
does to a record is in `recedit.pas`, apart from the window, and can be used in a program of yours.

## Building and testing

`./build.sh` (at the top of the tree) compiles every program with these units into `bin/`, with
the compiled units in `bin/units`. It also builds `bin/libmvmini.so`, the embedded database as a
C library (`libmvmini/libmvmini.pas`, its API in `libmvmini/libmvmini.h`), which Python's
`mvmini.open_folder` uses. `./build.sh test` also runs `bin/selftest`, which tests the units in
its own process, `bin/test_mvmini`, which tests the client against `bin/mvmini-server`, and
`bin/test_libmvmini`, which tests the library from C.
