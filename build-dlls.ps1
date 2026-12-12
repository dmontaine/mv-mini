# Builds, from their source releases, the DLLs MV Mini for Windows loads at run time, into bin\:
#   libcrypto-3-x64.dll, libssl-3-x64.dll   OpenSSL 3.5 (the long-term branch), for TLS
#   lua54.dll                               Lua 5.4, for Lua extensions
# with their licences beside them (LICENSE-OpenSSL.txt, Apache-2.0; LICENSE-Lua.txt, MIT).
#
#   .\build-dlls.ps1
#
# Needs MSYS2 (C:\msys64, or $env:MSYS2) with its UCRT64 gcc, make, perl and gnupg:
#   winget install MSYS2.MSYS2
#   C:\msys64\usr\bin\bash.exe -lc "pacman -S --needed mingw-w64-ucrt-x86_64-gcc make perl gnupg"
#
# The sources are downloaded into build-dlls\ (not kept in git) and checked before anything is
# built: each against the SHA-256 pinned below (taken from the project's own published checksum),
# and OpenSSL's also against its release signature, by the key doc/fingerprints.txt names.  To move
# to a new release, change the version and its SHA-256 here; the signature is checked anew.
#
# OpenSSL reads a settings file (openssl.cnf) from OPENSSLDIR, fixed when it is built.  A prebuilt
# DLL may name a folder any user can make (C:\usr\local\ssl, say) and so plant settings in; this one
# names a folder under Program Files, which only an administrator can make or change.  No engines,
# no legacy provider, no loadable modules: TLS 1.2 and 1.3 as MV Mini uses them.
#
# The DLLs need only Windows' own DLLs (the UCRT, on Windows 10 and later): gcc's runtime is linked
# in, and the script refuses a DLL that names any other.
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot

$OpenSslVersion = '3.5.10'
$OpenSslSha256 = '809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03'
$OpenSslKey = 'B146647E45A7B33947AB226B2A2C87D161692D40'      # "OpenSSL", doc/fingerprints.txt
$LuaVersion = '5.4.9'
$LuaSha256 = '2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6'
$OpenSslDir = 'C:/Program Files/Common Files/MV Mini/SSL'        # see OPENSSLDIR above
$OpenSslPrefix = 'C:/Program Files/MV Mini/OpenSSL'

$msys = if ($env:MSYS2) { $env:MSYS2 } else { 'C:\msys64' }
$bash = Join-Path $msys 'usr\bin\bash.exe'
if (-not (Test-Path $bash)) { throw "build-dlls.ps1: MSYS2 not found at $msys (winget install MSYS2.MSYS2, or set MSYS2)" }

$work = Join-Path $here 'build-dlls'
$out = Join-Path $here 'bin'
New-Item -ItemType Directory -Force (Join-Path $work 'src'), $out | Out-Null

# the build itself, in MSYS2's bash (UCRT64); paths are handed over in the environment
$env:MSYSTEM = 'UCRT64'
$env:CHERE_INVOKING = '1'
$env:MV_WORK = $work
$env:MV_OUT = $out
$env:OSSL_V = $OpenSslVersion; $env:OSSL_SHA = $OpenSslSha256; $env:OSSL_KEY = $OpenSslKey
$env:LUA_V = $LuaVersion; $env:LUA_SHA = $LuaSha256
$env:OSSL_DIR = $OpenSslDir; $env:OSSL_PREFIX = $OpenSslPrefix
$script = @'
set -euo pipefail
W=$(cygpath -u "$MV_WORK"); O=$(cygpath -u "$MV_OUT")
cd "$W/src"
fetch() {  # fetch FILE URL SHA256: download unless there, then check
  if [ ! -f "$1" ]; then curl -fsSL -o "$1.part" "$2"; mv "$1.part" "$1"; fi
  echo "$3 *$1" | sha256sum -c --quiet - || { echo "build-dlls: $1 does not match its SHA-256"; rm -f "$1"; exit 1; }
}
OSSL=openssl-$OSSL_V
fetch $OSSL.tar.gz https://github.com/openssl/openssl/releases/download/$OSSL/$OSSL.tar.gz "$OSSL_SHA"
[ -f $OSSL.tar.gz.asc ] || curl -fsSL -o $OSSL.tar.gz.asc https://github.com/openssl/openssl/releases/download/$OSSL/$OSSL.tar.gz.asc
export GNUPGHOME="$W/gnupg"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --quiet --list-keys "$OSSL_KEY" >/dev/null 2>&1 || \
  gpg --batch --quiet --keyserver hkps://keys.openpgp.org --recv-keys "$OSSL_KEY"
