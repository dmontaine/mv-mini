#!/usr/bin/env python3
"""marks -- the dynamic-array functions, one line each, with the marks shown as ^ ] \\
(no server needed: these run in the program)

    marks.py            -h or --help prints this usage"""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
import mvmini  # noqa: E402
from mvmini import FM, VM, SVM  # noqa: E402

mvmini.check_args("marks.py", 0)

rec = "Ada" + FM + "London" + VM + "Paris" + FM + "555-1" + SVM + "home" + VM + "555-2" + SVM + "work"


def show(label, value):
    print(mvmini.pad_text(label, 34) + mvmini.show_marks(str(value)))


show("the record", rec)
show("extract(rec, 2)", mvmini.extract(rec, 2))
show("extract(rec, 2, 2)", mvmini.extract(rec, 2, 2))
show("extract(rec, 3, 2, 1)", mvmini.extract(rec, 3, 2, 1))
show('replace(rec, 1, 0, 0, "Grace")', mvmini.replace(rec, 1, 0, 0, "Grace"))
show('replace(rec, 2, -1, 0, "Rome")', mvmini.replace(rec, 2, -1, 0, "Rome"))
show('replace(rec, 5, 0, 0, "x")', mvmini.replace(rec, 5, 0, 0, "x"))
show('insert(rec, 2, 1, 0, "Oslo")', mvmini.insert(rec, 2, 1, 0, "Oslo"))
show("remove(rec, 2, 1)", mvmini.remove(rec, 2, 1))
show("remove(rec, 3, 1, 2)", mvmini.remove(rec, 3, 1, 2))
show("dcount(field 2, VM)", mvmini.dcount(mvmini.extract(rec, 2), VM))
found, p = mvmini.locate("Paris", rec, 2)
if found:
    show('locate("Paris", rec, 2)', "value %d" % p)
found, p = mvmini.locate("Rome", rec, 2)
if not found:
    show('locate("Rome", rec, 2)', "not there; would go at %d" % p)
