#!/usr/bin/env python3
"""hello -- the smallest MV Mini program in Python: open a database, write records, read them back.

    hello.py [WHERE]        default $MVMINI_WHERE or 127.0.0.1:7171; token from $MVMINI_TOKEN

WHERE is a server (HOST:PORT, tls:HOST:PORT or unix:/PATH) or a folder, opened in this program as
the Pascal hello (programs/hello.pas) does: ./data (that needs libmvmini.so; see the README)."""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402

mvmini.check_args("hello.py [WHERE]", 1)
try:
    db = mvmini.connect_env(sys.argv[1] if len(sys.argv) > 1 else None)
except mvmini.MvError as e:
    sys.exit("cannot connect: %s" % e.message)
try:
    db.create_file("GREETINGS")
except mvmini.MvError as e:            # MV_FILE_EXISTS after the first run: fine
    if e.status != mvmini.MV_FILE_EXISTS:
        raise

# a record: field 1 a language, field 2 its greetings (multivalued)
FM, VM = mvmini.FM, mvmini.VM
db.write("GREETINGS", "fr", "French" + FM + "Bonjour" + VM + "Salut" + VM + "Coucou")
db.write("GREETINGS", "ja", "Japanese" + FM + "こんにちは")
db.write("GREETINGS", "de", "German" + FM + "Grüß Gott" + VM + "Hallo")

for id in db.select_all("GREETINGS"):
    rec = db.read("GREETINGS", id)
    print(mvmini.extract(rec, 1) + ": " + ", ".join(mvmini.fields(mvmini.extract(rec, 2), VM)))
db.close()
