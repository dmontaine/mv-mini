# MV Mini behind nginx

Worked examples of running `mvmini-server` behind nginx. Each folder has a complete
`nginx.conf`, a short README, and a `run.sh` that starts the servers and nginx in a scratch
folder, sends real requests (curl, and the Python or Lua client), checks the answers and stops
everything again.

```sh
./build.sh                                # bin/mvmini-server and the tools
examples/nginx/run-all.sh                 # every example; or one: examples/nginx/limits/run.sh
MVMINI_NGINX_WORK=/tmp/mvx examples/nginx/json-gateway/run.sh   # keep the scratch folder and logs
KEEP_RUNNING=1 examples/nginx/web-page/run.sh                   # leave the page up to try it
```

The scripts need nginx with the stream module and lua-nginx-module (Debian:
`apt install nginx libnginx-mod-stream libnginx-mod-http-lua`, or OpenResty), python3, curl
and openssl, plus Lua 5.4 with LuaSocket and LuaSec for the Lua checks. nginx runs as you, on
ports 8101–8163 of 127.0.0.1, with `nginx -p SCRATCH -c SCRATCH/nginx.conf`: it never touches
the system's nginx, and nothing needs root. Certificates, passwords and tokens are made fresh
in the scratch folder each run, and deleted with it.

## Which one

Two ways through nginx, and you can use both at once:

* **stream (the binary protocol).** nginx passes the bytes on. The clients are the usual ones
  (Pascal, Python, Lua, the tools), and they keep all of MV Mini: locks across calls,
  transactions, `WaitChange`. Each client still signs in with a server token.
* **the gateway (HTTP/JSON).** `clients/lua/mvmini_http.lua` runs inside nginx and turns
  `GET /mv/FILE/ID`, `PUT`, `PATCH`, `DELETE` and `POST /mv/_call/CMD` into MV Mini calls,
  with fields named by the dictionary. Anything that speaks HTTP can use it: a browser, curl,
  another language. Each request is one short session: no lock or transaction outlives it.
  The gateway signs in with one token for every HTTP client, so **nginx's access control is
  what decides who gets in.**

| example | what it shows | use it when |
|---|---|---|
| [tls-stream](tls-stream/) | nginx ends TLS for the binary protocol; the server stays on loopback | nginx already holds your certificates, or you want its logs and limits in front |
| [several-databases](several-databases/) | one server per folder, each on its own port and URL path | more than one database on a machine (pairs with `mvmini@NAME`) |
| [json-gateway](json-gateway/) | the gateway: reads, pages of ids, finds, writes, and every refusal; read-only and read-write locations with their own tokens | anything that speaks HTTP and JSON |
| [access-control](access-control/) | passwords, address lists and client certificates in front of the gateway | always, with the gateway |
| [web-page](web-page/) | a contacts browser in plain HTML and JavaScript on the gateway | a small web front end with no application server |
| [limits](limits/) | rate (429), concurrency (503), body size (413), timeouts, on both sides | anything reachable by people you don't control |
| [unix-socket](unix-socket/) | nginx to the server over a Unix socket, stream and gateway | nginx and the server on one machine, no TCP port for the server |
| [systemd](systemd/) | units that run nginx with an `mvmini@` instance, ordered and tied together | a real installation (checked with `systemd-analyze verify`, not run) |

Things that hold for all of them:

* **One server per data folder.** A folder's lock admits one server, so there is no load
  balancing over one folder: several servers means several folders (several databases).
  An nginx `upstream` with two servers on one folder would only ever reach one of them.
* **The server sees nginx's address,** not the client's (it does not speak the PROXY
  protocol). Use nginx's access log to know who connected; the server's audit trail names the
  token's application (`--tokens-file`), which is why json-gateway gives each location its own.
* **Give `proxy_timeout` (stream) more than your clients' longest quiet spell** — a
  `WaitChange`, or a user thinking with a record locked. When nginx closes a quiet connection,
  the server ends that session, locks and transaction with it.
* **The paths in the configs are relative to nginx's prefix** (`-p`), so they run anywhere:
  `modules/` is the module folder (Debian: `/usr/lib/nginx/modules`; run.sh links it),
  `lua/` holds `mvrec.lua`, `mvmini.lua` and `mvmini_http.lua`, and the gateway's
  `token_file` may be relative too. In `/etc/nginx` use absolute paths, as `systemd/nginx.conf` does.

## The files

* `lib.sh` — what every run.sh shares: the scratch folder, starting and stopping, `make_ca`
  (a throwaway CA, server and client certificates), `expect`.
* `seed.py` — the example data, written through a server: BOOKS, CONTACTS, ACCOUNTS.
* `run-all.sh` — every example in turn.

The book's chapter "Behind nginx" walks through two of the configurations.
