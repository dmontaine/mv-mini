#!/usr/bin/env bash
# Builds dist/mvmini-VERSION.zip: the sources, the prebuilt linux x86-64 programs (bin/, without
# the compiled units), the book and the docs.  VERSION is MVMINI_VERSION in mvmini/mvmini.pas.
#   ./make-release.sh            (after ./build.sh and book/make-book.sh)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
ver="$(sed -n "s/^ *MVMINI_VERSION *= *'\([^']*\)'.*/\1/p" "$here/mvmini/mvmini.pas")"
[ -n "$ver" ] || { echo "make-release.sh: no MVMINI_VERSION in mvmini/mvmini.pas" >&2; exit 1; }
name="mvmini-$ver"
stage="$(mktemp -d)"; trap 'rm -rf "$stage"' EXIT
dst="$stage/$name"
mkdir -p "$dst"

cd "$here"
[ -x bin/mvmini-server ] || { echo "make-release.sh: no bin/mvmini-server: run ./build.sh first" >&2; exit 1; }
for d in mvmini libmvmini server extensions examples programs tests lazarus service clients measurements; do
    [ -d "$d" ] && cp -r "$d" "$dst/"
done
mkdir -p "$dst/book" "$dst/bin"
cp book/book.src.html book/assemble.py book/make-book.sh book/library-session.txt book/people.csv \
   book/mvbrowser.png book/Using-MV-Mini.pdf "$dst/book/"
# the programs build.sh made, not its units or logs
find bin -maxdepth 1 -type f -perm -u+x -exec cp {} "$dst/bin/" \;
cp README.md CHANGES.md build.sh install.sh uninstall.sh make-release.sh "$dst/"
for f in LICENSE LICENSE-docs; do [ -f "$f" ] && cp "$f" "$dst/"; done

# no build leftovers or data folders from running things in the tree
find "$dst" -name __pycache__ -prune -exec rm -rf {} +
find "$dst" \( -name bin -o -name lib -o -name backup -o -name out \) -type d -not -path "$dst/bin" -prune -exec rm -rf {} +
find "$dst" \( -name '*.mvf' -o -name '*.mvj' -o -name '*.sock' -o -name 'mvmini.lock' -o -name '*.o' -o -name '*.ppu' \
               -o -name '*.compiled' -o -name 'build.log' -o -name '*.log' -o -name '*-data' \) -prune -exec rm -rf {} +
# the tiko client's programs are built with tiko on the user's machine (install.sh does it)
rm -rf "${dst:?}/clients/tiko/bin"

mkdir -p "$here/dist"
rm -f "$here/dist/$name.zip"
if command -v zip >/dev/null; then
    ( cd "$stage" && zip -qr -X -y "$here/dist/$name.zip" "$name" )
else                                        # no zip: Python's zipfile keeps the permissions too
    ( cd "$stage" && python3 -m zipfile -c "$here/dist/$name.zip" "$name" )
fi
# the download page's README, beside the zip
[ -f release/README.md ] && cp release/README.md "$here/dist/README.md"
echo "release: $here/dist/$name.zip ($(du -h "$here/dist/$name.zip" | cut -f1))"
