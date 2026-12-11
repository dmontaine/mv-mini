#!/usr/bin/env bash
# json-gateway/run.sh -- one mvmini-server with three named tokens (reader, writer, admin), and
# nginx's gateway on /ro/ (reader, read_only) and /rw/ (writer).  Reads, a select, a find by a
# dictionary name, writes, and the refusals, with curl and the Python client.
. "$(dirname "$0")/../lib.sh"

say "tokens: one per application, in the server's --tokens-file and in nginx's secrets/"
for app in reader writer admin; do token "$WORK/secrets/$app.token"; done
cp "$WORK"/secrets/{reader,writer}.token "$PREFIX/secrets/"
( umask 077; {
  echo "reader $(cat "$WORK/secrets/reader.token")"
  echo "writer $(cat "$WORK/secrets/writer.token")"
  echo "admin  $(cat "$WORK/secrets/admin.token") admin"; } > "$WORK/secrets/tokens" )

server server 127.0.0.1:8121 "$WORK/library" --tokens-file "$WORK/secrets/tokens"
seed 127.0.0.1:8121 "$WORK/secrets/admin.token" library
start_nginx 127.0.0.1:8122
U=http://127.0.0.1:8122

say "reading"
expect "GET /ro/ lists the files"            '"BOOKS"'                  "$(get $U/ro/)"
r="$(get $U/ro/BOOKS/1)"
expect "GET a record: 200"                   '200 '                     "$r"
expect "  fields named by the dictionary"    '"TITLE":"The Left Hand of Darkness"' "$r"
expect "  a multivalued field is an array"   '"TAGS":["fiction","sf"]'  "$r"
expect "  a D4/ date as a person reads it"   '"ADDED":"03/01/2024"'     "$r"
expect "?raw=1 skips the conversions"        '"ADDED":"20'              "$(get "$U/ro/BOOKS/1?raw=1")"
r="$(get $U/ro/BOOKS/99)"
expect "a missing record: 404"               '404 {"error":' "$r"
expect "  with the MV_ status"               '"status":"MV_NOT_FOUND"}' "$r"
expect "a missing file: 404"                 '"MV_NO_FILE"'             "$(get $U/ro/NOSUCH/1)"

say "selecting: a page of ids, then the next"
expect "GET /ro/BOOKS?limit=2"               '{"ids":["1","2"],"next":"2"}'      "$(get "$U/ro/BOOKS?limit=2")"
expect "GET /ro/BOOKS?after=2&limit=2"       '{"ids":["3","4"],"next":"4"}'      "$(get "$U/ro/BOOKS?after=2&limit=2")"
expect "the last page has next null"         '{"ids":["5"],"next":null}'         "$(get "$U/ro/BOOKS?after=4&limit=2")"
expect "find by a dictionary name (index)"   '{"ids":["1","2"]}' \
       "$(get -G "$U/ro/BOOKS" --data-urlencode field=AUTHOR --data-urlencode "value=Ursula K. Le Guin")"
expect "find by a field number"              '{"ids":["3"]}' \
       "$(get -G "$U/ro/BOOKS" --data-urlencode field=2 --data-urlencode "value=Frederick P. Brooks")"
expect "find a name not in the dictionary: 400" '400 ' "$(get "$U/ro/BOOKS?field=PRICE&value=1")"

say "writing"
J='Content-Type: application/json'
expect "PUT on /ro/ is refused: 403"         '403 {"error":"this gateway is read-only","status":"MV_DENIED"}' \
       "$(get -X PUT -H "$J" -d '{"TITLE":"x"}' $U/ro/BOOKS/6)"
expect "DELETE on /ro/ is refused: 403"      '403 ' "$(get -X DELETE $U/ro/BOOKS/1)"
r="$(get -X PUT -H "$J" -d '{"TITLE":"Dune","AUTHOR":"Frank Herbert","YEAR":"1965","TAGS":["fiction","sf"],"ADDED":"12/11/2026"}' $U/rw/BOOKS/6)"
expect "PUT /rw/BOOKS/6 writes the record"   '200 {"_id":"6","TITLE":"Dune"' "$r"
expect "  and /ro/ reads it"                 '"AUTHOR":"Frank Herbert"' "$(get $U/ro/BOOKS/6)"
expect "the Python client sees the date stored as a day number" "['Dune', 'Frank Herbert', '1965', 'fiction\\x1esf', '21530']" "$(
    MVMINI_TOKEN="$(cat "$WORK/secrets/admin.token")" py <<'PY'
import os, mvmini
with mvmini.connect("127.0.0.1:8121", os.environ["MVMINI_TOKEN"]) as db:
    print(mvmini.fields(db.read("BOOKS", "6")))
PY
)"
r="$(get -X PATCH -H "$J" -d '{"YEAR":"1966"}' $U/rw/BOOKS/6)"
expect "PATCH changes only the fields given" '"TITLE":"Dune","AUTHOR":"Frank Herbert","YEAR":"1966"' "$r"
expect "a field not in the dictionary: 400"  '400 {"error":"no field PRICE in the dictionary"' \
       "$(get -X PATCH -H "$J" -d '{"PRICE":"9"}' $U/rw/BOOKS/6)"
expect "a date that is no date: 400"         '"status":"MV_BAD_CONVERSION"' \
       "$(get -X PATCH -H "$J" -d '{"ADDED":"next tuesday"}' $U/rw/BOOKS/6)"
expect "a body that is no JSON: 400"         '400 ' "$(get -X PUT -H "$J" -d '{"TITLE":' $U/rw/BOOKS/6)"
expect "extension calls are off on /rw/: 403" '403 {"error":"extension calls are off"' \
       "$(get -X POST -d '[]' $U/rw/_call/ANYTHING)"

say "a record another session holds locked: 423 after the gateway's 2 s wait"
MVMINI_TOKEN="$(cat "$WORK/secrets/admin.token")" py > "$WORK/locker.out" 2>&1 <<'PY' &
import os, time, mvmini
with mvmini.connect("127.0.0.1:8121", os.environ["MVMINI_TOKEN"]) as db:
    db.read_u("BOOKS", "6")
    print("locked", flush=True)
    time.sleep(4)
PY
locker=$!
for _ in $(seq 100); do grep -q locked "$WORK/locker.out" 2>/dev/null && break; sleep 0.05; done
r="$(get -X PATCH -H "$J" -d '{"YEAR":"1967"}' $U/rw/BOOKS/6)"
expect "PATCH a locked record: 423"          '423 {"error":' "$r"
expect "  with the MV_ status"               '"status":"MV_LOCKED"}' "$r"
expect "  a read does not wait for the lock" '"YEAR":"1966"' "$(get $U/ro/BOOKS/6)"
wait "$locker"

say "deleting"
expect "DELETE /rw/BOOKS/6"                  '200 {"deleted":"6"}' "$(get -X DELETE $U/rw/BOOKS/6)"
expect "  then it is gone"                   '404 ' "$(get $U/ro/BOOKS/6)"
expect "outside /ro/ and /rw/: 404"          '404' "$(code $U/BOOKS/1)"
