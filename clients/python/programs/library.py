#!/usr/bin/env python3
"""library -- a small library catalog with loans, on MV Mini, in Python.

    library.py WHERE        HOST:PORT, tls:HOST:PORT or unix:/PATH
                            (token from $MVMINI_TOKEN, TLS roots from $MVMINI_TLS_CA), or a
                            folder, opened in this program (libmvmini.so)

The same program as the Pascal library (programs/library.pas), and the same data: run one of each against one
mvmini-server and they share the catalog and respect each other's locks.

It reads commands, one per line, from the keyboard or from a script piped into it:

    addbook TITLE | AUTHOR; AUTHOR ... | YEAR | ISBN | COPIES
    addmember NAME | EMAIL
    books                      members
    show BOOK-ID               member MEMBER-ID
    author NAME                isbn ISBN            (index lookups)
    lend BOOK-ID MEMBER-ID [DAYS]                   (default 14 days)
    return BOOK-ID MEMBER-ID
    overdue [MM/DD/YYYY]       (default today)
    help                       quit

FILES
  BOOKS    1 title  2 authors (mv)  3 year  4 ISBN  5 copies  6 borrowers (mv)
           7 due dates (mv, with 6)  8 authors in upper case (mv, indexed)
  MEMBERS  1 name  2 email  3 books on loan (mv)
"""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402
from mvmini import FM, VM, extract, replace, remove, locate, dcount, pad_text  # noqa: E402

db = None


def upper(s):
    return mvmini._ascii_upper(s)          # as the library's UCase: the index keys match the Pascal program's


def show_date(day):
    return mvmini.oconv(str(day), "D4/")


def word(s):
    """(the text before the first space, what follows it)"""
    s = s.strip(" ")
    w, _, rest = s.partition(" ")
    return w, rest.strip(" ")


def find(file, field, key):
    """The ids with key in field (an index lookup): [] when there are none."""
    try:
        return db.find(file, field, key)
    except mvmini.NotFound:
        return []


def problem(what, e):
    print("  ! %s: %s" % (what, e.message))


def setup():
    for f in ("BOOKS", "MEMBERS"):
        try:
            db.create_file(f)
        except mvmini.MvError:
            pass
    if not db.list_indexes("BOOKS"):
        db.create_index("BOOKS", 4)
        db.create_index("BOOKS", 8)
        db.create_index("MEMBERS", 2)
        db.define_field("BOOKS", "TITLE", 1, "", "", "Title")
        db.define_field("BOOKS", "AUTHORS", 2, "", "", "Authors, one value each")
        db.define_field("BOOKS", "YEAR", 3)
        db.define_field("BOOKS", "ISBN", 4)
        db.define_field("BOOKS", "COPIES", 5)
        db.define_field("BOOKS", "BORROWERS", 6, "", "", "Member ids, associated with DUE")
        db.define_field("BOOKS", "DUE", 7, "D4/", "D4/", "Due dates, associated with BORROWERS")
        db.define_field("BOOKS", "AUTHOR.KEYS", 8, "", "", "Authors in upper case, for the index")
        db.define_field("MEMBERS", "NAME", 1)
        db.define_field("MEMBERS", "EMAIL", 2)
        db.define_field("MEMBERS", "LOANS", 3, "", "", "Book ids on loan")


def num(s):
    try:
        return int(s.strip(" "))
    except ValueError:
        return 0


def available(book):
    return num(extract(book, 5)) - dcount(extract(book, 6), VM)


def print_book_line(id, book):
    shown = ", ".join(mvmini.fields(extract(book, 2), VM))
    print("  " + pad_text(id, 4) + pad_text(extract(book, 1), 34) + " " + pad_text(shown, 28) + " " +
          extract(book, 3) + "  %d/%s in" % (available(book), extract(book, 5)))

# ---------------------------------------------------------------- commands


def add_book(args):
    if "|" not in args:
        print("  usage: addbook TITLE | AUTHOR; AUTHOR | YEAR | ISBN | COPIES")
        return
    p = [x.strip(" ") for x in args.split("|")] + [""] * 5
    title, author_list, year, isbn = p[0], p[1], p[2], p[3]
    copies = max(num(p[4]), 1)
    if not title:
        print("  a book needs a title")
        return
    if isbn:
        ids = find("BOOKS", 4, isbn)
        if ids:
            print("  ISBN %s is book %s already" % (isbn, FM.join(ids)))
            return
    authors = keys = ""
    for a in author_list.split(";"):
        a = a.strip(" ")
        if a:
            authors = replace(authors, 1, -1, 0, a)
            keys = replace(keys, 1, -1, 0, upper(a))
    try:
        id = db.next_id("BOOKS")
        db.write("BOOKS", id, FM.join([title, authors, year, isbn, str(copies), "", "", keys]))
    except mvmini.MvError as e:
        problem("write", e)
        return
    print("  book %s added" % id)


