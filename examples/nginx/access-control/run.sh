#!/usr/bin/env bash
# access-control/run.sh -- the gateway behind a password and an address list (8132), and behind
# client certificates (8133).  curl --interface 127.0.0.2 plays a machine that is not allowed.
. "$(dirname "$0")/../lib.sh"

say "a gateway token, a password file and certificates, all made here"
token "$WORK/secrets/server.token"; cp "$WORK/secrets/server.token" "$PREFIX/secrets/gateway.token"
PW="$(head -c 12 /dev/urandom | base64)"
( umask 077; printf 'ann:%s\n' "$(openssl passwd -6 "$PW")" > "$PREFIX/secrets/htpasswd" )
make_ca "$PREFIX/tls"
T="$PREFIX/tls"
( cd "$T"; umask 077                 # a second client certificate, from the same CA: may only read
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout reader.key -out reader.csr \
      -subj "/CN=example-reader" 2>/dev/null
  openssl x509 -req -in reader.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -out reader.crt \
      -extfile <(printf 'extendedKeyUsage=clientAuth\n') 2>/dev/null
  rm -f reader.csr ca.srl )
make_ca "$WORK/other-ca"             # a client certificate from a CA nginx does not trust

server server 127.0.0.1:8131 "$WORK/library" --token-file "$WORK/secrets/server.token"
seed 127.0.0.1:8131 "$WORK/secrets/server.token" library
start_nginx 127.0.0.1:8132 127.0.0.1:8133
U=http://127.0.0.1:8132

say "/mv/: an allowed address and the password (satisfy all)"
expect "no password: 401"                  401 "$(code $U/mv/BOOKS/1)"
expect "a wrong password: 401"             401 "$(code -u ann:wrong $U/mv/BOOKS/1)"
expect "the password from 127.0.0.1: 200"  '200 {"_id":"1"' "$(get -u "ann:$PW" $U/mv/BOOKS/1)"
expect "  and may write"                   200 "$(code -u "ann:$PW" -X PATCH -d '{"YEAR":"1970"}' $U/mv/BOOKS/1)"
expect "the password from 127.0.0.2: 403"  403 "$(code --interface 127.0.0.2 -u "ann:$PW" $U/mv/BOOKS/1)"

say "/lan/: an allowed address or the password (satisfy any)"
expect "127.0.0.1 without a password: 200" 200 "$(code $U/lan/BOOKS/1)"
expect "127.0.0.2 without a password: 401" 401 "$(code --interface 127.0.0.2 $U/lan/BOOKS/1)"
expect "127.0.0.2 with the password: 200"  200 "$(code --interface 127.0.0.2 -u "ann:$PW" $U/lan/BOOKS/1)"
expect "/lan/ is read-only: 403"           403 "$(code -X DELETE $U/lan/BOOKS/1)"

say "8133: client certificates"
S=https://localhost:8133
expect "no client certificate: 400"        400 "$(code --cacert "$T/ca.crt" $S/mv/BOOKS/1)"
expect "another CA's certificate: 400"     400 "$(code --cacert "$T/ca.crt" --cert "$WORK/other-ca/client.crt" --key "$WORK/other-ca/client.key" $S/mv/BOOKS/1)"
C=(--cacert "$T/ca.crt" --cert "$T/client.crt" --key "$T/client.key")
R=(--cacert "$T/ca.crt" --cert "$T/reader.crt" --key "$T/reader.key")
expect "CN=example-client reads"           '200 {"_id":"1","TITLE":"The Left Hand of Darkness"' "$(get "${C[@]}" $S/mv/BOOKS/1)"
expect "  and writes"                      200 "$(code "${C[@]}" -X PUT -d '{"TITLE":"By certificate"}' $S/mv/BOOKS/8)"
expect "CN=example-reader reads"           '"TITLE":"By certificate"' "$(get "${R[@]}" $S/mv/BOOKS/8)"
expect "  but may not write: 403"          '403 {"error":"this gateway is read-only"' "$(get "${R[@]}" -X DELETE $S/mv/BOOKS/8)"
sleep 0.2
expect "the access log names the user"      'user=ann' "$(cat "$PREFIX/logs/access.log")"
expect "  and the certificate"              'cert="CN=example-reader"' "$(cat "$PREFIX/logs/access.log")"
