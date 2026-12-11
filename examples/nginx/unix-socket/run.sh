#!/usr/bin/env bash
# unix-socket/run.sh -- mvmini-server on a Unix socket only, with a token; nginx in front of it
# by stream (8161) and by the gateway (8162).  Everything runs as one user here, which the
# server admits as its own; another user (www-data) needs the steps in README.md, which take root.
. "$(dirname "$0")/../lib.sh"

SOCK="$WORK/run/mvmini.sock"
mkdir -p "$WORK/run"; chmod 750 "$WORK/run"
token "$WORK/secrets/server.token"; cp "$WORK/secrets/server.token" "$PREFIX/secrets/gateway.token"
export MVMINI_TOKEN="$(cat "$WORK/secrets/server.token")" SOCK
server server "unix:$SOCK" "$WORK/library" --token-file "$WORK/secrets/server.token"
seed "unix:$SOCK" "$WORK/secrets/server.token" library
start_nginx 127.0.0.1:8161 127.0.0.1:8162

say "the socket"
expect "is made 0660 (owner and group)"     "660" "$(stat -c %a "$SOCK")"
expect "the server's own user gets in, with the token" "5" "$(py <<'PY' 2>&1
import os, mvmini
with mvmini.connect("unix:" + os.environ["SOCK"], os.environ["MVMINI_TOKEN"]) as db:
    print(db.count("BOOKS"))
PY
)"
expect "with a token file, the socket asks for it too" "MV_DENIED" "$(py <<'PY' 2>&1
import os, mvmini
try:
    mvmini.connect("unix:" + os.environ["SOCK"], "")
except mvmini.MvError as e:
    print(mvmini.status_name(e.status))
PY
)"

say "stream: 127.0.0.1:8161 -> the socket"
expect "a client with the token"            "Invisible Cities" "$(py <<'PY' 2>&1
import os, mvmini
with mvmini.connect("127.0.0.1:8161", os.environ["MVMINI_TOKEN"]) as db:
    print(mvmini.extract(db.read("BOOKS", "5"), 1))
PY
)"
expect "a client without it: refused"       "MV_DENIED" "$(py <<'PY' 2>&1
import mvmini
try:
    mvmini.connect("127.0.0.1:8161", "")
except mvmini.MvError as e:
    print(mvmini.status_name(e.status))
PY
)"
expect "the Lua client, through the stream" "Italo Calvino" "$(lua <<'LUA' 2>&1
local mvmini = require "mvmini"
local db = assert(mvmini.connect("127.0.0.1:8161", { token = os.getenv("MVMINI_TOKEN") }))
print(mvmini.extract(assert(db:read("BOOKS", "5")), 2))
db:close()
LUA
)"

say "the gateway: 127.0.0.1:8162/mv/ -> the socket"
expect "GET /mv/BOOKS/5"                    '200 {"_id":"5","TITLE":"Invisible Cities"' "$(get http://127.0.0.1:8162/mv/BOOKS/5)"
expect "PATCH /mv/BOOKS/5"                  '"YEAR":"1974"' "$(get -X PATCH -d '{"YEAR":"1974"}' http://127.0.0.1:8162/mv/BOOKS/5)"
expect "the audit trail names a Unix session by user and process" "unix uid $(id -u) pid" "$(py <<'PY' 2>&1
import os, mvmini
with mvmini.connect("unix:" + os.environ["SOCK"], os.environ["MVMINI_TOKEN"]) as db:
    db.create_file("AUDIT"); db.set_audit("AUDIT")
    db.write("BOOKS", "10", "audited")
    print([db.read("AUDIT", i) for i in db.select_all("AUDIT")])
PY
)"