def add_member(args):
    p = [x.strip(" ") for x in args.split("|")] + [""]
    name, email = p[0], p[1].lower()
    if not name or "@" not in email:
        print("  usage: addmember NAME | EMAIL")
        return
    ids = find("MEMBERS", 2, email)
    if ids:
        print("  %s is member %s already" % (email, FM.join(ids)))
        return
    try:
        id = db.next_id("MEMBERS")
        db.write("MEMBERS", id, name + FM + email)
    except mvmini.MvError as e:
        problem("write", e)
        return
    print("  member %s added" % id)


def list_books(ids):
    for id in ids:
        book = db.get("BOOKS", id)
        if book is not None:
            print_book_line(id, book)


def books():
    ids = db.select_all("BOOKS")
    if not ids:
        print("  no books yet")
    list_books(ids)


def members():
    ids = db.select_all("MEMBERS")
    if not ids:
        print("  no members yet")
    for id in ids:
        rec = db.get("MEMBERS", id)
        if rec is not None:
            print("  " + pad_text(id, 4) + pad_text(extract(rec, 1), 24) + " " + pad_text(extract(rec, 2), 26) +
                  " %d on loan" % dcount(extract(rec, 3), VM))


def show_book(id):
    try:
        book = db.read("BOOKS", id)
    except mvmini.MvError as e:
        problem("book " + id, e)
        return
    print_book_line(id, book)
    print("      ISBN " + extract(book, 4))
    for i in range(1, dcount(extract(book, 6), VM) + 1):
        mid = extract(book, 6, i)
        member = db.get("MEMBERS", mid) or ""
        due = mvmini.oconv(extract(book, 7, i), "D4/")          # the DUE field's conversion
        print("      lent to %s (%s), due %s" % (extract(member, 1), mid, due))


def show_member(id):
    try:
        rec = db.read("MEMBERS", id)
    except mvmini.MvError as e:
        problem("member " + id, e)
        return
    print("  %s <%s>" % (extract(rec, 1), extract(rec, 2)))
    for bid in mvmini.fields(extract(rec, 3), VM):
        print("      has book %s: %s" % (bid, extract(db.get("BOOKS", bid) or "", 1)))


def find_by(field, key, nothing):
    ids = find("BOOKS", field, key)
    if not ids:
        print(nothing)
    list_books(ids)


def lock_both(bid, mid):
    """Locks the book, then the member (always in that order: no deadlock).  On any failure
    both are unlocked again.  (book, member), or None."""
    try:
        book = db.read_u("BOOKS", bid, 3000)
    except mvmini.MvError as e:
        if e.status == mvmini.MV_NOT_FOUND:
            db.unlock("BOOKS", bid)
        problem("book " + bid, e)
        return None
    try:
        member = db.read_u("MEMBERS", mid, 3000)
    except mvmini.MvError as e:
        if e.status == mvmini.MV_NOT_FOUND:
            db.unlock("MEMBERS", mid)
        problem("member " + mid, e)
        db.unlock("BOOKS", bid)
        return None
    return book, member


def unlock_both(bid, mid):
    db.unlock("MEMBERS", mid)
    db.unlock("BOOKS", bid)


def lend(args):
    bid, rest = word(args)
    mid, rest = word(rest)
    days = num(rest) if rest else 14
    if not mid:
        print("  usage: lend BOOK-ID MEMBER-ID [DAYS]")
        return
    both = lock_both(bid, mid)
    if both is None:
        return
    book, member = both
    if available(book) < 1:
        print("  every copy of book %s is out" % bid)
        unlock_both(bid, mid)
        return
    if locate(bid, member, 3)[0]:
        print("  member %s has book %s already" % (mid, bid))
        unlock_both(bid, mid)
        return
    due = mvmini.today() + days
    book = replace(book, 6, -1, 0, mid)              # borrower and due date are appended
    book = replace(book, 7, -1, 0, str(due))         # together: value n goes with value n
    member = replace(member, 3, -1, 0, bid)
    try:
        db.write("BOOKS", bid, book)
    except mvmini.MvError as e:
        problem("write book", e)
        unlock_both(bid, mid)
        return
    try:
        db.write("MEMBERS", mid, member)
    except mvmini.MvError as e:
        problem("write member", e)
        return
    print("  book %s lent to member %s, due %s" % (bid, mid, show_date(due)))


