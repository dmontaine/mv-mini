"""mvmini -- MV Mini from Python: a client for mvmini-server, or a database folder opened in
this process through the engine's library (libmvmini.so).

    import mvmini

    with mvmini.connect("127.0.0.1:7171", token="...") as db:
        db.create_file("CUSTOMERS")
        db.write("CUSTOMERS", "1", mvmini.join(["Ann Lee", "Paris", "2024-03-01"]))
        rec = db.read("CUSTOMERS", "1")
        print(mvmini.extract(rec, 2))          # Paris

WHERE is "HOST:PORT", "tls:HOST:PORT" or "unix:/PATH" -- as the MV Mini tools take it.  The
token is the server's (from --token-file, or FOLDER/server.token); a Unix socket needs none.

EMBEDDED: open_folder("./data") opens a database folder in this process, with no server, as a
Pascal program's TMvEmbeddedDb does.  It needs libmvmini.so (./build.sh makes bin/libmvmini.so),
found through $MVMINI_LIB, beside this file, the source tree's bin/, ~/.local/lib or the system's
library folders.  The Database it gives has the same calls and answers as a connected one;
open_session() gives another session on the folder, for another thread.  Everything else in
this module is pure standard library, and connect() never needs the library.

This module speaks the wire protocol of book appendix A, with nothing but the standard library
(socket, ssl, struct; ctypes for open_folder).  It is the MV Mini API (TMvDatabase in mvmini/mvmini.pas), in Python's manners:

  * methods are snake_case: Read is read, ReadU is read_u, SelectPage is select_page ...
  * a failure raises MvError (or one of its subclasses: NotFound, Locked, Changed, Denied,
    ConnectionLost); its .status is the MV_ status number and .message LastError's text.
    exists() and in_transaction() answer True or False instead.
  * records are str.  A record is a dynamic array: fields with FM between them, values with VM,
    subvalues with SVM.  fields(), join(), extract() and replace() take them apart and together.
  * lists of ids come back as Python lists (the Pascal API gives them FM between).
  * waits are in milliseconds, as in the other clients: read_u(file, id, wait_ms=5000).

One Database is one session on the server (or on the open folder), with its own locks and
transaction, and its requests are answered in order.  It may be shared by threads (a lock keeps their requests
apart), but a thread that needs locks of its own needs a Database of its own.

TLS: connect("tls:dbhost:7171", token, ca_file="server.crt") checks the server's certificate
against the system's trusted roots plus ca_file, and its name against the host (or server_name).
"""

import atexit
import os
import socket
import ssl
import struct
import threading
import weakref

__all__ = [
    "connect", "connect_env", "open_folder", "open_where", "is_folder_where", "library_path", "Database", "status_text", "status_name",
    "IM", "part", "dcount", "insert", "remove", "locate", "show_marks", "pad_text", "columns",
    "assoc_count", "assoc_append", "assoc_get", "assoc_set", "assoc_remove", "assoc_find",
    "is_valid_name", "oconv", "iconv", "is_valid_conversion", "today",
    "parse_csv", "csv_cell", "csv_line", "json_string", "json_field", "record_to_json", "MvError", "NotFound", "Locked", "Changed", "Denied", "ConnectionLost",
    "FM", "VM", "SVM", "TM", "fields", "join", "extract", "replace",
    "PROTOCOL", "MIN_PROTOCOL", "CLIENT_VERSION",
]

CLIENT_VERSION = "0.3.2"        # the MV Mini release this client follows
PROTOCOL = 2                    # the wire protocol it speaks
MIN_PROTOCOL = 1                # the oldest server protocol it works with
MAX_FRAME = 300 * 1024 * 1024   # the largest frame either side sends

# The marks of a dynamic array.
FM = "\x1d"     # field mark
VM = "\x1e"     # value mark
SVM = "\x1f"    # subvalue mark
TM = "\x1a"     # text mark

# ------------------------------------------------------------------ statuses (MvStatus)

_STATUS_NAMES = [
    "MV_OK", "MV_NOT_FOUND", "MV_LOCKED", "MV_NOT_LOCKED", "MV_NO_FILE", "MV_FILE_EXISTS",
    "MV_BAD_NAME", "MV_BAD_UTF8", "MV_NO_INDEX", "MV_INDEX_EXISTS", "MV_NOT_OPEN",
    "MV_ALREADY_OPEN", "MV_IN_USE", "MV_IO", "MV_CORRUPT", "MV_PROTOCOL", "MV_NETWORK",
    "MV_DENIED", "MV_BAD_ARGUMENT", "MV_BAD_CONVERSION", "MV_NO_EXTENSION",
    "MV_EXTENSION_FAILED", "MV_CHANGED", "MV_TOO_LARGE", "MV_FULL", "MV_NO_TRANSACTION",
    "MV_IN_TRANSACTION", "MV_REFUSED", "MV_VERSION",
]
for _n, _name in enumerate(_STATUS_NAMES):
    globals()[_name] = _n
    __all__.append(_name)
MV_USER = 1000                  # an extension's own statuses start here
MV_SYNC_DEFAULT, MV_SYNC_ON, MV_SYNC_OFF = 0, 1, 2
__all__ += ["MV_USER", "MV_SYNC_DEFAULT", "MV_SYNC_ON", "MV_SYNC_OFF"]

_STATUS_TEXT = {
    0: "ok", 1: "not found", 2: "locked by another session", 3: "not locked by this session",
    4: "no such file", 5: "file already exists", 6: "name not allowed", 7: "not valid UTF-8",
    8: "no index on that field", 9: "index already exists", 10: "database not open",
    11: "database already open", 12: "database in use by another program", 13: "input/output error",
    14: "data file damaged", 15: "protocol error", 16: "network error", 17: "access denied",
    18: "bad argument", 19: "bad conversion", 20: "no such extension command",
    21: "extension command failed", 22: "record changed since it was read", 23: "too large",
    24: "file full", 25: "no transaction", 26: "in a transaction", 27: "refused by a hook",
    28: "version mismatch",
}


def status_text(status):
    """StatusText: a status number in words."""
    if status in _STATUS_TEXT:
        return _STATUS_TEXT[status]
    if status >= MV_USER:
        return "extension status %d" % status
    return "unknown status %d" % status


def status_name(status):
    """The MV_ constant's name for a status number ("MV_NOT_FOUND"), or "" for an extension's."""
    return _STATUS_NAMES[status] if 0 <= status < len(_STATUS_NAMES) else ""


class MvError(Exception):
    """A command answered with a status other than MV_OK."""

    def __init__(self, status, message=""):
        self.status = status
        self.message = message or status_text(status)
        name = status_name(status)
        super().__init__("%s: %s" % (name, self.message) if name else self.message)


class NotFound(MvError):
    """MV_NOT_FOUND: no such record, field or index entry."""


class Locked(MvError):
    """MV_LOCKED: another session holds the lock, and the wait ran out."""


class Changed(MvError):
    """MV_CHANGED: write_if found the record changed since read_stamp."""


class Denied(MvError):
    """MV_DENIED: a wrong token, a user the socket does not admit, or an admin command."""


class ConnectionLost(MvError):
    """MV_NETWORK: the connection failed or was lost (reconnect() tries again)."""


_ERROR_CLASSES = {1: NotFound, 2: Locked, 22: Changed, 17: Denied, 16: ConnectionLost}


def _error(status, message):
    return _ERROR_CLASSES.get(status, MvError)(status, message)

# ------------------------------------------------------------------ command numbers (MvCommand)

(CMD_HELLO, CMD_CREATEFILE, CMD_DELETEFILE, CMD_LISTFILES, CMD_COMPACT, CMD_READ, CMD_READU,
 CMD_WRITE, CMD_WRITEU, CMD_DELETE, CMD_EXISTS, CMD_READV, CMD_WRITEV, CMD_SELECT, CMD_COUNT,
 CMD_NEXTID, CMD_LOCK, CMD_UNLOCK, CMD_UNLOCKALL, CMD_CREATEINDEX, CMD_DELETEINDEX,
 CMD_LISTINDEXES, CMD_FIND, CMD_DEFINEFIELD, CMD_REMOVEFIELD, CMD_GETFIELD, CMD_LISTFIELDS,
 CMD_CALL, CMD_LISTEXT, CMD_PING, CMD_READMANY, CMD_WRITEMANY, CMD_READSTAMP, CMD_WRITEIF,
 CMD_SELECTPAGE, CMD_FINDRANGE, CMD_FINDPREFIX, CMD_BEGIN, CMD_COMMIT, CMD_ROLLBACK, CMD_INTXN,
 CMD_LOCKSHARED, CMD_LOCKFILE, CMD_UNLOCKFILE, CMD_WATCH, CMD_UNWATCH, CMD_WAITCHANGE, CMD_STATS,
 CMD_SETFILESYNC, CMD_SETLIMITS, CMD_FILEINFO, CMD_NEXTSEQ, CMD_SETSEQ, CMD_GETDICT, CMD_BACKUP,
 CMD_SETAUDIT, CMD_GETAUDIT, CMD_FINDCOUNT) = range(1, 59)

