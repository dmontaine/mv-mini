#!/usr/bin/env bash
# Installs an MV Mini release.
#
#   ./install.sh [--prefix DIR] [--pascal-dir DIR] [--python-dir DIR] [--lua-dir DIR]
#                [--tiko DIR] [--tiko-options OPTS] [--build]
#                [--no-programs] [--no-pascal] [--no-python] [--no-lua] [--no-tiko]
#                [--no-test] [--no-parity]
#
#   build     bin/ is built with ./build.sh (Free Pascal: sudo apt install fpc) when it is missing,
#             or always with --build; otherwise the prebuilt linux x86-64 programs in bin/ are used
#   programs  into DIR (--prefix, default ~/.local/bin):
#               mvmini-server  mvmini-custom-server (the server with the example extensions in it)
#               mvcsv  mvdict  mvbank  mvmini-library  mvmini-dump  mvmini-bench  mvmini-contacts
#               mvmini-hello  mvmini-marks  mvmini-dates  mvmini-counter  mvmini-example-client
#               mvmini-browser (the Lazarus record browser, when it was built)
#   pascal    the units and the Lazarus package -> DIR (--pascal-dir, default
#             ~/.local/lib/mvmini-pascal), laid out as here: mvmini/ (the units and
#             mvmini_client.lpk), extensions/, server/, programs/, examples/, lazarus/mvbrowser/.
#             Build against it with  fpc -FuDIR/mvmini prog.pas ; in Lazarus, open
#             DIR/mvmini/mvmini_client.lpk once and add mvmini_client to the project.
#   lua       clients/lua -> DIR (--lua-dir, default ~/.local/lib/mvmini-lua): the Lua client
#             (mvmini.lua, mvrec.lua), mvserver.lua -- which mvmini-server --lua-dir finds there
#             by itself, as ../lib/mvmini-lua beside it -- the nginx gateway (mvmini_http.lua,
#             nginx/mvmini.conf) and examples/ (extensions/lua).  Copied even without Lua: the
#             server loads Lua 5.4 only when --lua-dir is given.
#   python    clients/python -> DIR (--python-dir, default ~/.local/lib/mvmini-python): the
#             client module mvmini.py and its programs; `import mvmini` works in any python3
#             (a mvmini.pth in your user site-packages), and each program has a command:
#               mvmini-py-hello  mvmini-py-library  mvmini-py-mvcsv ...  (links in --prefix)
#   tiko      only when a tiko toolchain is found (--tiko DIR, $TIKO_DIR, default ~/tiko-lang):
#             the tiko client module goes into TIKO/pkg/vendor/mvmini (#import "vendor/mvmini")
#             and its programs, built with tiko unless clients/tiko/bin has them, are installed
#             as mvmini-tiko-hello  mvmini-tiko-library ... in --prefix.  --tiko-options OPTS (or
#             $TIKO_OPTIONS) is handed to `tiko build --options`, e.g. "-p DIR" for a library path.
#   test      at the end: bin/selftest (in a temporary folder), the Pascal client tests, the
#             Python tests, the Lua tests (with lua5.4 and LuaSocket), the tiko client's tests
#             (when built), then tests/parity/run.sh if this tree has it (development only; skip it
#             with --no-parity).  Each starts its own servers and stops them.
#
# Everything installed is listed in ~/.local/share/mvmini/install-manifest, which
# ./uninstall.sh reads to take it all away again.  Nothing else is changed, and nothing
# needs root.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
prefix="$HOME/.local/bin"
tiko="${TIKO_DIR:-${TIKO_HOME:-$HOME/tiko-lang}}"
tikoopts="${TIKO_OPTIONS:-}"
pydir="$HOME/.local/lib/mvmini-python"
luadir="$HOME/.local/lib/mvmini-lua"
pasdir="$HOME/.local/lib/mvmini-pascal"
build=0 programs=1 pascal=1 python=1 lua=1 tikoc=1 test=1 parity=1

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix)       prefix="$2"; shift ;;
        --pascal-dir)   pasdir="$2"; shift ;;
        --python-dir)   pydir="$2"; shift ;;
        --lua-dir)      luadir="$2"; shift ;;
        --tiko)         tiko="$2"; shift ;;
        --tiko-options) tikoopts="$2"; shift ;;
        --build)        build=1 ;;
        --no-programs)  programs=0 ;;
        --no-pascal)    pascal=0 ;;
        --no-python)    python=0 ;;
        --no-lua)       lua=0 ;;
        --no-tiko)      tikoc=0 ;;
        --no-test)      test=0 ;;
        --no-parity)    parity=0 ;;
        -h|--help)      sed -n '2,46p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "install.sh: unknown option $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
