# mvmini for Python

A client for `mvmini-server`, in one file of standard-library Python (3.8 or later): no
dependencies, nothing to compile. It speaks the wire protocol of the book's appendix A and
has the calls of MV Mini's `TMvDatabase`, named in Python's way. With the engine's library,
`libmvmini.so`, it also opens a database folder in your own program, with no server
([Embedded](#embedded)).

```python
import mvmini

with mvmini.connect("127.0.0.1:7171", token=open("/var/lib/mvmini/data/server.token").read().strip()) as db:
    db.create_file("CUSTOMERS")
    db.write("CUSTOMERS", "1", mvmini.join(["Ann Lee", "Paris", "2024-03-01"]))
    rec = db.read("CUSTOMERS", "1")
    print(mvmini.extract(rec, 2))                     # Paris

    rec = db.read_u("CUSTOMERS", "1", wait_ms=5000)   # read and lock
    db.write("CUSTOMERS", "1", mvmini.replace(rec, 2, 0, 0, "Lyon"))   # write and unlock

    with db.transaction():                            # all or nothing
        db.write("CUSTOMERS", "2", "Bob")
        db.write("CUSTOMERS", "3", "Cy")
```

Install it with the release's `install.sh` (which also installs the programs below), with
`pip install clients/python`, or by copying `mvmini.py` next to your program.

## Connecting

`mvmini.connect(where, token="", ca_file=None, server_name=None, timeout=5.0)`, where `where` is
what the MV Mini tools take:

| `where` | |
|---|---|
| `"127.0.0.1:7171"`, `"[::1]:7171"` | TCP: a token is always needed |
| `"tls:dbhost:7171"` | TCP with TLS: the server's certificate is checked against the system's roots plus `ca_file`, and its name against the host (or `server_name`) |
| `"unix:/run/mvmini/mvmini.sock"` | a Unix socket: no token; the server checks who you are |

`Database()` then `use_tls()`, `connect(host, port, token)` and `connect_to(where, ...)` do the same in
steps. `reconnect()` connects again (a new session), `close()` or the `with` block ends the session.

## The calls

The MV Mini names in snake case: `read`, `read_u`, `write`, `write_u`, `delete`, `exists`, `read_v`,
`write_v`, `read_many`, `write_many`, `read_stamp`, `write_if`, `select_all`, `select_page`, `count`,
`next_id`, `next_seq`, `set_seq`, `lock`, `lock_shared`, `unlock`, `lock_file`, `unlock_file`,
`unlock_all`, `begin_transaction`, `commit`, `rollback`, `in_transaction`, `create_index`,
`delete_index`, `list_indexes`, `find`, `find_range`, `find_prefix`, `define_field`, `remove_field`,
`list_fields`, `get_field`, `get_dictionary`, `create_file`, `delete_file`, `list_files`, `compact`,
`set_file_sync`, `set_limits`, `file_info`, `watch`, `unwatch`, `wait_change`, `call`,
`list_extensions`, `stats`, `backup`, `set_audit`, `get_audit`, `ping`.

Where Python does it differently:

* **Failures raise** `mvmini.MvError`, with `.status` (an `MV_` number, as `mvmini-server` answers) and `.message`.
  The common ones have their own classes: `NotFound`, `Locked`, `Changed`, `Denied`,
  `ConnectionLost`. `exists()` and `in_transaction()` answer `True` or `False`.
* **Records are `str`**: dynamic arrays with `mvmini.FM`, `VM` and `SVM` between their parts.
  `fields(rec)`, `join(list)`, `extract(rec, f, v, s)` and `replace(rec, f, v, s, value)` take
  them apart and put them together, counting from 1 as MV Mini does.
* **Lists are lists**: `select_all`, `find` and the rest return Python lists of ids.
  `read_many(file, ids)` returns the records in order, `None` for each one that isn't there.
  `write_many` takes a dict or `(id, record)` pairs. `wait_change` returns `(file, id, "W"|"D")`
  tuples. `list_indexes` returns `(field, conversion)` pairs, `get_dictionary` a dict.
* **Extras**: `get(file, id, default=None)` and `get_u` give `None` for a missing record, instead of
  raising. `iter_ids(file)` walks a file a page at a time. `db.transaction()` is a context manager
  that commits, or rolls back on an exception.

Waits are milliseconds, as everywhere in MV Mini. One `Database` is one session, with its own locks and
transaction. Threads may share one, since a lock keeps their requests apart, but a thread that
needs locks of its own needs its own `Database`.

## Without a server

These run in your program, with the same answers as MV Mini's own (unit `MvMini`):

* **Dynamic arrays**: `part`, `dcount`, `extract`, `replace` (`-1` appends), `insert`, `remove`,
  `locate`, `show_marks`, `pad_text`, `columns`, and `assoc_count`, `assoc_append`, `assoc_get`,
  `assoc_set`, `assoc_remove` and `assoc_find` for associated fields.
* **Conversions**: `oconv(internal, code)` and `iconv(external, code)` take every code MV Mini does
  (D, D4/, D2-, DISO and the E forms; MT, MTS; MDn, MDn, and MDn,$; MCU, MCL, MCT; Ln, Rn; Gsdn;
  Tn and Ts,n; MX), give the same answers, and raise `MvError` with `MV_BAD_CONVERSION` where
  `OConv` returns it. `today()` is today as an internal date. `is_valid_conversion(code)`.
* **CSV and JSON**: `parse_csv(text)` gives rows of cells (RFC 4180), `csv_cell` and `csv_line` make
  them, and `json_string`, `json_field` and `record_to_json` write JSON.

And with a connection, the dictionary tools: `field_no`, `read_named`, `write_named`,
`find_named` (through the field's conversions), `rename_field`, `set_field_conversions`,
`set_field_description`, `clear_dictionary`, `export_dictionary`, `import_dictionary` (every line
is checked before anything changes), `copy_dictionary`, `field_names` and `check_record`.
`connect_env(where=None)` opens a database the way the tools do: `where`, else `$MVMINI_WHERE`, else
127.0.0.1:7171, with the token from `$MVMINI_TOKEN` and TLS roots from `$MVMINI_TLS_CA`; a folder
is opened embedded (below).

## Embedded

`mvmini.open_folder(path, sync_writes=True)` opens a database folder **in your own process**, as
a Pascal program's `TMvEmbeddedDb` does: no server, no token, no network. It gives the same kind
of `Database` as `connect()`, with the same calls, answers and errors, so code written for one
works with the other.

```python
import mvmini

with mvmini.open_folder("./data") as db:      # made if missing
    db.create_file("CUSTOMERS")
    db.write("CUSTOMERS", "1", mvmini.join(["Ann Lee", "Paris"]))
    print(mvmini.extract(db.read("CUSTOMERS", "1"), 2))      # Paris
```

* **The library.** Embedded mode runs MV Mini's engine through `libmvmini.so` (`./build.sh` makes
  `bin/libmvmini.so`; `install.sh` puts it beside `mvmini.py`), loaded with `ctypes`. It is found
  through `$MVMINI_LIB` (the file, or its folder), then beside `mvmini.py`, the source tree's
  `bin/`, `~/.local/lib`, `/usr/local/lib`, then the system's library path.
  `mvmini.library_path()` says which one, or `None`. Without it, `open_folder` raises `MvError`
  saying how to get it; `connect()` never needs it (nor `ctypes`).
* **One program owns a folder.** While it is open, another program, a server, or a second
  `open_folder` of it get `MV_IN_USE`, as `open_folder` does for a folder a server is serving.
  Close it, or stop the server, and the other side can open it: the folder and its files are
  the same either way.
* **Threads.** One `Database` is one session. For another thread, `db.open_session()` gives
  another session on the same open folder, with its own locks, transaction and watches; the
  folder stays open until the last session closes. Sessions run their commands at the same
  time (`ctypes` lets go of the GIL), and one waiting for a lock (`read_u(..., wait_ms=)`) holds up
  only its own thread. `open_session()` works on a connected database too: another connection.
* **Closing.** `close()` (or the `with` block) ends the session; the last one closes the folder.
  Any still open at exit are closed then. `sync_writes=False` flushes writes to the disk in the
  background (faster; a power cut may lose the last ones).
* **Where it differs.** An embedded session is the owner's, so admin commands (`backup`,
  `set_audit`) are allowed, as in a Pascal program. Extension commands, Lua commands and write
  hooks are not available embedded from Python (`call` answers `MV_NO_EXTENSION`); use a server
  for those. `is_remote()` is `False`. A wait inside the library (a long `read_u` or
  `wait_change`) finishes before Ctrl-C is seen.
* **WHERE.** `open_where(where, token)` and `connect_env` take either kind, by the rule of every MV
  Mini program (`is_folder_where`): `unix:PATH` is a server's socket; a WHERE with a `:` and no
  `/` is a server (`HOST:PORT`, `tls:HOST:PORT`); anything else is a folder (`./data`, `data`,
  `/srv/mv`; `./a:b` for a name with a colon).

Calls from Python cost about half what they cost through a local server: on this machine a
`read` of a small record takes about 6 µs embedded, 11 µs over a Unix socket and 12 µs over TCP.
Writes that wait for the disk (`sync_writes=True`) cost the same either way.

The library's C face, for C, LuaJIT's FFI or any other language, is `libmvmini/libmvmini.h` in the
source tree.

## The programs

`programs/` has MV Mini's example programs in Python. Their WHERE is a server (`HOST:PORT`,
`tls:HOST:PORT` or `unix:/PATH`) or a folder, opened in the program (embedded, with
`libmvmini.so`), as the Pascal programs take it. Where the WHERE argument is optional, it
defaults to `$MVMINI_WHERE`, then 127.0.0.1:7171.