# ------------------------------------------------------------------ dynamic arrays


IM = "\x1c"     # item mark (separates the cells of a parsed CSV row, the records of a list)


def _ascii_upper(s):
    """Upper case for ASCII letters only, as the server's library does on UTF-8 bytes: index keys made here
    match those made by a Pascal program."""
    return s.translate(_UPPER)


def _ascii_lower(s):
    return s.translate(_LOWER)


_UPPER = {c: c - 32 for c in range(97, 123)}
_LOWER = {c: c + 32 for c in range(65, 91)}


def fields(rec, mark=FM):
    """The parts of rec between marks, as a list: fields(rec) for fields, fields(f, VM) for values.
    An empty record has no fields."""
    return rec.split(mark) if rec else []


def join(parts, mark=FM):
    """The opposite of fields(): join(["Ann", "Paris"]) is "Ann" FM "Paris"."""
    return mark.join(str(p) for p in parts)


def part(s, mark, n):
    """Part n (from 1) of s split on mark; "" when there is no such part.  (as Part in mvmini/mvmini.pas)"""
    if n < 1:
        return ""
    p = s.split(mark)
    return p[n - 1] if n <= len(p) else ""


def dcount(text, mark):
    """How many parts text has when split on mark: 0 for "", otherwise the marks + 1."""
    return text.count(mark) + 1 if text else 0


def _replace_part(s, d, n, new):
    if n == -1:
        return new if s == "" else s + d + new
    if n < 1:
        return s
    p = s.split(d)
    if n <= len(p):
        p[n - 1] = new
        return d.join(p)
    return s + d * (n - len(p)) + new


def _insert_part(s, d, n, new):
    if n == -1:
        return _replace_part(s, d, -1, new)
    if n < 1:
        return s
    if s == "":
        return _replace_part(s, d, n, new)
    p = s.split(d)
    if n <= len(p):
        p.insert(n - 1, new)
        return d.join(p)
    return s + d * (n - len(p)) + new


def _remove_part(s, d, n):
    if n < 1:
        return s
    p = s.split(d)
    if n > len(p):
        return s
    del p[n - 1]
    return d.join(p)


def extract(rec, f, v=0, s=0):
    """Field f, its value v, its subvalue s (from 1; 0 is the whole).  A part past the end is ""."""
    if f < 1:
        return rec
    fld = part(rec, FM, f)
    if v < 1:
        return fld
    vl = part(fld, VM, v)
    if s < 1:
        return vl
    return part(vl, SVM, s)


def replace(rec, f, v, s, text):
    """rec with field f (value v, subvalue s; 0 for the whole) set to text.  Missing parts are
    added empty; -1 at the deepest level given appends a new one at the end."""
    if f == 0:
        return text
    if v == 0:
        return _replace_part(rec, FM, f, text)
    fld = part(rec, FM, f)
    if s == 0:
        nf = _replace_part(fld, VM, v, text)
    else:
        nf = _replace_part(fld, VM, v, _replace_part(part(fld, VM, v), SVM, s, text))
    return _replace_part(rec, FM, f, nf)


def insert(rec, f, v, s, text):
    """rec with text inserted before that part (-1, or past the end: appended)."""
    if f == 0:
        return rec
    if v == 0:
        return _insert_part(rec, FM, f, text)
    fld = part(rec, FM, f)
    if s == 0:
        nf = _insert_part(fld, VM, v, text)
    else:
        nf = _replace_part(fld, VM, v, _insert_part(part(fld, VM, v), SVM, s, text))
    return _replace_part(rec, FM, f, nf)


def remove(rec, f, v=0, s=0):
    """rec with that part and its mark taken out (DELETE)."""
    if f < 1:
        return rec
    if v < 1:
        return _remove_part(rec, FM, f)
    if f > len(rec.split(FM)):
        return rec
    fld = part(rec, FM, f)
    if s < 1:
        nf = _remove_part(fld, VM, v)
    else:
        if v > len(fld.split(VM)):
            return rec
        nf = _replace_part(fld, VM, v, _remove_part(part(fld, VM, v), SVM, s))
    return _replace_part(rec, FM, f, nf)


def locate(needle, rec, f=0, v=0):
    """(found, pos): needle among the fields (f = 0), the values of field f (v = 0), or the
    subvalues of value v of field f.  pos is its place, or where a new one would be appended."""
    if f < 1:
        area, d = rec, FM
    elif v < 1:
        area, d = part(rec, FM, f), VM
    else:
        area, d = extract(rec, f, v), SVM
    items = area.split(d) if area else []
    for i, it in enumerate(items):
        if it == needle:
            return True, i + 1
    return False, len(items) + 1


def show_marks(text):
    """text with its marks made visible: FM ^, VM ], SVM \\, TM {, IM _"""
    return text.translate({0x1d: "^", 0x1e: "]", 0x1f: "\\", 0x1a: "{", 0x1c: "_"})


def pad_text(text, cols):
    """text cut or padded with spaces to exactly cols characters, for columns."""
    if cols <= 0:
        return ""
    return text[:cols] + " " * (cols - len(text[:cols]))


def columns(cells, widths, gap=" "):
    """One line of a table: cells (FM between them, or a list) each padded or cut to its width.
    widths: commas between (or a list); a negative width aligns that column to the right."""
    if isinstance(cells, str):
        cells = cells.split(FM)
    if isinstance(widths, str):
        widths = [int(w) for w in widths.split(",")]
    out = []
    for i, w in enumerate(widths):
        c = cells[i] if i < len(cells) else ""
        if w < 0:
            c = pad_text(c, -w).rstrip(" ")
            out.append(" " * (-w - len(c)) + c)
        else:
            out.append(pad_text(c, w))
    return gap.join(out)


# associated fields: value n of each field in the group belongs together ("6,7" or [6, 7])

def _assoc_fields(field_list):
    if isinstance(field_list, str):
        return [int(x) for x in field_list.split(",")]
    return list(field_list)


def assoc_count(rec, field_list):
    """How many entries the group holds: the most values any of its fields has."""
    return max((dcount(extract(rec, f), VM) for f in _assoc_fields(field_list)), default=0)


def assoc_append(rec, field_list, values):
    """rec with an entry added at the end of every field of the group (values: a list)."""
    at = assoc_count(rec, field_list) + 1
    for i, f in enumerate(_assoc_fields(field_list)):
        rec = replace(rec, f, at, 0, values[i] if i < len(values) else "")
    return rec


def assoc_get(rec, field_list, n):
    """Entry n of the group, as a list of its values."""
    return [extract(rec, f, n) for f in _assoc_fields(field_list)]


def assoc_set(rec, field_list, n, values):
    for i, f in enumerate(_assoc_fields(field_list)):
        rec = replace(rec, f, n, 0, values[i] if i < len(values) else "")
    return rec


def assoc_remove(rec, field_list, n):
    for f in _assoc_fields(field_list):
        if n <= dcount(extract(rec, f), VM):
            rec = remove(rec, f, n)
    return rec


def assoc_find(rec, key_field, value):
    """The entry whose value in key_field is value: its position, or 0."""
    found, p = locate(value, rec, key_field, 0)
    return p if found else 0


def is_valid_name(name):
    """A file or field name: 1-64 characters, a letter, then letters, digits, _ . -"""
    if not 1 <= len(name) <= 64:
        return False
    for i, ch in enumerate(name):
        c = ord(ch)
        ok = 65 <= c <= 90 or 97 <= c <= 122
        if i > 0:
            ok = ok or 48 <= c <= 57 or c in (95, 46, 45)
        if not ok:
            return False
    return True

# ------------------------------------------------------------------ conversions
#
#   oconv(internal, code) -> what a person reads;  iconv(external, code) -> internal
#   Both raise MvError(MV_BAD_CONVERSION) when the code is unknown or a part cannot be converted.
#   The codes are the server's (book chapter 9 / OConv in mvmini/mvmini.pas says what each does): D D4/ D2/ D4- DISO (and E for
#   day first), MT MTS, MDn MDn, MDn,$ (MRn the same), MCU MCL MCT, Ln Rn, Gsdn, Tn Ts,n, MX.
#   A multivalued field is converted part by part, the marks kept; empty parts stay empty.

