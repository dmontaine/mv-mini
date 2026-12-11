#!/usr/bin/env python3
"""mvcsv -- moves data between CSV files and MV Mini files (mvcsv, programs/mvcsv.pas, in Python).

  mvcsv.py import WHERE FILE CSV [--key N] [--mv C] [--sv C] [--iconv]
      Loads a CSV file (RFC 4180; a UTF-8 BOM is skipped).  The first row names the columns.
        --key N     column N (from 1) is the record id; the others become fields 1, 2, ...
                    in order.  --key 0: ids are made with next_id.  Default 1.
        --mv C      a cell holding C is split into values (default ";")
        --sv C      a value holding C is split into subvalues (default: no split)
        --iconv     cells go through each field's input conversion (dates etc.)
      The file and a dictionary are made if missing.  Fields already defined keep their
      conversions.

  mvcsv.py export WHERE FILE [--json] [--raw] [--mv C] [--sv C]
      Writes FILE to standard output as CSV (or, with --json, one JSON object per line).
      Columns are the id, then the dictionary's names in field order (F1, F2 ... where there
      is no name).  Values go through the output conversions unless --raw.

  WHERE: HOST:PORT, tls:HOST:PORT or unix:/PATH (token from $MVMINI_TOKEN, TLS roots from
  $MVMINI_TLS_CA), or a folder, opened in this program (libmvmini.so)."""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402
from mvmini import FM, VM, SVM, extract, replace  # noqa: E402

USAGE = ("mvcsv.py import WHERE FILE CSV [--key N] [--mv C] [--sv C] [--iconv]\n"
         "       mvcsv.py export WHERE FILE [--json] [--raw] [--mv C] [--sv C]")


def fail(msg):
    print("mvcsv: " + msg)
    sys.exit(1)


def field_name(col, n):
    s = "".join(ch if ("0" <= ch <= "9" or "A" <= ch <= "Z" or "a" <= ch <= "z" or ch in "_.-") else "_"
                for ch in col.strip(" "))
    if not s:
        s = "F%d" % n
    if not ("A" <= mvmini._ascii_upper(s[0]) <= "Z"):
        s = "F" + s
    return mvmini._ascii_upper(s[:64])


def cell_to_field(cell, mv, sv):
    if cell == "":
        return ""
    vals = [v.strip(" ") for v in cell.split(mv)] if mv else [cell]
    if sv:
        vals = [SVM.join(x.strip(" ") for x in v.split(sv)) for v in vals]
    return VM.join(vals)


def field_to_cell(f, mv, sv):
    return f.replace(VM, mv or ";").replace(SVM, sv or "|")


def do_import(db, file, path, key, mv, sv, use_iconv):
    try:
        with open(path, encoding="utf-8", newline="") as fh:
            rows = mvmini.parse_csv(fh.read())
    except OSError as e:
        fail("cannot read %s: %s" % (path, (e.strerror or str(e)).lower()))
    except ValueError:
        fail(path + ": a quoted cell is never closed")
    if not rows:
        fail(path + " is empty")
    header = rows[0]
    ncol = len(header)
    if key < 0 or key > ncol:
        fail("--key %d: the file has %d columns" % (key, ncol))
    try:
        db.create_file(file)
    except mvmini.MvError as e:
        if e.status != mvmini.MV_FILE_EXISTS:
            fail(e.message)
    # the dictionary: column c -> field f; existing definitions are kept
    iconvs, f = {}, 0
    for c in range(1, ncol + 1):
        if c == key:
            continue
        f += 1
        name = field_name(header[c - 1], f)
        try:
            iconvs[f] = db.get_field(file, name)[2]
        except mvmini.NotFound:
            db.define_field(file, name, f, "", "", "from CSV column %d" % c)
    written = skipped = 0
    for r, row in enumerate(rows[1:], 2):
        row = row + [""] * (ncol - len(row))
        id = row[key - 1].strip(" ") if key > 0 else db.next_id(file)
        rec, f, bad = "", 0, False
        for c in range(1, ncol + 1):
            if c == key:
                continue
            f += 1
            fld = cell_to_field(row[c - 1], mv, sv)
            if use_iconv and iconvs.get(f):
                try:
                    fld = mvmini.iconv(fld, iconvs[f])
                except mvmini.MvError:
                    print("  row %d: column %d '%s' does not convert; row skipped" % (r, c, fld))
                    bad = True
                    break
            rec = replace(rec, f, 0, 0, fld)
        if bad:
            skipped += 1
            continue
        rec = rec.rstrip(FM)                     # trailing empty fields are not stored
        try:
            db.write(file, id, rec)
            written += 1
        except mvmini.MvError as e:
            print("  row %d (id '%s'): %s" % (r, id, e.message))
            skipped += 1
    print("mvcsv: %d record%s written to %s%s" % (written, "" if written == 1 else "s", file,
                                                  ", %d skipped" % skipped if skipped else ""))


