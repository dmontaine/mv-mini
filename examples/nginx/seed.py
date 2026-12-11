"""seed.py WHERE KIND -- the nginx examples' data, written through mvmini-server.

    MVMINI_TOKEN=... python3 seed.py 127.0.0.1:8121 library

KIND is one of
    library   BOOKS: TITLE, AUTHOR, YEAR, TAGS (multivalued), ADDED (a D4/ date); an index on AUTHOR
    contacts  CONTACTS: NAME, EMAIL, PHONES (multivalued), CITY, JOINED (D4/); an index on CITY
    accounts  ACCOUNTS (1 balance in cents MD2, 2 in, 3 out) and LEDGER, for ACCOUNTS.TRANSFER
              (extensions/lua/accounts.lua)
The token comes from MVMINI_TOKEN (none for a Unix socket without one).  Run it on a new database."""
import os
import sys

import mvmini


def fields(db, file, defs, index=()):
    db.create_file(file)
    for name, no, conv in defs:
        db.define_field(file, name, no, conv, conv)
    for no in index:
        db.create_index(file, no)


def library(db):
    fields(db, "BOOKS", [("TITLE", 1, ""), ("AUTHOR", 2, ""), ("YEAR", 3, ""), ("TAGS", 4, ""),
                         ("ADDED", 5, "D4/")], index=[2])
    books = [
        ("1", "The Left Hand of Darkness", "Ursula K. Le Guin", "1969", ["fiction", "sf"], "03/01/2024"),
        ("2", "A Wizard of Earthsea", "Ursula K. Le Guin", "1968", ["fiction", "fantasy"], "03/01/2024"),
        ("3", "The Mythical Man-Month", "Frederick P. Brooks", "1975", ["computing"], "06/15/2025"),
        ("4", "Pick: The Multivalue Database", "Dick Pick", "1973", ["computing", "databases"], "12/11/2026"),
        ("5", "Invisible Cities", "Italo Calvino", "1972", ["fiction"], "01/20/2026"),
    ]
    for id_, title, author, year, tags, added in books:
        db.write("BOOKS", id_, mvmini.join([title, author, year, mvmini.VM.join(tags),
                                             mvmini.iconv(added, "D4/")]))


def contacts(db):
    fields(db, "CONTACTS", [("NAME", 1, ""), ("EMAIL", 2, ""), ("PHONES", 3, ""), ("CITY", 4, ""),
                            ("JOINED", 5, "D4/")], index=[4])
    people = [
        ("C1", "Ann Lee", "ann@example.org", ["555-1111", "555-2222"], "Paris", "03/01/2024"),
        ("C2", "Bob Okafor", "bob@example.org", ["555-3333"], "Lagos", "07/04/2025"),
        ("C3", "Chen Wei", "chen@example.org", [], "Paris", "11/30/2025"),
        ("C4", "Dana Novak", "dana@example.org", ["555-4444"], "Prague", "12/11/2026"),
    ]
    for id_, name, email, phones, city, joined in people:
        db.write("CONTACTS", id_, mvmini.join([name, email, mvmini.VM.join(phones), city,
                                                mvmini.iconv(joined, "D4/")]))


def accounts(db):
    fields(db, "ACCOUNTS", [("BALANCE", 1, "MD2"), ("IN", 2, ""), ("OUT", 3, "")])
    fields(db, "LEDGER", [("FROM", 1, ""), ("TO", 2, ""), ("AMOUNT", 3, "MD2"), ("NOTE", 4, ""),
                          ("DATE", 5, "D4/"), ("TIME", 6, "MTS")])
    for id_, cents in (("A1", 100000), ("A2", 2500), ("A3", 0)):
        db.write("ACCOUNTS", id_, mvmini.join([str(cents), "0", "0"]))


def main():
    if len(sys.argv) != 3 or sys.argv[2] not in ("library", "contacts", "accounts"):
        sys.exit(__doc__)
    where, kind = sys.argv[1:]
    with mvmini.connect(where, token=os.environ.get("MVMINI_TOKEN", "")) as db:
        globals()[kind](db)


if __name__ == "__main__":
    main()
