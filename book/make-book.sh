#!/usr/bin/env bash
# Builds book/Using-MV-Mini.pdf: runs the programs to capture their real output, puts the
# sources and the output into book.src.html, and prints that to PDF with headless Chrome.
#   book/make-book.sh            (after ./build.sh; needs python3 and google-chrome or chromium)
# The servers it starts use ports 7951-7953 on loopback, and are stopped before it ends.
set -euo pipefail
BOOK="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$BOOK")"
BIN="$ROOT/bin"
OUT="$BOOK/out"
rm -rf "$OUT"; mkdir -p "$OUT"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

run() { local name="$1"; shift; { echo "\$ $*"; "$@" 2>&1; } > "$OUT/$name.txt" || true; }

run hello  "$BIN/hello"
sed -i "s|$BIN/||" "$OUT/hello.txt"
"$BIN/marks"  > "$OUT/marks.txt"
"$BIN/dates"  > "$OUT/dates.txt"
"$BIN/dump" ./hello-data GREETINGS > "$OUT/dump.txt"
"$BIN/library" ./library-data < "$BOOK/library-session.txt" > "$OUT/library.txt"
cp "$BOOK/people.csv" .
{ echo '$ cat people.csv'; cat people.csv
  echo '$ mvcsv import ./crm PEOPLE people.csv'; "$BIN/mvcsv" import ./crm PEOPLE people.csv
  echo '$ mvcsv export ./crm PEOPLE'; "$BIN/mvcsv" export ./crm PEOPLE
  echo '$ mvcsv export ./crm PEOPLE --json'; "$BIN/mvcsv" export ./crm PEOPLE --json; } > "$OUT/mvcsv.txt"
"$BIN/dump" ./crm PEOPLE > "$OUT/mvcsv-dump.txt"
{ echo '$ mvdict ./crm PEOPLE list'; "$BIN/mvdict" ./crm PEOPLE list
  echo '$ mvdict ./crm PEOPLE rename NOTE REMARK'; "$BIN/mvdict" ./crm PEOPLE rename NOTE REMARK
  echo '$ mvdict ./crm PEOPLE conv BORN D4/ D4/'; "$BIN/mvdict" ./crm PEOPLE conv BORN D4/ D4/
  echo '$ mvdict ./crm PEOPLE check'; "$BIN/mvdict" ./crm PEOPLE check || true
  echo '$ mvdict ./crm PEOPLE export'; "$BIN/mvdict" ./crm PEOPLE export | sed 's/\t/  →  /g'; } > "$OUT/mvdict.txt"
{ echo '$ mvbank --workers 8 --seconds 3'; "$BIN/mvbank" --workers 8 --seconds 3 --port 7951 2>&1 | grep -v '^mvmini-server'; } > "$OUT/mvbank.txt"
{ echo '$ mvbank --workers 8 --seconds 3 --server-side'; "$BIN/mvbank" --workers 8 --seconds 3 --port 7952 --server-side 2>&1 | grep -v '^mvmini-server'; } > "$OUT/mvbank-server.txt"

# five counters at once against one server, each adding 200: none of the 1000 increments is lost
export MVMINI_TOKEN="book-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
"$BIN/mvmini-server" ./counter-data --port 7953 > counter-server.log 2>&1 &
srv=$!
for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/7953) 2>/dev/null && break; sleep 0.05; done
pids=()
for i in 1 2 3 4 5; do "$BIN/counter" 200 127.0.0.1:7953 > "counter-$i.txt" 2>&1 & pids+=($!); done
wait "${pids[@]}" || true
kill "$srv"; wait "$srv" 2>/dev/null || true
sort -t' ' -k7 -n counter-[1-5].txt > "$OUT/counter.txt"
unset MVMINI_TOKEN

python3 "$BOOK/assemble.py" "$BOOK/book.src.html" "$BOOK/Using-MV-Mini.html" "$ROOT"
CHROME="$(command -v google-chrome || command -v chromium || command -v chromium-browser)"
"$CHROME" --headless --disable-gpu --no-pdf-header-footer --generate-pdf-document-outline \
          --print-to-pdf="$BOOK/Using-MV-Mini.pdf" "file://$BOOK/Using-MV-Mini.html" 2>/dev/null
echo "book: $BOOK/Using-MV-Mini.pdf"