gpg --batch --status-fd 1 --verify $OSSL.tar.gz.asc $OSSL.tar.gz 2>/dev/null | grep -q "VALIDSIG .* $OSSL_KEY\$" || \
  { echo "build-dlls: the signature of $OSSL.tar.gz is not by $OSSL_KEY"; exit 1; }
echo "build-dlls: $OSSL.tar.gz checked (SHA-256 and signature)"
LUA=lua-$LUA_V
fetch $LUA.tar.gz https://www.lua.org/ftp/$LUA.tar.gz "$LUA_SHA"
echo "build-dlls: $LUA.tar.gz checked (SHA-256)"

# OpenSSL: a fresh tree each time
cd "$W"; rm -rf $OSSL; tar xzf src/$OSSL.tar.gz; cd $OSSL
perl Configure mingw64 shared no-legacy no-engine no-module no-tests no-docs \
  --prefix="$OSSL_PREFIX" --openssldir="$OSSL_DIR" -static-libgcc -Wl,--no-insert-timestamp > ../openssl-configure.log
make -j"$(nproc)" build_libs > ../openssl-build.log 2>&1 || { tail -30 ../openssl-build.log; exit 1; }
cp libcrypto-3-x64.dll libssl-3-x64.dll "$O/"
cp LICENSE.txt "$O/LICENSE-OpenSSL.txt"

# Lua: its own makefile's mingw target makes lua54.dll
cd "$W"; rm -rf $LUA; tar xzf src/$LUA.tar.gz; cd $LUA/src
make -j"$(nproc)" mingw MYLDFLAGS="-static-libgcc -Wl,--no-insert-timestamp" > ../../lua-build.log 2>&1 || { tail -30 ../../lua-build.log; exit 1; }
cp lua54.dll "$O/"
# the licence, as lua.h states it at its end
sed -n '/^\/\*\*\*\*\*\*\*\*/,/^\*\*\*\*\*\*\*\*.*\*\//p' lua.h | sed '1d;$d' > "$O/LICENSE-Lua.txt"
grep -q "Permission is hereby granted" "$O/LICENSE-Lua.txt" || { echo "build-dlls: the Lua licence was not found in lua.h"; exit 1; }

# only Windows' own DLLs may be named
cd "$O"
for d in libcrypto-3-x64.dll libssl-3-x64.dll lua54.dll; do
  bad=$(objdump -p $d | sed -n 's/^\s*DLL Name: //p' | grep -viE '^(kernel32|user32|advapi32|ws2_32|crypt32|bcrypt|msvcrt|api-ms-win-[a-z0-9-]*|libcrypto-3-x64)\.dll$' || true)
  [ -z "$bad" ] || { echo "build-dlls: $d needs $bad"; exit 1; }
done
# OPENSSLDIR must be exactly the folder asked for: MSYS2 rewrites path-like arguments, and a rewritten
# one would quietly undo the protection (see OPENSSLDIR above)
got=$(strings -a libcrypto-3-x64.dll | grep -m1 '^OPENSSLDIR: ' || true)
[ "$got" = "OPENSSLDIR: \"$OSSL_DIR\"" ] || { echo "build-dlls: OPENSSLDIR is [$got], not \"$OSSL_DIR\""; rm -f libcrypto-3-x64.dll libssl-3-x64.dll; exit 1; }
echo "build-dlls: $got"
sha256sum libcrypto-3-x64.dll libssl-3-x64.dll lua54.dll
'@
& $bash -lc ($script -replace "`r", '')
if ($LASTEXITCODE -ne 0) { throw "build-dlls.ps1: the build failed" }
Write-Host "build-dlls: libcrypto-3-x64.dll libssl-3-x64.dll lua54.dll and their licences are in $out"
