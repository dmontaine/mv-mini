#!/usr/bin/env bash
# Builds MV Mini with Free Pascal into bin/: the server (mvmini-server), the server with the example
# extensions built in (custom-server), the engine as a C library (libmvmini.so, libmvmini/libmvmini.h: embedded
# MV Mini for Python, C and LuaJIT), the programs (programs/*.pas, examples/*.pas), the tests and, when
# Lazarus is installed, the record browser (mvbrowser).  Compiled units go to bin/units (the library's,
# position-independent, to bin/units/lib).
#
#   ./build.sh            build everything
#   ./build.sh test       build, then run the tests
#
# Needs fpc 3.2 (Debian: sudo apt install fpc); mvbrowser needs lazbuild (sudo apt install lazarus)
# and is skipped without it.  The library's C test (libmvmini/test_libmvmini.c) needs cc, and is skipped
# without it.  TLS needs OpenSSL 3 (libssl.so.3) at run time.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/bin"
mkdir -p "$out/units"
command -v fpc >/dev/null || { echo "build.sh: no fpc (sudo apt install fpc)" >&2; exit 1; }

# fpcc NAME SOURCE [options]: compile SOURCE into bin/NAME
fpcc() {
    local name="$1" src="$2"; shift 2
    rm -f "$out/$name"
    fpc -v0ew -O2 -Fu"$here/mvmini" -FU"$out/units" "$@" -o"$out/$name" "$src" \
        | grep -v '^Free Pascal\|^Copyright' || true
    [ -x "$out/$name" ] || { echo "build.sh: $name did not build" >&2; exit 1; }
    built="$built $name"
}

built=""
fpcc mvmini-server "$here/server/mvmini_server.pas"
fpcc custom-server "$here/server/custom_server.pas" -Fu"$here/extensions"
# the library's units are compiled apart, with -Cg (position-independent code); the RTL's units from
# Debian's fpc are already built that way on x86_64
mkdir -p "$out/units/lib"
fpcc libmvmini.so "$here/libmvmini/libmvmini.pas" -Cg -FU"$out/units/lib"
for f in "$here"/programs/*.pas "$here"/examples/*.pas; do
    [ -e "$f" ] && fpcc "$(basename "$f" .pas)" "$f" -Fu"$here/extensions"
done
for f in "$here"/tests/*.pas; do
    fpcc "$(basename "$f" .pas)" "$f" -Fu"$here/extensions" -Fu"$here/lazarus/mvbrowser"
done
echo "built:$built"
if command -v lazbuild >/dev/null; then
    lazbuild -q "$here/lazarus/mvbrowser/mvbrowser.lpi" >/dev/null 2>"$out/lazbuild.log" \
        && echo "built: mvbrowser (Lazarus)" \
        || { echo "build.sh: the Lazarus browser did not build; see bin/lazbuild.log" >&2; exit 1; }
else
    rm -f "$out/mvbrowser"                       # one from an earlier build would go into a release
    echo "(mvbrowser skipped: no lazbuild)"
fi
if [ "${1:-}" = "test" ]; then
    # at the same time (only selftest uses ports); each one's output when it has ended
    pids=() names=() bad=0
    for t in "$here"/tests/*.pas; do
        n="$(basename "$t" .pas)"
        "$out/$n" >"$out/$n.log" 2>&1 & pids+=($!); names+=("$n")
    done
    for i in "${!pids[@]}"; do
        wait "${pids[$i]}" || bad=1
        cat "$out/${names[$i]}.log"
    done
    [ "$bad" = 0 ] || { echo "build.sh: a test failed" >&2; exit 1; }
    if command -v cc >/dev/null; then
        cc -O2 -Wall -I"$here/libmvmini" "$here/libmvmini/test_libmvmini.c" -L"$out" -lmvmini -Wl,-rpath,'$ORIGIN' \
            -lpthread -o "$out/test_libmvmini"
        "$out/test_libmvmini"
    else
        echo "(test_libmvmini skipped: no cc)"
    fi
fi
