# Building MV Mini on Windows

MV Mini builds and runs on 64-bit Windows from the same sources as on Linux. Using it on Windows (the release zip, the server,
tokens, TLS, the firewall, file names, moving folders between systems) is covered by the chapter "MV Mini on Windows" in the
book, `book/Using-MV-Mini.pdf`. This file is about building from source.

## What it needs

- **Windows 10 version 1903 or later, or Windows 11, x86-64.** POSIX-style rename and delete need 1809; the UTF-8 code page that
  the programs ask for in their manifest needs 1903.
- **Free Pascal 3.2** for win64, on its own or as part of Lazarus (`C:\lazarus`). Lazarus's `lazbuild` builds the record browser
  too.
- For the DLLs and the C library's test: **MSYS2**, with its UCRT64 gcc.
- For the Python client's tests: **Python 3.8** or later.

## Building

```powershell
.\build.ps1
```

`build.ps1` puts everything into `bin\` that `build.sh` builds on Linux: `mvmini-server.exe`, `custom-server.exe`,
`libmvmini.dll`, the programs and examples as `NAME.exe`, the tests and `mvbrowser.exe`.

```powershell
.\build.ps1 test
```

builds, then runs `selftest`, `storetest`, `modeltest`, `browsertest`, `test_mvmini`, the library's C test (when MSYS2's gcc is installed) and the Python client's tests
(when Python runs).

## The installer

```powershell
.\build.ps1 release
```

```powershell
.\build.ps1 installer
```

`installer` makes `dist\win-mvmini-VERSION-setup.exe` from the zip that `release` made, with Inno Setup 7 and `windows\mvmini.iss`.

## The DLLs

```powershell
.\build-dlls.ps1
```

`build-dlls.ps1` builds OpenSSL 3.5 (the long-term branch) and Lua 5.4 from their source releases into `bin\`, with their licences
(`LICENSE-OpenSSL.txt`, Apache-2.0; `LICENSE-Lua.txt`, MIT). It needs MSYS2:

```powershell
winget install MSYS2.MSYS2
```

```powershell
C:\msys64\usr\bin\bash.exe -lc "pacman -S --needed mingw-w64-ucrt-x86_64-gcc make perl gnupg"
```

The script checks each download against the SHA-256 pinned in it, and OpenSSL's release signature. It stops if the built
`libcrypto` would read its settings from anywhere but `C:\Program Files\Common Files\MV Mini\SSL`, a folder only an administrator
can create or change, or a file named in the `OPENSSL_CONF` environment variable, if you set one. MV Mini loads the DLLs only from its own folder, by full path, never from the search path.

## Your own programs

A Pascal program that uses MV Mini's units should carry the same UTF-8 manifest as MV Mini's programs:

```pascal
{$IFDEF WINDOWS}{$R mvmini/mvmini-utf8.rc}{$ENDIF}
```

with the path to `mvmini-utf8.rc` as seen from the program's source. The book's chapter has the details.
