# mvmini for tiko

The tiko client of `mvmini-server`: the `mvmini` module, which speaks the wire protocol of the
book's appendix A and has the whole tiko `Database` API of MV Mini 0.2, every call made by the
server. Programs written for MV Mini 0.2 that connected to a server compile unchanged.

```freebasic
#import "vendor/mvmini"

dim as mvmini.Database db
if( db.ConnectTo( "127.0.0.1:7171", environ( "MVMINI_TOKEN" ) ) <> mvmini.MV_OK ) then
    print db.LastError( ) : end 1
end if
db.CreateFile( "CUSTOMERS" )
db.Write( "CUSTOMERS", "1", "Ann Lee" & mvmini.FM & "Paris" & mvmini.FM & "2024-03-01" )
dim as string rec
db.Read( "CUSTOMERS", "1", rec )
print mvmini.Extract( rec, 2 )                              '' Paris

if( db.ReadU( "CUSTOMERS", "1", rec, 5000 ) = mvmini.MV_OK ) then      '' read and lock
    db.Write( "CUSTOMERS", "1", mvmini.Replace( rec, 2, 0, 0, "Lyon" ) )  '' write and unlock
end if

db.BeginTransaction( )                                      '' all or nothing
db.Write( "CUSTOMERS", "2", "Bob" )
db.Write( "CUSTOMERS", "3", "Cy" )
db.Commit( )
db.Close( )
```

## Install

Three ways to reach the module:

* **Into the toolchain**, next to `vendor/libpq` and `vendor/mariadb`:
  `clients/tiko/install-into-tiko.sh [TIKO_DIR]` (default `$TIKO_DIR`, then `~/tiko-lang`)
  copies `mvmini/` to `TIKO_DIR/pkg/vendor/mvmini`. Any program can then write
  `#import "vendor/mvmini"` with nothing in its `tiko.toml`. `--uninstall` takes it out again.
* **As a dependency** in a project's `tiko.toml`:
  `mvmini = { path = "/path/to/MV-Mini/clients/tiko/mvmini" }` (the module's folder), then
  `#import "mvmini"`.
* **By path**, as the programs here do: `#import "../mvmini"`.

The module needs nothing beyond tiko's standard library (`std/net`, `std/tls`, `std/fs`,
`std/containers`). The release's `install.sh` builds and installs it with the programs below.

## Connecting

| | |
|---|---|
| `Connect( host, port, token [, timeoutMs] )` | TCP; `host` may be `"unix:/PATH"` (port ignored) |
| `ConnectTo( where, token [, caFile [, timeoutMs]] )` | `where` as the tools take it, below |
| `ConnectEnv( [where] )` | as the tools connect: `where`, else `$MVMINI_WHERE`, else `127.0.0.1:7171`; the token from `$MVMINI_TOKEN`, extra TLS roots from `$MVMINI_TLS_CA` |
| `UseTls( [caFile [, serverName]] )` | before `Connect`: TCP connections use TLS |
| `Reconnect( )` | connects again with the same arguments: a new session, the old locks are gone |
| `Ping( )`, `Close( )` | |
| `IsOpen( )`, `IsRemote( )`, `ServerVersion( )`, `ServerProtocol( )` | |

