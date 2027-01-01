# MV Mini

A very small multivalue database, written in Free Pascal, for Linux and Windows. It is a data provider: it has no command shell, no query language and no embedded language. Your program does the programming, through one class, `TMvDatabase`.

| Mode | Like | How | For |
|---|---|---|---|
| Embedded | SQLite | `TMvEmbeddedDb.Create` then `Db.Open('/path/to/folder')` | one program, one user |
| Service | PostgreSQL / MySQL | `TMvDatabase.Create` then `Db.ConnectTo('127.0.0.1:7171', Token)`, `Db.ConnectTo('unix:/run/mvmini/mvmini.sock')` or, with TLS, `Db.ConnectTo('tls:dbhost:7171', Token, CaFile)` against `mvmini-server` | many programs and users |

Both modes have the same calls and behave the same way. Python, Lua and tiko programs reach the server through their own clients.

## Quick start

```bash
./build.sh                      # needs fpc 3.2 (sudo apt install fpc); everything into bin/
./install.sh                    # the server, programs, Pascal units and clients; then the tests
mvmini-server ./data &          # serves ./data on 127.0.0.1:7171; prints where it put its token
export MVMINI_TOKEN=$(cat data/server.token)
mvmini-hello 127.0.0.1:7171     # a first program, through the server
mvmini-hello ./other-data       # the same program, embedded: it opens the folder itself
```

`./install.sh --help` lists its options: `--prefix` (programs, default `~/.local/bin`), `--pascal-dir`, `--python-dir`, `--lua-dir`, `--tiko`, `--build`, and `--no-…` to leave a part out. It needs no root and records what it installs in `~/.local/share/mvmini/install-manifest`; `./uninstall.sh` (`--dry-run` to see first) removes exactly that. Data folders are never touched. A release zip (`./make-release.sh` builds one) has the programs prebuilt for linux x86-64, so installing it needs no compiler.

### On Windows

MV Mini runs on 64-bit Windows 10 (version 1903 or later) and Windows 11. The installer, `win-mvmini-VERSION-setup.exe`, puts it in a folder you choose, adds the server to the Start menu and, if you like, the programs to `Path`; its uninstaller leaves your databases alone. Or unpack `win-mvmini-VERSION.zip` and run it from its folder. In PowerShell:

```powershell
Expand-Archive win-mvmini-0.3.2.zip .
cd win-mvmini-0.3.2
.\bin\hello.exe .\hello-data                    # embedded: it opens the folder itself
.\bin\mvmini-server.exe .\data                  # the server, in a window of its own
```

```powershell
.\bin\hello.exe 127.0.0.1:7171                  # in another window: the server saved its token for you
```

A data folder works on both systems unchanged. Unix sockets, systemd and the nginx examples are for Linux. Chapter 17 of the book covers Windows in full, and [WINDOWS.md](WINDOWS.md) covers building there.

## A first program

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

A record is a dynamic array held as UTF-8: fields are separated by FM (0x1D), values by VM (0x1E) and subvalues by SVM (0x1F), the marks WebMV/TFMD uses. Invalid UTF-8 is refused. Record ids are 1–255 bytes of UTF-8 with no marks or control characters.

The unit `MvMini` has the functions that work on records, none of which needs a database:

* dynamic arrays: `Extract`, `Replace`, `MvInsert`, `Remove`, `DCount`, `Locate`, `Part`, `SplitMarks`, `Join`, the `TMvRecord` wrapper, and `AssocAppend`, `AssocFind`, `AssocGet`, `AssocSet`, `AssocRemove`, `AssocCount` for associated values;
* conversions: `OConv` and `IConv` with the date (`D`, `D4/`, `DISO` …), time (`MT`, `MTS`), scaled-number (`MDn`, `MDn,$`), case (`MCU`, `MCL`, `MCT`), padding (`Ln`, `Rn`), extraction (`Gsdn`, `Tn`) and hex (`MX`) codes;
* display, CSV and JSON: `ShowMarks`, `CharCount`, `PadText`, `Columns`, `ParseCsv`, `CsvLine`, `RecordToJson`.

## Calls

