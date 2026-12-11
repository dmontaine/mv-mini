#!/usr/bin/env python3
"""bench -- times MV Mini's common operations from Python, through mvmini-server or on a folder, so one
version can be compared with the next (and Python with Pascal: bench, programs/bench.pas, does the same steps).

    bench.py [N] [WHERE]      defaults 20000 and $MVMINI_WHERE or 127.0.0.1:7171
                              (token from $MVMINI_TOKEN, TLS roots from $MVMINI_TLS_CA); a
                              folder (./bench-data) is opened in this program (libmvmini.so)

Each line is: the operation, how many, the time, and the operations per second.  The files
BENCH and BENCHS are emptied first; run it on an idle machine, a few times, and keep the best
of each line."""
import os
import sys
import time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402
from mvmini import FM, VM  # noqa: E402

failures = 0


def report(what, n, secs):
    rate = n / secs if secs > 0 else 0
    print("%-28s%9d%12s%12d /s" % (what[:28], n, "%d ms" % int(secs * 1000), int(rate)))


def need(fn, *args, what=""):
    global failures
    try:
        return fn(*args)
    except mvmini.MvError as e:
        failures += 1
        if failures <= 5:
            print("  ! %s: %d %s" % (what or fn.__name__, e.status, e.message))
        return None


def make_rec(i):
    return ("Name %d" % i + FM + "City%d" % (i % 50) + FM + "555-" + ("0000%d" % i)[-4:] + VM +
            "555-9%d" % (i % 1000) + FM + str(18000 + i % 3000) + FM + chr(65 + i % 26) * 60)


USAGE = "bench.py [N] [WHERE]"


def main():
    mvmini.check_args(USAGE, 2)
    n = mvmini.arg_int(USAGE, "N", sys.argv[1], 1, 1000000000) if len(sys.argv) > 1 else 20000
    try:
        db = mvmini.connect_env(sys.argv[2] if len(sys.argv) > 2 else None)
    except mvmini.MvError as e:
        sys.exit("connect: " + e.message)
    print("MV Mini python bench: N = %d, %s %s (MV Mini %s)" % (n, "server" if db.is_remote() else "folder", sys.argv[2] if len(sys.argv) > 2 else os.environ.get("MVMINI_WHERE", "127.0.0.1:7171"), mvmini.extract(db.stats(), 1)))
    for f in ("BENCH", "BENCHS"):
        try:
            db.delete_file(f)
        except mvmini.MvError:
            pass
        need(db.create_file, f)
    need(db.set_file_sync, "BENCH", mvmini.MV_SYNC_OFF)

    t = time.perf_counter()                       # writes without fsync: the engine's own cost
    for i in range(1, n + 1):
        need(db.write, "BENCH", str(i), make_rec(i))
    report("write (sync off)", n, time.perf_counter() - t)

    m = max(n // 20, 50)                          # writes with fsync: the disk's cost
    t = time.perf_counter()
    for i in range(1, m + 1):
        need(db.write, "BENCHS", str(i), make_rec(i))
    report("write (sync on)", m, time.perf_counter() - t)

    t = time.perf_counter()                       # transactions of 10 writes each
    for i in range(1, m // 10 + 1):
        need(db.begin_transaction)
        for j in range(1, 11):
            need(db.write, "BENCHS", "T%d.%d" % (i, j), make_rec(j))
        need(db.commit)
    report("commit of 10 (sync on)", m // 10, time.perf_counter() - t)

    t = time.perf_counter()                       # reads, in a scattered order
    for i in range(1, n + 1):
        need(db.read, "BENCH", str(1 + (i * 7919) % n))
    report("read", n, time.perf_counter() - t)

    m = n // 4                                    # rewrites under a lock
    t = time.perf_counter()
    for i in range(1, m + 1):
        rec = need(db.read_u, "BENCH", str(i)) or ""
        need(db.write, "BENCH", str(i), rec + FM + "x")
    report("ReadU + Write", m, time.perf_counter() - t)

    batch = 100                                   # many at once
    t = time.perf_counter()
    for i in range(1, n // batch + 1):
        need(db.read_many, "BENCH", [str((i - 1) * batch + j) for j in range(1, batch + 1)])
    report("ReadMany of 100", n // batch, time.perf_counter() - t)

    t = time.perf_counter()
    for _ in range(10):
        need(db.select_all, "BENCH")
    report("SelectAll (%d ids)" % n, 10, time.perf_counter() - t)

    t = time.perf_counter()
    pages = 0
    for _ in db.iter_ids("BENCH", 500):
        pass
    pages = (n + 499) // 500 + 1
    report("SelectPage of 500, all", pages, time.perf_counter() - t)

    t = time.perf_counter()                       # indexes: 50 values, and nearly unique
    need(db.create_index, "BENCH", 2)
    report("CreateIndex (50 values)", n, time.perf_counter() - t)
    t = time.perf_counter()
    need(db.create_index, "BENCH", 4, "N")
    report("CreateIndex (3000 values, N)", n, time.perf_counter() - t)

    m = 2000
    t = time.perf_counter()
    for i in range(1, m + 1):
        need(db.find, "BENCH", 4, str(18000 + (1 + (i - 1) % n) % 3000))  # a value record 1..n has
    report("Find, indexed", m, time.perf_counter() - t)
    t = time.perf_counter()
    for _ in range(200):
        need(db.find_range, "BENCH", 4, "18100", "18200")
    report("FindRange (100 keys)", 200, time.perf_counter() - t)

    m = n // 4                                    # writes that keep two indexes up to date
    t = time.perf_counter()
    for i in range(1, m + 1):
        need(db.write, "BENCH", str(i), make_rec(i + 7))
    report("write, 2 indexes", m, time.perf_counter() - t)

    m = 2000
    t = time.perf_counter()
    for _ in range(m):
        need(db.next_id, "BENCH")
    report("NextId", m, time.perf_counter() - t)

    info = need(db.file_info, "BENCH") or ""
    print("  BENCH before compact (FileInfo): " + " | ".join(mvmini.fields(info)))
    t = time.perf_counter()
    need(db.compact, "BENCH")
    report("Compact", 1, time.perf_counter() - t)
    info = need(db.file_info, "BENCH") or ""
    print("  BENCH after compact  (FileInfo): " + " | ".join(mvmini.fields(info)))
    db.close()
    if failures:
        print("%d calls failed" % failures)
        sys.exit(1)


if __name__ == "__main__":
    main()