_MONTHS = "JANFEBMARAPRMAYJUNJULAUGSEPOCTNOVDEC"


def _days_from_civil(y, m, d):
    if m <= 2:
        y -= 1
    era = (y if y >= 0 else y - 399) // 400
    yoe = y - era * 400
    mm = m - 3 if m > 2 else m + 9
    doy = (153 * mm + 2) // 5 + d - 1
    doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def _civil_from_days(z):
    z += 719468
    era = (z if z >= 0 else z - 146096) // 146097
    doe = z - era * 146097
    yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    y = yoe + era * 400
    doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    mp = (5 * doy + 2) // 153
    d = doy - (153 * mp + 2) // 5 + 1
    m = mp + 3 if mp < 10 else mp - 9
    if m <= 2:
        y += 1
    return y, m, d


_EPOCH = _days_from_civil(1967, 12, 31)


def _digits(s):
    return s != "" and all("0" <= c <= "9" for c in s)


def _fits(s, n):
    """digits, and few enough for the server library's 32-bit numbers (n of them at most)"""
    return _digits(s) and len(s) <= n


def _integer(s):
    return _digits(s[1:]) if s.startswith("-") else _digits(s)


def _valid_date(y, m, d):
    if y < 1 or y > 9999 or m < 1 or m > 12 or d < 1:
        return False
    return _civil_from_days(_days_from_civil(y, m, d)) == (y, m, d)


def _year(s):
    y = int(s)
    if len(s) <= 2:
        y += 2000 if y < 68 else 1900
    return y


