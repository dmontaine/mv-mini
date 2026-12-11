# lib.sh -- sourced by every example's run.sh.  Starts mvmini-server and nginx in a scratch
# folder as the normal user (never root, never the system's nginx.conf), checks answers, and
# stops everything when the script ends, however it ends.
#
#   MVMINI_NGINX_WORK=DIR   scratch folder (DIR/EXAMPLE is wiped and kept afterwards for its
#                           logs); default a fresh mktemp -d, removed at the end
#   NGINX=PATH              the nginx binary (default: nginx on PATH, else /usr/sbin/nginx)
#   NGINX_MODULES=DIR       its dynamic modules (default /usr/lib/nginx/modules, Debian's)
#   MVMINI_BIN=DIR          mvmini-server and the tools (default ROOT/bin, from ./build.sh)
set -euo pipefail

EX="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"          # examples/nginx
ROOT="$(cd "$EX/../.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"                       # this example's folder
NAME="$(basename "$HERE")"
BIN="${MVMINI_BIN:-$ROOT/bin}"
NGINX="${NGINX:-$(command -v nginx || echo /usr/sbin/nginx)}"
NGINX_MODULES="${NGINX_MODULES:-/usr/lib/nginx/modules}"
export PYTHONPATH="$ROOT/clients/python${PYTHONPATH:+:$PYTHONPATH}"
export LUA_PATH="$ROOT/clients/lua/?.lua;;"

if [ -n "${MVMINI_NGINX_WORK:-}" ]; then
    WORK="$MVMINI_NGINX_WORK/$NAME"; rm -rf "$WORK"; mkdir -p "$WORK"; KEEP_WORK=1
else
    WORK="$(mktemp -d)"; KEEP_WORK=
fi
WORK="$(cd "$WORK" && pwd)"
PREFIX="$WORK/nginx"                                        # nginx -p PREFIX
mkdir -p "$PREFIX"/{logs,temp,lua,secrets} "$WORK/secrets"
chmod 700 "$WORK/secrets" "$PREFIX/secrets"

[ -x "$BIN/mvmini-server" ] || { echo "$NAME: no $BIN/mvmini-server: run ./build.sh first" >&2; exit 2; }
[ -x "$NGINX" ] || { echo "$NAME: no nginx at $NGINX" >&2; exit 2; }

PIDS=()
PASS=0
FAILED=0

finish() {
    local rc=$?
    for ((i = ${#PIDS[@]} - 1; i >= 0; i--)); do kill -TERM "${PIDS[$i]}" 2>/dev/null || true; done
    for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
    if [ "$FAILED" -gt 0 ] || [ "$rc" -ne 0 ]; then
        echo "$NAME: $PASS passed, $FAILED FAILED (logs in $WORK)"
        [ -n "$KEEP_WORK" ] || echo "  (set MVMINI_NGINX_WORK=DIR to keep them)"
        [ -n "$KEEP_WORK" ] || rm -rf "$WORK"
        exit 1
    fi
    echo "$NAME: $PASS passed"
    [ -n "$KEEP_WORK" ] || rm -rf "$WORK"
}
trap finish EXIT
trap 'exit 130' INT TERM

say()  { echo "-- $*"; }
die()  { echo "$NAME: $*" >&2; exit 1; }
ok()   { PASS=$((PASS + 1)); echo "  ok    $1"; }
bad()  { FAILED=$((FAILED + 1)); echo "  FAIL  $1"; [ -z "${2+x}" ] || echo "        got: ${2:0:400}"; }

# expect DESCRIPTION TEXT ACTUAL: passes when ACTUAL holds TEXT
expect() { if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1" "$3"; fi; }
# expect_not DESCRIPTION TEXT ACTUAL: passes when ACTUAL does not hold TEXT
expect_not() { if [[ "$3" != *"$2"* ]]; then ok "$1"; else bad "$1" "$3"; fi; }

# code CURL-ARGS...: the HTTP status only;  get CURL-ARGS...: status, a space, then the body
code() { curl -s -o /dev/null -w '%{http_code}' "$@" || true; }
get()  { curl -s -w '\n%{http_code}' "$@" | { b="$(cat)"; printf '%s %s' "${b##*$'\n'}" "${b%$'\n'*}"; } || true; }

# py: runs Python with the MV Mini client on its path (the script on stdin, args after)
py()  { python3 - "$@"; }
# lua: the same with Lua 5.4 (LuaSocket, and LuaSec for tls:)
lua() { lua5.4 - "$@"; }

# token FILE: a new random token, readable by its owner only
token() { (umask 077; head -c 24 /dev/urandom | base64 > "$1"); }

# wait_for HOST:PORT | unix:PATH -- until something listens there (10 s at most)
wait_for() {
    local i
    for i in $(seq 200); do
        case "$1" in
            unix:*) [ -S "${1#unix:}" ] && return 0 ;;
            *) (exec 3<>"/dev/tcp/${1%:*}/${1##*:}") 2>/dev/null && return 0 ;;
        esac
        sleep 0.05
    done
    die "nothing listens on $1"
}

# server LOGNAME WHERE FOLDER OPTIONS... -- mvmini-server in the background; WHERE is what it
# listens on (127.0.0.1:PORT or unix:PATH), and gives --host and --port
server() {
    local log="$WORK/$1.log" where="$2" folder="$3"; shift 3
    local hostport
    case "$where" in
        unix:*) hostport=(--host "$where") ;;
        *) hostport=(--host "${where%:*}" --port "${where##*:}") ;;
    esac
    "$BIN/mvmini-server" "$folder" "${hostport[@]}" "$@" > "$log" 2>&1 &
    PIDS+=($!)
    wait_for "$where"
}

