"""Fills book.src.html's markers, then writes the HTML the PDF is printed from.

    <!--INCLUDE path-->                the named file (relative to the project), HTML-escaped
    <!--INCLUDE path 12-40-->          lines 12 to 40 of it
    <!--INCLUDE path /FROM/../UNTIL/-->  from the first line holding FROM, up to (not including)
                                       the next line holding UNTIL; /FROM/..$ runs to the end.
                                       Text, not line numbers, so an edit above the part shown
                                       cannot shift it.
    <!--VERSION-->                     MVMINI_VERSION from mvmini/mvmini.pas

out/NAME.txt are the captured runs of make-book.sh.  A marker whose file or text is missing
stops the build: the book never shows a stale or empty example."""
import html, re, sys
src, dst, root = sys.argv[1:4]
text = open(src, encoding="utf-8").read()


def fail(msg):
    sys.exit("assemble: " + msg)


def show(m):
    path, rng = m.group(1), m.group(2)
    full = root + "/" + path if not path.startswith("out/") else root + "/book/" + path
    try:
        lines = open(full, encoding="utf-8").read().splitlines()
    except OSError as e:
        fail(f"{path}: {e.strerror}")
    if rng and rng[0] == "/":
        t = re.fullmatch(r"/(.+?)/\.\.(?:/(.+?)/|\$)", rng)
        if not t:
            fail(f"{path}: a range is /FROM/../UNTIL/ or /FROM/..$, not {rng}")
        a = next((i for i, ln in enumerate(lines) if t.group(1) in ln), None)
        if a is None:
            fail(f"{path}: no line holds {t.group(1)!r}")
        b = len(lines)
        if t.group(2):
            b = next((i for i in range(a + 1, len(lines)) if t.group(2) in lines[i]), None)
            if b is None:
                fail(f"{path}: no line after {t.group(1)!r} holds {t.group(2)!r}")
        lines = lines[a:b]
    elif rng:
        a, b = map(int, rng.split("-"))
        lines = lines[a - 1:b]
    while lines and not lines[-1].strip():
        lines.pop()
    if not lines:
        fail(f"{path} {rng or ''}: nothing to show")
    body = "\n".join(lines)
    # the marks are control characters: show them as the book does everywhere
    body = body.replace("\x1d", "^").replace("\x1e", "]").replace("\x1f", "\\")
    return html.escape(body, quote=False)


text, n = re.subn(r"<!--INCLUDE ([^ ]+?)(?: (\d+-\d+|/.+?/\.\.(?:/.+?/|\$)))?-->", show, text)
ver = re.search(r"MVMINI_VERSION\s*=\s*'([^']+)'", open(root + "/mvmini/mvmini.pas", encoding="utf-8").read())
if not ver:
    fail("no MVMINI_VERSION in mvmini/mvmini.pas")
text = text.replace("<!--VERSION-->", ver.group(1))
left = re.findall(r"<!--INCLUDE[^>]*-->", text)
if left:
    fail(f"markers not understood: {left}")
open(dst, "w", encoding="utf-8").write(text)
print(f"assemble: {n} includes, version {ver.group(1)}")
