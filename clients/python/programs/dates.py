#!/usr/bin/env python3
"""dates -- the conversion codes, both ways.  Internal dates are days since 31 Dec 1967,
times are seconds since midnight, decimals are scaled integers.  (No server needed.)

    dates.py            -h or --help prints this usage"""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402


mvmini.check_args("dates.py", 0)


def conv(fn, name, value, code):
    try:
        r = mvmini.show_marks(fn(value, code))
    except mvmini.MvError as e:
        r = "(%s)" % mvmini.status_text(e.status)
    print("%s( %s, %s ) = %s" % (name, mvmini.pad_text('"%s"' % mvmini.show_marks(value), 16),
                                 mvmini.pad_text('"%s"' % code, 7), r))


def out(value, code):
    conv(mvmini.oconv, "OConv", value, code)


def in_(value, code):
    conv(mvmini.iconv, "IConv", value, code)


today = str(mvmini.today())
print("today is day " + today)
print()
for code in ("D", "D4/", "D4/E", "D2-", "DISO"):
    out(today, code)
out("0", "D")
in_("1969-07-20", "DISO")
in_("07/20/69", "D2/")
in_("20 JUL 1969", "D")
in_("02/30/2026", "D4/")
print()
out("45296", "MT")
out("45296", "MTS")
in_("12:34:56", "MT")
print()
out("1234567", "MD2")
out("1234567", "MD2,")
out("-5", "MD2")
in_("1,234.567", "MD2")
print()
out("ada LOVELACE", "MCT")
out("Ada", "MCU")
out("100" + mvmini.VM + "250", "MD2")