def _conv_one(s, code, outward):
    """One part converted, or None when it cannot be."""
    if s == "":
        return ""
    c = _ascii_upper(code)
    if c == "MCU":
        return _ascii_upper(s)
    if c == "MCL":
        return _ascii_lower(s)
    if c == "MCT":
        r, start = [], True
        for ch in _ascii_lower(s):
            r.append(chr(ord(ch) - 32) if start and "a" <= ch <= "z" else ch)
            start = ch in " -"
        return "".join(r)
    if c.startswith("MT"):
        secs = c == "MTS"
        if c != "MT" and not secs:
            return None
        if outward:
            if not _fits(s, 18):
                return None
            t = int(s) % 86400
            r = "%02d:%02d" % (t // 3600, (t % 3600) // 60)
            return r + (":%02d" % (t % 60) if secs else "")
        hh, mi, ss = part(s, ":", 1), part(s, ":", 2), part(s, ":", 3) or "0"
        if not (_fits(hh, 9) and _fits(mi, 9) and _fits(ss, 9)):
            return None
        if int(hh) > 23 or int(mi) > 59 or int(ss) > 59:
            return None
        return str(int(hh) * 3600 + int(mi) * 60 + int(ss))
    if c == "MX":
        if outward:
            return s.encode("utf-8").hex().upper()
        if len(s) % 2 or any(ch not in "0123456789ABCDEFabcdef" for ch in s):
            return None
        try:
            return bytes.fromhex(s).decode("utf-8")
        except UnicodeDecodeError:
            return None
    if c[:1] in ("L", "R") and _digits(c[1:]):
        if not _fits(c[1:], 4):                 # at most 9999 wide
            return None
        w = int(c[1:])
        if w < 1:
            return None
        if not outward:
            return s.strip(" ")
        cut = pad_text(s, w)
        if c[0] == "L":
            return cut
        t = cut.rstrip(" ")
        return " " * (w - len(t)) + t
    if c.startswith("G"):
        i = 1
        while i < len(code) and code[i].isdigit() and code[i] in "0123456789":
            i += 1
        if i >= len(code) or i - 1 > 9:
            return None
        skip = int(code[1:i] or 0)
        d, cnt = code[i], code[i + 1:]
        if not _fits(cnt, 9):
            return None
        if not outward:
            return s
        n, have = int(cnt), dcount(s, d)
        return d.join(part(s, d, k) for k in range(skip + 1, skip + n + 1) if k <= have)
    if c.startswith("T"):
        body = c[1:]
        a, b = part(body, ",", 1), part(body, ",", 2)
        first = 1
        if dcount(body, ",") == 2:
            if not (_fits(a, 9) and _fits(b, 9)):
                return None
            first, n = int(a), int(b)
        else:
            if not _fits(a, 9):
                return None
            n = int(a)
        if first < 1:
            return None
        if not outward:
            return s
        return s[first - 1:first - 1 + n]
    if c.startswith("MD") or c.startswith("MR"):
        rest = c[2:]
        dollar = "$" in rest
        if dollar:
            rest = rest.replace("$", "", 1)
        commas = rest.endswith(",")
        if commas:
            rest = rest[:-1]
        rest = rest or "0"
        if not _fits(rest, 1):                  # 0 to 9 places
            return None
        n = int(rest)
        if outward:
            if not _integer(s):
                return None
            neg = s.startswith("-")
            digits = (s[1:] if neg else s).lstrip("0") or "0"
            if len(digits) < n + 1:
                digits = "0" * (n + 1 - len(digits)) + digits
            ip, fp = digits[:len(digits) - n], digits[len(digits) - n:]
            if commas:
                g = ""
                while len(ip) > 3:
                    g = "," + ip[-3:] + g
                    ip = ip[:-3]
                ip += g
            return ("-" if neg else "") + ("$" if dollar else "") + ip + ("." + fp if n > 0 else "")
        t = s
        neg = t.startswith("-")
        if neg:
            t = t[1:]
        if t.startswith("$"):
            t = t[1:]
        if dcount(t, ".") > 2:
            return None
        ip2, fp2 = part(t, ".", 1), part(t, ".", 2)
        clean = ip2.replace(",", "") or "0"
        if not _digits(clean) or (fp2 and not _digits(fp2)):
            return None
        if len(clean) + n > 18:
            return None
        v = int(clean)
        for i in range(1, n + 1):
            v = v * 10 + (int(fp2[i - 1]) if i <= len(fp2) else 0)
        if len(fp2) > n and fp2[n] >= "5":
            v += 1
        return ("-" if neg and v != 0 else "") + str(v)
    if c.startswith("D"):
        sep, yd, euro, iso, plain = "/", 4, False, False, False
        if c == "D":
            plain = True
        elif c == "DISO":
            iso = True
        else:
            body = c[1:]
            if body.endswith("E"):
                euro, body = True, body[:-1]
            if len(body) != 2 or body[0] not in "24" or body[1] not in "/-.":
                return None
            yd, sep = int(body[0]), body[1]
        if outward:
            # a day number: at most 9 digits, and a year from 1 to 9999
            if not _integer(s) or len(s) > (10 if s.startswith("-") else 9):
                return None
            y, m, d = _civil_from_days(int(s) + _EPOCH)
            if y < 1 or y > 9999:
                return None
            ys = "%02d" % (y % 100) if yd == 2 else ("000" + str(y))[-4:]
            if plain:
                return "%02d %s %s" % (d, _MONTHS[(m - 1) * 3:m * 3], ys)
            if iso:
                return "%s-%02d-%02d" % (ys, m, d)
            if euro:
                return "%02d%s%02d%s%s" % (d, sep, m, sep, ys)
            return "%02d%s%02d%s%s" % (m, sep, d, sep, ys)
        t = _ascii_upper(s.strip(" "))
        if len(t) == 10 and t[4] == "-" and t[7] == "-":
            if not _digits(t[:4] + t[5:7] + t[8:]):
                return None
            y, m, d = int(t[:4]), int(t[5:7]), int(t[8:])
        elif dcount(t, " ") == 3:
            mon = part(t, " ", 2)
            mp = _MONTHS.find(mon)
            if len(mon) != 3 or mp < 0 or mp % 3:
                return None
            if not (_fits(part(t, " ", 1), 2) and _fits(part(t, " ", 3), 4)):
                return None
            d, m, y = int(part(t, " ", 1)), mp // 3 + 1, _year(part(t, " ", 3))
        else:
            u = t.replace("-", "/").replace(".", "/")
            if dcount(u, "/") != 3:
                return None
            a, b, cc = part(u, "/", 1), part(u, "/", 2), part(u, "/", 3)
            if not (_fits(a, 2) and _fits(b, 2) and _fits(cc, 4)):
                return None
            d, m = (int(a), int(b)) if euro else (int(b), int(a))
            y = _year(cc)
        if not _valid_date(y, m, d):
            return None
        return str(_days_from_civil(y, m, d) - _EPOCH)
    return None


_MARK_CHARS = "\x1a\x1c\x1d\x1e\x1f"


def _conv_all(s, code, outward):
    if not code:
        return s
    out, piece = [], []
    for ch in s + "\0":
        if ch in _MARK_CHARS or ch == "\0":
            r = _conv_one("".join(piece), code, outward)
            if r is None:
                raise MvError(MV_BAD_CONVERSION, "%r does not convert with %s" % ("".join(piece), code))
            out.append(r)
            if ch != "\0":
                out.append(ch)
            piece = []
        else:
            piece.append(ch)
    return "".join(out)


def oconv(internal, code):
    """internal -> what a person reads.  ("" code: unchanged)"""
    return _conv_all(str(internal), code, True)


def iconv(external, code):
    """What a person typed -> internal."""
    return _conv_all(str(external), code, False)


def is_valid_conversion(code):
    """True when code is a conversion MV Mini knows ("" included)."""
    if not code:
        return True
    c = _ascii_upper(code)
    probe = "2000-01-01" if c.startswith("D") else "00:00" if c.startswith("MT") else "30" if c == "MX" else "0"
    return _conv_one("0", code, True) is not None and _conv_one(probe, code, False) is not None


def today():
    """Today as an internal date (days since 31 Dec 1967)."""
    import datetime
    t = datetime.date.today()
    return _days_from_civil(t.year, t.month, t.day) - _EPOCH

# ------------------------------------------------------------------ CSV and JSON


def parse_csv(text):
    """CSV text (RFC 4180: quotes, "" inside them, commas and line breaks inside them, CRLF or
    LF, a UTF-8 BOM skipped) as a list of rows, each a list of cells.  ValueError on a quote
    that is never closed."""
    rows, row, cell = [], [], []
    in_q = any_ = False
    i, n = (1 if text.startswith("﻿") else 0), len(text)
    while i < n:
        c = text[i]
        if in_q:
            if c == '"':
                if i + 1 < n and text[i + 1] == '"':
                    cell.append('"')
                    i += 1
                else:
                    in_q = False
            else:
                cell.append(c)
        elif c == '"':
            in_q = any_ = True
        elif c == ",":
            row.append("".join(cell))
            cell, any_ = [], True
        elif c == "\r":
            pass
        elif c == "\n":
            if any_ or cell:
                rows.append(row + ["".join(cell)])
            row, cell, any_ = [], [], False
        else:
            cell.append(c)
            any_ = True
        i += 1
    if in_q:
        raise ValueError("a quoted cell is never closed")
    if any_ or cell:
        rows.append(row + ["".join(cell)])
    return rows


def csv_cell(s):
    """s as one CSV cell: quoted when it holds a comma, a quote or a line break."""
    if not any(c in s for c in ',"\n\r'):
        return s
    return '"' + s.replace('"', '""') + '"'


def csv_line(cells):
    """One CSV line from cells (a list, or FM between them)."""
    if isinstance(cells, str):
        cells = fields(cells)
    return ",".join(csv_cell(c) for c in cells)


def json_string(s):
    """s as a JSON string, the way JsonString in mvmini/mvmini.pas writes it."""
    out = ['"']
    for ch in s:
        c = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif c < 32:
            out.append("\\u00%02x" % c)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def json_field(f):
    """A field as JSON: a string, an array of values, or arrays of subvalues inside it."""
    if VM not in f and SVM not in f:
        return json_string(f)
    vals = []
    for vl in f.split(VM):
        if SVM in vl:
            vals.append("[" + ",".join(json_string(x) for x in vl.split(SVM)) + "]")
        else:
            vals.append(json_string(vl))
    return "[" + ",".join(vals) + "]"


def record_to_json(id, rec, names=None):
    """A record as a JSON object: "_id", then each non-empty field by its name (names: a list,
    or FM between them; a missing name is the field's number)."""
    if isinstance(names, str):
        names = fields(names)
    names = names or []
    out = ['{"_id":' + json_string(id)]
    for f, v in enumerate(fields(rec), 1):
        if v == "":
            continue
        nm = names[f - 1] if f <= len(names) and names[f - 1] else str(f)
        out.append(json_string(nm) + ":" + json_field(v))
    return ",".join(out) + "}"

# ------------------------------------------------------------------ frames


def _pack_list(items):
    """len(4) bytes, len(4) bytes ... -- one part holding many (ReadMany, WriteMany)."""
    out = bytearray()
    for it in items:
        b = it if isinstance(it, bytes) else str(it).encode("utf-8")
        out += struct.pack("<i", len(b))
        out += b
    return bytes(out)


def _unpack_list(b):
    items, p = [], 0
    while p < len(b):
        if p + 4 > len(b):
            raise MvError(MV_PROTOCOL, "a packed list is cut short")
        (n,) = struct.unpack_from("<i", b, p)
        p += 4
        if n < 0 or p + n > len(b):
            raise MvError(MV_PROTOCOL, "a packed list is cut short")
        items.append(b[p:p + n])
        p += n
    return items


def _encode_frame(parts):
    body = bytearray(struct.pack("<i", len(parts)))
    for p in parts:
        body += struct.pack("<i", len(p))
        body += p
    return struct.pack("<i", len(body)) + bytes(body)


def _arg(a):
    if isinstance(a, bytes):
        return a
    if isinstance(a, bool):
        return b"1" if a else b"0"
    return str(a).encode("utf-8")


def _text(b):
    return b.decode("utf-8", errors="replace")


def _ids(b):
    """An FM-separated id list as a Python list."""
    return fields(_text(b))

# ------------------------------------------------------------------ connecting


def connect(where, token="", ca_file=None, server_name=None, timeout=5.0):
    """A connected Database.  where: "HOST:PORT", "tls:HOST:PORT" or "unix:/PATH"; an IPv6 host
    in brackets ("[::1]:7171").  ca_file and server_name are for TLS (see Database.use_tls)."""
    db = Database()
    if where.lower().startswith("tls:"):
        db.use_tls(ca_file, server_name)
    db.connect_to(where, token, timeout=timeout, _keep_tls=True)
    return db


def is_folder_where(where):
    """True when WHERE names a database folder rather than a server, by the rule every MV Mini
    program uses: "unix:PATH" is a server's socket; one with a ':' and no '/' is a server
    (HOST:PORT, tls:HOST:PORT, [::1]:7171); the rest are folders (./data, /srv/mv, data).  A folder
    whose name holds a ':' is written with a '/' (./a:b)."""
    if where.lower().startswith("unix:"):
        return False
    if _WINDOWS:                                # a \ or a drive (C:\data, C:data) is a folder too
        if "\\" in where:
            return True
        if len(where) >= 2 and where[0].isalpha() and where[0].isascii() and where[1] == ":" and \
                (len(where) == 2 or not where[2].isdigit()):
            return True
    return ":" not in where or "/" in where


def open_where(where, token="", ca_file=None, timeout=5.0, sync_writes=True):
    """A folder (is_folder_where) through open_folder, else a server through connect: one
    argument for either, as the MV Mini programs take it."""
    if is_folder_where(where):
        return open_folder(where, sync_writes)
    return connect(where, token, ca_file, timeout=timeout)


def saved_token(where):
    """On Windows, the token saved for the server at where in %APPDATA%\\MV Mini\\tokens (by a
    server started on this computer, or by mvtoken.exe); "" when there is none, and on Linux."""
    if os.name != "nt" or not os.environ.get("APPDATA"):
        return ""

    def key(w):
        w = w.strip().lower()
        tls, w = (w[:4], w[4:]) if w.startswith("tls:") else ("", w)
        host, colon, port = w.rpartition(":")
        if host in ("localhost", "[::1]", "::1"):
            host = "127.0.0.1"
        return tls + host + colon + port

    try:
        with open(os.path.join(os.environ["APPDATA"], "MV Mini", "tokens"), encoding="utf-8") as f:
            for line in f:
                at, _, token = line.strip().partition(" ")
                if token and not at.startswith("#") and key(at) == key(where):
                    return token.strip()
    except (OSError, UnicodeError):
        pass
    return ""


def connect_env(where=None, timeout=5.0):
    """open_where, the way the MV Mini tools do: where from the argument, else $MVMINI_WHERE, else
    127.0.0.1:7171; the token from $MVMINI_TOKEN (on Windows, else saved_token); TLS roots from
    $MVMINI_TLS_CA.  A folder is
    opened in this process (open_folder), which needs libmvmini.so."""
    where = where or os.environ.get("MVMINI_WHERE") or "127.0.0.1:7171"
    return open_where(where, os.environ.get("MVMINI_TOKEN") or saved_token(where), os.environ.get("MVMINI_TLS_CA") or None,
                      timeout=timeout)


# ---------------------------------------------------------------- embedded: libmvmini.so
#
# The engine's C face (libmvmini/libmvmini.h in the source tree): mv_open gives a handle (a session),
# mv_exec runs one command -- its number and arguments, as on the wire -- and answers the status,
# the message and the results, all of them bytes with lengths.  A reply is one block of the
# library's, given back with mv_free.  ctypes lets go of the GIL during each call, so threads,
# each with a session of its own, run their commands at the same time.

ctypes = None                               # imported by the first open_folder: connect never needs it
_Reply = None                               # struct mv_reply, made then too
_lib = None
_lib_path = None
_lib_lock = threading.Lock()
_WINDOWS = os.name == "nt"
_LIB_NAME = "libmvmini.dll" if _WINDOWS else "libmvmini.so"
_NO_UNIX = "unix: sockets are not available on Windows: connect over TCP (127.0.0.1:PORT) with a token"
_open_local = weakref.WeakSet()             # Databases open on a folder: closed at exit


def _lib_candidates():
    """Where open_folder looks for libmvmini.so, in order (the system's folders come after)."""
    here = os.path.dirname(os.path.abspath(__file__))
    if _WINDOWS:                                # libmvmini.dll: beside it, or the source tree's bin
        return [os.path.join(here, _LIB_NAME),
                os.path.normpath(os.path.join(here, "..", "..", "bin", _LIB_NAME))]
    return [os.path.join(here, "libmvmini.so"),                                        # installed beside it
            os.path.normpath(os.path.join(here, "..", "..", "bin", "libmvmini.so")),    # the source tree
            os.path.join(os.path.expanduser("~"), ".local", "lib", "libmvmini.so"),
            "/usr/local/lib/libmvmini.so"]


def library_path():
    """The libmvmini.so open_folder uses, or None when there is none: $MVMINI_LIB (the file, or
    a folder holding it) when set, else the first of _lib_candidates() there is, else the one
    the system's loader finds (ctypes.util.find_library)."""
    if _lib_path is not None:
        return _lib_path
    env = os.environ.get("MVMINI_LIB")
    if env:
        c = os.path.join(env, _LIB_NAME) if os.path.isdir(env) else env
        return c if os.path.isfile(c) else None
    for c in _lib_candidates():
        if os.path.isfile(c):
            return c
    import ctypes.util as cu
    return cu.find_library("mvmini")


def _library():
    global _lib, _lib_path
    if _lib is not None:
        return _lib
    with _lib_lock:
        if _lib is not None:
            return _lib
        global ctypes, _Reply
        import ctypes as _ct
        ctypes = _ct

        class _Reply(ctypes.Structure):
            _fields_ = [("status", ctypes.c_int32), ("count", ctypes.c_int32),
                        ("message", ctypes.c_void_p), ("message_len", ctypes.c_size_t),
                        ("results", ctypes.POINTER(ctypes.c_void_p)),
                        ("lengths", ctypes.POINTER(ctypes.c_size_t))]
        path = library_path()
        if path is None:
            env = os.environ.get("MVMINI_LIB")
            raise MvError(MV_NOT_OPEN, "open_folder needs " + _LIB_NAME + " (the MV Mini engine as a library) and "
                          + ("$MVMINI_LIB names none: %s" % env if env else
                             "found none in %s or the system's library folders" % ", ".join(_lib_candidates()))
                          + (".  Build it with .\\build.ps1 (bin\\libmvmini.dll)" if _WINDOWS else
                             ".  Build it with ./build.sh (bin/libmvmini.so)")
                          + ", or connect to mvmini-server instead")
        try:
            lib = ctypes.CDLL(path)
        except OSError as e:
            raise MvError(MV_NOT_OPEN, "libmvmini.so: %s" % e)
        vp, cp, i = ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int
        lib.mv_version.restype, lib.mv_version.argtypes = cp, []
        lib.mv_protocol.restype, lib.mv_protocol.argtypes = i, []
        lib.mv_status_text.restype, lib.mv_status_text.argtypes = cp, [i]
        lib.mv_free.restype, lib.mv_free.argtypes = None, [vp]
        lib.mv_open.restype, lib.mv_open.argtypes = i, [cp, i, ctypes.POINTER(vp), ctypes.POINTER(vp)]
        lib.mv_open_session.restype, lib.mv_open_session.argtypes = i, [vp, ctypes.POINTER(vp), ctypes.POINTER(vp)]
        lib.mv_exec.restype = i
        lib.mv_exec.argtypes = [vp, i, ctypes.POINTER(cp), ctypes.POINTER(ctypes.c_size_t),
                                ctypes.POINTER(ctypes.POINTER(_Reply))]
        lib.mv_close.restype, lib.mv_close.argtypes = i, [vp]
        _lib_path, _lib = path, lib
        return lib


def _take_message(lib, msg):
    """A message the library handed back, as str; given back to it."""
    if not msg.value:
        return ""
    try:
        return _text(ctypes.string_at(msg.value))
    finally:
        lib.mv_free(msg.value)


class _Local:
    """A session of the engine in this process: what a socket is to a connected Database."""

    def __init__(self, lib, handle):
        self.lib = lib
        self.handle = handle

    def call(self, parts):
        n = len(parts)
        argv = (ctypes.c_char_p * n)(*parts)
        lens = (ctypes.c_size_t * n)(*[len(p) for p in parts])
        reply = ctypes.POINTER(_Reply)()
        st = self.lib.mv_exec(self.handle, n, argv, lens, ctypes.byref(reply))
        if not reply:
            raise MvError(st, "libmvmini.so: no memory for the reply")
        try:
            r = reply.contents
            msg = _text(ctypes.string_at(r.message, r.message_len)) if r.message_len else ""
            res = [ctypes.string_at(r.results[k], r.lengths[k]) for k in range(r.count)]
            return r.status, msg, res
        finally:
            self.lib.mv_free(reply)

    def open_session(self):
        lib = self.lib
        h, msg = ctypes.c_void_p(), ctypes.c_void_p()
        st = lib.mv_open_session(self.handle, ctypes.byref(h), ctypes.byref(msg))
        m = _take_message(lib, msg)
        if st != MV_OK:
            raise _error(st, m)
        return _Local(lib, h.value)

    def close(self):
        h, self.handle = self.handle, None
        if h:
            self.lib.mv_close(h)


def _local_database(local):
    db = Database()
    db._local = local
    db.server_version = _text(local.lib.mv_version())
    db.server_protocol = local.lib.mv_protocol()
    _open_local.add(db)
    return db


def open_folder(path, sync_writes=True):
    """A Database on the folder at path, opened in this process (embedded): no server.  The folder
    is made if it is missing.  This program owns it until the last session closes: another
    program, or a server, gets MV_IN_USE, as this one does for a folder a server is serving.
    sync_writes=False: writes are not flushed to the disk one by one (faster; a power cut may
    lose the last ones).  Needs libmvmini.so (see library_path)."""
    lib = _library()
    h, msg = ctypes.c_void_p(), ctypes.c_void_p()
    st = lib.mv_open(os.fsencode(path), 1 if sync_writes else 0, ctypes.byref(h), ctypes.byref(msg))
    m = _take_message(lib, msg)
    if st != MV_OK:
        raise _error(st, m)
    return _local_database(_Local(lib, h.value))


@atexit.register
def _close_folders():
    """Sessions still open at exit are closed, the last of each folder closing it (its deferred
    flushes are done)."""
    for db in list(_open_local):
        try:
            db.close()
        except Exception:
            pass


# ---------------------------------------------------------------- command lines of the programs

def help_asked(argv=None):
    """-h or --help among the arguments."""
    import sys
    return any(a in ("-h", "--help") for a in (sys.argv[1:] if argv is None else argv))


def show_help(usage):
    """The usage on standard output, exit 0."""
    print("usage: " + usage)
    raise SystemExit(0)


def bad_args(usage, msg=""):
    """'PROG: msg' (when there is one) and the usage on standard error, exit 2.  The first word of
    the usage is the program's name."""
    import sys
    if msg:
        print(usage.split(" ", 1)[0] + ": " + msg, file=sys.stderr)
    print("usage: " + usage, file=sys.stderr)
    raise SystemExit(2)


def check_args(usage, max_args):
    """The checks every example program makes of its arguments: -h or --help prints the usage and
    exits 0; another word starting with '-' is an unknown option, and more than max_args
    arguments is too many: both print the usage on standard error and exit 2."""
    import sys
    a = sys.argv[1:]
    if help_asked(a):
        show_help(usage)
    for w in a:
        if w.startswith("-"):
            bad_args(usage, "unknown option " + w)
    if len(a) > max_args:
        bad_args(usage, "too many arguments")


def arg_int(usage, what, text, lo, hi):
    """text as a whole number from lo to hi, else bad_args (what names it in the message)."""
    if not (text.isascii() and text.isdigit() and len(text) <= 10):
        bad_args(usage, "%s must be a whole number, not %s" % (what, text))
    n = int(text)
    if not lo <= n <= hi:
        bad_args(usage, "%s must be a whole number from %d to %d, not %s" % (what, lo, hi, text))
    return n


class Database:
    """One session on an mvmini-server.  See the module's description."""

    def __init__(self):
        self._sock = None
        self._lock = threading.Lock()
        self._tls = None                # an ssl.SSLContext once use_tls was called
        self._tls_name = None
        self._args = None               # what connect was given, for reconnect
        self._local = None              # a _Local when open on a folder in this process (open_folder)
        self.server_version = ""
        self.server_protocol = 0

    # -------------------------------------------------------------- opening and closing

    def use_tls(self, ca_file=None, server_name=None):
        """Before connect: TCP connections use TLS.  The server's certificate must chain to one of
        the system's trusted roots or to one in ca_file (PEM; a self-signed certificate can be its
        own), and name server_name, or the host connected to when that is None."""
        if self._sock is not None or self._local is not None:
            raise MvError(MV_ALREADY_OPEN, "use_tls comes before connect")
        ctx = ssl.create_default_context()
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        if ca_file:
            try:
                ctx.load_verify_locations(cafile=ca_file)
            except (OSError, ssl.SSLError) as e:
                raise MvError(MV_BAD_ARGUMENT, "TLS: %s: %s" % (ca_file, e))
        self._tls = ctx
        self._tls_name = server_name

    def connect(self, host, port=7171, token="", timeout=5.0):
        """Connect to mvmini-server at host and port, or to "unix:/PATH" (port ignored)."""
        if self._sock is not None or self._local is not None:
            raise MvError(MV_ALREADY_OPEN, "")
        self._args = (host, port, token, timeout)
        try:
            if host.lower().startswith("unix:") and _WINDOWS:
                raise MvError(MV_NETWORK, _NO_UNIX)
            if host.lower().startswith("unix:"):
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.settimeout(timeout)
                s.connect(host[5:])
            else:
                if not 1 <= int(port) <= 65535:
                    raise MvError(MV_BAD_ARGUMENT, "bad port %s" % port)
                s = socket.create_connection((host, int(port)), timeout=timeout)
                s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                s.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
                for opt, val in (("TCP_KEEPIDLE", 60), ("TCP_KEEPINTVL", 10), ("TCP_KEEPCNT", 3)):
                    if hasattr(socket, opt):   # a server whose machine went away is noticed in ~90 s
                        s.setsockopt(socket.IPPROTO_TCP, getattr(socket, opt), val)
                if self._tls is not None:
                    try:
                        s = self._tls.wrap_socket(s, server_hostname=self._tls_name or host)
                    except (ssl.SSLError, ssl.CertificateError) as e:
                        s.close()
                        raise ConnectionLost(MV_NETWORK, "TLS: %s" % e)
            s.settimeout(None)          # waits (read_u, wait_change) may take as long as asked
        except MvError:
            raise
        except OSError as e:
            raise ConnectionLost(MV_NETWORK, str(e))
        self._sock = s
        # the HELLO says which protocol this client speaks; the answer says the server's
        try:
            res = self._run(CMD_HELLO, token, "p%d %s" % (PROTOCOL, CLIENT_VERSION))
        except MvError:
            self._drop()
            raise
        self.server_version = _text(res[0]) if len(res) >= 1 else "0.2.0"
        self.server_protocol = int(res[1]) if len(res) >= 2 else 1
        if self.server_protocol < MIN_PROTOCOL:
            self._drop()
            raise MvError(MV_VERSION, "mvmini-server %s speaks protocol %d; this client needs %d or later"
                          % (self.server_version, self.server_protocol, MIN_PROTOCOL))

    def connect_to(self, where, token="", ca_file=None, timeout=5.0, _keep_tls=False):
        """connect, from one string: "HOST:PORT", "tls:HOST:PORT" (TLS, ca_file as use_tls's) or
        "unix:/PATH"."""
        if where.lower().startswith("unix:"):
            return self.connect(where, 0, token, timeout)
        hp = where
        if hp.lower().startswith("tls:"):
            hp = hp[4:]
            if not _keep_tls:
                self.use_tls(ca_file)
        host, sep, port = hp.rpartition(":")
        if not sep or not host:
            raise MvError(MV_BAD_ARGUMENT, "expected HOST:PORT, tls:HOST:PORT or unix:PATH, not " + where)
        if host.startswith("[") and host.endswith("]"):
            host = host[1:-1]
        return self.connect(host, int(port), token, timeout)

    def reconnect(self):
        """Connect again with what connect was given (after a server restart, say).  The old
        session's locks and transaction are gone.  On a folder (open_folder): a new session on
        it in place of this one."""
        with self._lock:
            if self._local is not None:
                new = self._local.open_session()
                old, self._local = self._local, new
                old.close()
                return
        if self._args is None:
            raise MvError(MV_NOT_OPEN, "reconnect needs an earlier connect")
        self._drop()
        self.connect(*self._args)

    def close(self):
        """Ends the session: the server releases its locks and rolls back its transaction.  On a
        folder, the last session's close closes the folder and lets go of it."""
        self._drop()

    def is_open(self):
        return self._sock is not None or self._local is not None

    def is_remote(self):
        """True when connected to a server, False when open on a folder in this process (or closed)."""
        return self._sock is not None

    def open_session(self):
        """Another Database on the same database, with locks, a transaction and watches of its
        own: for another thread.  On a folder, another session of this process's engine (the
        folder stays open until the last one closes); on a server, another connection with the
        same address, token and TLS."""
        if self._local is not None:
            with self._lock:
                if self._local is None:
                    raise MvError(MV_NOT_OPEN, "")
                return _local_database(self._local.open_session())
        if self._sock is None or self._args is None:
            raise MvError(MV_NOT_OPEN, "")
        db = Database()
        db._tls, db._tls_name = self._tls, self._tls_name
        db.connect(*self._args)
        return db

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
        return False

    def __del__(self):
        try:
            self._drop()
        except Exception:
            pass

    def _drop(self):
        loc, self._local = self._local, None
        if loc is not None:
            with self._lock:            # not while one of this session's commands runs
                loc.close()
        s, self._sock = self._sock, None
        if s is not None:
            try:
                s.close()
            except OSError:
                pass

    # -------------------------------------------------------------- the exchange

    def _recv_exact(self, n):
        buf = bytearray()
        while len(buf) < n:
            chunk = self._sock.recv(min(n - len(buf), 1 << 20))
            if not chunk:
                raise OSError("the server closed the connection")
            buf += chunk
        return bytes(buf)

    def _exchange(self, parts):
        frame = _encode_frame(parts)
        if len(frame) - 4 > MAX_FRAME:
            raise MvError(MV_TOO_LARGE, "the request is larger than the service takes at once (300 MB): "
                                        "send less at a time")
        with self._lock:
            if self._sock is None:
                raise MvError(MV_NOT_OPEN, "")
            try:
                self._sock.sendall(frame)
                (total,) = struct.unpack("<i", self._recv_exact(4))
                if total < 4 or total > MAX_FRAME:
                    raise OSError("a bad frame from the server")
                body = self._recv_exact(total)
            except OSError:
                self._drop()
                raise ConnectionLost(MV_NETWORK, "the connection to mvmini-server was lost")
        (count,) = struct.unpack_from("<i", body, 0)
        out, p = [], 4
        for _ in range(count):
            if p + 4 > len(body):
                raise MvError(MV_PROTOCOL, "a frame cut short")
            (n,) = struct.unpack_from("<i", body, p)
            p += 4
            if n < 0 or p + n > len(body):
                raise MvError(MV_PROTOCOL, "a frame cut short")
            out.append(body[p:p + n])
            p += n
        return out

    def _call(self, cmd, *args):
        """(status, message, results): a command, whatever it answers."""
        if self._local is not None:
            parts = [str(cmd).encode()] + [_arg(a) for a in args]
            if sum(len(p) + 4 for p in parts) + 4 > MAX_FRAME:
                raise MvError(MV_TOO_LARGE, "the request is larger than the service takes at once (300 MB): "
                                            "send less at a time")
            with self._lock:
                loc = self._local
                if loc is None:
                    raise MvError(MV_NOT_OPEN, "")
                return loc.call(parts)
        reply = self._exchange([str(cmd).encode()] + [_arg(a) for a in args])
        if len(reply) < 2:
            raise MvError(MV_PROTOCOL, "short reply from mvmini-server")
        return int(reply[0]), _text(reply[1]), reply[2:]

    def _run(self, cmd, *args):
        """The results of a command that must answer MV_OK; otherwise raises."""
        st, msg, res = self._call(cmd, *args)
        if st != MV_OK:
            raise _error(st, msg)
        return res

    def _first(self, cmd, *args):
        res = self._run(cmd, *args)
        return _text(res[0]) if res else ""

    # -------------------------------------------------------------- files

    def ping(self):
        """Raises unless the database answers."""
        self._run(CMD_PING)

    def create_file(self, file):
        self._run(CMD_CREATEFILE, file)

    def delete_file(self, file):
        """Admin."""
        self._run(CMD_DELETEFILE, file)

    def list_files(self):
        return _ids(self._run(CMD_LISTFILES)[0])

    def compact(self, file):
        self._run(CMD_COMPACT, file)

    def set_file_sync(self, file, mode):
        """Admin.  MV_SYNC_DEFAULT, MV_SYNC_ON or MV_SYNC_OFF."""
        self._run(CMD_SETFILESYNC, file, mode)

    def set_limits(self, file, max_bytes, max_records):
        """Admin.  The largest record and the most records (0: no limit)."""
        self._run(CMD_SETLIMITS, file, max_bytes, max_records)

    def file_info(self, file):
        """1 records  2 bytes on disk  3 live bytes  4 sync mode  5 record size limit
        6 record count limit  7 indexed fields (VM between)  8 their conversions -- a dynamic array."""
        return self._first(CMD_FILEINFO, file)

    # -------------------------------------------------------------- records

    def read(self, file, id):
        """The record; NotFound when there is none."""
        return self._first(CMD_READ, file, id)

    def get(self, file, id, default=None):
        """The record, or default when there is none."""
        st, msg, res = self._call(CMD_READ, file, id)
        if st == MV_NOT_FOUND:
            return default
        if st != MV_OK:
            raise _error(st, msg)
        return _text(res[0]) if res else ""

    def read_u(self, file, id, wait_ms=0):
        """Read and lock for update: the record ("" when there is none yet -- NotFound is raised,
        with the lock held, as the server does; use get_u to have None instead).  Waits up to wait_ms
        for another session's lock, then raises Locked."""
        return self._first(CMD_READU, file, id, wait_ms)

    def get_u(self, file, id, wait_ms=0):
        """read_u that gives None for a record not there yet (the lock is held either way)."""
        st, msg, res = self._call(CMD_READU, file, id, wait_ms)
        if st == MV_NOT_FOUND:
            return None
        if st != MV_OK:
            raise _error(st, msg)
        return _text(res[0]) if res else ""

    def write(self, file, id, rec):
        """Write the record, and release this session's lock on it."""
        self._run(CMD_WRITE, file, id, rec)

    def write_u(self, file, id, rec):
        """Write the record and keep the lock."""
        self._run(CMD_WRITEU, file, id, rec)

    def delete(self, file, id):
        """Delete the record (and release this session's lock on it); NotFound when there is none."""
        self._run(CMD_DELETE, file, id)

    def exists(self, file, id):
        st, msg, _ = self._call(CMD_EXISTS, file, id)
        if st == MV_OK:
            return True
        if st == MV_NOT_FOUND:
            return False
        raise _error(st, msg)

    def read_v(self, file, id, field):
        """One field of a record."""
        return self._first(CMD_READV, file, id, field)

    def write_v(self, file, id, field, value):
        """Set one field of a record (made if there is none)."""
        self._run(CMD_WRITEV, file, id, field, value)

    def read_many(self, file, ids):
        """The records of ids, in order: None for each one that is not there."""
        ids = list(ids)
        st, msg, res = self._call(CMD_READMANY, file, _pack_list(ids))
        if st not in (MV_OK, MV_NOT_FOUND):
            raise _error(st, msg)
        if len(res) != 2:
            raise MvError(MV_PROTOCOL, "ReadMany answered %d parts" % len(res))
        recs, found = _unpack_list(res[0]), res[1]
        return [_text(recs[i]) if i < len(found) and found[i:i + 1] == b"1" else None
                for i in range(len(ids))]

    def write_many(self, file, items):
        """Write many records, all or none: items is a dict id -> record, or (id, record) pairs."""
        pairs = list(items.items()) if isinstance(items, dict) else list(items)
        self._run(CMD_WRITEMANY, file, _pack_list([i for i, _ in pairs]), _pack_list([r for _, r in pairs]))

    def read_stamp(self, file, id):
        """(record, stamp): the stamp for write_if."""
        res = self._run(CMD_READSTAMP, file, id)
        return (_text(res[0]) if res else "", _text(res[1]) if len(res) > 1 else "0")

    def write_if(self, file, id, rec, stamp):
        """Write only if the record is as read_stamp found it; Changed otherwise."""
        self._run(CMD_WRITEIF, file, id, rec, stamp)

    def select_all(self, file):
        """Every id in the file, in id order (numbers by value)."""
        return _ids(self._run(CMD_SELECT, file)[0])

    def select_page(self, file, after="", n=500):
        """Up to n ids after the id after ("" from the start), in the same order as select_all."""
        return _ids(self._run(CMD_SELECTPAGE, file, after, n)[0])

    def iter_ids(self, file, page=500):
        """Every id in the file, a page at a time."""
        after = ""
        while True:
            ids = self.select_page(file, after, page)
            yield from ids
            if len(ids) < page:
                return
            after = ids[-1]

    def count(self, file):
        return int(self._first(CMD_COUNT, file) or 0)

    def next_id(self, file):
        """A new numeric id, one past the largest given out so far."""
        return self._first(CMD_NEXTID, file)

    def next_seq(self, name):
        return self._first(CMD_NEXTSEQ, name)

    def set_seq(self, name, value):
        self._run(CMD_SETSEQ, name, value)

    # -------------------------------------------------------------- locks

    def lock(self, file, id, wait_ms=0):
        """Lock a record (it need not exist); waits up to wait_ms, then raises Locked."""
        self._run(CMD_LOCK, file, id, wait_ms)

    def lock_shared(self, file, id, wait_ms=0):
        self._run(CMD_LOCKSHARED, file, id, wait_ms)

    def unlock(self, file, id):
        self._run(CMD_UNLOCK, file, id)

    def lock_file(self, file, wait_ms=0):
        self._run(CMD_LOCKFILE, file, wait_ms)

    def unlock_file(self, file):
        self._run(CMD_UNLOCKFILE, file)

    def unlock_all(self):
        self._run(CMD_UNLOCKALL)

    # -------------------------------------------------------------- transactions

    def begin_transaction(self):
        self._run(CMD_BEGIN)

    def commit(self):
        self._run(CMD_COMMIT)

    def rollback(self):
        self._run(CMD_ROLLBACK)

    def in_transaction(self):
        st, _, res = self._call(CMD_INTXN)
        return st == MV_OK and bool(res) and res[0] == b"1"

    def transaction(self):
        """with db.transaction(): ... -- commits at the end, rolls back on an exception."""
        return _Transaction(self)

    # -------------------------------------------------------------- indexes

    def create_index(self, file, field, conv=""):
        self._run(CMD_CREATEINDEX, file, field, conv)

    def delete_index(self, file, field):
        self._run(CMD_DELETEINDEX, file, field)

    def list_indexes(self, file):
        """[(field, conversion), ...]"""
        res = self._run(CMD_LISTINDEXES, file)
        flds = _ids(res[0]) if res else []
        convs = _text(res[1]).split(FM) if len(res) > 1 else []
        return [(int(f), convs[i] if i < len(convs) else "") for i, f in enumerate(flds)]

    def find(self, file, field, value):
        """The ids whose field holds value (any of its values), by the field's index."""
        return _ids(self._run(CMD_FIND, file, field, value)[0])

    def find_range(self, file, field, lo, hi):
        """The ids whose field is from lo to hi, both included, in the index's order."""
        return _ids(self._run(CMD_FINDRANGE, file, field, lo, hi)[0])

    def find_prefix(self, file, field, prefix):
        return _ids(self._run(CMD_FINDPREFIX, file, field, prefix)[0])

    def count_find(self, file, field, value):
        """How many records find would list (0 when none), without listing them."""
        return int(self._first(CMD_FINDCOUNT, file, field, "V", value, "") or 0)

    def count_range(self, file, field, lo, hi):
        """How many records find_range would list; a record with several values in the range counts once."""
        return int(self._first(CMD_FINDCOUNT, file, field, "R", lo, hi) or 0)

    def count_prefix(self, file, field, prefix):
        """How many records find_prefix would list; each record counts once."""
        return int(self._first(CMD_FINDCOUNT, file, field, "P", prefix, "") or 0)

    # -------------------------------------------------------------- the dictionary

    def define_field(self, file, name, field, oconv="", iconv="", description=""):
        self._run(CMD_DEFINEFIELD, file, name, field, oconv, iconv, description)

    def remove_field(self, file, name):
        self._run(CMD_REMOVEFIELD, file, name)

    def list_fields(self, file):
        return _ids(self._run(CMD_LISTFIELDS, file)[0])

    def get_field(self, file, name):
        """(field number, oconv, iconv, description)"""
        info = self._first(CMD_GETFIELD, file, name)
        return (int(extract(info, 1) or 0), extract(info, 2), extract(info, 3), extract(info, 4))

    def get_dictionary(self, file):
        """{name: (field number, oconv, iconv, description)} for every defined field."""
        res = self._run(CMD_GETDICT, file)
        if len(res) != 5:
            return {}
        names = fields(_text(res[0]))
        cols = [_text(r).split(FM) for r in res[1:]]      # by position: an empty column is ""

        def at(c, i):
            return cols[c][i] if i < len(cols[c]) else ""
        return {n: (int(at(0, i) or 0), at(1, i), at(2, i), at(3, i)) for i, n in enumerate(names)}

    # -------------------------------------------------------------- changes, extensions, operations

    def watch(self, file):
        self._run(CMD_WATCH, file)

    def unwatch(self, file):
        self._run(CMD_UNWATCH, file)

    def wait_change(self, wait_ms):
        """What other sessions wrote to watched files since the last call: [(file, id, "W" or "D")],
        [] if nothing within wait_ms.  [("*", "*", "OVERFLOW")] means too much changed to list."""
        ch = self._first(CMD_WAITCHANGE, wait_ms)
        out = []
        for c in fields(ch):
            p = c.split(VM)
            out.append((p[0], p[1] if len(p) > 1 else "", p[2] if len(p) > 2 else ""))
        return out

    def call(self, command, args=""):
        """An extension command the server has built in: its result."""
        return self._first(CMD_CALL, command, args)

    def list_extensions(self):
        return _ids(self._run(CMD_LISTEXT)[0])

    def stats(self):
        """1 version  2 sessions  3 commands run  4 records locked  5 shared  6 files locked
        7 open transactions  8 watching sessions  9 seconds up  10 open files ... -- a dynamic array."""
        return self._first(CMD_STATS)

    def backup(self, folder):
        """Admin.  A consistent copy of the database into folder, on the server's machine."""
        self._run(CMD_BACKUP, folder)

    def set_audit(self, file):
        """Admin.  Every write is recorded in file ("" turns the audit off)."""
        self._run(CMD_SETAUDIT, file)

    def get_audit(self):
        return self._first(CMD_GETAUDIT)


    # -------------------------------------------------------------- the dictionary, client side
    #
    # Made of define_field, remove_field, get_field and get_dictionary, as TMvDatabase does (mvmini/mvmini.pas).
    # The text form (export_dictionary / import_dictionary): a line per field, tabs between
    #     name  field number  output conversion  input conversion  description

    def field_no(self, file, name):
        """The field number the dictionary gives name, or 0."""
        try:
            return self.get_field(file, name)[0]
        except NotFound:
            return 0

    def read_named(self, file, id, name, convert=True):
        """A field by its dictionary name, through its output conversion (unless convert=False)."""
        f, oc, _, _ = self.get_field(file, name)
        raw = self.read_v(file, id, f)
        return oconv(raw, oc) if convert else raw

    def write_named(self, file, id, name, value, convert=True):
        """Set a field by its dictionary name, through its input conversion."""
        f, _, ic, _ = self.get_field(file, name)
        self.write_v(file, id, f, iconv(value, ic) if convert else value)

    def find_named(self, file, name, value, convert=True):
        f, _, ic, _ = self.get_field(file, name)
        return self.find(file, f, iconv(value, ic) if convert else value)

    def rename_field(self, file, old, new):
        f, o, i, d = self.get_field(file, old)
        if _ascii_upper(old) != _ascii_upper(new) and self.field_no(file, new):
            raise MvError(MV_BAD_ARGUMENT, "the dictionary of %s has a field %s already" % (file, new))
        self.define_field(file, new, f, o, i, d)
        if _ascii_upper(old) != _ascii_upper(new):
            self.remove_field(file, old)

    def set_field_conversions(self, file, name, oconv_code, iconv_code):
        f, _, _, d = self.get_field(file, name)
        self.define_field(file, name, f, oconv_code, iconv_code, d)

    def set_field_description(self, file, name, description):
        f, o, i, _ = self.get_field(file, name)
        self.define_field(file, name, f, o, i, description)

    def clear_dictionary(self, file):
        """Removes every field name of file.  The records are not touched."""
        for n in self.list_fields(file):
            self.remove_field(file, n)

    def export_dictionary(self, file):
        return "".join("%s\t%d\t%s\t%s\t%s\n" % (n, f, o, i, d)
                       for n, (f, o, i, d) in self.get_dictionary(file).items())

    def import_dictionary(self, file, text, replace_all=False):
        """Defines every field the text lists.  Every line is checked first, so a mistake
        changes nothing; the error names the line."""
        lines = [ln[:-1] if ln.endswith("\r") else ln for ln in text.split("\n")]
        if text.endswith("\n"):
            lines.pop()
        self.list_fields(file)                        # the file must exist
        todo = []
        for k, ln in enumerate(lines, 1):
            if not ln.strip(" ") or ln.lstrip(" ").startswith("#"):
                continue
            nm, num = part(ln, "\t", 1), part(ln, "\t", 2)
            if not is_valid_name(nm):
                raise MvError(MV_BAD_NAME, "line %d: bad field name '%s'" % (k, nm))
            # digits only, 1 to 2147483647: the same in every client
            if not (num.isascii() and num.isdigit() and 1 <= int(num[:4000]) <= 2147483647):
                raise MvError(MV_BAD_ARGUMENT, "line %d: bad field number '%s'" % (k, num))
            for c in (part(ln, "\t", 3), part(ln, "\t", 4)):
                if not is_valid_conversion(c):
                    raise MvError(MV_BAD_CONVERSION, "line %d: unknown conversion %s" % (k, c))
            # as the engine asks: a line it refused below would leave the dictionary half changed
            desc = part(ln, "\t", 5)
            if FM in desc or VM in desc or any("\ud800" <= c <= "\udfff" for c in desc):
                raise MvError(MV_BAD_ARGUMENT,
                              "line %d: a description is UTF-8 text with no field or value marks" % k)
            todo.append((k, ln))
        if replace_all:
            self.clear_dictionary(file)
        for k, ln in todo:
            try:
                self.define_field(file, part(ln, "\t", 1), int(part(ln, "\t", 2)), part(ln, "\t", 3),
                                  part(ln, "\t", 4), part(ln, "\t", 5))
            except MvError as e:
                raise _error(e.status, "line %d: %s" % (k, e.message))

    def copy_dictionary(self, from_file, to_file, replace_all=False):
        self.import_dictionary(to_file, self.export_dictionary(from_file), replace_all)

    def field_names(self, file, field):
        """Every name the dictionary gives field number field (a field may have several)."""
        names = [n for n, v in self.get_dictionary(file).items() if v[0] == field]
        if not names:
            raise NotFound(MV_NOT_FOUND, "the dictionary of %s names no field %d" % (file, field))
        return names

    def check_record(self, file, rec):
        """Every value of every named field with an output conversion that does not convert:
        [(name, value number, value)].  [] when the record fits the dictionary."""
        problems = []
        for n, (f, oc, _, _) in self.get_dictionary(file).items():
            if not oc:
                continue
            for v, val in enumerate(fields(extract(rec, f), VM), 1):
                for one in val.split(SVM):
                    if one and _conv_one(one, oc, True) is None:
                        problems.append((n, v, one))
        return problems


class _Transaction:
    def __init__(self, db):
        self.db = db

    def __enter__(self):
        self.db.begin_transaction()
        return self.db

    def __exit__(self, kind, value, tb):
        if kind is None:
            self.db.commit()
        else:
            try:
                self.db.rollback()
            except MvError:
                pass
        return False
