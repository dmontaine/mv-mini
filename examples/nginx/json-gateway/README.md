# json-gateway: read-only and read-write gateways

One `mvmini-server` (8121) with a `--tokens-file` of three applications:

```text
reader TOKEN1
writer TOKEN2
admin  TOKEN3 admin
```

nginx (8122) serves the gateway twice: `/ro/` signs in as `reader` with `read_only = true`
(GET and HEAD only), and `/rw/` as `writer` with `call = false` (no extension commands).
Neither is the admin token, so neither can delete a file or change the database's settings.
Each location has its own connection pool, and the server's audit trail names the
application that made each change.

```text
GET    /ro/                                   {"files":["BOOKS"]}
GET    /ro/BOOKS/1                            {"_id":"1","TITLE":"The Left Hand of Darkness",
                                               "AUTHOR":"Ursula K. Le Guin","YEAR":"1969",
                                               "TAGS":["fiction","sf"],"ADDED":"03/01/2024"}
GET    /ro/BOOKS/1?raw=1                      the same with no conversions ("ADDED":"20515")
GET    /ro/BOOKS?limit=2                      {"ids":["1","2"],"next":"2"}
GET    /ro/BOOKS?after=2&limit=2              {"ids":["3","4"],"next":"4"}
GET    /ro/BOOKS?field=AUTHOR&value=Ursula%20K.%20Le%20Guin   {"ids":["1","2"]}   (the index)
PUT    /rw/BOOKS/6   {"TITLE":"Dune",...}     the whole record
PATCH  /rw/BOOKS/6   {"YEAR":"1966"}          only the fields given, under the record's lock
DELETE /rw/BOOKS/6                            {"deleted":"6"}
```

`run.sh` checks those and the refusals: a missing record or file (404 `MV_NOT_FOUND`,
`MV_NO_FILE`), a find on a name not in the dictionary (400), PUT and DELETE on `/ro/` (403),
a field not in the dictionary or a date that is no date (400 `MV_BAD_CONVERSION`), a body that
is not JSON (400), `/_call/` on `/rw/` (403), and a PATCH of a record another session holds
locked (423, after the gateway's 2-second wait) while a GET of it still answers at once. The
Python client confirms that the date went in as a day number.

`read_only` is the gateway's own check, before it talks to the server. To refuse other
methods in nginx as well, add `limit_except GET { deny all; }` to the location.
