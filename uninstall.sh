#!/usr/bin/env bash
# Removes what ./install.sh installed.
#
#   ./uninstall.sh [--dry-run] [--prefix DIR] [--pascal-dir DIR] [--python-dir DIR] [--lua-dir DIR]
#                  [--tiko DIR]
#
#   It reads the list install.sh keeps (~/.local/share/mvmini/install-manifest) and removes
#   each thing on it: the programs, the Pascal folder, the Python client with its commands and
#   mvmini.pth, the Lua folder, the tiko client's commands and its module in the tiko toolchain
#   (TIKO/pkg/vendor/mvmini).  Without that list (an install from before it existed) it removes
#   the same things from the default places, or from those given with --prefix, --pascal-dir,
#   --python-dir, --lua-dir and --tiko, as install.sh would have put them.
#   Earlier releases' names go too: the mvmini-pas-* commands in --prefix.
#   --dry-run   only says what it would remove
#
# Your data is never touched: no folder of MV Mini files is removed, nor this unpacked release.
set -euo pipefail
prefix="$HOME/.local/bin"
tiko="${TIKO_DIR:-${TIKO_HOME:-$HOME/tiko-lang}}"
pydir="$HOME/.local/lib/mvmini-python"
luadir="$HOME/.local/lib/mvmini-lua"
pasdir="$HOME/.local/lib/mvmini-pascal"
dry=0
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)    dry=1 ;;
        --prefix)     prefix="$2"; shift ;;
        --pascal-dir) pasdir="$2"; shift ;;
        --python-dir) pydir="$2"; shift ;;
        --lua-dir)    luadir="$2"; shift ;;
        --tiko)       tiko="$2"; shift ;;
        -h|--help)    sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "uninstall.sh: unknown option $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
done

# the programs install.sh names (its cmdname), for the case without a list
progs="mvmini-server mvmini-custom-server mvcsv mvdict mvbank mvmini-library mvmini-dump mvmini-bench
       mvmini-contacts mvmini-hello mvmini-marks mvmini-dates mvmini-counter mvmini-example-client mvmini-browser"

manifest="${XDG_DATA_HOME:-$HOME/.local/share}/mvmini/install-manifest"
paths=()
if [ -f "$manifest" ]; then
    while IFS= read -r p; do [ -n "$p" ] && paths+=("$p"); done < "$manifest"
else
    for p in $progs; do paths+=("$prefix/$p"); done
    for p in "$prefix"/mvmini-py-* "$prefix"/mvmini-tiko-*; do [ -e "$p" ] || [ -L "$p" ] && paths+=("$p"); done
    paths+=("$tiko/pkg/vendor/mvmini" "$pydir" "$luadir" "$pasdir")
    site="$(python3 -m site --user-site 2>/dev/null || true)"
    [ -n "$site" ] && paths+=("$site/mvmini.pth")
fi
# earlier releases: the Pascal client's programs were links mvmini-pas-* into the Pascal folder
for d in "$prefix" "$(cd "$(dirname "$pasdir")/../bin" 2>/dev/null && pwd || true)"; do
    [ -n "$d" ] || continue
    for p in "$d"/mvmini-pas-*; do [ -L "$p" ] && paths+=("$p"); done
done

# only what install.sh puts in place: a program, a link, mvmini.pth, or one of its folders
allowed() {
    local b; b="$(basename "$1")"
    case " $(echo $progs) " in *" $b "*) return 0 ;; esac
    case "$1" in
        */mvmini-py-*|*/mvmini-tiko-*|*/mvmini-pas-*) return 0 ;;
        */mvmini.pth|*/pkg/vendor/mvmini) return 0 ;;
        *) [ -d "$1" ] && { { [ -f "$1/mvmini.py" ] && [ -d "$1/programs" ]; } ||
                            { [ -f "$1/mvmini.lua" ] && [ -f "$1/mvserver.lua" ]; } ||
                            { [ -f "$1/mvmini/mvmini.pas" ] && [ -f "$1/mvmini/mvmini_client.lpk" ]; } ||
                            { [ -f "$1/mvmini.pas" ] && [ -f "$1/mvmini_client.lpk" ]; }; } ;;
    esac
}

removed=0
seen=" "
for p in "${paths[@]}"; do
    case "$seen" in *" $p "*) continue ;; esac
    seen="$seen$p "
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then continue; fi
    if ! allowed "$p"; then
        echo "  kept      $p  (not something install.sh makes)"
        continue
    fi
    if [ "$dry" = 1 ]; then
        echo "  would remove  $p"
    else
        rm -rf -- "${p:?}"
        echo "  removed   $p"
    fi
    removed=$((removed + 1))
done
if [ "$dry" = 0 ]; then
    rm -f -- "$manifest"
    rmdir -- "$(dirname "$manifest")" 2>/dev/null || true
fi
if [ "$removed" = 0 ]; then
    echo "uninstall.sh: nothing of MV Mini's is installed"
elif [ "$dry" = 1 ]; then
    echo "uninstall.sh: $removed to remove (nothing removed: --dry-run)"
else
    echo "uninstall.sh: done; your MV Mini data folders are untouched"
fi
