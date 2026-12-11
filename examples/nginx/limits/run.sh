#!/usr/bin/env bash
# limits/run.sh -- a burst of requests gets 429, too many at once get 503, a large body 413; on
# the stream port a third session is closed and a silent one is cut after proxy_timeout.
. "$(dirname "$0")/../lib.sh"

token "$WORK/secrets/server.token"; cp "$WORK/secrets/server.token" "$PREFIX/secrets/gateway.token"
export MVMINI_TOKEN="$(cat "$WORK/secrets/server.token")"
server server 127.0.0.1:8151 "$WORK/library" --token-file "$WORK/secrets/server.token"
seed 127.0.0.1:8151 "$WORK/secrets/server.token" library
start_nginx 127.0.0.1:8152 127.0.0.1:8153
U=http://127.0.0.1:8152

say "limit_req: 20 requests at once, 10 a second with a burst of 5"
codes="$(seq 20 | xargs -P 20 -I{} curl -s -o /dev/null -w '%{http_code}\n' $U/mv/BOOKS/1 | sort | uniq -c | tr -s ' ')"
echo "$codes" | sed 's/^/        /'
expect "some are answered: 200"            " 200" "$codes"
expect "the rest are refused: 429"         " 429" "$codes"
sleep 1
expect "a second later, 200 again"         200 "$(code $U/mv/BOOKS/1)"

say "limit_conn: 2 at once; a record held locked makes requests wait (2 s, then 423)"
py > "$WORK/locker.out" 2>&1 <<'PY' &
import os, time, mvmini
with mvmini.connect("127.0.0.1:8151", os.environ["MVMINI_TOKEN"]) as db:
    db.read_u("BOOKS", "2")
    print("locked", flush=True)
    time.sleep(4)
PY
locker=$!
for _ in $(seq 100); do grep -q locked "$WORK/locker.out" 2>/dev/null && break; sleep 0.05; done
codes="$(seq 4 | xargs -P 4 -I{} curl -s -o /dev/null -w '%{http_code}\n' -X PATCH -d '{"YEAR":"1"}' $U/mv/BOOKS/2 | sort | uniq -c | tr -s ' ')"
echo "$codes" | sed 's/^/        /'
expect "the 2 let in wait for the lock: 423" " 2 423" "$codes"
expect "the others are refused at once: 503" " 2 503" "$codes"
wait "$locker"

say "client_max_body_size 16k"
big="$(head -c 30000 /dev/zero | tr '\0' x)"
expect "a 30 KB body: 413"                 413 "$(code -X PUT -d "{\"TITLE\":\"$big\"}" $U/mv/BOOKS/9)"
expect "a small one: 200"                  200 "$(code -X PUT -d '{"TITLE":"small"}' $U/mv/BOOKS/9)"

say "stream: limit_conn 2 and proxy_timeout 3s"
expect "a third session at once is closed" "2 open; the third: MV_NETWORK" "$(py <<'PY' 2>&1
import os, mvmini
t = os.environ["MVMINI_TOKEN"]
a, b = mvmini.connect("127.0.0.1:8153", t), mvmini.connect("127.0.0.1:8153", t)
a.ping(); b.ping()
try:
    mvmini.connect("127.0.0.1:8153", t).ping()
    print("3 open")
except mvmini.MvError as e:
    print("2 open; the third:", mvmini.status_name(e.status))
PY
)"
expect "a session silent past proxy_timeout is cut" "MV_NETWORK" "$(py <<'PY' 2>&1
import os, time, mvmini
db = mvmini.connect("127.0.0.1:8153", os.environ["MVMINI_TOKEN"])
db.ping()
time.sleep(4)
try:
    db.ping()
    print("still open")
except mvmini.MvError as e:
    print(mvmini.status_name(e.status))
PY
)"
expect "  and a client that keeps talking is not" "ok" "$(py <<'PY' 2>&1
import os, time, mvmini
db = mvmini.connect("127.0.0.1:8153", os.environ["MVMINI_TOKEN"])
for _ in range(5):
    time.sleep(1); db.ping()
print("ok")
PY
)"
