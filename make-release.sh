#!/usr/bin/env bash
# Builds dist/mvmini-VERSION.zip: the sources, the prebuilt linux x86-64 programs (bin/, without
# the compiled units), the book and the docs.  VERSION is MVMINI_VERSION in mvmini/mvmini.pas.
#   ./make-release.sh            (after ./build.sh and book/make-book.sh)
# Run it in the public tree that publish-github.sh makes: the sources come from git's index (nothing untracked),
# the programs from bin/ by name, and it refuses a private file or a path of this machine's user.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
ver="$(sed -n "s/^ *MVMINI_VERSION *= *'\([^']*\)'.*/\1/p" "$here/mvmini/mvmini.pas")"
[ -n "$ver" ] || { echo "make-release.sh: no MVMINI_VERSION in mvmini/mvmini.pas" >&2; exit 1; }
name="mvmini-$ver"
stage="$(mktemp -d)"; trap 'rm -rf "$stage"' EXIT
dst="$stage/$name"
mkdir -p "$dst"

cd "$here"
# run it in the public tree (publish-github.sh's output), with the programs built
for p in measurements website publish-github.sh DEVELOPMENT.md .claude; do
    [ -e "$p" ] && { echo "make-release.sh: $p is here: run it in the public tree that publish-github.sh makes" >&2; exit 1; }
done
# the sources come from git's index (publish-github.sh stages them there), and the files must match it
git diff --quiet || { echo "make-release.sh: files differ from what git has staged: git add or undo them first" >&2; exit 1; }
tree="$(git write-tree)"
[ -x bin/mvmini-server ] || { echo "make-release.sh: no bin/mvmini-server: run ./build.sh first" >&2; exit 1; }
# the sources: what git holds, nothing untracked
git archive "$tree" mvmini libmvmini server extensions examples programs tests lazarus service clients windows \
    book/book.src.html book/assemble.py book/make-book.sh book/library-session.txt book/people.csv \
    book/mvbrowser.png book/Using-MV-Mini.pdf LICENSE LICENSE-docs README.md CHANGES.md WINDOWS.md \
    build.sh build.ps1 build-dlls.ps1 install.sh uninstall.sh make-release.sh | tar -x -C "$dst"
mkdir -p "$dst/bin"
# the programs build.sh made, by name: not its units, logs or anything left from earlier builds
progs="mvmini-server custom-server libmvmini.so bench contacts counter dates dump example-client hello library
       marks mvbank mvcsv mvdict embedded selftest storetest modeltest browsertest test_mvmini"
for p in $progs; do
    [ -x "bin/$p" ] || { echo "make-release.sh: no bin/$p: run ./build.sh first" >&2; exit 1; }
    cp "bin/$p" "$dst/bin/"
done
if [ -x bin/mvbrowser ]; then                # Lazarus leaves debug info and its build paths in it
    cp bin/mvbrowser "$dst/bin/"; strip "$dst/bin/mvbrowser"
fi

# no build leftovers or data folders from running things in the tree
find "$dst" -name __pycache__ -prune -exec rm -rf {} +
find "$dst" \( -name bin -o -name lib -o -name backup -o -name out \) -type d -not -path "$dst/bin" -prune -exec rm -rf {} +
find "$dst" \( -name '*.mvf' -o -name '*.mvj' -o -name '*.mvx' -o -name '*.sock' -o -name 'mvmini.lock' -o -name '*.o' -o -name '*.ppu' \
               -o -name '*.compiled' -o -name 'build.log' -o -name '*.log' -o -name '*-data' \) -prune -exec rm -rf {} +
# the tiko client's programs are built with tiko on the user's machine (install.sh does it)
rm -rf "${dst:?}/clients/tiko/bin"

# the checks, as build.ps1 makes them: no path of this machine's user or its name in any file, one release in CHANGES.md
bad="$(grep -rlaF -e "$HOME/" -e "$(hostname)" "$dst" 2>/dev/null | sed "s|$stage/||" || true)"
[ -z "$bad" ] || { echo "make-release.sh: these files name this machine or its user:" >&2; echo "$bad" >&2; exit 1; }
[ "$(grep -c '^## ' "$dst/CHANGES.md")" -eq 1 ] && grep -q "^## .*$ver" "$dst/CHANGES.md" ||
    { echo "make-release.sh: CHANGES.md should hold one release, $ver (run it in the public tree)" >&2; exit 1; }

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
