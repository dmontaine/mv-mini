# several-databases: one server per folder

Two databases, two `mvmini-server` processes: library on 127.0.0.1:8111 and accounts on
8112 (the accounts server loads `extensions/lua` for `ACCOUNTS.TRANSFER`). Each has its own
folder and token. nginx gives each

* a public port of its own for the binary protocol (stream): library 8113, accounts 8114;
* a URL path on one HTTP port (the gateway): `/library/...` (read-only) and `/accounts/...`.

`run.sh` checks: each port reaches its own database; the library's token does not open
accounts; a transfer through the stream port; `GET /library/BOOKS/3` and
`GET /accounts/ACCOUNTS/A1` (an MD2 balance, `"975.00"`); `/library/` has no ACCOUNTS
file; `POST /accounts/_call/ACCOUNTS.TRANSFER` moves money, and with too little in the account
answers 422 with the command's own status; and a second server on the library folder stops at
once with "database in use".

## On a real machine: mvmini@NAME

`service/mvmini@.service` runs one server per database:

```sh
# /etc/mvmini/library.conf            # /etc/mvmini/accounts.conf
MVMINI_PORT=7172                      MVMINI_PORT=7173
                                      MVMINI_OPTIONS=--lua-dir /usr/local/lib/mvmini-lua/examples
sudo systemctl enable --now mvmini@library mvmini@accounts
```

and the nginx configuration here, with `proxy_pass 127.0.0.1:7172;` / `7173` and the
gateway's `where` changed to match. The gateway reads each database's token: copy
`/etc/mvmini/library.token` to a file nginx's user can read (`/etc/nginx/mvmini/library.token`,
`root:www-data`, mode 0640), since `/etc/mvmini` is closed to it. `../systemd` starts nginx
after the instances.

With many databases, one location can serve them all by a pattern, with the server and token
picked from a Lua table: `location ~ ^/(?<db>[a-z]+)/` and `where = dbs[ngx.var.db]`,
`prefix = "/" .. ngx.var.db`. Answer 404 for a name not in the table.
