#!/usr/bin/env python3
"""mvbank -- a multi-user load test that proves itself: many clients move money between
accounts at once, and at the end no money has been made or lost.  (mvbank, programs/mvbank.pas, in Python.)

    mvbank.py [--connect WHERE] [--folder DIR] [--port N] [--accounts N] [--workers N]
              [--seconds N] [--server-side]

  --connect   an mvmini-server to use (token from $MVMINI_TOKEN; tls:HOST:PORT for TLS), or a
              folder to open in this program (./data: needs libmvmini.so), its workers
              sessions of the program's own engine
  --folder    or: start mvmini-server on DIR (default ./mvbank-data), found beside these
              programs or on the PATH ($MVMINI_SERVER names another), and stop it at the end
  --port      that server's port (default 7272)
  --server-side  each transfer is one call of the ACCOUNTS.TRANSFER extension: locks, checks
              and a transaction, all on the server.  The server must have it built in
              (custom-server does; the plain mvmini-server does not).
  defaults    20 accounts, 8 workers, 5 seconds

Each worker is a thread with a session of its own (open_session: a connection of its own to a
server, or another session on the folder).  A transfer:
  1. picks two accounts at random and an amount
  2. locks both with read_u, the lower id first: every worker takes locks in the same order,
     so two transfers can never wait on each other in a circle (no deadlock)
  3. if the source has enough, writes a ledger record (LEDGER, id from next_id) and both
     balances (write releases each lock); otherwise unlocks both
Meanwhile an auditor thread keeps summing the balances, all of them in one read_many.
At the end the total must be what it was at the start and the ledger must hold one record
per transfer; mvbank exits 1 when either fails.

FILES   ACCOUNTS  1 balance (cents)  2 number of transfers in  3 number out
        LEDGER    1 from  2 to  3 amount (cents)  4 worker"""
import os
import random
import secrets
import shutil
import subprocess
import sys
import threading
import time
HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
import mvmini  # noqa: E402
from mvmini import FM, extract, replace  # noqa: E402

START_BALANCE = 100000                    # $1,000.00 each
INSUFFICIENT = mvmini.MV_USER + 1         # ACCOUNTS.TRANSFER: the from account has too little
USAGE = ("mvbank.py [--connect WHERE] [--folder DIR] [--port N] [--accounts N] [--workers N] "
         "[--seconds N] [--server-side]")


def account_id(i):
    return "A%03d" % i


def money(cents):
    return "$" + mvmini.oconv(str(cents), "MD2,")


def num(s):
    try:
        return int(s)
    except ValueError:
        return 0


