"""Tests for the Python client, against the real mvmini-server (bin/mvmini-server, built with
./build.sh), and the same checks again on a folder opened in this process (open_folder, through
bin/libmvmini.so).  Run from anywhere:  python3 clients/python/test_mvmini.py
The TLS tests need openssl to make a throwaway certificate, and are skipped without it; the
embedded tests need libmvmini.so, and are skipped without it."""

import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mvmini  # noqa: E402

WINDOWS = os.name == "nt"
SERVER = os.path.join(HERE, "..", "..", "bin", "mvmini-server" + (".exe" if WINDOWS else ""))
TOKEN = "py-test-token-0123456789"
HAVE_LIB = mvmini.library_path() is not None
needs_lib = unittest.skipUnless(HAVE_LIB, "libmvmini.so not found (./build.sh makes bin/libmvmini.so)")


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Server:
    """An mvmini-server in a temporary folder, stopped at the end."""

    def __init__(self, tmp, name, extra=(), unix=False):
        self.folder = os.path.join(tmp, name)
        tok = os.path.join(tmp, name + ".token")
        with open(tok, "w") as f:
            f.write(TOKEN)
        os.chmod(tok, 0o600)
        if unix:
            self.where = "unix:" + os.path.join(tmp, name + ".sock")
            args = ["--host", self.where]
        else:
            self.port = free_port()
            self.where = "127.0.0.1:%d" % self.port
            args = ["--port", str(self.port), "--token-file", tok]
        self.proc = subprocess.Popen([SERVER, self.folder] + args + list(extra),
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(100):           # until it answers
            try:
                if unix:
                    if os.path.exists(self.where[5:]):
                        return
                else:
                    socket.create_connection(("127.0.0.1", self.port), timeout=0.2).close()
                    return
            except OSError:
                pass
            if self.proc.poll() is not None:
                raise RuntimeError("mvmini-server stopped: " + self.proc.stdout.read().decode())
            time.sleep(0.05)
        raise RuntimeError("mvmini-server did not start")

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        self.proc.stdout.close()


class ClientChecks:
    """The checks of the calls, made once through a server (ClientTests) and once on a folder
    opened in this process (EmbeddedClientTests).  db() is a new session each time."""

    def db(self):
        raise NotImplementedError

    def test_dynamic_arrays(self):
        rec = mvmini.join(["Ann", "a" + mvmini.VM + "b" + mvmini.SVM + "c", "x"])
        self.assertEqual(mvmini.extract(rec, 1), "Ann")
        self.assertEqual(mvmini.extract(rec, 2, 2), "b" + mvmini.SVM + "c")
        self.assertEqual(mvmini.extract(rec, 2, 2, 2), "c")
        self.assertEqual(mvmini.extract(rec, 9), "")
        self.assertEqual(mvmini.fields(rec), ["Ann", "a" + mvmini.VM + "b" + mvmini.SVM + "c", "x"])
        self.assertEqual(mvmini.fields(""), [])
        self.assertEqual(mvmini.replace("", 3, 0, 0, "z"), mvmini.FM + mvmini.FM + "z")
        self.assertEqual(mvmini.replace(rec, 2, 3, 0, "d"), mvmini.join(["Ann", "a" + mvmini.VM + "b" + mvmini.SVM + "c" + mvmini.VM + "d", "x"]))
        self.assertEqual(mvmini.extract(mvmini.replace(rec, 1, 1, 2, "s"), 1), "Ann" + mvmini.SVM + "s")

    def test_hello_and_records(self):
        db = self.db()
        self.assertEqual(db.server_version, mvmini.CLIENT_VERSION)
        self.assertEqual(db.server_protocol, mvmini.PROTOCOL)
        db.ping()
        db.create_file("CUST")
        self.assertIn("CUST", db.list_files())
        with self.assertRaises(mvmini.MvError) as e:
            db.create_file("CUST")
        self.assertEqual(e.exception.status, mvmini.MV_FILE_EXISTS)
        rec = mvmini.join(["Zoë Ångström", "Paris", "日本"])
        db.write("CUST", "1", rec)
        self.assertEqual(db.read("CUST", "1"), rec)
        self.assertTrue(db.exists("CUST", "1"))
        self.assertFalse(db.exists("CUST", "2"))
        with self.assertRaises(mvmini.NotFound):
            db.read("CUST", "2")
        self.assertIsNone(db.get("CUST", "2"))
        self.assertEqual(db.read_v("CUST", "1", 2), "Paris")
        db.write_v("CUST", "1", 2, "Lyon")
        self.assertEqual(mvmini.extract(db.read("CUST", "1"), 2), "Lyon")
        db.delete("CUST", "1")
        with self.assertRaises(mvmini.NotFound):
            db.delete("CUST", "1")
        big = "x" * (3 * 1024 * 1024)
        db.write("CUST", "big", big)
        self.assertEqual(db.read("CUST", "big"), big)
        self.assertEqual(db.count("CUST"), 1)

    def test_many_pages_and_ids(self):
        db = self.db()
        db.create_file("MANY")
        db.write_many("MANY", {str(i): "rec %d" % i for i in range(1, 1201)})
        self.assertEqual(db.count("MANY"), 1200)
        got = db.read_many("MANY", ["3", "nope", "1200"])
        self.assertEqual(got, ["rec 3", None, "rec 1200"])
        all_ids = db.select_all("MANY")
        self.assertEqual(all_ids[:3], ["1", "2", "3"])           # numbers by value
        self.assertEqual(list(db.iter_ids("MANY", page=500)), all_ids)
        self.assertEqual(db.next_id("MANY"), "1201")
        self.assertEqual(db.next_seq("INVOICE"), "1")
        db.set_seq("INVOICE", "100")
        self.assertEqual(db.next_seq("INVOICE"), "101")

    def test_locks_between_sessions(self):
        a, b = self.db(), self.db()
        a.create_file("ACCT")
        a.write("ACCT", "7", "100")
        self.assertEqual(a.read_u("ACCT", "7"), "100")
        t0 = time.time()
        with self.assertRaises(mvmini.Locked):
            b.read_u("ACCT", "7", wait_ms=200)
        self.assertGreaterEqual(time.time() - t0, 0.15)
        # b waits; a writes, which releases the lock, and b gets it with the new value
        out = {}
        th = threading.Thread(target=lambda: out.setdefault("v", b.read_u("ACCT", "7", wait_ms=5000)))
        th.start()
        time.sleep(0.2)
        a.write("ACCT", "7", "150")
        th.join(10)
        self.assertEqual(out.get("v"), "150")
        b.write("ACCT", "7", "160")
        self.assertIsNone(a.get_u("ACCT", "new"))               # not there yet, locked
        a.unlock("ACCT", "new")

    def test_stamps(self):
        a, b = self.db(), self.db()
        a.create_file("ST")
        a.write("ST", "1", "v1")
        rec, stamp = a.read_stamp("ST", "1")
        b.write("ST", "1", "v2")
        with self.assertRaises(mvmini.Changed):
            a.write_if("ST", "1", rec + "!", stamp)
        rec, stamp = a.read_stamp("ST", "1")
        a.write_if("ST", "1", rec + "!", stamp)
        self.assertEqual(b.read("ST", "1"), "v2!")

    def test_transactions(self):
        db = self.db()
        db.create_file("TX")
        with db.transaction():
            db.write("TX", "a", "1")
            db.write("TX", "b", "2")
            self.assertTrue(db.in_transaction())
        self.assertFalse(db.in_transaction())
        self.assertEqual(db.read_many("TX", ["a", "b"]), ["1", "2"])
        with self.assertRaises(ZeroDivisionError):
            with db.transaction():
                db.write("TX", "c", "3")
                1 / 0
        self.assertFalse(db.exists("TX", "c"))
        with self.assertRaises(mvmini.MvError) as e:
            db.commit()
        self.assertEqual(e.exception.status, mvmini.MV_NO_TRANSACTION)

    def test_indexes_and_dictionary(self):
        db = self.db()
        db.create_file("PEOPLE")
        db.write_many("PEOPLE", [("1", mvmini.join(["Ann", "Paris", "30"])),
                                 ("2", mvmini.join(["Bob", "Rome", "45"])),
                                 ("3", mvmini.join(["Cy", "Paris" + mvmini.VM + "Rome", "7"]))])
        db.create_index("PEOPLE", 2)
        db.create_index("PEOPLE", 3, "N")
        self.assertEqual(db.list_indexes("PEOPLE"), [(2, ""), (3, "N")])
        self.assertEqual(sorted(db.find("PEOPLE", 2, "Rome")), ["2", "3"])
        self.assertEqual(db.find_range("PEOPLE", 3, "8", "45"), ["1", "2"])
        self.assertEqual(db.find_prefix("PEOPLE", 2, "Par"), ["1", "3"])
        self.assertEqual(db.count_find("PEOPLE", 2, "Rome"), 2)
        self.assertEqual(db.count_range("PEOPLE", 3, "8", "45"), 2)
        self.assertEqual(db.count_range("PEOPLE", 2, "P", "S"), 3)     # Cy once, with Paris and Rome
        self.assertEqual(db.count_prefix("PEOPLE", 2, "Par"), 2)
        self.assertEqual(db.count_find("PEOPLE", 2, "Oslo"), 0)
        with self.assertRaises(mvmini.MvError) as e:
            db.find("PEOPLE", 1, "Ann")
        self.assertEqual(e.exception.status, mvmini.MV_NO_INDEX)
        db.define_field("PEOPLE", "CITY", 2, description="where they live")
        self.assertEqual(db.list_fields("PEOPLE"), ["CITY"])
        self.assertEqual(db.get_field("PEOPLE", "CITY"), (2, "", "", "where they live"))
        self.assertEqual(db.get_dictionary("PEOPLE"), {"CITY": (2, "", "", "where they live")})
        self.assertEqual(mvmini.extract(db.file_info("PEOPLE"), 1), "3")
        # an import with a mistake in a later line changes nothing, the old dictionary included
        for bad, status in (("Y\t2\t\t\ta" + mvmini.VM + "b", mvmini.MV_BAD_ARGUMENT),
                            ("Y\t2\t\t\tcaf\udce9", mvmini.MV_BAD_ARGUMENT),
                            ("Y\t2abc", mvmini.MV_BAD_ARGUMENT), ("Y\t4294967297", mvmini.MV_BAD_ARGUMENT),
                            ("Y\t\u0662", mvmini.MV_BAD_ARGUMENT), ("Y\t0", mvmini.MV_BAD_ARGUMENT),
                            ("bad!\t1", mvmini.MV_BAD_NAME)):
            with self.assertRaises(mvmini.MvError) as e:
                db.import_dictionary("PEOPLE", "X\t1\n" + bad, True)
            self.assertEqual(e.exception.status, status, bad.encode("utf-8", "surrogateescape"))
            self.assertIn("line 2", str(e.exception))
        self.assertEqual(db.list_fields("PEOPLE"), ["CITY"])

    def test_watch(self):
        a, b = self.db(), self.db()
        a.create_file("W")
        a.watch("W")
        self.assertEqual(a.wait_change(50), [])
        b.write("W", "9", "x")
        self.assertEqual(a.wait_change(2000), [("W", "9", "W")])
        b.delete("W", "9")
        self.assertEqual(a.wait_change(2000), [("W", "9", "D")])

    def test_reconnect(self):
        db = self.db()
        db.create_file("RC")
        db.lock("RC", "1")
        db.reconnect()                          # a new session: the lock went with the old one
        other = self.db()
        other.lock("RC", "1")
        self.assertEqual(mvmini.extract(db.stats(), 1), mvmini.CLIENT_VERSION)

    def test_closed(self):
        db = self.db()
        db.close()
        self.assertFalse(db.is_open())
        with self.assertRaises(mvmini.MvError) as e:
            db.ping()
        self.assertEqual(e.exception.status, mvmini.MV_NOT_OPEN)
        with self.assertRaises(mvmini.MvError) as e:
            db.open_session()
        self.assertEqual(e.exception.status, mvmini.MV_NOT_OPEN)

    def test_sessions(self):
        a = self.db()
        b = a.open_session()                    # another session on the same database
        self.addCleanup(b.close)
        a.create_file("SES")
        a.lock("SES", "1")
        with self.assertRaises(mvmini.Locked):
            b.lock("SES", "1")
        a.unlock_all()
        b.lock("SES", "1")
        self.assertEqual(a.is_remote(), b.is_remote())

    def test_bytes_and_errors(self):
        db = self.db()
        db.create_file("BYTES")
        rec = "a\x00b" + mvmini.FM + "\x00" + mvmini.VM + "é"         # NULs and marks travel whole
        db.write("BYTES", "1", rec)
        self.assertEqual(db.read("BYTES", "1"), rec)
        self.assertEqual(db.read_many("BYTES", ["1", "2"]), [rec, None])
        with self.assertRaises(mvmini.MvError) as e:
            db.create_file("bad name!")
        self.assertEqual(e.exception.status, mvmini.MV_BAD_NAME)
        st, msg, res = db._call(999)
        self.assertEqual((st, res), (mvmini.MV_PROTOCOL, []))
        self.assertIn("unknown command", msg)
        st, msg, res = db._call(mvmini.CMD_READ, "BYTES")
        self.assertEqual(st, mvmini.MV_PROTOCOL)


class ClientTests(ClientChecks, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="mvmini-py-")
        cls.srv = Server(cls.tmp, "db")

    @classmethod
    def tearDownClass(cls):
        cls.srv.stop()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def db(self):
        d = mvmini.connect(self.srv.where, TOKEN)
        self.addCleanup(d.close)
        return d

    def test_wrong_token(self):
        with self.assertRaises(mvmini.Denied):
            mvmini.connect(self.srv.where, "wrong")
        self.assertTrue(self.db().is_remote())

    def test_no_server(self):
        with self.assertRaises(mvmini.ConnectionLost):
            mvmini.connect("127.0.0.1:%d" % free_port(), TOKEN)
        with self.assertRaises(mvmini.MvError):
            mvmini.connect("nohostport", TOKEN)


@needs_lib
class EmbeddedClientTests(ClientChecks, unittest.TestCase):
    """The same checks on a folder opened in this process: the first session opens it, and every
    db() after is another session on it (open_session), as a second connection is to a server."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="mvmini-pyemb-")
        cls.owner = mvmini.open_folder(os.path.join(cls.tmp, "db"))

    @classmethod
    def tearDownClass(cls):
        cls.owner.close()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def db(self):
        d = self.owner.open_session()
        self.addCleanup(d.close)
        return d


class ConversionTests(unittest.TestCase):
    """The same answers as OConv and IConv in mvmini/mvmini.pas; these values were checked
    against the Pascal library."""

    def test_both_ways(self):
        cases = [("0", "D", "31 DEC 1967"), ("21530", "DISO", "2026-12-11"), ("21530", "D4/", "12/11/2026"),
                 ("21530", "D4/E", "11/12/2026"), ("21530", "D2-", "12-11-26"), ("567", "D", "20 JUL 1969"),
                 ("2933628", "DISO", "9999-12-31"), ("45296", "MTS", "12:34:56"), ("45296", "MT", "12:34"),
                 ("1234567", "MD2,", "12,345.67"), ("1234567", "MD2,$", "$12,345.67"), ("-5", "MD2", "-0.05"),
                 ("100" + mvmini.VM + "250", "MD2", "1.00" + mvmini.VM + "2.50"), ("ada LOVELACE", "MCT", "Ada Lovelace"),
                 ("Zürich", "MCU", "ZüRICH"), ("Hi", "MX", "4869"), ("a/b/c", "G1/1", "b"), ("abcdef", "T2,3", "bcd"),
                 ("ab", "R4", "  ab"), ("", "D", "")]
        for internal, code, external in cases:
            self.assertEqual(mvmini.oconv(internal, code), external, (internal, code))
        for external, code, internal in [("1969-07-20", "DISO", "567"), ("07/20/69", "D2/", "567"),
                                         ("20 jul 1969", "D", "567"), ("12:34:56", "MT", "45296"),
                                         ("1,234.567", "MD2", "123457"), ("$1.5", "MD2", "150"),
                                         ("4869", "MX", "Hi"), ("  x ", "L5", "x")]:
            self.assertEqual(mvmini.iconv(external, code), internal, (external, code))

    def test_refused(self):
        for value, code, fn in [("02/30/2026", "D4/", mvmini.iconv), ("abc", "MD2", mvmini.oconv),
                                ("9999999999999999999", "D", mvmini.oconv), ("2933629", "DISO", mvmini.oconv),
                                ("07/20/99999", "D4/", mvmini.iconv), ("24:00", "MT", mvmini.iconv),
                                ("x", "L99999", mvmini.oconv), ("x", "Q", mvmini.oconv), ("4", "MX", mvmini.iconv)]:
            with self.assertRaises(mvmini.MvError) as cm:
                fn(value, code)
            self.assertEqual(cm.exception.status, mvmini.MV_BAD_CONVERSION, (value, code))
        self.assertTrue(mvmini.is_valid_conversion("MD2,$"))
        self.assertFalse(mvmini.is_valid_conversion("D3/"))

    def test_csv_and_json(self):
        rows = mvmini.parse_csv('\ufeffa,"b,""c"""\r\n"x\ny",\n')
        self.assertEqual(rows, [["a", 'b,"c"'], ["x\ny", ""]])
        self.assertEqual(mvmini.csv_line(["a", 'b,"c"']), 'a,"b,""c"""')
        self.assertEqual(mvmini.json_field("1" + mvmini.VM + "2" + mvmini.SVM + "3"), '["1",["2","3"]]')
        with self.assertRaises(ValueError):
            mvmini.parse_csv('"open')


PROGRAMS = os.path.join(HERE, "programs")


class SavedTokenTests(unittest.TestCase):
    def test_saved_token(self):
        with tempfile.TemporaryDirectory(prefix="mvmini-saved-") as d:
            os.mkdir(os.path.join(d, "MV Mini"))
            with open(os.path.join(d, "MV Mini", "tokens"), "w", newline="") as f:
                f.write("# mine\r\n127.0.0.1:7171 one\r\ntls:dbhost:7171 two words\r\n")
            with unittest.mock.patch.dict(os.environ, APPDATA=d):
                with unittest.mock.patch.object(mvmini.os, "name", "nt"):
                    got = [mvmini.saved_token(w) for w in
                           ("127.0.0.1:7171", "LOCALHOST:7171", "[::1]:7171", "tls:dbhost:7171", "dbhost:7171", "127.0.0.1:7172")]
                with unittest.mock.patch.object(mvmini.os, "name", "posix"):
                    linux = mvmini.saved_token("127.0.0.1:7171")
        self.assertEqual(got, ["one", "one", "one", "two words", "", ""])
        self.assertEqual(linux, "")


class ProgramChecks:
    """Each program in programs/ run as a user would run it, with WHERE (cls.where) a server
    (ProgramTests) or a folder each program opens itself (EmbeddedProgramTests)."""

    def run_prog(self, name, *args, stdin="", code=0):
        r = subprocess.run([sys.executable, "-W", "error", os.path.join(PROGRAMS, name)] + list(args),
                           input=stdin, capture_output=True, text=True, encoding="utf-8",
                           env=dict(self.env, PYTHONIOENCODING="utf-8"), timeout=120)   # a pipe: UTF-8, as on Linux
        self.assertEqual(r.returncode, code, r.stdout + r.stderr)
        return r.stdout

    def test_small_programs(self):
        self.assertIn("Japanese: こんにちは", self.run_prog("hello.py"))
        self.assertIn("Ada^London]Paris]Rome", self.run_prog("marks.py"))
        self.assertIn('OConv( "0"             , "D"     ) = 31 DEC 1967', self.run_prog("dates.py"))
        self.assertIn("widgets in stock: 1", self.run_prog("example_client.py"))
        self.assertIn("born: 12/10/1815", self.run_prog("contacts.py"))
        self.assertIn("ZüRICH", self.run_prog("dump.py", self.where, "CONTACTS"))

    def test_library(self):
        out = self.run_prog("library.py", self.where, stdin="addbook Dune | Frank Herbert | 1965 | 1 | 1\n"
                            "addmember Ada | ada@example.org\nlend 1 1\nlend 1 1\nshow 1\nreturn 1 1\n"
                            "author frank herbert\nlend 9 1\nquit\n")
        for want in ("book 1 added", "member 1 added", "book 1 lent to member 1", "every copy of book 1 is out",
                     "lent to Ada (1)", "book 1 returned", "Dune", "! book 9: no record 9 in BOOKS"):
            self.assertIn(want, out)

    def test_csv_and_dictionary(self):
        csv = os.path.join(self.tmp, "in.csv")
        with open(csv, "w", encoding="utf-8", newline="") as f:
            f.write('id,Name,Born\r\nC1,"Lovelace, Ada",12/10/1815\r\nC2,Zoë,bad\r\n')
        self.assertIn("2 records written to PEOPLE", self.run_prog("mvcsv.py", "import", self.where, "PEOPLE", csv))
        w = self.where
        self.run_prog("mvdict.py", w, "PEOPLE", "conv", "BORN", "D4/", "D4/")
        self.assertIn("BORN                     2 D4/", self.run_prog("mvdict.py", w, "PEOPLE", "list"))
        self.assertIn("C2: BORN value 1 'bad'", self.run_prog("mvdict.py", w, "PEOPLE", "check", code=1))
        out = self.run_prog("mvcsv.py", "export", w, "PEOPLE", "--json")
        self.assertIn('{"id":"C1","NAME":"Lovelace, Ada","BORN":"12/10/1815"}', out)
        self.assertIn('"Lovelace, Ada"', self.run_prog("mvcsv.py", "export", w, "PEOPLE"))
        self.run_prog("mvdict.py", w, "PEOPLE", "define", "bad!", "1", code=1)

    def test_mvbank(self):
        out = self.run_prog("mvbank.py", "--connect", self.where, "--seconds", "1", "--workers", "4")
        self.assertIn("mvbank: CONSISTENT", out)

    def test_bench(self):
        out = self.run_prog("bench.py", "3000", self.where)     # 3000: every key Find looks for exists
        self.assertIn("Compact", out)


class ProgramTests(ProgramChecks, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="mvmini-pyprog-")
        cls.srv = Server(cls.tmp, "db")
        cls.where = cls.srv.where
        cls.env = dict(os.environ, MVMINI_TOKEN=TOKEN, MVMINI_WHERE=cls.where)

    @classmethod
    def tearDownClass(cls):
        cls.srv.stop()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_counter_loses_nothing(self):
        procs = [subprocess.Popen([sys.executable, os.path.join(PROGRAMS, "counter.py"), "100"], env=self.env,
                                  stdout=subprocess.DEVNULL) for _ in range(3)]
        for p in procs:
            self.assertEqual(p.wait(60), 0)
        self.assertIn("the counter is now 301", self.run_prog("counter.py", "1"))


@needs_lib
class EmbeddedProgramTests(ProgramChecks, unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="mvmini-pyprog-emb-")
        cls.where = os.path.join(cls.tmp, "db")
        cls.env = dict(os.environ, MVMINI_WHERE=cls.where)
        cls.env.pop("MVMINI_TOKEN", None)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_counter(self):
        # a folder is one program's at a time: the counters run one after another
        for _ in range(3):
            self.run_prog("counter.py", "100")
        self.assertIn("the counter is now 301", self.run_prog("counter.py", "1"))

    def test_one_program_at_a_time(self):
        db = mvmini.open_folder(self.where)
        try:
            err = subprocess.run([sys.executable, os.path.join(PROGRAMS, "hello.py"), self.where],
                                 capture_output=True, text=True, env=self.env, timeout=60)
            self.assertNotEqual(err.returncode, 0)
            self.assertIn("open in another program", err.stderr)
        finally:
            db.close()


@needs_lib
class EmbeddedTests(unittest.TestCase):
    """What only a folder opened in this process has: sessions in threads, the folder's lock
    against other programs and servers, and a library that leaves the host alone."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="mvmini-pyemb-")
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def test_where_rules(self):
        for w in ("./data", "/srv/mv", "data", "./a:b", "C:/x"):
            self.assertTrue(mvmini.is_folder_where(w), w)
        for w in ("127.0.0.1:7171", "tls:db:7171", "[::1]:7171", "unix:/run/mv.sock", "UNIX:x", "db:1"):
            self.assertFalse(mvmini.is_folder_where(w), w)

    def test_threads_locked_increments(self):
        owner = mvmini.open_folder(os.path.join(self.tmp, "db"), sync_writes=False)
        self.addCleanup(owner.close)
        owner.create_file("CNT")
        threads, rounds, problems = 8, 250, []

        def work():
            db = owner.open_session()           # a session of its own, in this thread
            try:
                for _ in range(rounds):
                    rec = db.get_u("CNT", "1", wait_ms=10000) or "0"
                    db.write("CNT", "1", str(int(rec) + 1))
            except Exception as e:              # noqa: BLE001 -- reported below
                problems.append(e)
            finally:
                db.close()

        ts = [threading.Thread(target=work) for _ in range(threads)]
        for t in ts:
            t.start()
        for t in ts:
            t.join(120)
        self.assertEqual(problems, [])
        self.assertEqual(owner.read("CNT", "1"), str(threads * rounds))
        # threads that come and go, each with a session for one write: the library sets each
        # one up on its first call and cleans it up when it ends
        def once(k):
            with owner.open_session() as db:
                db.write("CNT", "t%d" % k, "x")
        for k in range(100):
            t = threading.Thread(target=once, args=(k,))
            t.start()
            t.join(30)
        self.assertEqual(owner.count("CNT"), 101)

    def test_a_wait_blocks_only_its_thread(self):
        a = mvmini.open_folder(os.path.join(self.tmp, "db"))
        self.addCleanup(a.close)
        b = a.open_session()
        self.addCleanup(b.close)
        c = a.open_session()
        self.addCleanup(c.close)
        a.create_file("W")
        a.lock("W", "1")
        out = {}
        th = threading.Thread(target=lambda: out.setdefault("v", b.get_u("W", "1", wait_ms=5000)))
        t0 = time.time()
        th.start()
        time.sleep(0.1)
        for k in range(200):                    # b is waiting in the library; c and this thread are not
            c.write("W", str(k + 2), "x")
        self.assertLess(time.time() - t0, 3)
        self.assertTrue(th.is_alive())
        a.write("W", "1", "done")               # lets go of the lock: b gets it
        th.join(10)
        self.assertEqual(out.get("v"), "done")

    def test_one_owner(self):
        folder = os.path.join(self.tmp, "db")
        db = mvmini.open_folder(folder)
        with self.assertRaises(mvmini.MvError) as e:
            mvmini.open_folder(folder)          # one open of a folder, even in this process
        self.assertEqual(e.exception.status, mvmini.MV_IN_USE)
        s = db.open_session()
        db.close()                              # the folder stays open while a session is
        s.create_file("F")
        s.write("F", "1", "x")
        s.close()
        mvmini.open_folder(folder).close()      # now it is free

    def test_server_and_embedded_take_turns(self):
        folder = os.path.join(self.tmp, "db")
        with mvmini.open_folder(folder) as db:
            db.create_file("X")
            db.write("X", "emb", "written embedded" + mvmini.FM + "é")
            db.create_index("X", 1)
            # while this program has it, a server cannot serve it
            tok = os.path.join(self.tmp, "db.token")
            with open(tok, "w") as f:
                f.write(TOKEN)
            os.chmod(tok, 0o600)
            r = subprocess.run([SERVER, folder, "--port", str(free_port()), "--token-file", tok],
                               capture_output=True, text=True, timeout=30)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("in use", (r.stdout + r.stderr).lower())
        srv = Server(self.tmp, "db")
        try:
            with mvmini.connect(srv.where, TOKEN) as db:
                self.assertEqual(db.read("X", "emb"), "written embedded" + mvmini.FM + "é")
                self.assertEqual(db.find("X", 1, "written embedded"), ["emb"])
                db.write("X", "srv", "written by the server")
            with self.assertRaises(mvmini.MvError) as e:
                mvmini.open_folder(folder)      # the server has it
            self.assertEqual(e.exception.status, mvmini.MV_IN_USE)
        finally:
            srv.stop()
        with mvmini.open_folder(folder) as db:
            self.assertEqual(db.read("X", "srv"), "written by the server")
            self.assertEqual(sorted(db.select_all("X")), ["emb", "srv"])

    def test_host_left_alone(self):
        # in a fresh Python: SIGPIPE as the host had it, Python's SIGINT handler still working,
        # and its floating point untouched
        code = r"""
import os, signal, sys, time
WINDOWS = os.name == "nt"           # no SIGPIPE, no /proc, and os.kill(SIGINT) ends a process there
if not WINDOWS:
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
def masks():
    if WINDOWS:
        return [signal.getsignal(s) for s in (signal.SIGINT, signal.SIGTERM, signal.SIGBREAK)]
    return [l for l in open("/proc/self/status") if l.startswith(("SigIgn", "SigCgt", "SigBlk"))]
before, handler = masks(), signal.getsignal(signal.SIGINT)
sys.path.insert(0, sys.argv[1])
import mvmini
db = mvmini.open_folder(sys.argv[2])
db.create_file("S")
db.write("S", "1", "x")
assert masks() == before, (before, masks())
assert signal.getsignal(signal.SIGINT) is handler
assert str(float("inf") - float("inf")) == "nan" and 1e308 * 10 == float("inf")
try:
    if WINDOWS:
        signal.raise_signal(signal.SIGINT)
    else:
        os.kill(os.getpid(), signal.SIGINT)
    time.sleep(2)
    print("no KeyboardInterrupt")
except KeyboardInterrupt:
    print("KeyboardInterrupt")
db.close()
"""
        r = subprocess.run([sys.executable, "-c", code, HERE, os.path.join(self.tmp, "db")],
                           capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), "KeyboardInterrupt")

    def test_no_library(self):
        # without the library: open_folder says so, connect works as ever
        srv = Server(self.tmp, "nl")
        self.addCleanup(srv.stop)
        code = r"""
import os, sys
sys.path.insert(0, sys.argv[1])
import mvmini
assert mvmini.library_path() is None
with mvmini.connect(sys.argv[3], sys.argv[4]) as db:
    db.ping()
print("ctypes" in sys.modules)              # the network needs nothing of it
try:
    mvmini.open_folder(sys.argv[2])
    print("opened?")
except mvmini.MvError as e:
    print(e.status, ("libmvmini.dll" in e.message and "build.ps1" in e.message) if os.name == "nt" else
                    ("libmvmini.so" in e.message and "./build.sh" in e.message))
"""
        env = dict(os.environ, MVMINI_LIB=os.path.join(self.tmp, "none", "libmvmini.so"))
        r = subprocess.run([sys.executable, "-c", code, HERE, os.path.join(self.tmp, "db"), srv.where, TOKEN],
                           capture_output=True, text=True, env=env, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.split("\n")[:2], ["False", "%d True" % mvmini.MV_NOT_OPEN])


class UnixSocketTests(unittest.TestCase):
    @unittest.skipUnless(WINDOWS, "Windows only")
    def test_unix_socket_refused(self):
        with self.assertRaises(mvmini.MvError) as e:
            mvmini.connect("unix:" + os.path.join(tempfile.gettempdir(), "x.sock"))
        self.assertIn("not available on Windows", e.exception.message)

    @unittest.skipIf(WINDOWS, "no unix: sockets on Windows")
    def test_unix_socket(self):
        tmp = tempfile.mkdtemp(prefix="mvmini-py-")
        self.addCleanup(shutil.rmtree, tmp, True)
        srv = Server(tmp, "udb", unix=True)
        self.addCleanup(srv.stop)
        with mvmini.connect(srv.where) as db:       # no token: the kernel says who connects
            db.create_file("U")
            db.write("U", "1", "over a socket")
            self.assertEqual(db.read("U", "1"), "over a socket")


@unittest.skipUnless(shutil.which("openssl"), "openssl makes the test certificate")
class TlsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="mvmini-py-")
        cls.crt, key = os.path.join(cls.tmp, "srv.crt"), os.path.join(cls.tmp, "srv.key")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                        "-nodes", "-keyout", key, "-out", cls.crt, "-days", "2", "-subj", "/CN=py-test",
                        "-addext", "subjectAltName=IP:127.0.0.1,DNS:localhost"],
                       check=True, capture_output=True)
        os.chmod(key, 0o600)
        cls.srv = Server(cls.tmp, "tdb", extra=["--tls-cert", cls.crt, "--tls-key", key])

    @classmethod
    def tearDownClass(cls):
        cls.srv.stop()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_tls(self):
        with mvmini.connect("tls:" + self.srv.where, TOKEN, ca_file=self.crt) as db:
            db.create_file("T")
            db.write("T", "1", "secret")
            self.assertEqual(db.read("T", "1"), "secret")
            db.reconnect()                          # keeps TLS
            self.assertEqual(db.read("T", "1"), "secret")
        with mvmini.connect("tls:localhost:%d" % self.srv.port, TOKEN, ca_file=self.crt) as db:
            db.ping()

    def test_tls_refusals(self):
        with self.assertRaises(mvmini.ConnectionLost):
            mvmini.connect("tls:" + self.srv.where, TOKEN)                 # not a trusted root
        with self.assertRaises(mvmini.ConnectionLost):
            mvmini.connect("tls:" + self.srv.where, TOKEN, ca_file=self.crt, server_name="db.example.com")
        with self.assertRaises(mvmini.MvError):
            mvmini.connect(self.srv.where, TOKEN, timeout=3)               # no TLS: the server refuses


if __name__ == "__main__":
    unittest.main(verbosity=1)
