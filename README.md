# MV Mini

A very small multivalue database, written in **Free Pascal**. It's a data provider and nothing more: it has no command shell, no query language and no embedded language. Your program does all the programming, through one class, `TMvDatabase`.

| Mode | Like | How | For |
|---|---|---|---|
| Embedded | SQLite | `TMvEmbeddedDb.Create` then `Db.Open('/path/to/folder')` | one program, one user |
| Service | PostgreSQL / MySQL | `TMvDatabase.Create` then `Db.ConnectTo('127.0.0.1:7171', Token)`, `Db.ConnectTo('unix:/run/mvmini/mvmini.sock')` or, with TLS, `Db.ConnectTo('tls:dbhost:7171', Token, CaFile)` against `mvmini-server` | many programs and users |

Both modes have the same calls, and they behave the same way. Each call becomes a command that one dispatcher runs, either inside the program or inside the server. Python, Lua and tiko programs reach the same server through their own clients.

## Quick start

```bash
./build.sh                      # needs fpc 3.2 (sudo apt install fpc); everything into bin/
./install.sh                    # the server, programs, Pascal units and clients; then the tests
mvmini-server ./data &          # serves ./data on 127.0.0.1:7171; prints where it put its token
export MVMINI_TOKEN=$(cat data/server.token)
mvmini-hello 127.0.0.1:7171     # a first program, through the server
mvmini-hello ./other-data       # the same program, embedded: it opens the folder itself
```

`./install.sh --help` lists its options: `--prefix` (programs, default `~/.local/bin`), `--pascal-dir`, `--python-dir`, `--lua-dir`, `--tiko`, `--build`, and `--no-…` to leave a part out. It lists what it installs in `~/.local/share/mvmini/install-manifest`, and `./uninstall.sh` (`--dry-run` to see first) takes exactly that away again; your data folders are never touched. A release zip from `./make-release.sh` has the programs prebuilt for linux x86-64, so installing it needs no compiler.

A first program of your own:

```pascal
program first;
{$mode objfpc}{$H+}
uses cthreads, MvMini, MvEmbedded;
var
  Db: TMvEmbeddedDb;
  Ids: string;
begin
  Db := TMvEmbeddedDb.Create;
  if Db.Open('./data') <> MV_OK then begin WriteLn(Db.LastError); Halt(1); end;
  Db.CreateFile('CUSTOMERS');
  Db.Write('CUSTOMERS', 'C1', 'Zoë Müller' + FM + 'Zürich' + FM + '555-0101' + VM + '555-0102');
  Db.CreateIndex('CUSTOMERS', 3);
  Db.Find('CUSTOMERS', 3, '555-0102', Ids);       { 'C1': found by either phone number }
  WriteLn(Ids);
  Db.Free;
end.
```

```bash
fpc -Fu$HOME/.local/lib/mvmini-pascal/mvmini first.pas     # or -Fu/path/to/MV-Mini/mvmini
```

A client needs only `uses MvMini;` and a `TMvDatabase`. For Lazarus, open `mvmini/mvmini_client.lpk` once and add `mvmini_client` to the project. [mvmini/README.md](mvmini/README.md) describes the units.

## Data