class Worker(threading.Thread):
    def __init__(self, n, db0, accounts, until, server_side):
        super().__init__(daemon=True)
        self.n, self.db0, self.accounts = n, db0, accounts
        self.until, self.server_side = until, server_side
        self.rng = random.Random(secrets.randbits(64))
        self.transfers = self.refused = self.timeouts = self.errors = 0
        self.problem = ""

    def pick(self):
        a = self.rng.randint(1, self.accounts)
        b = self.rng.randint(1, self.accounts - 1)
        if b >= a:
            b += 1                                  # b is any account but a
        return a, b, self.rng.randint(1, 5000)

    def fail(self, e):
        self.errors += 1
        self.problem = e.message

    def run(self):
        try:
            db = self.db0.open_session()
        except mvmini.MvError as e:
            self.problem = "connect: " + e.message
            return
        while time.monotonic() < self.until:
            a, b, amount = self.pick()
            src, dst = account_id(a), account_id(b)
            if self.server_side:
                try:
                    db.call("ACCOUNTS.TRANSFER", FM.join([src, dst, str(amount), str(self.n)]))
                    self.transfers += 1
                except mvmini.MvError as e:
                    if e.status == INSUFFICIENT:
                        self.refused += 1
                    elif e.status == mvmini.MV_LOCKED:
                        self.timeouts += 1
                    else:
                        self.fail(e)
                continue
            first, second = min(src, dst), max(src, dst)
            try:
                r1 = db.read_u("ACCOUNTS", first, 2000)
            except mvmini.Locked:
                self.timeouts += 1
                continue
            except mvmini.MvError as e:
                self.fail(e)
                continue
            try:
                r2 = db.read_u("ACCOUNTS", second, 2000)
            except mvmini.MvError as e:
                if e.status == mvmini.MV_LOCKED:
                    self.timeouts += 1
                else:
                    self.fail(e)
                db.unlock("ACCOUNTS", first)
                continue
            rec_src, rec_dst = (r1, r2) if src == first else (r2, r1)
            balance = num(extract(rec_src, 1))
            if balance < amount:
                self.refused += 1
                db.unlock("ACCOUNTS", first)
                db.unlock("ACCOUNTS", second)
                continue
            rec_src = replace(rec_src, 1, 0, 0, str(balance - amount))
            rec_src = replace(rec_src, 3, 0, 0, str(num(extract(rec_src, 3)) + 1))
            rec_dst = replace(rec_dst, 1, 0, 0, str(num(extract(rec_dst, 1)) + amount))
            rec_dst = replace(rec_dst, 2, 0, 0, str(num(extract(rec_dst, 2)) + 1))
            try:                                    # the ledger first: in the ledger before money moves
                db.write("LEDGER", db.next_id("LEDGER"), FM.join([src, dst, str(amount), str(self.n)]))
            except mvmini.MvError as e:
                self.fail(e)
                db.unlock("ACCOUNTS", first)
                db.unlock("ACCOUNTS", second)
                continue
            try:
                db.write("ACCOUNTS", src, rec_src)
                db.write("ACCOUNTS", dst, rec_dst)
            except mvmini.MvError as e:
                self.fail(e)
                db.unlock_all()
                continue
            self.transfers += 1
        db.close()


class Auditor(threading.Thread):
    """Sums every balance, all in one read_many: one command, so one moment."""

    def __init__(self, db0, accounts):
        super().__init__(daemon=True)
        self.db0, self.accounts = db0, accounts
        self.stop = threading.Event()
        self.passes = self.unbalanced = 0

    def run(self):
        try:
            db = self.db0.open_session()
        except mvmini.MvError:
            return
        ids = [account_id(i) for i in range(1, self.accounts + 1)]
        while not self.stop.is_set():
            total = sum(num(extract(r or "", 1)) for r in db.read_many("ACCOUNTS", ids))
            self.passes += 1
            if total != self.accounts * START_BALANCE:
                self.unbalanced += 1
        db.close()


def find_server():
    for p in (os.environ.get("MVMINI_SERVER"), os.path.join(HERE, "..", "..", "..", "bin", "mvmini-server"),
              shutil.which("mvmini-server")):
        if p and os.access(p, os.X_OK):
            return p
    return None


