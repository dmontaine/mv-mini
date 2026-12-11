# access-control: who may reach the gateway

The gateway signs in to `mvmini-server` with one token for all its HTTP clients, so nginx
must decide who gets that far. Three ways, in one `nginx.conf`:

* **8132 `/mv/`: a password and an address** (`satisfy all`): `allow 127.0.0.1;
  allow 192.168.1.0/24; deny all;` and `auth_basic` with a password file.
* **8132 `/lan/`: an address or a password** (`satisfy any`), read-only.
* **8133: client certificates.** `ssl_verify_client on` with the CA that issues them. A
  `map` on `$ssl_client_s_dn` decides per request whether the gateway is read-only:
  `CN=example-client` may write, any other certificate from the CA only reads.

The password file is made with openssl (no Apache tools needed):

```sh
printf 'ann:%s\n' "$(openssl passwd -6 'the password')" > /etc/nginx/mvmini.htpasswd
```

`-6` is SHA-512 crypt, which nginx checks through the system's `crypt()` (glibc);
`-apr1` is the one nginx checks itself, everywhere. Serve `auth_basic` over TLS only: the
password crosses the network with every request.

`run.sh` checks: no password or a wrong one is 401; the password from 127.0.0.1 is 200 and may
write; the password from 127.0.0.2 (curl `--interface 127.0.0.2`, an address not allowed) is
403. On `/lan/`, 127.0.0.1 needs no password, 127.0.0.2 needs it (401, then 200), and DELETE
is 403. On 8133, no client certificate or one from another CA is 400; `CN=example-client`
reads and writes; `CN=example-reader` reads but its DELETE is 403. The access log names the
user and the certificate of each request.