def do_export(db, file, json, raw, mv, sv):
    labels, convs, max_f = {}, {}, 0
    for name, (f, oc, _, _) in sorted(db.get_dictionary(file).items()):
        if f not in labels:
            labels[f], convs[f] = name, oc
        max_f = max(max_f, f)
    try:
        ids = db.select_all(file)
    except mvmini.MvError as e:
        fail(e.message)
    recs = {}
    for i in range(0, len(ids), 200):            # 200 records a round trip
        chunk = ids[i:i + 200]
        for id, rec in zip(chunk, db.read_many(file, chunk)):
            if rec is not None:
                recs[id] = rec
                max_f = max(max_f, mvmini.dcount(rec, FM))
    for f in range(1, max_f + 1):
        labels.setdefault(f, "F%d" % f)
    if not json:
        print("ID" + "".join("," + mvmini.csv_cell(labels[f]) for f in range(1, max_f + 1)))
    for id in ids:
        if id not in recs:
            continue
        rec = recs[id]
        out = ['{"id":' + mvmini.json_string(id)] if json else [mvmini.csv_cell(id)]
        for f in range(1, max_f + 1):
            v = extract(rec, f)
            shown = v
            if not raw and convs.get(f):
                try:
                    shown = mvmini.oconv(v, convs[f])
                except mvmini.MvError:
                    shown = v
            if json:
                out.append(mvmini.json_string(labels[f]) + ":" + mvmini.json_field(shown))
            else:
                out.append(mvmini.csv_cell(field_to_cell(shown, mv, sv)))
        print(",".join(out) + ("}" if json else ""))


def main():
    a = sys.argv[1:]
    if mvmini.help_asked(a):
        mvmini.show_help(USAGE)
    if a and a[0].startswith("-"):
        mvmini.bad_args(USAGE, "unknown option " + a[0])
    if len(a) < 3 or a[0] not in ("import", "export"):
        mvmini.bad_args(USAGE)
    verb, where, file = a[0], a[1], a[2]
    for w in a[1:3] + (a[3:4] if verb == "import" else []):
        if w.startswith("-"):
            mvmini.bad_args(USAGE, "unknown option " + w)
    rest = a[3:]
    path = ""
    if verb == "import":
        if not rest:
            mvmini.bad_args(USAGE)
        path, rest = rest[0], rest[1:]
    key, mv, sv, json, raw, use_iconv = 1, ";", "", False, False, False
    i = 0
    while i < len(rest):
        o = rest[i]
        if o in ("--key", "--mv", "--sv"):
            i += 1
            if i >= len(rest):
                mvmini.bad_args(USAGE, o + " needs a value")
            if o == "--key":
                key = mvmini.arg_int(USAGE, o, rest[i], 0, 1000000000)
            elif o == "--mv":
                mv = rest[i]
            else:
                sv = rest[i]
        elif o == "--json" and verb == "export":
            json = True
        elif o == "--raw" and verb == "export":
            raw = True
        elif o == "--iconv" and verb == "import":
            use_iconv = True
        else:
            mvmini.bad_args(USAGE, "unknown option " + o)
        i += 1
    try:
        db = mvmini.connect_env(where)
    except mvmini.MvError as e:
        fail(e.message)
    if verb == "import":
        do_import(db, file, path, key, mv, sv, use_iconv)
    else:
        do_export(db, file, json, raw, mv, sv)
    db.close()


if __name__ == "__main__":
    main()