* **Records are dynamic arrays held as UTF-8.** Fields are separated by **FM (0x1D)**, values by **VM (0x1E)** and subvalues by **SVM (0x1F)**. TM is 0x1A and IM is 0x1C. These are the same marks WebMV/TFMD uses. They're ASCII control bytes, so they never collide with a byte inside a UTF-8 character.
* **Invalid UTF-8 is refused.** Record ids are 1–255 bytes of UTF-8 with no marks or control characters.
* **Dynamic-array functions:** `Extract`, `Replace`, `MvInsert` (Pascal's own `Insert` has the plain name), `Remove` (DELETE), `DCount`, `Locate`, `Part`, `SplitMarks`, `Join`. They work at the field, value and subvalue level, and `-1` appends.
* **Display helpers:** `ShowMarks` prints marks as `^ ] \`. `CharCount` and `PadText` count and pad UTF-8 by character, not byte, and `Columns(Cells, '20,-8')` makes a table line (negative widths align right).
* **`TMvRecord`:** `R.F(3)`, `R.V(3, 2)`, `R.Append(3, X)`, `R.RemoveV`, `R.Find`, … over one record; `R.Text` is the dynamic array.
* **Associated values:** `AssocAppend(Rec, '6,7', A + FM + B)`, `AssocFind`, `AssocGet`, `AssocSet`, `AssocRemove`, `AssocCount` keep value *n* of several fields together.
* **Conversions:** `OConv` / `IConv` with `D`, `D4/`, `D2-`, `D4/E`, `DISO`, `MT`, `MTS`, `MDn`, `MDn,`, `MDn,$` / `MRn,$`, `MCU`, `MCL`, `MCT`, `Ln`, `Rn`, `Gsdn`, `Tn`, `Ts,n`, `MX`.
* **CSV and JSON:** `ParseCsv`, `CsvCell`, `CsvLine`, `JsonString`, `JsonField`, `RecordToJson`.

## What it does

| Area | Calls |
|---|---|
| Files | `CreateFile` `DeleteFile` `ListFiles` `Compact` `SetLimits` `SetFileSync` `FileInfo` |
| Records | `Read` `ReadU` `Write` `WriteU` `DeleteRecord` `Exists` `ReadV` `WriteV` `ReadArray` `WriteArray` `ReadMany` `WriteMany` |
| Optimistic writes | `ReadStamp` `WriteIf` (`MV_CHANGED` if the record's contents changed since) |
| Listing | `SelectAll` `SelectPage` `Count` `NextId`; client side `TSelectList` `SortIds` `FilterIds` |
| Sequences | `NextSeq` `SetSeq` |
| Transactions | `BeginTransaction` `Commit` `Rollback` `InTransaction`: all or nothing, across crashes |
| Locks | `Lock` `LockShared` `Unlock` `LockFile` `UnlockFile` `UnlockAll`, with an optional wait in ms (waiters are served in turn) |
| Indexes | `CreateIndex(File, F [, Conv])` (exact, `'N'` numeric, or through a conversion such as `'MCU'`) `DeleteIndex` `ListIndexes` `IndexConversion` `Find` `FindRange` `FindPrefix` |
| Dictionary (optional) | `DefineField` `RemoveField` `GetField` `ListFields` `GetDictionary` `FieldNo` `ReadNamed` `WriteNamed` `FindNamed` `CacheDictionary` |
| Dictionary upkeep | `RenameField` `SetFieldConversions` `SetFieldDescription` `FieldNames` `ExportDictionary` `ImportDictionary` `CopyDictionary` `ClearDictionary` `CheckRecord` |
| Changes | `Watch` `Unwatch` `WaitChange` |
| Operations | `Stats` `Backup` (online, consistent) `SetAudit` `GetAudit` `Ping` `Reconnect` `ServerVersion` |
| Sessions | `OpenSession(Owner)`: another session on an embedded database, with its own locks, transaction and watches (one per thread) |
| Extensions and hooks | `CallExtension` `ListExtensions`; in the server `RegisterExtension`, `RegisterHook`; for one embedded database `Db.RegisterHook` |

* **Every call returns a status**, `MV_OK` (0) or the reason (`MV_NOT_FOUND`, `MV_LOCKED` …); `LastError` says why in words. Nothing raises an exception. Answers come back in `out` parameters.
* **Locks are mandatory record locks that belong to a session.** If another session holds a record's lock, a `Write` or `DeleteRecord` of it is refused with `MV_LOCKED`. `Write` and `DeleteRecord` release your lock; `WriteU` keeps it. If `ReadU` returns `MV_NOT_FOUND`, it still holds the lock, so you can create the new record safely. A session's locks end with it, so a crashed client never leaves records locked.
* **Indexes hold every value and subvalue** of their field, live in memory, are rebuilt when a file is opened and updated with every write, so they can't drift out of step with the data.
* **Selection is deliberately small.** `SelectAll` lists every id in a stable order (numeric ids by number, then the rest); `Find`, `FindRange` and `FindPrefix` go through an index. Anything more is the client's job, or an extension's.
* **Transactions** keep a session's writes until `Commit`, which checks them all and then stores them all or none, even across a crash: in one file as one group flushed once, across files through a journal that the next open finishes. A transaction holds at most 100,000 writes and 256 MB.

## The service

```bash
mvmini-server /var/lib/mvmini/data --host 127.0.0.1 --port 7171 --token-file /etc/mvmini/token
mvmini-server /var/lib/mvmini/data --host unix:/run/mvmini/mvmini.sock --allow-gid 1001
mvmini-server /var/lib/mvmini/data --host 0.0.0.0 --token-file /etc/mvmini/token \
    --tls-cert /etc/mvmini/tls.crt --tls-key /etc/mvmini/tls.key \
    --admin-token-file /etc/mvmini/admin-token --backup-dir /var/backups/mvmini
```

* **A thread and a session per connection.** Every client sends the token first; tokens are compared in constant time, and a wrong one is answered only after a second.
* **TCP always needs a token**, loopback included. Without `--token-file` or `MVMINI_TOKEN`, the server makes one into `FOLDER/server.token` (0600) and says where it is. A token file other users may read is refused.
* **A Unix socket** needs no token: the kernel says who connects, and the server's own user, root and `--allow-uid` / `--allow-gid` are let in.
* **An admin token** (`--admin-token-file`) is the only one that may `DeleteFile`, `SetFileSync`, `SetLimits`, `Backup` and `SetAudit`. **One token per application:** `--tokens-file` (`NAME TOKEN [admin]` a line).
* **TLS** (`--tls-cert`, `--tls-key`; PEM, the key PKCS#8) uses the system's OpenSSL 3, loaded when first needed. Clients call `ConnectTo('tls:dbhost:7171', Token, CaFile)`; the tools take `tls:HOST:PORT` with `$MVMINI_TLS_CA`.
* **Synced writes share their flushes**: a write is acknowledged once it is on the disk, and one flush covers every session waiting for it.
* **An error ends a session, never the server**; an exception in an extension or a hook fails that one command.
* **Lua commands:** `--lua-dir DIR` makes every `NAME.lua` in DIR a set of commands, with no new build (Lua 5.4, loaded only then).
* **systemd:** `service/mvmini.service` runs one server; `service/mvmini@.service` runs one per database folder (`systemctl enable --now mvmini@library`), each with its own port and token. See [service/README.md](service/README.md).
* **Your own server:** `TMvService` (unit `MvEmbedded`) serves a folder from a thread of your program, with your extensions and hooks. `server/custom_server.pas` is the server with the example extensions built in, `bin/custom-server`.

## Extensions and hooks

An extension is a Pascal function compiled into your server; clients in any language call it by name:

```pascal
function PostOrder(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
{ Db is bound to the CALLING session: ReadU, Write, Find, ReadNamed ... as that client }
...
RegisterExtension('ORDERS.POST', @PostOrder);              { unit MvExt, at start-up }

St := Db.CallExtension('ORDERS.POST', Join([Cust, Item, '2']), OrderId);   { any client }
```

`extensions/` has `orders.pas` (ORDERS.POST), `accounts.pas` (ACCOUNTS.TRANSFER: two locks and a transaction in one round trip), `search.pas` (SEARCH.CONTAINS, SEARCH.COUNT) and a write hook, `bookkeys.pas`; `extensions/lua/accounts.lua` is ACCOUNTS.TRANSFER as a Lua command. A write hook (`RegisterHook('BOOKS', @Before, @After)`) runs on every write of a file from every session, and may change the record or refuse the write (`MV_REFUSED`).

## Programs

`build.sh` puts them in `bin/`; `install.sh` installs them as `mvmini-NAME` (and `mvcsv`, `mvdict`, `mvbank`). `WHERE` is a folder (opened in the program), or a server: `HOST:PORT`, `tls:HOST:PORT` or `unix:/PATH`, with the token from `$MVMINI_TOKEN`.

| Program | What it shows |
|---|---|
| `hello [WHERE]` | open, write, read: the smallest program |
| `marks`, `dates` | the dynamic-array functions; the conversion codes, both ways |
| `dump WHERE FILE` | every record, labelled and converted through the dictionary |
| `counter [N] [WHERE]` | a shared counter under a record lock; run several at once and none of their increments is lost |
| `example-client [WHERE]`, `contacts [WHERE]` | a client's first steps; a dictionary, named fields and an index on a multivalued field |
| **`library WHERE`** | a library catalog with loans: multivalued authors, associated borrowers and due dates, indexes, locks in a fixed order |
| **`mvcsv import\|export WHERE FILE ...`** | CSV in (RFC 4180, header row → dictionary) and CSV or JSON out, through the conversions |
| **`mvdict WHERE FILE ...`** | the dictionary from the command line |
| **`mvbank [...]`** | a multi-threaded load test that checks itself; `--server-side` does each transfer with ACCOUNTS.TRANSFER |
| **`bench [N] [WHERE]`** | times the common operations |
| `mvbrowser [WHERE [FILE [ID]]]` | a Lazarus window that browses and edits records through the dictionary (`lazarus/mvbrowser`) |

## Clients

All of them speak the wire protocol to `mvmini-server`, have the same calls, the same record functions and conversions (with the same answers), and the example programs in their language. `install.sh` installs them.

* **Python:** `clients/python/mvmini.py`, one file of standard-library Python 3.8+; failures raise `MvError`. Programs as `mvmini-py-NAME`. It reaches MV Mini through `mvmini-server` (`mvmini.connect`) or opens a folder in its own process (`mvmini.open_folder`, through `bin/libmvmini.so`, which `./build.sh` makes and `install.sh` puts beside `mvmini.py`). The same library, with its C API in `libmvmini/libmvmini.h`, embeds MV Mini in C programs and LuaJIT. [clients/python/README.md](clients/python/README.md)
* **Lua:** `clients/lua/mvmini.lua` for Lua 5.1–5.4 and LuaJIT, through LuaSocket or nginx's cosockets; also the server side of Lua commands and an HTTP/JSON gateway for nginx. [clients/lua/README.md](clients/lua/README.md)
* **tiko:** `clients/tiko/mvmini`, the `Database` API of MV Mini 0.2 as a client; programs as `mvmini-tiko-NAME`. [clients/tiko/README.md](clients/tiko/README.md)

## Behind nginx

nginx can stand in front of `mvmini-server` in two ways: `stream {}` passes the binary protocol on (adding TLS, limits and logs, with the clients unchanged), and the HTTP/JSON gateway `clients/lua/mvmini_http.lua` (lua-nginx-module or OpenResty) turns `GET /mv/FILE/ID`, `PUT`, `PATCH` and `DELETE` into MV Mini calls, with fields named by the dictionary. [examples/nginx](examples/nginx/README.md) has worked examples, each with a `run.sh` that starts the servers and nginx as your own user in a scratch folder, sends real requests and checks the answers:

| example | |
|---|---|
| `tls-stream` | nginx ends TLS for the binary protocol; the server stays on loopback |
| `several-databases` | one server per folder, each on its own port and URL path (with `mvmini@NAME`) |
| `json-gateway` | the gateway, with a read-only and a read-write location on their own tokens |
| `access-control` | passwords, address lists and client certificates in front of the gateway |
| `web-page` | a contacts browser in plain HTML and JavaScript on the gateway |
| `limits` | rate, concurrency, body size and timeouts (429, 503, 413) |
| `unix-socket` | nginx to the server over a Unix socket, and the permissions that takes |
| `systemd` | units running nginx with an `mvmini@` instance, ordered and tied together |

```bash
examples/nginx/run-all.sh       # after ./build.sh; needs nginx with the stream and Lua modules
```

## Storage

A database is a folder: `mvmini.lock` (the one program that owns it holds an exclusive lock on it), `_catalog.mvf` (files, indexes, dictionaries, limits, sequences, the format number), one `NAME.mvf` per file, `_journal.mvj` only while a transaction over several files is being stored, and `server.token` when the server made its own. Everything is its owner's alone (folders 0700, files 0600).

Each `.mvf` is an append-only log of CRC-checked entries. A write is one append and a flush (`--no-sync` or `Open(Folder, False)` for speed instead). After a crash a torn entry at the end is cut off; damage with good entries after it gives `MV_CORRUPT` and leaves the file alone. Old copies are reclaimed by `Compact`, or by themselves once more than half of a file over 1 MB is dead. `Backup` copies a consistent folder while writes go on. The book's appendix B has the format byte by byte.

## Limits

| Thing | Limit |
|---|---|
| file and field names | 1–64 characters: a letter, then letters, digits, `_ . -` |
| record ids | 1–255 bytes of UTF-8, no marks or control characters |
| a record | about 256 MB, or the file's own limit (`SetLimits`) |
| a wire message | 300 MB; a larger answer gets `MV_TOO_LARGE` and the connection stays |
| sessions on a server | one thread each; at most 512 connections at once, 16 of them still to give their token |
| a transaction | 100,000 writes and 256 MB; past that a write gets `MV_TOO_LARGE` |
| a token off loopback | at least 16 bytes |
| before the token is accepted | 64 KB, within 10 seconds of connecting |
| numbers in a command | −2,147,483,648 to 2,147,483,647 (field numbers, page sizes, waits, limits); a larger one gets `MV_BAD_ARGUMENT`, never a wrapped value |
| a Lua command | `--lua-max-steps` instructions a call (default 100 million), `--lua-max-mb` of memory a session (default 64) |

What MV Mini leaves out on purpose (a query language, a report writer, computed dictionary fields, users and permissions inside the database, replication) is listed in chapter 1 of the book.

## Tests

```bash
./build.sh test                 # bin/selftest, then bin/test_mvmini
```

* **`bin/selftest`** tests the units in its own process: dynamic arrays and conversions; the embedded database (records, indexes, the dictionary, persistence, crash-tail repair, compaction); a service run in-process (sessions, mandatory locks, lock waits, tokens and admin rights, Unix sockets, TLS, the connection limits, StopServe); transactions and the journal, hooks, watches, backup, audit, extensions and Lua. It serves on ports 7701-7708.
* **`bin/test_mvmini`** starts `bin/mvmini-server` over TCP, a Unix socket and TLS, and tests the client against it.
* Each client has its own tests: `python3 clients/python/test_mvmini.py`, `lua5.4 clients/lua/test_mvmini.lua`, and the tiko client's `bin/test_mvmini` in `clients/tiko`.

The TLS tests need `openssl`, and the Lua ones Lua 5.4; each set is skipped without them.

## Layout

```
mvmini/          the units (mvmini/README.md): MvMini (the API, client, record functions),
                 MvEmbedded (embedded mode, TMvService, OpenWhere), MvEngine, MvStore, MvProto,
                 MvServe, MvExt, MvLua, MvTls, MvTlsServer; mvmini_client.lpk for Lazarus
server/          mvmini_server.pas (mvmini-server), custom_server.pas (with the example extensions)
extensions/      orders, accounts, search (extensions), bookkeys (a write hook), extutil;
                 lua/accounts.lua: ACCOUNTS.TRANSFER as a Lua command
programs/        hello marks dates dump counter example-client contacts library mvcsv mvdict
                 mvbank bench
examples/        embedded.pas; nginx/: mvmini-server behind nginx, eight examples with run.sh
lazarus/         mvbrowser: a Lazarus record browser
tests/           selftest.pas, test_mvmini.pas
clients/python/  mvmini.py, its tests and programs
clients/lua/     mvmini.lua + mvrec.lua (the client), mvserver.lua (Lua commands in the server),
                 mvmini_http.lua + nginx/ (the HTTP/JSON gateway), test_mvmini.lua
clients/tiko/    the tiko client module, its tests and programs; install-into-tiko.sh
service/         systemd units: mvmini.service, mvmini@.service (one server per database)
book/            Using the MV Mini System (PDF, the HTML it is made from, make-book.sh)
bin/             what build.sh makes
build.sh         builds everything with fpc; ./build.sh test also runs the tests
install.sh       installs the server, programs, units and clients; uninstall.sh removes them
make-release.sh  builds dist/mvmini-VERSION.zip
CHANGES.md       what changed in each version
```

## The book

*Using the MV Mini System* (`book/Using-MV-Mini.pdf`) covers all of this at length, with every example taken from the real sources. `book/make-book.sh` rebuilds it after `./build.sh`: it runs the programs to capture their output, puts the sources in, and prints the PDF with headless Chrome.

## Changes

What changed in each version is in [CHANGES.md](CHANGES.md).

## License

Copyright (c) 2026, Donald Montaine.

* **The software** is under the [BSD 2-Clause License](LICENSE). That covers every program, library unit, script, client, example, test and build file, including code shown in the book.
* **The documentation** is under [CC BY-SA 4.0](LICENSE-docs). That covers the book, this README and the other Markdown files.