| program | what it shows |
|---|---|
| `hello.py [WHERE]` | open, write, read back |
| `marks.py` | the dynamic-array functions (no server needed) |
| `dates.py` | the conversions, both ways (no server needed) |
| `dump.py WHERE FILE` | every record, labelled and converted by the dictionary |
| `counter.py [N] [WHERE]` | a shared counter under a lock: run several at once, nothing is lost |
| `example_client.py [WHERE]` | a client's first steps (the Pascal `example-client`) |
| `contacts.py [WHERE]` | the Pascal `contacts`: dictionary, named fields, an index on a multivalued field |
| `library.py WHERE` | the interactive library: loans, associated fields, locks in a fixed order |
| `mvcsv.py import\|export WHERE FILE ...` | CSV in and out, JSON out |
| `mvdict.py WHERE FILE VERB ...` | look after a dictionary |
| `mvbank.py [--connect WHERE] ...` | the load test that proves itself, its workers threads with sessions of their own (a folder works too); it starts `mvmini-server` itself without `--connect` |
| `bench.py [N] [WHERE]` | times the common operations, the same steps as the Pascal bench |

They give the same output as the Pascal programs (hello, contacts, example_client, marks, dates,
dump, library, mvcsv and mvdict were compared line for line, on folders and through a server),
and library and mvbank work on the same files as the Pascal versions, respecting their locks.
After `install.sh` each one is a command: `mvmini-py-library`, `mvmini-py-mvcsv` and so on.
There is no Python custom-server: extensions are Pascal units built into a server, or Lua scripts
run by `mvmini-server --lua-dir`; Python calls either with `call`.

## Tests

`python3 clients/python/test_mvmini.py` (after `./build.sh`) starts `bin/mvmini-server` on TCP, on a
Unix socket and with TLS, and tests against it: the calls, the conversions, and each program. It
runs the same checks of the calls and programs again on folders opened embedded, and tests
what only embedded mode has: sessions in threads doing locked increments, a folder refused while
a server holds it (and the other way round), folders passed between the two, and a library that
leaves Python's signals alone. The TLS tests need `openssl`, and the embedded ones
`bin/libmvmini.so`; each is skipped without it.
