#!/usr/bin/env bash
# run-all.sh -- runs every example's run.sh in turn and says which passed.
#   examples/nginx/run-all.sh                  (after ./build.sh; nginx with the Lua and stream modules)
#   MVMINI_NGINX_WORK=DIR examples/nginx/run-all.sh    keeps each example's scratch folder in DIR
set -uo pipefail
cd "$(dirname "$0")"
failed=()
for ex in tls-stream several-databases json-gateway access-control web-page limits unix-socket systemd; do
    echo "== $ex"
    ./"$ex"/run.sh || failed+=("$ex")
done
echo
if [ ${#failed[@]} -eq 0 ]; then echo "all examples passed"; else echo "FAILED: ${failed[*]}"; exit 1; fi