# seed WHERE TOKENFILE KIND -- the example data (seed.py), straight to the server
seed() { MVMINI_TOKEN="$(cat "$2")" python3 "$EX/seed.py" "$1" "$3"; }

# make_ca DIR -- a throwaway CA, a server certificate for localhost and 127.0.0.1, and a
# client certificate (CN=example-client), all signed by the CA.  Made here, never committed.
make_ca() {
    local d="$1" ec=(-newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes)
    mkdir -p "$d"; chmod 700 "$d"
    (
        cd "$d"; umask 077
        openssl req -x509 "${ec[@]}" -days 2 -keyout ca.key -out ca.crt -subj "/CN=MV Mini example CA" \
            -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
        openssl req "${ec[@]}" -keyout server.key -out server.csr -subj "/CN=localhost" 2>/dev/null
        printf '%s\n' "subjectAltName=DNS:localhost,IP:127.0.0.1" "basicConstraints=critical,CA:FALSE" \
            "keyUsage=critical,digitalSignature" "extendedKeyUsage=serverAuth" \
            "subjectKeyIdentifier=hash" "authorityKeyIdentifier=keyid" > server.ext
        openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 \
            -extfile server.ext -out server.crt 2>/dev/null
        openssl req "${ec[@]}" -keyout client.key -out client.csr -subj "/CN=example-client" 2>/dev/null
        printf '%s\n' "basicConstraints=critical,CA:FALSE" "keyUsage=critical,digitalSignature" \
            "extendedKeyUsage=clientAuth" "subjectKeyIdentifier=hash" "authorityKeyIdentifier=keyid" > client.ext
        openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 \
            -extfile client.ext -out client.crt 2>/dev/null
        rm -f ./*.csr ./*.ext ./*.srl
    )
}

# start_nginx WAIT... -- copies this example's nginx.conf (with @PREFIX@ and @WORK@ filled in) and its
# html/ folder, if any, into PREFIX, links PREFIX/modules to the nginx modules and PREFIX/lua
# to the Lua client, checks the configuration, starts nginx in the foreground of a background
# job, and waits until it listens on each HOST:PORT given
start_nginx() {
    ln -sfn "$NGINX_MODULES" "$PREFIX/modules"
    cp "$ROOT"/clients/lua/{mvrec,mvmini,mvmini_http}.lua "$PREFIX/lua/"
    sed -e "s|@PREFIX@|$PREFIX|g" -e "s|@WORK@|$WORK|g" "$HERE/nginx.conf" > "$PREFIX/nginx.conf"
    if [ -d "$HERE/html" ]; then rm -rf "$PREFIX/html"; cp -r "$HERE/html" "$PREFIX/html"; fi
    local args=(-p "$PREFIX/" -c "$PREFIX/nginx.conf" -e "$PREFIX/logs/error.log")
    "$NGINX" "${args[@]}" -t -q || die "nginx -t failed (see $PREFIX/logs/error.log)"
    "$NGINX" "${args[@]}" -g "daemon off;" &
    PIDS+=($!)
    local w
    for w in "$@"; do wait_for "$w"; done
}
