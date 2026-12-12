# Changes

## 0.2.1 (December 2026)

MV Mini 0.2.1 is a multivalue database written in Free Pascal, with an embedded mode, a server, and clients in Pascal, Python, Lua and tiko. It runs on Linux x86-64 and on 64-bit Windows.

### New in 0.2.1

* **Windows.** MV Mini now runs on 64-bit Windows 10 (1903 or later) and Windows 11, from one code base with the Linux version. `win-mvmini-0.2.1.zip` holds the programs prebuilt, `libmvmini.dll`, and OpenSSL 3.5 and Lua 5.4 built from their source releases. Database folders, the file format and the wire protocol are the same on both systems, so a folder can be copied between them and clients on one can use a server on the other.
* **The book** has a chapter on Windows (chapter 17; Reference is now chapter 18) and short "On Windows" notes in the other chapters.

### What the release contains

* `mvmini-server`, the multi-user service, over TCP, TLS or a Unix socket, and `custom-server`, the same server with the example extensions built in.
* The Pascal units in `mvmini/`: `MvMini` (the `TMvDatabase` client, the record functions and the conversions) and `MvEmbedded` (`TMvEmbeddedDb` for a folder opened in your program, `TMvService` for a server run from your program, `OpenWhere`), with `mvmini_client.lpk` for Lazarus.
* Twelve example programs in `programs/`, among them `library`, `mvcsv`, `mvdict`, the load test `mvbank` and `bench`, and a Lazarus record browser in `lazarus/mvbrowser`.
* Clients in `clients/`: Python (one file, standard library only), Lua (5.1 to 5.4 and LuaJIT) and tiko (a BASIC-like language, tiko-lang.net), each with the same calls, record functions and conversions. The Python and tiko clients come with the example programs in their language.
* `libmvmini.so`, the engine as a C library (`libmvmini/libmvmini.h`). Python's `mvmini.open_folder` uses it to open a folder in the Python program's own process.
* The Windows release, `win-mvmini-0.2.1.zip`: the same programs, `libmvmini.dll`, and OpenSSL 3.5 and Lua 5.4 built from their source releases.
* systemd units in `service/`: `mvmini.service` for one server, `mvmini@.service` for one server per database folder.
* Eight worked nginx configurations in `examples/nginx`, each with a script that runs and checks it: TLS for the binary protocol, several databases, the HTTP/JSON gateway, access control, a web page, limits, Unix sockets and systemd.
* The book, *Using the MV Mini System* (`book/Using-MV-Mini.pdf`).

### Features

* Files of records held as UTF-8 dynamic arrays (fields, values, subvalues), with reads and writes of whole records, single fields and many records in one call.
* Mandatory record locks that belong to a session, shared locks, file locks, lock waits served in turn, and optimistic writes (`ReadStamp`, `WriteIf`).
* Transactions that store all of their writes or none, across files and across a crash.
* Indexes on any field (exact, numeric, or through a conversion), with `Find`, `FindRange` and `FindPrefix`.
* An optional dictionary with named fields and input and output conversions.
* Change notification (`Watch`, `WaitChange`), statistics, an audit trail, online backup, sequences, and per-file limits and sync settings.
* Extensions (Pascal functions compiled into a server, called by name from any client), server-side commands in Lua (`--lua-dir`, sandboxed, with step and memory limits), and write hooks.
* Tokens for TCP connections, an optional admin token, a token per application (`--tokens-file`), peer checks on Unix sockets, and TLS through the system's OpenSSL 3.

### Behaviour to know

* Every call returns a status; nothing raises an exception. The statuses and their numbers are the same in every client.
* TCP always needs a token, loopback included. A server started without one makes a token in `FOLDER/server.token` and prints where it is.
* A write is acknowledged once it is on the disk, unless syncing is turned off (`--no-sync`, `Open(Folder, False)` or `SetFileSync`). Synced writes from many sessions share their flushes.
* A database folder is owned by one program at a time, a server or an embedded program. A second open answers `MV_IN_USE`.
* An exception in an extension fails that command (`MV_EXTENSION_FAILED`), one in a before hook refuses the write (`MV_REFUSED`), and any other failure in a session ends that session only. The server goes on.
* SIGTERM, SIGINT, SIGHUP and SIGQUIT stop the server cleanly.
* `Today`, `TimeNow` and the audit trail use the local time zone, as the C library reads `TZ`.
* File names are case-sensitive, but `CreateFile` refuses, with `MV_BAD_NAME`, a name that differs only in case from an existing file's, and the names Windows reserves for devices (`CON`, `NUL`, `COM1` and so on). A database folder can then be used on Linux and on Windows.
* Every example program prints its usage for `-h` or `--help`, and exits with status 2 for an unknown option or a bad argument.
* The tiko module is a client only. A tiko program connects to a server; it cannot open a folder itself.

### On Windows

* Windows 10 version 1903 or later, or Windows 11, x86-64, with data folders on NTFS.
* The zip is unpacked and run from its folder. It needs no administrator and changes nothing else on the machine.
* A data folder works on Linux and Windows unchanged. A folder that holds two files whose names differ only in case is refused on Windows.
* An access list that admits only the owner, SYSTEM and Administrators takes the place of modes 0700 and 0600.
* There are no Unix sockets: a local server is reached on `127.0.0.1` with a token. There is no Windows service, and the nginx examples are for Linux.
* The Pascal, Python and C clients are tested on Windows; the Lua and tiko clients are not.

### Compatibility

* The folder format number is 1. A folder is the same whether a server or an embedded program opens it, in Pascal or through `libmvmini.so`, and a folder with a newer format number is refused with `MV_VERSION`.
* The wire protocol number is 2. Clients and servers also accept protocol 1, and refuse anything else with `MV_VERSION`.
* The Pascal, Python, Lua and tiko clients work against the same server at once and respect each other's locks.

### Installation

* `./install.sh` installs the server and programs into `~/.local/bin`, the Pascal units into `~/.local/lib/mvmini-pascal`, the Python and Lua clients, and the tiko client when a tiko toolchain is found. Then it runs the tests. It needs no root; `./install.sh --help` lists the options.
* `./uninstall.sh` removes what `install.sh` installed and never touches data folders.
* The release zips have the programs prebuilt, for linux x86-64 and for Windows x86-64. Building from source needs Free Pascal 3.2: `./build.sh`, or `./build.sh test` to run the tests as well; on Windows `.\build.ps1` and `.\build.ps1 test`.
* Optional at run time, each loaded only when used: OpenSSL 3 for TLS, Lua 5.4 for `--lua-dir`.
* The software is under the BSD 2-Clause License (`LICENSE`). The book and the documentation are under CC BY-SA 4.0 (`LICENSE-docs`).
