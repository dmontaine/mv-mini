# tls-stream: TLS for the binary protocol

`mvmini-server` listens on 127.0.0.1:8101 only, with no certificate. nginx's `stream {}`
listens on 8102 with `ssl`, and passes the decrypted bytes on. Clients connect to
`tls:HOST:8102` and trust the CA that signed nginx's certificate:

```python
mvmini.connect("tls:localhost:8102", token, ca_file="ca.crt")        # Python
mvmini.connect("tls:localhost:8102", { token = t, ca_file = "ca.crt" })  -- Lua
MVMINI_TLS_CA=ca.crt MVMINI_TOKEN=... dump tls:localhost:8102 BOOKS  # the tools
```

`run.sh` makes a throwaway CA and a certificate for `localhost` and `127.0.0.1`, then checks:
Python reads and writes through TLS, by name and by IP; without the CA file the certificate is
refused; a wrong token is still refused (TLS is in front of the token, not instead of it);
plain TCP to the TLS port gets nowhere; the Lua client (LuaSec) and the Pascal `dump` tool
connect; nginx's stream log shows the TLS 1.3 sessions.

**Or the server's own TLS?** `mvmini-server --tls-cert --tls-key` does the same with one
process less. Use nginx when it already holds and renews your certificates, or when you want
its logs and limits (see limits/) in front of the port. The server could listen on a Unix
socket instead (`server unix:/run/mvmini/library/mvmini.sock;` in the `upstream`, see unix-socket/).