| `where` | |
|---|---|
| `"127.0.0.1:7171"`, `"[::1]:7171"` | TCP: a token is always needed |
| `"tls:dbhost:7171"` | TCP with TLS: the server's certificate is checked against the system's roots plus `caFile`, and its name against the host (or `UseTls`'s `serverName`) |
| `"unix:/run/mvmini/mvmini.sock"` | a Unix socket: no token; the server checks who you are |

TLS needs a thread with at least 256 KB of stack. The main thread has 8 MB; start others with
`threadcreate( @proc, param, 1024 * 1024 )`, or `Connect` refuses TLS with `MV_BAD_ARGUMENT`
instead of crashing in OpenSSL.

## The calls

Every call returns a status, `MV_OK` (0) or an `MV_` number; `LastError( )` says why the last
one failed and `LastStatus( )` gives its number. Results come back through `byref` arguments.

* **Files**: `CreateFile`, `DeleteFile`, `ListFiles`, `Compact`, `SetFileSync`, `SetLimits`, `FileInfo`.
* **Records**: `Read`, `ReadU`, `Write`, `WriteU`, `DeleteRecord`, `Exists`, `ReadV`, `WriteV`,
  `ReadArray`, `WriteArray`, `ReadMany`, `WriteMany`, `ReadStamp`, `WriteIf`, `SelectAll`,
  `SelectPage`, `Count`, `NextId`, `NextSeq`, `SetSeq`.
* **Transactions**: `BeginTransaction`, `Commit`, `Rollback`, `InTransaction`.
* **Locks**: `Lock`, `LockShared`, `Unlock`, `LockFile`, `UnlockFile`, `UnlockAll`. Waits are in
  milliseconds; 0 answers at once.
* **Indexes**: `CreateIndex`, `DeleteIndex`, `ListIndexes`, `IndexConversion`, `Find`,
  `FindRange`, `FindPrefix`.
* **The dictionary**: `DefineField`, `RemoveField`, `ListFields`, `GetField`, `GetDictionary`,
  `FieldNo`, `ReadNamed`, `WriteNamed`, `FindNamed` (through the field's conversions), and the
  upkeep: `RenameField`, `SetFieldConversions`, `SetFieldDescription`, `ClearDictionary`,
  `CopyDictionary`, `ExportDictionary`, `ImportDictionary`, `FieldNames`, `CheckRecord`,
  `CacheDictionary`.
* **Changes and operations**: `Watch`, `Unwatch`, `WaitChange`, `Stats`, `Backup`, `SetAudit`, `GetAudit`.
* **Extensions**: `CallExtension( command, args, result )` and `ListExtensions` run the server's
  own commands: built into a server program, or Lua scripts (`mvmini-server --lua-dir`).
* **One command as the wire has it**: `Exec( args, results )`, with `args[0]` a `CMD_` number.

Lists come back as dynamic arrays with `FM` between the entries: `DCount( list, FM )` and
`Part( list, FM, i )` walk them. One `Database` is one session (one connection) with its own
locks, transaction and watches, used by one thread at a time: give each thread its own.

**What went with the embedded engine.** MV Mini is now served by the Free Pascal
`mvmini-server`, and this module is only its client. `Open`, `OpenSession`, `RegisterHook`,
`UnregisterHook`, `Serve`, `RegisterExtension` and `EnableLua` are gone, with the engine,
the store and the server they belonged to. A program that opened a folder connects to a
server instead; hooks and extensions belong in the server (Lua scripts with `--lua-dir`, or
Pascal extensions built into it).

## Without a server

These run in your program:

* **Dynamic arrays**: `Part`, `DCount`, `Extract`, `Replace` (`-1` appends), `Insert`,
  `Remove`, `Locate`, `ShowMarks`, `PadText`, `CharCount`, `Columns`, `IsValidUtf8`,
  `IsValidId`, `IsValidName`, and `AssocCount`, `AssocAppend`, `AssocGet`, `AssocSet`,
  `AssocRemove` and `AssocFind` for associated fields. The `Record` type wraps a record,
  `SelectList` walks a list of ids, and `SortIds` and `FilterIds` sort and filter them.
* **Conversions**: `OConv( internal, code, external )` and `IConv( external, code, internal )`
  take every code MV Mini does (D, D4/, D2-, DISO and the E forms; MT, MTS; MDn, MDn, and
  MDn,$; MCU, MCL, MCT; Ln, Rn; Gsdn; Tn and Ts,n; MX). `IsValidConversion( code )`.
* **CSV and JSON**: `ParseCsv`, `CsvCell`, `CsvLine`, `JsonString`, `JsonField`, `RecordToJson`.
* **Constants**: the marks `IM`, `FM`, `VM`, `SVM`, `TM`; the `MV_` statuses and
  `StatusText( status )`; `MV_SYNC_DEFAULT`, `MV_SYNC_ON`, `MV_SYNC_OFF`, `MV_USER`; the `CMD_`
  numbers; `VERSION`, `PROTOCOL` and `MIN_PROTOCOL`.

## The programs

`programs/` has the MV Mini example programs. They take `HOST:PORT`, `tls:HOST:PORT` or
`unix:/PATH` where the 0.2 programs took a folder, and the same arguments as the Python and
Pascal versions; where WHERE is optional it defaults to `$MVMINI_WHERE`, then 127.0.0.1:7171.
The token comes from `$MVMINI_TOKEN`, extra TLS roots from `$MVMINI_TLS_CA`.

| program | what it shows |
|---|---|
| `hello [WHERE]` | connect, write, read back |
| `marks` | the dynamic-array functions (no server needed) |
| `dates` | the conversions, both ways (no server needed) |
| `dump WHERE FILE` | every record, labelled and converted by the dictionary |
| `counter [N] [WHERE]` | a shared counter under a lock: run several at once, nothing is lost |
| `example_client [WHERE]` | the 0.2 example-client |
| `contacts [WHERE]` | the 0.2 example-embedded: dictionary, named fields, an index on a multivalued field |
| `library WHERE` | the interactive library: loans, associated fields, locks in a fixed order |
| `mvcsv import\|export WHERE FILE ...` | CSV in and out, JSON out |
| `mvdict WHERE FILE VERB ...` | look after a dictionary |
| `mvbank [--connect WHERE] ...` | the load test that proves itself; without `--connect` it starts `mvmini-server` itself (`$MVMINI_SERVER`, else beside it, else the repository's `bin/`, else on the PATH) and stops it at the end |
| `bench [N] [WHERE]` | times the common operations, the same steps as the Pascal and Python benches |

Their output is the Pascal programs' line for line (all of them were compared on the same
inputs), and library, counter and mvbank share files and locks with the Pascal and Python
versions run against the same server. `mvbank --server-side` runs each transfer as the
server's `ACCOUNTS.TRANSFER`: start the server with `--lua-dir extensions/lua`.

## Building and testing

```bash
cd clients/tiko
tiko build                  # the module's test and every program, into clients/tiko/bin/
bin/test_mvmini             # needs ../../bin/mvmini-server (build.sh), or $MVMINI_SERVER
```

`bin/test_mvmini` starts `mvmini-server` on temporary folders, on ports from 7820-7849, over
TCP, on a Unix socket, with TLS and with Lua commands, and tests against it: every call, the
conversions, CSV and JSON, and each program, run as a user would run it (mvbank with 8
workers, client side, with its own server and with `--server-side`). It also checks that
`VERSION`, `PROTOCOL`, `MIN_PROTOCOL` and every `CMD_` and `MV_` number agree with the
server's `mvmini/mvmini.pas`. It ends with `tiko client: N passed, 0 failed`, and exits 1 on
any failure. The TLS tests need `openssl`; they are skipped without it.