def main():
    where, folder, port = None, "./mvbank-data", 7272
    n_accounts, workers, seconds, server_side = 20, 8, 5, False
    a = sys.argv[1:]
    if mvmini.help_asked(a):
        mvmini.show_help(USAGE)
    i = 0
    while i < len(a):
        o = a[i]
        if o == "--server-side":
            server_side = True
        elif o in ("--connect", "--folder", "--port", "--accounts", "--workers", "--seconds"):
            i += 1
            if i >= len(a):
                mvmini.bad_args(USAGE, o + " needs a value")
            if o == "--connect":
                where = a[i]
            elif o == "--folder":
                folder = a[i]
            else:
                k = mvmini.arg_int(USAGE, o, a[i], 0, 1000000000)
                if o == "--port":
                    port = k
                elif o == "--accounts":
                    n_accounts = k
                elif o == "--workers":
                    workers = k
                else:
                    seconds = k
        else:
            mvmini.bad_args(USAGE, ("unknown option " if o.startswith("-") else "unexpected argument ") + o)
        i += 1
    if not (2 <= n_accounts <= 999 and 1 <= workers <= 200 and seconds >= 1):
        mvmini.bad_args(USAGE, "2-999 accounts, 1-200 workers, at least 1 second")

    server = None
    if where is None:
        exe = find_server()
        exe = exe and os.path.normpath(exe)
        if exe is None:
            sys.exit("mvbank: no mvmini-server found (use --connect, or set $MVMINI_SERVER)")
        token = secrets.token_hex(24)
        os.makedirs(folder, exist_ok=True)
        server = subprocess.Popen([exe, folder, "--port", str(port), "--no-sync"],
                                  env=dict(os.environ, MVMINI_TOKEN=token),
                                  stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        where = "127.0.0.1:%d" % port
        print("mvbank: started %s on %s, port %d (writes not synced one by one)" % (exe, folder, port))
    else:
        token = os.environ.get("MVMINI_TOKEN", "")
    try:
        db = None
        for _ in range(50):                         # a server just started needs a moment
            try:
                db = mvmini.open_where(where, token, os.environ.get("MVMINI_TLS_CA") or None)
                break
            except mvmini.ConnectionLost:
                if server is None or server.poll() is not None:
                    raise
                time.sleep(0.1)
        if db is None:
            sys.exit("mvbank: the server did not answer")
        if server_side and "ACCOUNTS.TRANSFER" not in [x.upper() for x in db.list_extensions()]:
            sys.exit("mvbank: --server-side needs ACCOUNTS.TRANSFER: custom-server, or mvmini-server --lua-dir extensions/lua")
        # a fresh start: the accounts, each with the same balance, and an empty ledger
        for f in ("ACCOUNTS", "LEDGER"):
            try:
                db.delete_file(f)
            except mvmini.MvError as e:
                if e.status != mvmini.MV_NO_FILE:
                    raise
            db.create_file(f)
        for k in range(1, n_accounts + 1):
            db.write("ACCOUNTS", account_id(k), FM.join([str(START_BALANCE), "0", "0"]))
        print("mvbank: %d accounts of %s, %d workers, %d s%s" % (
            n_accounts, money(START_BALANCE), workers, seconds,
            ", transfers on the server (ACCOUNTS.TRANSFER)" if server_side else ""))

        t0 = time.monotonic()
        ws = [Worker(k + 1, db, n_accounts, t0 + seconds, server_side) for k in range(workers)]
        for w in ws:
            w.start()
        aud = Auditor(db, n_accounts)
        aud.start()
        for w in ws:
            w.join()
        elapsed = time.monotonic() - t0
        aud.stop.set()
        aud.join()

        transfers = sum(w.transfers for w in ws)
        refused = sum(w.refused for w in ws)
        timeouts = sum(w.timeouts for w in ws)
        errors = sum(w.errors for w in ws)
        for w in ws:
            if w.problem:
                print("  worker %d: %s" % (w.n, w.problem))
        total = ins = outs = 0
        for k in range(1, n_accounts + 1):
            rec = db.read("ACCOUNTS", account_id(k))
            total += num(extract(rec, 1))
            ins += num(extract(rec, 2))
            outs += num(extract(rec, 3))
        ledger = db.count("LEDGER")
        db.close()
    finally:
        if server is not None:
            server.terminate()
            server.wait(10)
            server.stderr.close()

    expected = n_accounts * START_BALANCE
    print("  transfers      %d  (%d a second, %s)" % (transfers, transfers / elapsed,
          "each 1 round trip" if server_side else "each 2 locks + 3 writes + 1 next_id"))
    print("  refused        %d  (not enough money)" % refused)
    print("  lock timeouts  %d" % timeouts)
    print("  errors         %d" % errors)
    print("  auditor        %d passes, %d saw a transfer half done" % (aud.passes, aud.unbalanced))
    print("  total money    %s  (expected %s)" % (money(total), money(expected)))
    print("  ledger         %d records; transfers in %d, out %d" % (ledger, ins, outs))
    ok = total == expected and ledger == transfers == ins == outs and errors == 0
    print("mvbank: CONSISTENT" if ok else "mvbank: INCONSISTENT")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
