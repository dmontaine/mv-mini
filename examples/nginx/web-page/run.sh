#!/usr/bin/env bash
# web-page/run.sh -- serves html/ and the gateway at /api/, then checks the page and every API
# call it makes with curl, and, when Chrome or Chromium is installed, renders the page headless
# and checks what it shows.  Leave it running to try it by hand:  KEEP_RUNNING=1 run.sh
. "$(dirname "$0")/../lib.sh"

token "$WORK/secrets/server.token"; cp "$WORK/secrets/server.token" "$PREFIX/secrets/gateway.token"
server server 127.0.0.1:8141 "$WORK/contacts" --token-file "$WORK/secrets/server.token"
seed 127.0.0.1:8141 "$WORK/secrets/server.token" contacts
start_nginx 127.0.0.1:8142
U=http://127.0.0.1:8142

say "the page"
expect "GET / is the page"                     '200 <!DOCTYPE html>' "$(get $U/)"
expect "app.js is served as JavaScript"        'application/javascript' "$(curl -sI $U/app.js)"
expect "with a Content-Security-Policy"        "default-src 'self'" "$(curl -sI $U/)"

say "the API calls it makes"
expect "the list: a page of ids"               '{"ids":["C1","C2","C3","C4"],"next":null}' "$(get "$U/api/CONTACTS?limit=200&after=")"
expect "the city search (index on CITY)"       '{"ids":["C1","C3"]}' "$(get "$U/api/CONTACTS?field=CITY&value=Paris")"
expect "one contact"                           '"NAME":"Ann Lee","EMAIL":"ann@example.org","PHONES":["555-1111","555-2222"],"CITY":"Paris","JOINED":"03/01/2024"' "$(get $U/api/CONTACTS/C1)"
J='Content-Type: application/json'
expect "Save on an edit (PATCH)"               '"CITY":"Lyon"' "$(get -X PATCH -H "$J" -d '{"NAME":"Ann Lee","EMAIL":"ann@example.org","PHONES":["555-1111"],"CITY":"Lyon","JOINED":"03/01/2024"}' $U/api/CONTACTS/C1)"
expect "Save on a new one checks it is new (404)" 404 "$(code $U/api/CONTACTS/C9)"
expect "  then PUTs it"                        '200 {"_id":"C9","NAME":"Eve Adams"' "$(get -X PUT -H "$J" -d '{"NAME":"Eve Adams","EMAIL":"","PHONES":[],"CITY":"Oslo","JOINED":"12/11/2026"}' $U/api/CONTACTS/C9)"
expect "a bad date is refused with a message"  '400 {"error":"JOINED: ' "$(get -X PATCH -H "$J" -d '{"JOINED":"soon"}' $U/api/CONTACTS/C9)"
expect "Delete"                                '{"deleted":"C9"}' "$(get -X DELETE $U/api/CONTACTS/C9)"

CHROME="$(command -v google-chrome || command -v chromium || command -v chromium-browser || true)"
if [ -n "$CHROME" ]; then
    say "rendered by $(basename "$CHROME") --headless"
    render() { "$CHROME" --headless --disable-gpu --no-first-run --user-data-dir="$WORK/chrome" \
                 --virtual-time-budget=5000 --dump-dom "$1" 2>/dev/null || true; }
    dom="$(render "$U/#C2")"
    expect "the list shows the contacts"       '<a href="#C4" data-id="C4">Dana Novak<small>Prague</small></a>' "$dom"
    expect "  sorted by name, 4 of them"       '<p id="count">4 contacts</p>' "$dom"
    expect "#C2 shows Bob Okafor"              '<h2>Bob Okafor</h2>' "$dom"
    expect "  with his date as the dictionary converts it" '<dt>JOINED</dt><dd>07/04/2025</dd>' "$dom"
    expect "  marked in the list"              'aria-current="page"' "$dom"
    dom="$(render "$U/#C4/edit")"
    expect "#C4/edit is the edit form"           'id="f-NAME"' "$dom"
    expect "  and Save"                        '<button type="submit">Save</button>' "$dom"
else
    say "no Chrome or Chromium: the page itself is not rendered (the API checks above stand)"
fi

if [ -n "${KEEP_RUNNING:-}" ]; then
    say "open $U/ -- Ctrl-C stops nginx and the server"
    trap 'exit 0' INT
    wait
fi
