# systemd: nginx and an mvmini@ instance together

These files are not installed by anything, and `run.sh` does not start them: that takes root.
It checks them instead, with `systemd-analyze verify` (the units, beside
`service/mvmini@.service`) and `nginx -t` (the configuration, its `/etc`, `/run` and `/var`
paths pointed into a scratch folder).

There are two setups, depending on whether nginx serves MV Mini alone.

## An nginx of its own: mvmini-nginx.service

`mvmini-nginx.service` runs nginx with `/etc/mvmini-nginx/nginx.conf` (`nginx.conf` here:
TLS for the binary protocol on 7173 and the gateway over HTTPS on 8443, both to
`mvmini@library` on 127.0.0.1:7172):

```ini
[Unit]
Requires=mvmini@library.service
After=mvmini@library.service network-online.target
```

`After=` starts nginx once the server has started, and stops it first. `Requires=` ties them:
starting mvmini-nginx starts mvmini@library, and stopping or restarting mvmini@library stops or
restarts nginx as well.

```sh
# the database (service/README.md has the one-time setup: the mvmini user, /etc/mvmini)
sudo install -m 0640 -g mvmini library.conf /etc/mvmini/library.conf
head -c 32 /dev/urandom | base64 | sudo tee /etc/mvmini/library.token >/dev/null
sudo chown root:mvmini /etc/mvmini/library.token && sudo chmod 0640 /etc/mvmini/library.token
# nginx's copy of the token: /etc/mvmini is closed to www-data
sudo install -d -m 0750 -g www-data /etc/mvmini-nginx /etc/mvmini-nginx/tls
sudo install -m 0640 -g www-data /etc/mvmini/library.token /etc/mvmini-nginx/library.token
sudo cp nginx.conf /etc/mvmini-nginx/       # and the certificate, key and htpasswd it names
sudo install -d /usr/local/lib/mvmini-lua && sudo cp clients/lua/{mvrec,mvmini,mvmini_http}.lua /usr/local/lib/mvmini-lua/
sudo cp mvmini-nginx.service /etc/systemd/system/ && sudo systemctl daemon-reload
sudo systemctl enable --now mvmini-nginx    # starts mvmini@library too
```

## The system's nginx: a drop-in

When `nginx.service` already serves other sites, add the gateway's locations to its
configuration and `nginx.service.d/mvmini.conf` as
`/etc/systemd/system/nginx.service.d/mvmini.conf`:

```ini
[Unit]
Wants=mvmini@library.service mvmini@accounts.service
After=mvmini@library.service mvmini@accounts.service
```

`Wants=`, not `Requires=`: a database stopping should not take every site down with it. The
gateway answers 502 (`MV_NETWORK`) for that database meanwhile, and reconnects by itself.

## Tokens

The server reads its token from `/etc/mvmini/NAME.token` (`root:mvmini`, 0640), and nginx's
workers read the gateway's from a copy they may read (`root:www-data`, 0640). The two must
match; after changing one, change the other and `systemctl restart mvmini@NAME` and
`systemctl reload nginx` (the gateway reads its token once per worker).
