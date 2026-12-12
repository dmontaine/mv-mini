# MV Mini 0.2.0

MV Mini is a small multivalue database written in Free Pascal. A program can open a database folder directly (embedded mode) or connect to `mvmini-server` (service mode); both modes have the same calls. Clients are included for Pascal, Python, Lua and tiko, a BASIC-like language hosted at https://tiko-lang.net.

## Download

`mvmini-0.2.0.zip` holds the sources, programs prebuilt for Linux x86-64, the book *Using the MV Mini System* (PDF) and the documentation.

## Requirements

* Linux x86-64 with glibc. No compiler is needed for the prebuilt programs.
* OpenSSL 3 (`libssl3`) for TLS connections.
* Optional: Python 3 for the Python client, Lua 5.4 with LuaSocket for the Lua client, a tiko toolchain (https://tiko-lang.net) for the tiko client, Free Pascal 3.2 to rebuild from source.

## Install

```bash
unzip mvmini-0.2.0.zip
cd mvmini-0.2.0
./install.sh
```

`install.sh` needs no root. It puts the programs in `~/.local/bin`, installs the Pascal units and the clients, and then runs the tests. `./install.sh --help` lists its options. `./uninstall.sh` removes what it installed and never touches data folders.

## First steps

```bash
mvmini-server ./data &
export MVMINI_TOKEN=$(cat data/server.token)
mvmini-hello 127.0.0.1:7171
```

The book (`book/Using-MV-Mini.pdf`) covers the API, the server, extensions, the clients and operations. `README.md` in the zip is a shorter overview.

## License

Copyright (c) 2026, Donald Montaine. The software is under the BSD 2-Clause License; the book and documentation are under CC BY-SA 4.0. See `LICENSE` and `LICENSE-docs` in the zip.

## Source

https://github.com/dmontaine/mv-mini
