# limits: rate, concurrency, size and time

nginx limits what one client can ask of the server, before it reaches it:

| directive | where | over the limit |
|---|---|---|
| `limit_req zone=mv_rate burst=5 nodelay` (10 r/s per address) | gateway | 429 (`limit_req_status`) |
| `limit_conn mv_conn 2` (per address) | gateway | 503 (`limit_conn_status`) |
| `client_max_body_size 16k` | gateway | 413 |
| `client_header_timeout`, `client_body_timeout`, `send_timeout` | gateway | the connection is closed |
| the gateway's `timeout = 5` | gateway → server | 502 `MV_NETWORK` |
| `limit_conn mv_stream 2` | stream | the third connection is closed at once |
| `proxy_timeout` | stream | a silent session is closed; the server ends it, locks and all |

`run.sh` checks: 20 requests at once get 6 answers and 14 × 429, and a second later 200
again; with a record held locked by another session, 4 PATCHes at once get 2 × 423 (they
waited 2 s for the lock) and 2 × 503 (refused at once); a 30 KB body is 413; on the stream
port a third session is closed, a session quiet for 4 s is cut (`proxy_timeout 3s`) and one
that keeps talking is not.

The numbers are small so the script can reach them. In production, pick them from your traffic,
and give `proxy_timeout` more than the longest `WaitChange` or pause your clients make (1h).
The server has limits of its own besides (book chapter 10): 512 connections, 16 waiting to
sign in, 10 s to do so, a wrong token answered only after a second.
