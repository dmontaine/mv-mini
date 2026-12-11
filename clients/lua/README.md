# MV Mini and Lua

Lua 5.4 works with MV Mini in three places:

| What | File | Runs in |
| --- | --- | --- |
| a **client**: every call of MV Mini's `TMvDatabase`, over TCP, TLS or a Unix socket | `mvmini.lua` (with `mvrec.lua`) | Lua 5.1–5.4 or LuaJIT, with LuaSocket (LuaSec for TLS), or inside nginx |
| **server-side commands**: scripts that `mvmini-server --lua-dir DIR` runs as extension commands, with no new build | `mvserver.lua` | mvmini-server (Lua 5.4) |
| an **HTTP/JSON gateway** in nginx | `mvmini_http.lua`, `nginx/mvmini.conf` | nginx with lua-nginx-module, or OpenResty |

`mvrec.lua` holds the record functions all three share: `extract`, `replace`, `locate`,
`oconv`/`iconv`, CSV and JSON. They give the same answers as MV Mini's own (unit `MvMini`), digit for digit, and the
tests compare the two on more than 6,000 cases.

Debian and Ubuntu packages:

```bash
sudo apt install lua5.4 lua-socket lua-sec
```

For the server's Lua scripting, `liblua5.4-0` is enough; the `lua5.4` package brings it in.

For the gateway, add `nginx` and `libnginx-mod-http-lua`.

## The client

```lua
package.path = os.getenv("HOME") .. "/.local/lib/mvmini-lua/?.lua;" .. package.path
local mvmini = require "mvmini"

local db = assert(mvmini.connect("127.0.0.1:7171", { token = os.getenv("MVMINI_TOKEN") }))
assert(db:write("CUSTOMERS", "C1", mvmini.join { "Ann Lee", "Paris" }))
print(mvmini.extract(db:read("CUSTOMERS", "C1"), 1))
db:close()
```

- **Addresses:** `"HOST:PORT"`, `"tls:HOST:PORT"` (with `{ ca_file = ... }`) and `"unix:/PATH"`. `mvmini.connect_env()` reads `$MVMINI_WHERE` and `$MVMINI_TOKEN`.
- **Errors** come back the Lua way, as `nil, message, status`. Wrap a call in `assert(...)`, or test the result.
- **Records** are strings. A missing record read with `read_many` is `false`.
- **Transactions:** `db:transaction(function(d) ... end)` commits, or rolls back on an error or on a `nil, msg` return.

The tests run against the real server:

```bash
lua5.4 clients/lua/test_mvmini.lua
```

They also pass under `luajit`.

## Commands written in Lua, run by the server

Each `NAME.lua` in the folder returns a table of functions. Every function becomes a command `NAME.FUNCTION`, which clients call as they call an extension compiled into the server (`CallExtension`, `db:call`, `db.call`):

```lua
-- /srv/mvmini/lua/orders.lua
local mvmini = require "mvmini"
local M = {}

function M.total(db, args)            -- ORDERS.TOTAL, args: an order id
    local order = assert(db:read("ORDERS", args))
    local sum = 0
    for _, amount in ipairs(mvmini.split(mvmini.extract(order, 3), mvmini.VM)) do
        sum = sum + (tonumber(amount) or 0)
    end
    return tostring(sum)              -- the result; or  return nil, "message", status
end

return M
```

```bash
mvmini-server /srv/mvmini/data --lua-dir /srv/mvmini/lua
```

