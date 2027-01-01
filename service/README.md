# Running mvmini-server as a service

Two systemd units:

* `mvmini.service`: one server, the database in `/var/lib/mvmini/data`, on 127.0.0.1:7171.
  The setup steps are in the comment at its top.
* `mvmini@.service`: a template, one server per database. `systemctl start mvmini@library`
  serves `/var/lib/mvmini/library`, with the settings in `/etc/mvmini/library.conf` and the
  token in `/etc/mvmini/library.token`.

Both run the server as the system user `mvmini`, with the folder writable and the rest of the
system read-only to it (`ProtectSystem=strict`). The server's own options are in
`mvmini-server --help` and the book's chapter on the service.

## One server per database

Set up once:

```sh
sudo useradd --system --home /var/lib/mvmini --shell /usr/sbin/nologin mvmini
sudo install -d -o root -g mvmini -m 0750 /etc/mvmini
sudo install -m 0755 ~/.local/bin/mvmini-server /usr/local/bin/
sudo cp mvmini@.service /etc/systemd/system/ && sudo systemctl daemon-reload
```

Then for each database, here `library` on port 7172:

```sh
sudo install -m 0640 -g mvmini example.conf /etc/mvmini/library.conf   # set MVMINI_PORT=7172
head -c 32 /dev/urandom | base64 | sudo tee /etc/mvmini/library.token >/dev/null
sudo chown root:mvmini /etc/mvmini/library.token && sudo chmod 0640 /etc/mvmini/library.token
sudo systemctl enable --now mvmini@library
systemctl status mvmini@library
journalctl -u mvmini@library              # what the server printed
```

systemd makes `/var/lib/mvmini/library` (owned by `mvmini`) the first time. Without
`/etc/mvmini/NAME.conf` the unit is skipped (`systemctl status` shows the condition that was
not met), so a mistyped name never starts a server on a new folder. The settings, each
optional:

| setting | default | |
|---|---|---|
| `MVMINI_PORT` | 7171 | give each instance its own |
| `MVMINI_HOST` | 127.0.0.1 | `0.0.0.0` for other machines (with TLS), or `unix:/run/mvmini/NAME/mvmini.sock` |
| `MVMINI_TOKEN_FILE` | `/etc/mvmini/NAME.token` | |
| `MVMINI_OPTIONS` | | more options: `--tls-cert F --tls-key F`, `--admin-token-file F`, `--backup-dir D` (under `/var/lib/mvmini`, the only path the unit may write), `--lua-dir D`, `--flush-within MS` or `--no-sync` (faster, but a power cut can lose acknowledged writes) |

## Several servers on one machine

Any number of servers can run side by side, as long as each has its own data folder and its own
port (or socket):

```sh
sudo systemctl enable --now mvmini@library mvmini@orders mvmini@accounts
```

with `MVMINI_PORT=7172`, `7173` and `7174` in their `.conf` files. A server takes a lock on
its folder (`mvmini.lock`) for as long as it runs, so a second server on the same folder, as a
service or by hand, stops at once with "database in use by another program". To work on a
database by hand (`mvdict`, `mvcsv`, a backup copy), either go through its server
(`mvcsv export 127.0.0.1:7172 BOOKS`, with the token in `$MVMINI_TOKEN`) or stop it first: `sudo systemctl stop mvmini@library`.

`mvmini.service` and `mvmini@data` would both serve `/var/lib/mvmini/data`: use one or the other.