| Area | Calls |
|---|---|
| Files | `CreateFile` `DeleteFile` `ListFiles` `Compact` `SetLimits` `SetFileSync` `FileInfo` |
| Records | `Read` `ReadU` `Write` `WriteU` `DeleteRecord` `Exists` `ReadV` `WriteV` `ReadArray` `WriteArray` `ReadMany` `WriteMany` |
| Optimistic writes | `ReadStamp` `WriteIf` (`MV_CHANGED` if the record's contents changed since) |
| Listing | `SelectAll` `SelectPage` `Count` `NextId`; client side `TSelectList` `SortIds` `FilterIds` |
| Sequences | `NextSeq` `SetSeq` |
| Transactions | `BeginTransaction` `Commit` `Rollback` `InTransaction` |
| Locks | `Lock` `LockShared` `Unlock` `LockFile` `UnlockFile` `UnlockAll`, with an optional wait in milliseconds |
| Indexes | `CreateIndex` (exact, numeric, or through a conversion such as `'MCU'`) `DeleteIndex` `ListIndexes` `IndexConversion` `Find` `FindRange` `FindPrefix` `CountFind` `CountRange` `CountPrefix` |
| Dictionary (optional) | `DefineField` `RemoveField` `GetField` `ListFields` `GetDictionary` `FieldNo` `ReadNamed` `WriteNamed` `FindNamed` `CacheDictionary` |
| Dictionary upkeep | `RenameField` `SetFieldConversions` `SetFieldDescription` `FieldNames` `ExportDictionary` `ImportDictionary` `CopyDictionary` `ClearDictionary` `CheckRecord` |
| Changes | `Watch` `Unwatch` `WaitChange` |
| Operations | `Stats` `Backup` `SetAudit` `GetAudit` `Ping` `Reconnect` `ServerVersion` |
| Sessions | `OpenSession`: another session on an embedded database, for another thread |
| Extensions and hooks | `CallExtension` `ListExtensions`; in a server or embedded program `RegisterExtension` `RegisterHook` |

* Every call returns a status, `MV_OK` (0) or the reason (`MV_NOT_FOUND`, `MV_LOCKED` …), and `LastError` gives the reason in words. Nothing raises an exception. Answers come back in `out` parameters.
* Locks are mandatory and belong to a session. While another session holds a record's lock, a `Write` or `DeleteRecord` of it is refused with `MV_LOCKED`. `Write` and `DeleteRecord` release your lock; `WriteU` keeps it. A session's locks end with it.
* Indexes hold every value and subvalue of their field. They are kept in memory, loaded when a file is opened (saved at the last clean close, or else rebuilt) and updated with every write.
* There is no query language. `SelectAll` lists every id in a stable order, and `Find`, `FindRange` and `FindPrefix` go through an index. Anything more is the client's job, or an extension's.
* A transaction keeps a session's writes until `Commit`, which stores all of them or none, even across a crash.

## The service

```bash
mvmini-server /var/lib/mvmini/data --host 127.0.0.1 --port 7171 --token-file /etc/mvmini/token
mvmini-server /var/lib/mvmini/data --host unix:/run/mvmini/mvmini.sock --allow-gid 1001
mvmini-server /var/lib/mvmini/data --host 0.0.0.0 --token-file /etc/mvmini/token \
    --tls-cert /etc/mvmini/tls.crt --tls-key /etc/mvmini/tls.key \
    --admin-token-file /etc/mvmini/admin-token --backup-dir /var/backups/mvmini
```

* Each connection is a session with its own thread, locks and transaction.
* TCP always needs a token, loopback included. Without `--token-file` or `MVMINI_TOKEN`, the server makes one in `FOLDER/server.token` (mode 0600) and prints where it is. On Windows it also saves it for your own programs, and `mvtoken save HOST:PORT FILE` saves the token of any other server, so nothing need be set in a new window.
* A Unix socket admits the server's own user, root and those named with `--allow-uid` and `--allow-gid`. It needs a token only if the server was given one.
* With `--admin-token-file`, only admin sessions may `DeleteFile`, `SetFileSync`, `SetLimits`, `Backup` and `SetAudit`. `--tokens-file` gives each application its own token (`NAME TOKEN [admin]` a line).
* TLS (`--tls-cert`, `--tls-key`) uses the system's OpenSSL 3. Clients connect to `tls:HOST:PORT`; the tools read the certificate to trust from `$MVMINI_TLS_CA`.
* `--lua-dir DIR` makes every `NAME.lua` in DIR a set of server-side commands (Lua 5.4).
* `service/` has systemd units for one server, or one per database folder: see [service/README.md](service/README.md).
* `TMvService` (unit `MvEmbedded`) serves a folder from a thread of your own program, with your extensions and hooks. `server/custom_server.pas` (`bin/custom-server`) is a server with the example extensions built in.

* `--flush-within MS` answers writes before they are on the disk and flushes them every MS milliseconds. It is off by default. **With it, a power cut can lose the last moment's acknowledged writes.** Files set to `MV_SYNC_ON`, and commits over several files, still wait for the disk.

Chapter 10 of the book covers the service in full, and chapter 16 what each choice risks.

## Extensions and hooks

An extension is a Pascal function compiled into your server; clients in any language call it by name:

```pascal
function PostOrder(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
{ Db is bound to the calling session: ReadU, Write, Find, ReadNamed ... as that client }
...
RegisterExtension('ORDERS.POST', @PostOrder);              { unit MvExt, at start-up }

St := Db.CallExtension('ORDERS.POST', Join([Cust, Item, '2']), OrderId);   { any client }
```

`extensions/` has `orders.pas` (ORDERS.POST), `accounts.pas` (ACCOUNTS.TRANSFER: two locks and a transaction in one round trip), `search.pas` (SEARCH.CONTAINS, SEARCH.COUNT) and a write hook, `bookkeys.pas`. `extensions/lua/accounts.lua` is ACCOUNTS.TRANSFER as a Lua command. A write hook (`RegisterHook('BOOKS', @Before, @After)`) runs on every write of a file from every session, and may change the record or refuse the write (`MV_REFUSED`).

## Programs

`build.sh` puts them in `bin/`; `install.sh` installs them as `mvmini-NAME` (and `mvcsv`, `mvdict`, `mvbank`). `WHERE` is a folder, opened in the program, or a server: `HOST:PORT`, `tls:HOST:PORT` or `unix:/PATH`, with the token from `$MVMINI_TOKEN`. Each program prints its usage with `--help`.

| Program | What it shows |
|---|---|
| `hello [WHERE]` | open, write, read |
| `marks`, `dates` | the dynamic-array functions; the conversion codes, both ways |
| `dump WHERE FILE` | every record, labelled and converted through the dictionary |
| `counter [N] [WHERE]` | a shared counter under a record lock |
| `example-client [WHERE]`, `contacts [WHERE]` | a client's first steps; a dictionary, named fields and an index on a multivalued field |
| `library WHERE` | a library catalog with loans: multivalued authors, associated borrowers and due dates, indexes, locks in a fixed order |
| `mvcsv import\|export WHERE FILE ...` | CSV in (RFC 4180, header row to dictionary) and CSV or JSON out, through the conversions |
| `mvdict WHERE FILE ...` | the dictionary from the command line |
| `mvbank [...]` | a multi-threaded load test that checks its own result; `--server-side` does each transfer with ACCOUNTS.TRANSFER |
| `bench [N] [WHERE]` | times the common operations |
| `mvbrowser [WHERE [FILE [ID]]]` | a Lazarus window that finds, browses, edits and exports records through the dictionary (`lazarus/mvbrowser`) |

## Clients

Each client speaks the wire protocol to `mvmini-server` and has the same calls, record functions and conversions. `install.sh` installs them.

* Python: `clients/python/mvmini.py`, one file of standard-library Python 3.8+. It can also open a folder in its own process (`mvmini.open_folder`), through `bin/libmvmini.so`. See [clients/python/README.md](clients/python/README.md).
* Lua: `clients/lua/mvmini.lua` for Lua 5.1–5.4 and LuaJIT, with the server side of Lua commands and an HTTP/JSON gateway for nginx. See [clients/lua/README.md](clients/lua/README.md).
* tiko, a BASIC-like language hosted at [tiko-lang.net](https://tiko-lang.net): the module `clients/tiko/mvmini`. See [clients/tiko/README.md](clients/tiko/README.md).
* C: `libmvmini.so` (`libmvmini.dll` on Windows) embeds MV Mini in C programs and LuaJIT; its API is in `libmvmini/libmvmini.h`.

## Behind nginx

nginx can stand in front of `mvmini-server` in two ways. Its `stream` module passes the binary protocol on, adding TLS, limits and logs, with the clients unchanged. The HTTP/JSON gateway `clients/lua/mvmini_http.lua` (lua-nginx-module or OpenResty) turns `GET /mv/FILE/ID`, `PUT`, `PATCH` and `DELETE` into MV Mini calls, with fields named by the dictionary. [examples/nginx](examples/nginx/README.md) has eight worked examples, each with a `run.sh` that starts the servers and nginx as your own user, sends requests and checks the answers:

```bash
examples/nginx/run-all.sh       # after ./build.sh; needs nginx with the stream and Lua modules
```

## Storage

A database is a folder: `mvmini.lock` (held by the one program that owns the folder), `_catalog.mvf` (files, indexes, dictionaries, limits, sequences), one `NAME.mvf` per file with its `NAME.mvx` (the id map and indexes saved at a clean close, to open fast; it can always be deleted), `_journal.mvj` while a transaction over several files is being stored, and `server.token` when the server made its own. Folders are created with mode 0700 and files with 0600.

Each `.mvf` is an append-only log of CRC-checked entries. A write is one append and a flush (`--no-sync` or `Open(Folder, False)` trades the flush for speed). After a crash what was cut short at the end is cut off; other damage with good entries after it gives `MV_CORRUPT` and leaves the file alone: at open when the whole log is read, or, when the file opens from its `.mvx`, at the first read of the damaged record. A disk that can't be read answers `MV_IO`, and nothing is cut off or removed because of it. A folder that has data files and no `_catalog.mvf` does not open: restore the catalog from a backup. Old copies are reclaimed by `Compact`, or automatically once more than half of a file over 1 MB is dead. `Backup` copies a consistent folder while writes go on, and checks every entry it copies. `mvmini-server --check FOLDER` checks a backup, or any folder no program has open.

Chapter 16 of the book covers storage and operations, chapter 18 lists the limits, and appendix B gives the file formats.

## Tests

```bash
./build.sh test                 # the programs of tests/, and bin/test_libmvmini with a C compiler
```

On Windows, `.\build.ps1 test`.

* `bin/selftest` tests the units in its own process, including a service run in-process on ports 7701-7710.
* `bin/storetest` puts the engine under faults: full disks, power cuts played on copies of files, damage, failed flushes.
* `bin/browsertest` tests what the record browser does to records, without its window: conversions, two people at one record, undo, export.
* `bin/modeltest` does random work on a folder and compares every record and search with a plain list.
* `bin/test_mvmini` starts `bin/mvmini-server` over TCP, a Unix socket and TLS, and tests the client against it.
* Each client has its own tests: `python3 clients/python/test_mvmini.py`, `lua5.4 clients/lua/test_mvmini.lua`, and the tiko client's `bin/test_mvmini` in `clients/tiko`.

The TLS tests need `openssl`, and the Lua ones Lua 5.4; each set is skipped without them.

## Layout

```
mvmini/          the units (mvmini/README.md): MvMini (the API, client, record functions),
                 MvEmbedded (embedded mode, TMvService, OpenWhere), MvEngine, MvStore,
                 MvKeyMap, MvBTree, MvProto, MvServe, MvExt, MvLua, MvTls, MvTlsServer,
                 MvOs (Windows' file calls);
                 mvmini_client.lpk for Lazarus
server/          mvmini_server.pas (mvmini-server), custom_server.pas (with the example extensions)
extensions/      orders, accounts, search (extensions), bookkeys (a write hook), extutil;
                 lua/accounts.lua: ACCOUNTS.TRANSFER as a Lua command
programs/        hello marks dates dump counter example-client contacts library mvcsv mvdict
                 mvbank bench
examples/        embedded.pas; nginx/: mvmini-server behind nginx, eight examples with run.sh
lazarus/         mvbrowser: a Lazarus record browser
libmvmini/       the engine as a C library (libmvmini.so): libmvmini.pas, libmvmini.h, a C test
tests/           selftest.pas, storetest.pas, modeltest.pas, browsertest.pas, test_mvmini.pas
clients/python/  mvmini.py, its tests and programs
clients/lua/     mvmini.lua + mvrec.lua (the client), mvserver.lua (Lua commands in the server),
                 mvmini_http.lua + nginx/ (the HTTP/JSON gateway), test_mvmini.lua
clients/tiko/    the tiko client module, its tests and programs; install-into-tiko.sh
service/         systemd units: mvmini.service, mvmini@.service (one server per database)
book/            Using the MV Mini System (the PDF, its HTML source, make-book.sh)
bin/             what build.sh makes
build.sh         builds everything with fpc; ./build.sh test also runs the tests
install.sh       installs the server, programs, units and clients; uninstall.sh removes them
build.ps1        the same on Windows; build-dlls.ps1 builds OpenSSL and Lua there (WINDOWS.md)
make-release.sh  builds dist/mvmini-VERSION.zip; release/README.md is the download page's README
CHANGES.md       release notes
```

## The book

*Using the MV Mini System* (`book/Using-MV-Mini.pdf`) is the full documentation. Its examples are taken from the sources in this tree. `book/make-book.sh` rebuilds it after `./build.sh`: it runs the programs to capture their output and prints the PDF with headless Chrome.

## Changes

Release notes are in [CHANGES.md](CHANGES.md).

## License

Copyright (c) 2026, Donald Montaine.

* The software is under the [BSD 2-Clause License](LICENSE). That covers every program, library unit, script, client, example, test and build file, including code shown in the book.
* The documentation is under [CC BY-SA 4.0](LICENSE-docs). That covers the book, this README and the other Markdown files.
