#!/usr/bin/env bash
# tls-stream/run.sh -- mvmini-server on 127.0.0.1:8101 (no TLS of its own), nginx with TLS on
# 8102.  A throwaway CA and certificates are made with openssl in the scratch folder.  The
# Python and Lua clients and the Pascal dump tool connect to tls:localhost:8102.
. "$(dirname "$0")/../lib.sh"

say "a throwaway CA and a certificate for localhost and 127.0.0.1"
make_ca "$PREFIX/tls"
CA="$PREFIX/tls/ca.crt"
token "$WORK/secrets/server.token"
export MVMINI_TOKEN="$(cat "$WORK/secrets/server.token")"

server server 127.0.0.1:8101 "$WORK/library" --token-file "$WORK/secrets/server.token"
seed 127.0.0.1:8101 "$WORK/secrets/server.token" library
start_nginx 127.0.0.1:8102

say "Python"
expect "tls:localhost:8102 with the CA reads a record" "The Left Hand of Darkness" "$(py "$CA" <<'PY' 2>&1
import os, sys, mvmini
with mvmini.connect("tls:localhost:8102", os.environ["MVMINI_TOKEN"], ca_file=sys.argv[1]) as db:
    print(mvmini.extract(db.read("BOOKS", "1"), 1))
PY
)"
expect "tls:127.0.0.1:8102 (the IP is in the certificate too)" "5" "$(py "$CA" <<'PY' 2>&1
import os, sys, mvmini
with mvmini.connect("tls:127.0.0.1:8102", os.environ["MVMINI_TOKEN"], ca_file=sys.argv[1]) as db:
    print(db.count("BOOKS"))
PY
)"
expect "and writes one" "ok" "$(py "$CA" <<'PY' 2>&1
import os, sys, mvmini
with mvmini.connect("tls:localhost:8102", os.environ["MVMINI_TOKEN"], ca_file=sys.argv[1]) as db:
    db.write("BOOKS", "7", mvmini.join(["Through TLS", "nginx"]))
    print("ok" if mvmini.extract(db.read("BOOKS", "7"), 2) == "nginx" else "no")
PY
)"
expect "without the CA the certificate is refused" "CERTIFICATE_VERIFY_FAILED" "$(py <<'PY' 2>&1
import os, mvmini
try:
    mvmini.connect("tls:localhost:8102", os.environ["MVMINI_TOKEN"])
except mvmini.MvError as e:
    print(e)
PY
)"
expect "a wrong token is refused through TLS too" "MV_DENIED" "$(py "$CA" <<'PY' 2>&1
import sys, mvmini
try:
    mvmini.connect("tls:localhost:8102", "not-the-token-at-all", ca_file=sys.argv[1])
except mvmini.MvError as e:
    print(mvmini.status_name(e.status), e)
PY
)"
expect "plain TCP to the TLS port gets nowhere" "MV_NETWORK" "$(py <<'PY' 2>&1
import os, mvmini
try:
    mvmini.connect("127.0.0.1:8102", os.environ["MVMINI_TOKEN"], timeout=3)
except mvmini.MvError as e:
    print(mvmini.status_name(e.status), e)
PY
)"

say "Lua (LuaSec)"
expect "tls:localhost:8102 with ca_file" "Ursula K. Le Guin" "$(lua "$CA" <<'LUA' 2>&1
local mvmini = require "mvmini"
local db = assert(mvmini.connect("tls:localhost:8102", { token = os.getenv("MVMINI_TOKEN"), ca_file = arg[1] }))
print(mvmini.extract(assert(db:read("BOOKS", "2")), 2))
db:close()
LUA
)"

say "the Pascal tools (MVMINI_TLS_CA)"
expect "dump tls:localhost:8102 BOOKS" "Through TLS" "$(MVMINI_TLS_CA="$CA" "$BIN/dump" tls:localhost:8102 BOOKS 2>&1)"

say "nginx's stream log"
sleep 0.2
expect "records the TLS sessions it passed on" "TLSv1.3 200" "$(cat "$PREFIX/logs/stream.log")"
expect "the server logged the wrong token nginx passed on" "refused: bad token" "$(cat "$WORK/server.log")"