done
case "$prefix" in /*) ;; *) prefix="$PWD/$prefix" ;; esac

say() { printf '  %s\n' "$*"; }

# what is installed, one path a line, for uninstall.sh (an earlier install's list is kept,
# so installing twice with different options still uninstalls everything)
manifest_dir="${XDG_DATA_HOME:-$HOME/.local/share}/mvmini"
manifest="$manifest_dir/install-manifest"
mkdir -p "$manifest_dir"
touch "$manifest"
installed() { for p in "$@"; do grep -qxF "$p" "$manifest" || printf '%s\n' "$p" >> "$manifest"; done; }
echo "MV Mini $(sed -n "s/^ *MVMINI_VERSION *= *'\([^']*\)'.*/\1/p" "$here/mvmini/mvmini.pas")"

# ---- build, if asked or needed
if [ "$build" = 0 ]; then
    for p in mvmini-server custom-server test_mvmini libmvmini.so; do [ -x "$here/bin/$p" ] || build=1; done
    if [ "$build" = 0 ] && [ "$(uname -s)-$(uname -m)" != "Linux-x86_64" ]; then
        echo "install.sh: the prebuilt programs are for x86-64 Linux; use --build" >&2; exit 1
    fi
fi
if [ "$build" = 1 ]; then
    command -v fpc >/dev/null || { echo "install.sh: MV Mini is built with Free Pascal: sudo apt install fpc" >&2; exit 1; }
    say "building with Free Pascal ..."
    "$here/build.sh" >"$here/bin-build.log" 2>&1 || { cat "$here/bin-build.log" >&2; echo "install.sh: the build failed" >&2; exit 1; }
    say "$(grep '^built:' "$here/bin-build.log" | tr '\n' ' ')"
    rm -f "$here/bin-build.log"
fi

# a program's installed name: the mv* tools keep theirs, the others get mvmini-, _ becomes -
cmdname() {
    case "$1" in
        mvmini-server|mvcsv|mvdict|mvbank) echo "$1" ;;
        custom-server) echo mvmini-custom-server ;;
        mvbrowser)     echo mvmini-browser ;;
        *)             echo "mvmini-$(printf '%s' "$1" | tr _ -)" ;;
    esac
}

