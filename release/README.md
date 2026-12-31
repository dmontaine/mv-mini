# MV Mini 0.3.0.1

MV Mini is a small multivalue database written in Free Pascal, for Linux and Windows. A program can open a database folder directly (embedded mode) or connect to `mvmini-server` (service mode); both modes have the same calls. Clients are included for Pascal, Python, Lua and tiko, a BASIC-like language hosted at https://tiko-lang.net.

## New in 0.3.0.1

* **An installer for Windows.** It needs no administrator's rights, lets you choose the program and database folders, can add the programs to `Path`, and puts the server, the record browser and the book in the Start menu. The uninstaller never removes a database folder.
* **Saved tokens on Windows.** The server saves its token for your own programs, so `MVMINI_TOKEN` need not be set in every new window. `mvtoken` saves the token of any other server.
* **UTF-8 on Windows.** The programs write UTF-8 whatever the window's code page. In 0.3.0, `mvcsv export` and `dump` could write `?` in place of a character: export such data again. The database itself was never affected.
* **On Linux**, programs built with Free Pascal 3.2.4 no longer stop with "invalid pointer" as they end. Nothing else changes there.
* The engine, the file format and the protocol are the ones of 0.3.0. Database folders and existing programs work unchanged.

## Download

| System | File |
|---|---|
| Linux x86-64 | `mvmini-0.3.0.1.zip` |
| Windows x86-64, the installer | `win-mvmini-0.3.0.1-setup.exe` |
| Windows x86-64, to unpack and run without installing | `win-mvmini-0.3.0.1.zip` |

Each holds the sources, prebuilt programs, the book *Using the MV Mini System* (PDF) and the documentation. A database folder made on one system works on the other.

## Linux

Requirements:

* Linux x86-64 with glibc. No compiler is needed for the prebuilt programs.
* OpenSSL 3 (`libssl3`) for TLS connections.
* Optional: Python 3 for the Python client, Lua 5.4 with LuaSocket for the Lua client, a tiko toolchain (https://tiko-lang.net) for the tiko client, Free Pascal 3.2 to rebuild from source.

Install:

```bash
unzip mvmini-0.3.0.1.zip
cd mvmini-0.3.0.1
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

With the installer: run `win-mvmini-0.3.0.1-setup.exe`, then start **MV Mini Server** from the Start menu. It serves your database folder until you close its window; nothing starts by itself when Windows does. Remove MV Mini in Settings, Apps.

With the zip, in PowerShell:

```powershell
Expand-Archive win-mvmini-0.3.0.1.zip .
cd win-mvmini-0.3.0.1
.\bin\mvmini-server.exe .\data
```

The server runs in that window until Ctrl+C. Deleting the folder removes this copy of MV Mini.

Either way, any other window can then use the server; there is no token to set:

```powershell
.\bin\hello.exe 127.0.0.1:7171
```

The programs and the installer are not signed. Windows may warn before it runs them, and where Smart App Control is on it may refuse them.

## Documentation

The book (`book/Using-MV-Mini.pdf`) covers the API, the server, extensions, the clients and operations; chapter 17 is about Windows. `README.md` in the zip is a shorter overview.

## License

Copyright (c) 2026, Donald Montaine. The software is under the BSD 2-Clause License; the book and documentation are under CC BY-SA 4.0. See `LICENSE` and `LICENSE-docs` in the zip. The Windows zip also holds OpenSSL (Apache License 2.0) and Lua (MIT License), with their licenses in `bin`.

## Source

https://github.com/dmontaine/mv-mini
