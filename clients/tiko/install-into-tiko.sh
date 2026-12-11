#!/bin/sh
# Installs the tiko client of MV Mini (the mvmini/ module beside this script) into a tiko
# toolchain, beside vendor/libpq and vendor/mariadb, so any tiko program can write
#     #import "vendor/mvmini"
# with nothing in its tiko.toml, and reach mvmini-server.
#
#   ./install-into-tiko.sh [TIKO_DIR]        (default: $TIKO_DIR, else ~/tiko-lang)
#   ./install-into-tiko.sh --uninstall [TIKO_DIR]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
remove=no
if [ "${1:-}" = "--uninstall" ]; then
    remove=yes
    shift
fi
tiko=${1:-${TIKO_DIR:-$HOME/tiko-lang}}
dest="$tiko/pkg/vendor/mvmini"
[ -d "$tiko/pkg/vendor" ] || { echo "no tiko toolchain at $tiko (no pkg/vendor in it)" >&2; exit 1; }
if [ $remove = yes ]; then
    rm -rf "$dest"
    echo "removed: $dest"
    exit 0
fi
[ -f "$here/mvmini/database.tiko" ] || { echo "no client module at $here/mvmini" >&2; exit 1; }
rm -rf "$dest"
mkdir -p "$dest"
cp "$here"/mvmini/*.tiko "$dest/"
for lic in "$here/LICENSE" "$here/../../LICENSE"; do
    if [ -f "$lic" ]; then
        cp "$lic" "$dest/LICENSE"
        break
    fi
done
echo "installed: $dest"
echo "use it with:  #import \"vendor/mvmini\""
