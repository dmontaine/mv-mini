# unix-socket: nginx to the server over a Unix socket

`mvmini-server --host unix:PATH` listens on a Unix socket and on no TCP port. nginx reaches
it both ways:

```nginx
stream { server { listen 127.0.0.1:8161; proxy_pass unix:/run/mvmini/library/mvmini.sock; } }
...    content_by_lua_block { require("mvmini_http").handle { where = "unix:/run/mvmini/library/mvmini.sock", ... } }
```

## Permissions

The server makes the socket mode 0660, owned by its user and group, and asks the kernel who
each connection comes from (`SO_PEERCRED`). Two checks, both needed:

1. **The file:** connecting needs write permission on the socket, so nginx's worker user must
   be the owner or in the group: `sudo usermod -aG mvmini www-data` (then restart nginx).
   The folder above it must be searchable by that group too: `mvmini@.service` makes
   `/run/mvmini/NAME` for the socket.
2. **The server:** it admits its own user and root, and those given with `--allow-uid` and
   `--allow-gid`. Admit the group: `MVMINI_OPTIONS=--allow-gid $(getent group mvmini | cut -d: -f3)`
   in `/etc/mvmini/library.conf` (a group admits its members, by their supplementary groups
   too). Anyone else is refused with `MV_DENIED` and a line in the server's log.

**Keep the token.** Without a token (`--token-file`, `--tokens-file` or `MVMINI_TOKEN`), a socket
lets in the users the server admits, with no token. nginx's stream port turns the socket into a TCP port, and every
connection through it is nginx's user, so it would let in anyone who can reach that port.
With a token file the server asks for the token on the socket as well, and so does every
client through nginx.

`run.sh` runs everything as one user (which the server admits as its own: testing another
user needs root). It checks: the socket is 0660; a client on the socket needs the token
(none: `MV_DENIED`); through the stream port, Python with the token reads and without it is
refused, and the Lua client reads; the gateway reads and writes over the socket; the audit
trail names a socket session by user id and process.
