# MV Mini 0.3.0

MV Mini is a small multivalue database written in Free Pascal, for Linux and Windows. A program can open a database folder directly (embedded mode) or connect to `mvmini-server` (service mode); both modes have the same calls. Clients are included for Pascal, Python, Lua and tiko, a BASIC-like language hosted at https://tiko-lang.net.

## New in 0.3.0

* **Faster.** Compared with 0.2.1, a large file opens about 11 times faster after a clean close (10 times on Windows) and takes about 40 % of the memory. `Find` is three to five times faster, `FindRange` and `FindPrefix` about nine times, and writes that change an indexed field 23 to 29 % faster.
* **Counting without listing.** `CountFind`, `CountRange` and `CountPrefix` say how many records a search would list, usually in well under a millisecond whether the answer is ten records or a million.
* **TLS on Windows** accepts every server certificate Windows trusts. Before, a certificate from an authority the computer had not yet needed was refused.
* Database folders, the file format and existing programs work unchanged. A folder can be used by 0.2.1 and 0.3.0 in turn.

## Download

| System | File |
|---|---|
| Linux x86-64 | `mvmini-0.3.0.zip` |
| Windows x86-64 | `win-mvmini-0.3.0.zip` |

Each holds the sources, prebuilt programs, the book *Using the MV Mini System* (PDF) and the documentation. A database folder made on one system works on the other.

## Linux

Requirements:

* Linux x86-64 with glibc. No compiler is needed for the prebuilt programs.
* OpenSSL 3 (`libssl3`) for TLS connections.
* Optional: Python 3 for the Python client, Lua 5.4 with LuaSocket for the Lua client, a tiko toolchain (https://tiko-lang.net) for the tiko client, Free Pascal 3.2 to rebuild from source.

Install:

```bash
unzip mvmini-0.3.0.zip
cd mvmini-0.3.0
./install.sh
```

`install.sh` needs no root. It puts the programs in `~/.local/bin`, installs the Pascal units and the clients, and then runs the tests. `./install.sh --help` lists its options. `./uninstall.sh` removes what it installed and never touches data folders.

First steps:

```bash
mvmini-server ./data &
export MVMINI_TOKEN=$(cat data/server.token)
mvmini-hello 127.0.0.1:7171
```

## Windows

Requirements:

* Windows 10 version 1903 or later, or Windows 11, x86-64, with data folders on NTFS. No compiler is needed for the prebuilt programs.
* OpenSSL 3 and Lua 5.4 are included.
* Optional: Python 3 for the Python client, Free Pascal 3.2 to rebuild from source.

There is no installer: unpack the zip and run the programs from its folder. Deleting the folder removes MV Mini. In PowerShell:

```powershell
Expand-Archive win-mvmini-0.3.0.zip .
cd win-mvmini-0.3.0
.\bin\mvmini-server.exe .\data
```

The server runs in that window until Ctrl+C. In a second window, in the same folder:

```powershell
$env:MVMINI_TOKEN = Get-Content .\data\server.token
.\bin\hello.exe 127.0.0.1:7171
```

The programs are not signed. Windows may warn before it runs them, and where Smart App Control is on it may refuse them.

## Documentation

The book (`book/Using-MV-Mini.pdf`) covers the API, the server, extensions, the clients and operations; chapter 17 is about Windows. `README.md` in the zip is a shorter overview.

## License

Copyright (c) 2026, Donald Montaine. The software is under the BSD 2-Clause License; the book and documentation are under CC BY-SA 4.0. See `LICENSE` and `LICENSE-docs` in the zip. The Windows zip also holds OpenSSL (Apache License 2.0) and Lua (MIT License), with their licenses in `bin`.

## Source

https://github.com/dmontaine/mv-mini
