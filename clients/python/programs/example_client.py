#!/usr/bin/env python3
"""example_client -- MV Mini used like PostgreSQL or MySQL, from Python: through mvmini-server.

    mvmini-server ./served-data &                   (prints where its token is)
    MVMINI_TOKEN=$(cat served-data/server.token) python3 example_client.py [WHERE]

WHERE defaults to $MVMINI_WHERE, then 127.0.0.1:7171."""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402

mvmini.check_args("example_client.py [WHERE]", 1)
try:
    db = mvmini.connect_env(sys.argv[1] if len(sys.argv) > 1 else None)
except mvmini.MvError as e:
    sys.exit("connect: " + e.message)

try:
    db.create_file("STOCK")
except mvmini.MvError:
    pass
try:
    # wait up to 2 seconds if another program has the record locked
    rec = db.get_u("STOCK", "WIDGET", wait_ms=2000) or ""
    qty = int(mvmini.extract(rec, 1) or 0) + 1
    db.write("STOCK", "WIDGET", mvmini.replace(rec, 1, 0, 0, str(qty)))
    print("widgets in stock: %d" % qty)
except mvmini.Locked as e:
    print("someone else is updating WIDGET: " + e.message)
except mvmini.MvError as e:
    print("error: " + e.message)
db.close()
