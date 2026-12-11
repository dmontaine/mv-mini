#!/usr/bin/env bash
# several-databases/run.sh -- a library server (8111) and an accounts server (8112, with the
# Lua ACCOUNTS.TRANSFER command), each with its own folder and token, behind nginx on a port
# each (8113, 8114) and by URL path (8115/library/, 8115/accounts/).
. "$(dirname "$0")/../lib.sh"

for db in library accounts; do token "$WORK/secrets/$db.token"; cp "$WORK/secrets/$db.token" "$PREFIX/secrets/"; done
server library  127.0.0.1:8111 "$WORK/library"  --token-file "$WORK/secrets/library.token"
server accounts 127.0.0.1:8112 "$WORK/accounts" --token-file "$WORK/secrets/accounts.token" \
       --lua-dir "$ROOT/extensions/lua" --lua-path "$ROOT/clients/lua"
seed 127.0.0.1:8111 "$WORK/secrets/library.token"  library
seed 127.0.0.1:8112 "$WORK/secrets/accounts.token" accounts
start_nginx 127.0.0.1:8113 127.0.0.1:8114 127.0.0.1:8115
LIB="$(cat "$WORK/secrets/library.token")"; ACC="$(cat "$WORK/secrets/accounts.token")"
export LIB ACC

say "the binary protocol: a port per database"
expect "8113 is the library" "BOOKS 5" "$(py <<'PY' 2>&1
import os, mvmini
with mvmini.connect("127.0.0.1:8113", os.environ["LIB"]) as db:
    print(" ".join(db.list_files()), db.count("BOOKS"))
PY
)"
expect "8114 is accounts" "ACCOUNTS LEDGER" "$(py <<'PY' 2>&1
import os, mvmini
with mvmini.connect("127.0.0.1:8114", os.environ["ACC"]) as db:
    print(" ".join(sorted(db.list_files())))
PY
)"
expect "the library's token does not open accounts" "MV_DENIED" "$(py <<'PY' 2>&1
import os, mvmini
try:
    mvmini.connect("127.0.0.1:8114", os.environ["LIB"])
except mvmini.MvError as e:
    print(mvmini.status_name(e.status))
PY
)"
expect "a transfer through the stream port (Lua command)" "1000.00 -> 975.00" "$(py <<'PY' 2>&1
import os, mvmini
with mvmini.connect("127.0.0.1:8114", os.environ["ACC"]) as db:
    before = mvmini.oconv(mvmini.extract(db.read("ACCOUNTS", "A1"), 1), "MD2")
    db.call("ACCOUNTS.TRANSFER", mvmini.join(["A1", "A3", "2500", "books"]))
    print(before, "->", mvmini.oconv(mvmini.extract(db.read("ACCOUNTS", "A1"), 1), "MD2"))
PY
)"

say "HTTP/JSON: a path per database"
U=http://127.0.0.1:8115
expect "/library/BOOKS/3"                     '200 {"_id":"3","TITLE":"The Mythical Man-Month"' "$(get $U/library/BOOKS/3)"
expect "/accounts/ACCOUNTS/A1 (MD2 balance)"  '"BALANCE":"975.00"' "$(get $U/accounts/ACCOUNTS/A1)"
expect "/library/ has no ACCOUNTS file"       '404 {"error":' "$(get $U/library/ACCOUNTS/A1)"
expect "/library/ is read-only"               '403 ' "$(get -X DELETE $U/library/BOOKS/1)"
r="$(get -X POST -d '["A1","A2","10000","rent"]' $U/accounts/_call/ACCOUNTS.TRANSFER)"
expect "POST /accounts/_call/ACCOUNTS.TRANSFER" '200 {"result":"' "$r"
expect "  moved 100.00"                       '"BALANCE":"125.00"' "$(get $U/accounts/ACCOUNTS/A2)"
expect "too little in the account: 422 with the command's own status" '422 {"error":' \
       "$(get -X POST -d '["A3","A1","999999","no"]' $U/accounts/_call/ACCOUNTS.TRANSFER)"
expect "the ledger has both transfers"        '{"ids":["1","2"]' "$(get $U/accounts/LEDGER)"

say "one server per folder"
"$BIN/mvmini-server" "$WORK/library" --port 8119 --token-file "$WORK/secrets/library.token" > "$WORK/second.log" 2>&1 &
second=$!
for _ in $(seq 60); do kill -0 "$second" 2>/dev/null || break; sleep 0.05; done
if kill -0 "$second" 2>/dev/null; then kill "$second"; bad "a second server on the library folder stops at once" "still running"
else wait "$second" || true; expect "a second server on the library folder stops at once" "in use" "$(cat "$WORK/second.log")"; fi
