#!/usr/bin/env python3
"""contacts -- the contacts example (programs/contacts.pas), in Python: a dictionary, named fields with
conversions, an index on a multivalued field, and an update under a lock.

    contacts.py [WHERE]        default $MVMINI_WHERE or 127.0.0.1:7171; a folder is opened in
                               this program (libmvmini.so)"""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402
from mvmini import FM, VM  # noqa: E402

mvmini.check_args("contacts.py [WHERE]", 1)
try:
    db = mvmini.connect_env(sys.argv[1] if len(sys.argv) > 1 else None)
except mvmini.MvError as e:
    sys.exit("connect: " + e.message)


def quietly(fn, *args):
    """A call whose 'already there' answer is fine (the second run)."""
    try:
        fn(*args)
    except mvmini.MvError as e:
        if e.status not in (mvmini.MV_FILE_EXISTS, mvmini.MV_INDEX_EXISTS):
            raise


# a file, a dictionary (optional), an index on a multivalued field
quietly(db.create_file, "CONTACTS")
db.define_field("CONTACTS", "NAME", 1, "", "", "Full name")
db.define_field("CONTACTS", "CITY", 2, "MCU")
db.define_field("CONTACTS", "PHONES", 3, "", "", "Phone numbers, multivalued")
db.define_field("CONTACTS", "BORN", 4, "D4/", "D4/")
quietly(db.create_index, "CONTACTS", 3)

id = db.next_id("CONTACTS")
db.write("CONTACTS", id, "Zoë Müller" + FM + "Zürich" + FM + "555-0101" + VM + "555-0102")
db.write_named("CONTACTS", id, "BORN", "12/10/1815")

# read it back, by number and by name
rec = db.read("CONTACTS", id)
print("record %s: %s, phones: %d" % (id, mvmini.extract(rec, 1), mvmini.dcount(mvmini.extract(rec, 3), VM)))
print("born: %s  (stored as day %s)" % (db.read_named("CONTACTS", id, "BORN"), mvmini.extract(rec, 4)))

# find by any one of the values of a multivalued field
print("555-0102 belongs to: " + ", ".join(db.find("CONTACTS", 3, "555-0102")))

# update under a lock
rec = db.read_u("CONTACTS", id)
db.write("CONTACTS", id, mvmini.replace(rec, 3, -1, 0, "555-0103"))      # write releases the lock
db.close()