def return_book(args):
    bid, rest = word(args)
    mid, rest = word(rest)
    if not mid:
        print("  usage: return BOOK-ID MEMBER-ID")
        return
    both = lock_both(bid, mid)
    if both is None:
        return
    book, member = both
    found, p = locate(mid, book, 6)
    if not found:
        print("  member %s does not have book %s" % (mid, bid))
        unlock_both(bid, mid)
        return
    due = num(extract(book, 7, p))
    book = remove(remove(book, 6, p), 7, p)          # the associated values go together
    found, q = locate(bid, member, 3)
    if found:
        member = remove(member, 3, q)
    try:
        db.write("BOOKS", bid, book)
    except mvmini.MvError as e:
        problem("write book", e)
        unlock_both(bid, mid)
        return
    try:
        db.write("MEMBERS", mid, member)
    except mvmini.MvError as e:
        problem("write member", e)
        return
    late = mvmini.today() - due
    print("  book %s returned%s" % (bid, ", %d day%s late" % (late, "" if late == 1 else "s") if late > 0 else ""))


def overdue(args):
    as_of = mvmini.today()
    if args.strip(" "):
        try:
            as_of = int(mvmini.iconv(args.strip(" "), "D4/"))
        except mvmini.MvError:
            print("  not a date: " + args)
            return
    found = 0
    for bid in db.select_all("BOOKS"):
        book = db.get("BOOKS", bid)
        if book is None:
            continue
        for v in range(1, dcount(extract(book, 6), VM) + 1):
            due = num(extract(book, 7, v))
            if due < as_of:
                who = extract(db.get("MEMBERS", extract(book, 6, v)) or "", 1)
                print("  %s %s due %s, %d days late" % (pad_text(extract(book, 1), 34), pad_text(who, 20),
                                                       show_date(due), as_of - due))
                found += 1
    if not found:
        print("  nothing overdue on " + show_date(as_of))


def help_():
    print("  addbook TITLE | AUTHOR; AUTHOR | YEAR | ISBN | COPIES     addmember NAME | EMAIL")
    print("  books    members    show BOOK-ID    member MEMBER-ID    author NAME    isbn ISBN")
    print("  lend BOOK-ID MEMBER-ID [DAYS]    return BOOK-ID MEMBER-ID    overdue [MM/DD/YYYY]    quit")

# ---------------------------------------------------------------- main


def main():
    global db
    usage = "library.py HOST:PORT | tls:HOST:PORT | unix:/PATH | FOLDER"
    mvmini.check_args(usage, 1)
    if len(sys.argv) < 2:
        mvmini.bad_args(usage)
    try:
        db = mvmini.connect_env(sys.argv[1])
    except mvmini.MvError as e:
        sys.exit("library: " + e.message)
    setup()
    piped = not sys.stdin.isatty()
    print("MV Mini library -- 'help' for the commands")
    commands = {
        "addbook": add_book, "addmember": add_member, "books": lambda a: books(),
        "members": lambda a: members(), "show": lambda a: show_book(word(a)[0]),
        "member": lambda a: show_member(word(a)[0]),
        "author": lambda a: find_by(8, upper(a.strip(" ")), "  nothing by " + a),
        "isbn": lambda a: find_by(4, a.strip(" "), "  no book has ISBN " + a),
        "lend": lend, "return": return_book, "overdue": overdue, "help": lambda a: help_(), "?": lambda a: help_(),
    }
    while True:
        print("library> ", end="", flush=True)
        ln = sys.stdin.readline()
        if not ln:
            print()
            break
        ln = ln.rstrip("\r\n")
        if piped:
            print(ln)                  # echo a script's lines, so its output reads like a session
        cmd, rest = word(ln)
        cmd = cmd.lower()
        if cmd == "":
            continue
        if cmd in ("quit", "exit"):
            break
        if cmd in commands:
            try:
                commands[cmd](rest)
            except mvmini.MvError as e:
                problem(cmd, e)
        else:
            print("  unknown command '%s' -- try help" % cmd)
    db.close()


if __name__ == "__main__":
    main()