# ---- the programs
if [ "$programs" = 1 ]; then
    mkdir -p "$prefix"
    # earlier releases linked the Pascal client's programs as mvmini-pas-*: gone now
    for p in "$prefix"/mvmini-pas-*; do [ -L "$p" ] && rm -f "$p"; done
    names=""
    progs="mvmini-server custom-server"
    for f in "$here"/programs/*.pas; do [ -e "$f" ] && progs="$progs $(basename "$f" .pas)"; done
    [ -x "$here/bin/mvbrowser" ] && progs="$progs mvbrowser"
    for p in $progs; do
        [ -x "$here/bin/$p" ] || { say "programs  (bin/$p is missing: not installed)"; continue; }
        n="$(cmdname "$p")"
        install -m 755 "$here/bin/$p" "$prefix/$n"
        [ "$p" = mvbrowser ] && { command -v strip >/dev/null && strip "$prefix/$n" 2>/dev/null || true; }
        installed "$prefix/$n"
        names="$names $n"
    done
    say "programs  $prefix:$names"
    case ":$PATH:" in *":$prefix:"*) ;; *) say "          ($prefix is not on your PATH)" ;; esac
fi

# ---- the Pascal units, the Lazarus package and the sources to start from
if [ "$pascal" = 1 ]; then
    rm -rf "${pasdir:?}"
    mkdir -p "$pasdir"
    ( cd "$here" && for d in mvmini libmvmini extensions server programs examples lazarus; do
          [ -d "$d" ] || continue
          find "$d" -type f \( -name '*.pas' -o -name '*.lpk' -o -name '*.lpi' -o -name '*.lpr' -o -name '*.lfm' -o -name '*.lua' -o -name '*.h' -o -name '*.c' \) \
               -not -path '*/bin/*' -not -path '*/lib/*' -not -path '*/backup/*' -print
      done ) | while IFS= read -r f; do
        mkdir -p "$pasdir/$(dirname "$f")"
        install -m 644 "$here/$f" "$pasdir/$f"
    done
    install -m 644 "$here/LICENSE" "$pasdir/"
    installed "$pasdir"
    say "pascal    $pasdir    (fpc -Fu$pasdir/mvmini; Lazarus: $pasdir/mvmini/mvmini_client.lpk)"
fi

# ---- the Python client and its programs
if [ "$python" = 1 ]; then
    if command -v python3 >/dev/null && python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
        rm -rf "${pydir:?}"
        mkdir -p "$pydir/programs"
        install -m 644 "$here/clients/python/mvmini.py" "$here/clients/python/README.md" "$here/LICENSE" "$pydir/"
        install -m 755 "$here"/clients/python/programs/*.py "$pydir/programs/"
        if [ -f "$here/bin/libmvmini.so" ]; then
            install -m 755 "$here/bin/libmvmini.so" "$pydir/"
            say "          embedded: $pydir/libmvmini.so (mvmini.open_folder)"
        else
            say "          (no bin/libmvmini.so: open_folder unavailable; ./build.sh makes it)"
        fi
        installed "$pydir"
        mkdir -p "$prefix"
        names=""
        for f in "$pydir"/programs/*.py; do
            n="mvmini-py-$(basename "$f" .py | tr _ -)"
            ln -sfn "$f" "$prefix/$n"
            installed "$prefix/$n"
            names="$names $n"
        done
        site="$(python3 -m site --user-site 2>/dev/null || true)"
        if [ -n "$site" ] && python3 -c 'import site, sys; sys.exit(not site.ENABLE_USER_SITE)'; then
            mkdir -p "$site"
            printf '%s\n' "$pydir" > "$site/mvmini.pth"
            installed "$site/mvmini.pth"
            say "python    $pydir    (import mvmini; $site/mvmini.pth)"
        else
            say "python    $pydir    (add it to PYTHONPATH to import mvmini)"
        fi
        say "          $prefix:$names"
    else
        python=0
        say "python    skipped: no python3 3.8 or later"
    fi
fi

# ---- the Lua client, the server's Lua side and the nginx gateway
if [ "$lua" = 1 ]; then
    rm -rf "${luadir:?}"
    mkdir -p "$luadir/nginx" "$luadir/examples"
    install -m 644 "$here"/clients/lua/mvrec.lua "$here"/clients/lua/mvmini.lua "$here"/clients/lua/mvserver.lua \
                   "$here"/clients/lua/mvmini_http.lua "$here"/clients/lua/README.md "$here/LICENSE" "$luadir/"
    install -m 644 "$here"/clients/lua/nginx/mvmini.conf "$luadir/nginx/"
    install -m 644 "$here"/extensions/lua/*.lua "$luadir/examples/"
    installed "$luadir"
    say "lua       $luadir    (package.path \"$luadir/?.lua\"; mvmini-server --lua-dir finds it)"
    if [ "$programs" = 1 ] && [ "$(cd "$luadir/.." && pwd)" != "$(cd "$prefix/.." && pwd)/lib" ]; then
        say "          (not beside $prefix: give mvmini-server --lua-path $luadir)"
    fi
fi

# ---- the tiko client, when there is a tiko toolchain
tikobuilt=0
if [ "$tikoc" = 1 ]; then
    tc="$here/clients/tiko"
    if [ ! -d "$tc" ]; then
        say "tiko      skipped: no clients/tiko in this release"
    elif [ ! -d "$tiko/pkg/vendor" ] || [ ! -x "$tiko/bin/tiko" ]; then
        say "tiko      skipped: no tiko toolchain at $tiko (use --tiko DIR)"
    else
        # the module, into the toolchain
        if [ -x "$tc/install-into-tiko.sh" ] || [ -f "$tc/install-into-tiko.sh" ]; then
            sh "$tc/install-into-tiko.sh" "$tiko" >/dev/null
        else
            rm -rf "$tiko/pkg/vendor/mvmini"; mkdir -p "$tiko/pkg/vendor/mvmini"
            cp "$tc"/mvmini/*.tiko "$tiko/pkg/vendor/mvmini/"
        fi
        installed "$tiko/pkg/vendor/mvmini"
        say "tiko      $tiko/pkg/vendor/mvmini    (#import \"vendor/mvmini\")"
        # the programs: built with tiko when asked or missing
        need=$build
        [ -x "$tc/bin/hello" ] && [ -x "$tc/bin/test_mvmini" ] || need=1
        if [ "$need" = 1 ]; then
            if command -v clang >/dev/null; then
                say "tiko      building the tiko client's programs ..."
                if ( cd "$tc" && if [ -n "$tikoopts" ]; then "$tiko/bin/tiko" build --options "$tikoopts"; else "$tiko/bin/tiko" build; fi ) \
                       >"$tc/build.log" 2>&1; then
                    rm -f "$tc/build.log"
                else
                    say "tiko      the build failed (see $tc/build.log; --tiko-options \"-p DIR\" gives a library path)"
                fi
            else
                say "tiko      programs not built: tiko needs clang (sudo apt install clang)"
            fi
        fi
        [ -x "$tc/bin/test_mvmini" ] && tikobuilt=1
        if [ "$programs" = 1 ] && [ -d "$tc/bin" ]; then
            names=""
            mkdir -p "$prefix"
            for f in "$tc"/bin/*; do
                b="$(basename "$f")"
                [ -f "$f" ] && [ -x "$f" ] && [ "$b" != test_mvmini ] || continue
                n="mvmini-tiko-$(printf '%s' "$b" | tr _ -)"
                install -m 755 "$f" "$prefix/$n"
                installed "$prefix/$n"
                names="$names $n"
            done
            [ -n "$names" ] && say "          $prefix:$names"
        fi
    fi
fi

# ---- the tests
if [ "$test" = 1 ]; then
    export MVMINI_SERVER="$here/bin/mvmini-server"
    check() {   # check LABEL OUTPUT-LAST-LINE: passes on "... 0 failed" or unittest's "OK"
        say "$1  $2"
        case "$2" in *" 0 failed"*|OK|"OK "*) ;; *) echo "install.sh: $1 failed" >&2; exit 1 ;; esac
    }
    if [ -x "$here/bin/selftest" ]; then
        check "selftest " "$( (cd "$(mktemp -d)" && "$here/bin/selftest") 2>&1 | tail -1 || true)"
    fi
    check "pascal   " "$("$here/bin/test_mvmini" 2>&1 | tail -1 || true)"
    if [ "$python" = 1 ]; then
        check "python   " "$(python3 "$here/clients/python/test_mvmini.py" 2>&1 | tail -1 || true)"
    fi
    if [ "$lua" = 1 ] && command -v lua5.4 >/dev/null && lua5.4 -e 'require "socket"' 2>/dev/null; then
        check "lua      " "$(lua5.4 "$here/clients/lua/test_mvmini.lua" 2>&1 | tail -1 || true)"
    elif [ "$lua" = 1 ]; then
        say "lua       tests skipped: no lua5.4 with LuaSocket (sudo apt install lua5.4 lua-socket)"
    fi
    if [ "$tikobuilt" = 1 ]; then
        check "tiko     " "$("$here/clients/tiko/bin/test_mvmini" 2>&1 | tail -1 || true)"
    fi
    if [ "$parity" = 1 ] && [ -x "$here/tests/parity/run.sh" ]; then
        result="$("$here/tests/parity/run.sh" 2>&1 | tail -1 || true)"
        say "parity    $result"
        case "$result" in skipped*|*" 0 failed"*) ;; *) echo "install.sh: the parity suite failed (tests/parity/run.sh)" >&2; exit 1 ;; esac
    fi
fi

echo "done.  The book: $here/book/Using-MV-Mini.pdf    To remove it all: $here/uninstall.sh"
