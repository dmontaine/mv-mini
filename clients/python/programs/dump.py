#!/usr/bin/env python3
"""dump -- prints every record of a file, field by field, marks shown as ] and \\.

    dump.py WHERE FILE       WHERE: HOST:PORT, tls:HOST:PORT or unix:/PATH
                             (token from $MVMINI_TOKEN, TLS roots from $MVMINI_TLS_CA), or a
                             folder, opened in this program (libmvmini.so)

With a dictionary, each field is labelled with its name and shown through its output
conversion."""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402

mvmini.check_args("dump.py WHERE FILE", 2)
if len(sys.argv) < 3:
    mvmini.bad_args("dump.py WHERE FILE")
file = sys.argv[2]
try:
    db = mvmini.connect_env(sys.argv[1])
    labels, convs = {}, {}
    for name, (f, oc, _, _) in db.get_dictionary(file).items():
        labels[f], convs[f] = name, oc
    ids = db.select_all(file)
    n = 0
    for page in range(0, len(ids), 100):          # a hundred records a round trip
        chunk = ids[page:page + 100]
        for id, rec in zip(chunk, db.read_many(file, chunk)):
            if rec is None:
                continue
            n += 1
            print("--- " + id)
            for f, v in enumerate(mvmini.fields(rec), 1):
                try:
                    shown = mvmini.oconv(v, convs.get(f, ""))
                except mvmini.MvError:
                    shown = v
                print("%3d %s %s" % (f, mvmini.pad_text(labels.get(f, ""), 12), mvmini.show_marks(shown)))
    print("%d record%s in %s" % (len(ids), "" if len(ids) == 1 else "s", file))
    db.close()
except mvmini.MvError as e:
    sys.exit(e.message)
