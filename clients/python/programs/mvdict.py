#!/usr/bin/env python3
"""mvdict -- looks after a file's dictionary: the field names, their numbers, conversions and
descriptions (mvdict, programs/mvdict.pas, in Python).

  mvdict.py WHERE FILE list                         the dictionary, one field a line
  mvdict.py WHERE FILE define NAME FIELD [OCONV [ICONV [DESCRIPTION]]]
  mvdict.py WHERE FILE remove NAME
  mvdict.py WHERE FILE rename OLD NEW
  mvdict.py WHERE FILE conv NAME OCONV [ICONV]      change a field's conversions
  mvdict.py WHERE FILE describe NAME TEXT
  mvdict.py WHERE FILE export                       tab-separated text, to standard output
  mvdict.py WHERE FILE import PATH [--replace]      define every field PATH lists
  mvdict.py WHERE FILE copy TOFILE [--replace]      give TOFILE this dictionary
  mvdict.py WHERE FILE clear                        remove every name (records untouched)
  mvdict.py WHERE FILE check                        every record against the conversions

  WHERE: HOST:PORT, tls:HOST:PORT or unix:/PATH (token from $MVMINI_TOKEN, TLS roots from
  $MVMINI_TLS_CA), or a folder, opened in this program (libmvmini.so).
  Exit status: 0 done, 1 failed (or check found problems), 2 usage."""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402

VERBS = "list|define|remove|rename|conv|describe|export|import|copy|clear|check"


USAGE = "mvdict.py WHERE FILE %s ...\n       (mvdict.py --help for more)" % VERBS
# how many arguments each verb takes after its name
MAX_EXTRA = {"list": 0, "export": 0, "clear": 0, "check": 0, "remove": 1, "rename": 2, "describe": 2,
             "import": 2, "copy": 2, "conv": 3, "define": 5}


def usage():
    mvmini.bad_args(USAGE)


def main():
    a = sys.argv[1:]
    if mvmini.help_asked(a):
        print(__doc__.split("\n\n", 1)[1])
        sys.exit(0)
    for w in a[:2]:
        if w.startswith("-"):
            mvmini.bad_args(USAGE, "unknown option " + w)
    if len(a) < 3 or a[2].lower() not in MAX_EXTRA:
        usage()
    where, file, verb = a[0], a[1], a[2].lower()
    if len(a) - 3 > MAX_EXTRA[verb]:
        w = a[3 + MAX_EXTRA[verb]]
        mvmini.bad_args(USAGE, "unknown option " + w if w.startswith("-") else "too many arguments")
    if verb in ("import", "copy"):
        if a[3:4] and a[3].startswith("-"):
            mvmini.bad_args(USAGE, "unknown option " + a[3])
        if a[4:5] and a[4] != "--replace":
            mvmini.bad_args(USAGE, ("unknown option " if a[4].startswith("-") else "unexpected argument ") + a[4])
    args = a[3:] + [""] * 5
    try:
        db = mvmini.connect_env(where)
    except mvmini.MvError as e:
        print("mvdict: " + e.message)
        sys.exit(1)
    try:
        if verb == "list":
            d = db.get_dictionary(file)
            if not d:
                print(file + " has no dictionary")
            else:
                w = "20,-5,8,8,40"
                print(mvmini.columns(["NAME", "FIELD", "OUTPUT", "INPUT", "DESCRIPTION"], w).rstrip())
                for name, (f, o, i, desc) in d.items():
                    print(mvmini.columns([name, str(f), o, i, desc], w).rstrip())
        elif verb == "define":
            if not args[1]:
                usage()
            db.define_field(file, args[0], int(args[1]) if args[1].isdigit() else 0, args[2], args[3], args[4])
            print("defined %s as field %s of %s" % (args[0], int(args[1]) if args[1].isdigit() else 0, file))
        elif verb == "remove":
            db.remove_field(file, args[0])
            print("removed " + args[0])
        elif verb == "rename":
            if not args[1]:
                usage()
            db.rename_field(file, args[0], args[1])
            print("renamed %s to %s" % (args[0], args[1]))
        elif verb == "conv":
            if not args[0]:
                usage()
            db.set_field_conversions(file, args[0], args[1], args[2])
            print("%s: output %s, input %s" % (args[0], args[1] or "(none)", args[2] or "(none)"))
        elif verb == "describe":
            db.set_field_description(file, args[0], args[1])
        elif verb == "export":
            print(db.export_dictionary(file), end="")
        elif verb == "import":
            try:
                with open(args[0], encoding="utf-8") as fh:
                    text = fh.read()
            except OSError as e:
                print("mvdict: %s: %s" % (args[0], e.strerror))
                sys.exit(1)
            db.import_dictionary(file, text, args[1] == "--replace")
            print("%s now names %d fields" % (file, len(db.list_fields(file))))
        elif verb == "copy":
            if not args[0]:
                usage()
            db.copy_dictionary(file, args[0], args[1] == "--replace")
            print("copied the dictionary of %s to %s" % (file, args[0]))
        elif verb == "clear":
            db.clear_dictionary(file)
            print("cleared the dictionary of " + file)
        elif verb == "check":
            records = bad = 0
            for id in db.iter_ids(file):
                rec = db.get(file, id)
                if rec is None:
                    continue
                records += 1
                for name, v, value in db.check_record(file, rec):
                    print("%s: %s value %d '%s' does not convert" % (id, name, v, value))
                    bad += 1
            print("%d records checked, %d problem(s)" % (records, bad))
            if bad:
                db.close()
                sys.exit(1)
        else:
            usage()
    except mvmini.MvError as e:
        print("mvdict: %s: %s" % (mvmini.status_text(e.status), e.message))
        db.close()
        sys.exit(1)
    db.close()


if __name__ == "__main__":
    main()
