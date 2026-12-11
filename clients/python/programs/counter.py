#!/usr/bin/env python3
"""counter -- adds 1 to a shared counter N times, under a record lock.
Run several at once (in Python, Pascal or both): no increment is ever lost, because each one
locks the record first.

    counter.py [N] [WHERE]      defaults 100 and $MVMINI_WHERE or 127.0.0.1:7171

WHERE is a server or a folder (./data, opened in this program: one program at a time then)."""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402

USAGE = "counter.py [N] [WHERE]"
mvmini.check_args(USAGE, 2)
n = mvmini.arg_int(USAGE, "N", sys.argv[1], 0, 1000000000) if len(sys.argv) > 1 else 100
try:
    db = mvmini.connect_env(sys.argv[2] if len(sys.argv) > 2 else None)
except mvmini.MvError as e:
    sys.exit("connect: " + e.message)
try:
    db.create_file("COUNTERS")
except mvmini.MvError:
    pass
last = 0
for _ in range(n):
    try:
        rec = db.get_u("COUNTERS", "HITS", wait_ms=5000) or ""     # wait up to 5 s for the lock
        last = int(mvmini.extract(rec, 1) or 0) + 1
        db.write("COUNTERS", "HITS", str(last))                     # releases the lock
    except mvmini.MvError as e:
        sys.exit("counter: " + e.message)
print("added %d; the counter is now %d" % (n, last))
db.close()
