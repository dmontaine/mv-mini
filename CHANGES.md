# Changes

## 0.3.0.1 (December 2026)

0.3.0 with an installer and saved tokens on Windows, and one fix on Linux. The engine, the file format and the protocol are 0.3.0's.

### New on Windows

* **An installer.** `win-mvmini-VERSION-setup.exe` installs MV Mini in a folder you choose, without administrator's rights, puts the server, the record browser and the book in the Start menu and, if you like, adds the programs to `Path`. The uninstaller takes away what was installed and never a database folder. The zip is still there, with the same files.
* **Tokens are saved for you.** `mvmini-server` saves the token it made for your own programs, so `MVMINI_TOKEN` need not be set in every new window. `mvtoken save WHERE FILE` saves the token of any other server; `mvtoken list` and `mvtoken forget` look after them. The file, `%APPDATA%\MV Mini\tokens`, is private to you, and a token is only sent to the address it was saved for. `MVMINI_TOKEN` still comes first. The Pascal, Python and Lua clients read it; the tiko client does not yet.

### Fixed on Windows

* **The programs write UTF-8, whatever the window's code page.** In a window with Windows' usual code page, `mvcsv export`, `dump` and the others wrote `?` in place of characters that page lacks, also into a file. This is in 0.3.0 too: export again anything exported there that holds such characters. The database itself was never affected.

Nothing starts by itself when Windows does: start **MV Mini Server** from the Start menu.

### Fixed on Linux

* **Programs built with Free Pascal 3.2.4 end cleanly.** Built with that version, `libmvmini.so` stopped with "invalid pointer" as the program using it ended, and the servers had the same fault. The released 0.3.0 programs, built with 3.2.2, never did.
