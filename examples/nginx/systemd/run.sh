#!/usr/bin/env bash
# systemd/run.sh -- what can be checked without root: the unit files with systemd-analyze verify
# (beside service/mvmini@.service, which mvmini-nginx.service requires), and nginx.conf with
# nginx -t after its /etc, /run and /var paths are pointed into the scratch folder.  Nothing is
# installed or started under systemd.
. "$(dirname "$0")/../lib.sh"

if command -v systemd-analyze > /dev/null; then
    say "systemd-analyze verify"
    U="$WORK/units"; mkdir -p "$U"
    cp "$HERE/mvmini-nginx.service" "$ROOT/service/mvmini@.service" "$U/"
    cp "$U/mvmini@.service" "$U/mvmini@library.service"
    out="$(cd "$U" && SYSTEMD_LOG_LEVEL=warning systemd-analyze verify --man=no \
             ./mvmini-nginx.service ./mvmini@library.service 2>&1 | grep -v 'Command .* is not executable\|is not executable: No such file' || true)"
    expect_not "mvmini-nginx.service and mvmini@library.service verify cleanly" "mvmini" "$out"
    expect "mvmini-nginx starts after mvmini@library" "After=mvmini@library.service" "$(cat "$HERE/mvmini-nginx.service")"
    expect "  and requires it" "Requires=mvmini@library.service" "$(cat "$HERE/mvmini-nginx.service")"
    D="$WORK/units/drop"; mkdir -p "$D/nginx.service.d"
    printf '[Unit]\nDescription=stand-in for nginx\n[Service]\nExecStart=/bin/true\n' > "$D/nginx.service"
    cp "$HERE/nginx.service.d/mvmini.conf" "$D/nginx.service.d/"
    cp "$ROOT/service/mvmini@.service" "$D/mvmini@library.service"
    cp "$ROOT/service/mvmini@.service" "$D/mvmini@accounts.service"
    out="$(cd "$D" && SYSTEMD_LOG_LEVEL=warning SYSTEMD_UNIT_PATH="$D:" systemd-analyze verify --man=no ./nginx.service 2>&1 \
             | grep -v 'is not executable' || true)"
    expect_not "the nginx.service drop-in verifies cleanly" "mvmini.conf" "$out"
else
    say "no systemd-analyze: the unit files are not checked"
fi

say "nginx -t on nginx.conf, its paths moved into the scratch folder"
make_ca "$PREFIX/tls"
mkdir -p "$PREFIX"/{log,lib}
sed -e "s|/etc/mvmini-nginx/|$PREFIX/|g; s|/var/log/mvmini-nginx/|$PREFIX/log/|g; s|/var/lib/mvmini-nginx/|$PREFIX/lib/|g" \
    -e "s|/run/mvmini-nginx.pid|$PREFIX/nginx.pid|; s|^user www-data;|# user www-data;|" \
    -e "s|/usr/lib/nginx/modules/|$NGINX_MODULES/|g" "$HERE/nginx.conf" > "$PREFIX/nginx.conf"
out="$("$NGINX" -p "$PREFIX/" -c "$PREFIX/nginx.conf" -e "$PREFIX/log/error.log" -t 2>&1 || true)"
expect "nginx -t accepts it" "test is successful" "$out"