- **`db` is the calling session itself.** The script uses the same calls as the client, but they run inside the server with no network in between. Locks, transactions and watches are the caller's, so a lock the script takes is held by the client that called it.
- **Results:**
  - A string or number is the result.
  - `nil, message, status` is a failure with a status of your own (`mvmini.MV_USER + n`, or one of MV Mini's).
  - An error, from `error(...)` or a failed `assert`, gives `MV_EXTENSION_FAILED` with its message.
- **Each session has a Lua state of its own.** It is made at the session's first Lua call and closed when the session ends. A script's top-level variables last from one call to the next within a session, and sessions run Lua in parallel with nothing shared.
- **Limits:**
  - A call may run `--lua-max-steps` instructions (default 100 million, a second or so).
  - A session's Lua may use `--lua-max-mb` of memory (default 64).
  - A call past either limit fails, and the session goes on.
- **The sandbox:**
  - Removed: `io`, `debug`, `dofile`, `loadfile`, binary chunks, C modules, `os.execute` and the rest of `os`, except `time`, `date`, `clock` and `difftime`.
  - Left: `require` of other `.lua` files from the script folder or the client folder.
  - A script works on the database only through `db`.
- **Names:**
  - A file whose name starts with `_` is a helper module, not a command set.
  - A Lua command may not have the name of a compiled (Pascal) extension.
  - The server reports a script that does not load when it starts, and refuses to start.

`extensions/lua/accounts.lua` is `ACCOUNTS.TRANSFER` (the Pascal `extensions/accounts.pas`) written in Lua. To use it, run:

```bash
mvmini-server DATA --lua-dir extensions/lua
```

`mvbank --server-side` then runs on a plain mvmini-server. In our runs it was about as fast as the Pascal extension built into `custom-server`, each transfer locked and written in a transaction.

Embedded Pascal programs, and those that run a `TMvService`, can enable Lua commands too: call `EnableLua(Dir, LibPath, ErrMsg)` (unit `MvEmbedded`) before `Open` or `Start`.

## The nginx gateway

`mvmini_http.lua` turns HTTP requests into MV Mini calls and answers in JSON:

```text
GET    /mv/                          {"files":[...]}
GET    /mv/FILE?after=ID&limit=N     {"ids":[...],"next":"ID"}
GET    /mv/FILE?field=NAME&value=V   {"ids":[...]}          (through an index)
GET    /mv/FILE/ID                   {"_id":"ID","NAME":"Ann Lee","PHONES":["1","2"],...}
PUT    /mv/FILE/ID   {"NAME":...}    the whole record
PATCH  /mv/FILE/ID   {"NAME":...}    only the fields given, under the record's lock
DELETE /mv/FILE/ID
POST   /mv/_call/ACCOUNTS.TRANSFER   ["1","2","250","rent"]    → {"result":"17"}
```

- **Fields:** the file's dictionary names the fields, and its conversions apply both ways. A `D4/` date reads as `12/11/2026` and is written back the same way. Add `?raw=1` to skip the conversions.
- **Values:** a multivalued field is a JSON array, and subvalues are an array inside it.
- **Errors** come with the HTTP status that fits: 404, 409, 423 for a lock, 400, and so on. The body is `{"error": ..., "status": "MV_NOT_FOUND"}`.

`nginx/mvmini.conf` shows the configuration. Connections come from nginx's pool. A request that leaves a lock or a transaction open has it cleared before the connection goes back to the pool. In our tests, 2,000 requests, 20 at a time, ran on 7 connections in under a second.

**The gateway signs in with one token for every HTTP client.** Put nginx's own access control in front of it: `auth_basic`, client certificates or `allow`/`deny`. Give the gateway the narrowest token that will do, or set `read_only = true`.

`nginx/mvmini.conf` also shows `stream {}`, which uses nginx to add TLS to the binary protocol.

The gateway's `token_file` may be relative: it is then under nginx's prefix (`nginx -p`). It is read once per nginx worker, so after changing the token, `nginx -s reload`.

**Worked examples** are in `examples/nginx` of the source tree and the release, each with a `run.sh` that starts the servers and nginx in a scratch folder and checks real requests: TLS for the binary protocol, several databases, read-only and read-write gateways, passwords, addresses and client certificates, a web page on the gateway, rate and connection limits, Unix sockets, and systemd units. `examples/nginx/README.md` says when to use which.
