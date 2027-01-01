# Builds MV Mini for Windows (x86-64) with Free Pascal into bin\: what build.sh builds on Linux.
#   mvmini-server.exe, custom-server.exe (the example extensions built in), libmvmini.dll (the engine
#   as a C library), the programs (programs\*.pas, examples\*.pas, each as NAME.exe
#   as build.sh names them), the tests and, when lazbuild is found, the record browser.
#   Compiled units go to bin\units\x86_64-win64 (the library's to ...\lib), apart from Linux's.
#
#   .\build.ps1            build everything
#   .\build.ps1 test       build, then run the tests
#   .\build.ps1 release    build, then make dist\win-mvmini-VERSION.zip from the last commit (see the end)
#   .\build.ps1 installer  dist\win-mvmini-VERSION-setup.exe from that zip, with Inno Setup 7; builds nothing
#
# Needs fpc 3.2 for win64: found on PATH, in $env:FPC, or in a Lazarus install (C:\lazarus\fpc\...).
# TLS needs OpenSSL 3 (libssl-3-x64.dll, libcrypto-3-x64.dll) beside the programs at run time, and
# Lua extensions lua54.dll; neither is needed to build.  .\build-dlls.ps1 builds all three from their
# checked source releases into bin\ (with MSYS2's gcc); the tests skip TLS and Lua without them.
param([string]$Action = '')
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot

# installer: the release's own zip, so the two hold the same files (windows\mvmini.iss)
if ($Action -eq 'installer') {
    $ver = (Select-String -Path "$here\mvmini\mvmini.pas" -Pattern "^\s*MVMINI_VERSION\s*=\s*'([^']+)'" |
            Select-Object -First 1).Matches[0].Groups[1].Value
    $zip = Join-Path $here "dist\win-mvmini-$ver.zip"
    if (-not (Test-Path $zip)) { throw "build.ps1: no $zip (run .\build.ps1 release first)" }
    $iscc = @($env:ISCC, "$env:ProgramFiles\Inno Setup 7\ISCC.exe", "$env:LOCALAPPDATA\Programs\Inno Setup 7\ISCC.exe") |
            Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
    if (-not $iscc) { throw 'build.ps1: no Inno Setup 7 (jrsoftware.org), or set $env:ISCC to ISCC.exe' }
    $stage = Join-Path ([IO.Path]::GetTempPath()) "mvmini-installer-$PID"
    if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
    try {
        Expand-Archive $zip $stage
        & $iscc /Q "/DVersion=$ver" "/DFiles=$stage\win-mvmini-$ver" "/O$here\dist" "$here\windows\mvmini.iss"
        if ($LASTEXITCODE -ne 0) { throw 'build.ps1: Inno Setup failed' }
    } finally {
        if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
    }
    $exe = Join-Path $here "dist\win-mvmini-$ver-setup.exe"
    Write-Host "installer: $exe"
    Write-Host "sha256:  $((Get-FileHash $exe -Algorithm SHA256).Hash.ToLower())"
    return
}
$out = Join-Path $here 'bin'
$units = Join-Path $out 'units\x86_64-win64'
New-Item -ItemType Directory -Force $units, (Join-Path $units 'lib') | Out-Null

function Find-Fpc {
    if ($env:FPC -and (Test-Path $env:FPC)) { return $env:FPC }
    $c = Get-Command fpc.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($root in 'C:\lazarus\fpc', "$env:LOCALAPPDATA\lazarus\fpc", 'C:\FPC') {
        if (Test-Path $root) {
            $f = Get-ChildItem $root -Recurse -Filter fpc.exe -ErrorAction SilentlyContinue |
                 Where-Object { $_.FullName -match 'x86_64-win64' } | Sort-Object FullName -Descending |
                 Select-Object -First 1
            if ($f) { return $f.FullName }
        }
    }
    throw 'build.ps1: no fpc for win64 (install Lazarus, or set $env:FPC to fpc.exe)'
}
$fpc = Find-Fpc

# Set-PeAslr FILE: marks a program or DLL DYNAMICBASE and NX_COMPAT in its PE header, as editbin
# /DYNAMICBASE /NXCOMPAT does: Windows then loads it at a random address and never runs its data as code.
# fpc 3.2 sets neither ({$SETPEOPTFLAGS} acts only where its unit is compiled); -WR gives the relocations
# a random address needs, and a file without them is refused rather than marked.
function Set-PeAslr([string]$path) {
    $b = [IO.File]::ReadAllBytes($path)
    $pe = [BitConverter]::ToInt32($b, 0x3c)
    if ([BitConverter]::ToUInt32($b, $pe) -ne 0x4550) { throw "build.ps1: $path is not a PE file" }
    if (([BitConverter]::ToUInt16($b, $pe + 22) -band 1) -ne 0) { throw "build.ps1: $path has no relocations (built without -WR?)" }
    $at = $pe + 24 + 70                                   # OptionalHeader.DllCharacteristics
    $v = [BitConverter]::ToUInt16($b, $at) -bor 0x0140
    $b[$at] = [byte]($v -band 0xff); $b[$at + 1] = [byte]($v -shr 8)
    [IO.File]::WriteAllBytes($path, $b)
}

$script:built = @()
# Build NAME SOURCE [options]: compile SOURCE into bin\NAME
function Build([string]$name, [string]$src, [string[]]$opts = @()) {
    $target = Join-Path $out $name
    if (Test-Path $target) { Remove-Item $target -Force }
    # -WR: relocations, so that Windows can load the program at a random address (Set-PeAslr)
    $args_ = @('-v0ew', '-O2', '-WR', "-Fu$here\mvmini", "-FU$units") + $opts + @("-o$target", $src)
    $msgs = & $fpc @args_ 2>&1 | Where-Object { "$_" -notmatch '^(Free Pascal|Copyright)' }
    if ($msgs) { $msgs | ForEach-Object { Write-Host "$_" } }
    if (-not (Test-Path $target)) { throw "build.ps1: $name did not build" }
    Set-PeAslr $target
    $script:built += $name
}

Build 'mvmini-server.exe' "$here\server\mvmini_server.pas"
Build 'custom-server.exe' "$here\server\custom_server.pas" @("-Fu$here\extensions")
Build 'mvtoken.exe' "$here\windows\mvtoken.pas"
Build 'libmvmini.dll' "$here\libmvmini\libmvmini.pas" @("-FU$units\lib")
foreach ($f in @(Get-ChildItem "$here\programs\*.pas") + @(Get-ChildItem "$here\examples\*.pas")) {
    Build ($f.BaseName + ".exe") $f.FullName @("-Fu$here\extensions")
}
foreach ($f in Get-ChildItem "$here\tests\*.pas") {
    Build ($f.BaseName + ".exe") $f.FullName @("-Fu$here\extensions", "-Fu$here\lazarus\mvbrowser")
}
Write-Host ("built: " + ($script:built -join ' '))

$laz = Get-Command lazbuild.exe -ErrorAction SilentlyContinue
if (-not $laz -and (Test-Path 'C:\lazarus\lazbuild.exe')) { $laz = Get-Item 'C:\lazarus\lazbuild.exe' }
if ($laz) {
    $lp = if ($laz.Source) { $laz.Source } else { $laz.FullName }
    & $lp -q '--opt=-WR' "$here\lazarus\mvbrowser\mvbrowser.lpi" *> (Join-Path $out 'lazbuild.log')
    if ($LASTEXITCODE -ne 0) { throw 'build.ps1: the Lazarus browser did not build; see bin\lazbuild.log' }
    # Lazarus builds it with debug information, which holds this machine's source paths: stripped, as fpc's programs have none
    $strip = Join-Path (Split-Path $fpc) 'strip.exe'
    if (Test-Path $strip) {
        & $strip --strip-all (Join-Path $out 'mvbrowser.exe')
        if ($LASTEXITCODE -ne 0) { throw 'build.ps1: strip failed on mvbrowser.exe' }
    }
    Set-PeAslr (Join-Path $out 'mvbrowser.exe')
    Write-Host 'built: mvbrowser (Lazarus)'
} else {
    # one from an earlier build would go into a release
    Remove-Item (Join-Path $out 'mvbrowser.exe') -Force -ErrorAction SilentlyContinue
    Write-Host '(mvbrowser skipped: no lazbuild)'
}

if ($Action -eq 'test') {
    foreach ($t in Get-ChildItem "$here\tests\*.pas") {
        & (Join-Path $out ($t.BaseName + '.exe'))
        if ($LASTEXITCODE -ne 0) { throw "build.ps1: $($t.BaseName) failed" }
    }
    # the library's C test, with MSYS2's gcc (C:\msys64, or $env:MSYS2) when there is one
    $msys = if ($env:MSYS2) { $env:MSYS2 } else { 'C:\msys64' }
    $gcc = Join-Path $msys 'ucrt64\bin\gcc.exe'
    if (Test-Path $gcc) {
        $env:PATH = (Join-Path $msys 'ucrt64\bin') + ';' + $env:PATH
        & $gcc -O2 -Wall -I"$here\libmvmini" "$here\libmvmini\test_libmvmini.c" "$out\libmvmini.dll" -static `
            -o "$out\test_libmvmini.exe"
        if ($LASTEXITCODE -ne 0) { throw 'build.ps1: test_libmvmini did not build' }
        & "$out\test_libmvmini.exe"
        if ($LASTEXITCODE -ne 0) { throw 'build.ps1: test_libmvmini failed' }
    } else {
        Write-Host '(test_libmvmini skipped: no gcc; see build-dlls.ps1 for MSYS2)'
    }
    # the Python client's tests, with Python when there is one. Windows may ship a python.exe that only opens the Store:
    # Get-Command finds it too, so the check is that python runs
    $py = Get-Command python -ErrorAction SilentlyContinue
    if ($py) {
        & $py.Source -c "pass" 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { $py = $null }
    }
    if ($py) {
        & $py.Source -I "$here\clients\python\test_mvmini.py"
        if ($LASTEXITCODE -ne 0) { throw 'build.ps1: the Python client tests failed' }
    } else {
        Write-Host '(Python client tests skipped: no python)'
    }
}

# release: dist\win-mvmini-VERSION.zip, top folder win-mvmini-VERSION (apart from Linux's mvmini-VERSION).
# Run it in the tree the release is made from.  The sources come from `git archive HEAD` and an explicit
# list, so nothing untracked goes in; bin\ adds the programs just built, by name (Linux's make-release.sh
# has the same list), the four DLLs and their licences.  OpenSSL and Lua must be the versions build-dlls.ps1
# pins (the version text in libcrypto and lua54; libssl holds none, and comes from the same build).  The
# entries are marked as made on Unix, with mode 0644, or 0755 for the .sh scripts, so unzip on Linux keeps
# them runnable.  The zip is then checked: '/' in every name, nothing but .pas files in tests, one release in
# CHANGES.md, no data, token, key or compiled-unit files, and no path of this machine's user in any file.
if ($Action -eq 'release') {
    $ver = (Select-String -Path "$here\mvmini\mvmini.pas" -Pattern "^\s*MVMINI_VERSION\s*=\s*'([^']+)'" |
            Select-Object -First 1).Matches[0].Groups[1].Value
    if (-not $ver) { throw 'build.ps1: no MVMINI_VERSION in mvmini\mvmini.pas' }
    $name = "win-mvmini-$ver"
    $dirs = @('mvmini', 'libmvmini', 'server', 'extensions', 'examples', 'programs', 'tests', 'lazarus', 'service', 'clients', 'windows')
    $files = @('README.md', 'CHANGES.md', 'LICENSE', 'LICENSE-docs', 'WINDOWS.md', 'build.ps1', 'build-dlls.ps1',
               'build.sh', 'install.sh', 'uninstall.sh', 'make-release.sh',
               'book/book.src.html', 'book/assemble.py', 'book/make-book.sh', 'book/library-session.txt',
               'book/people.csv', 'book/mvbrowser.png', 'book/Using-MV-Mini.pdf')
    $programs = @('mvmini-server', 'custom-server', 'bench', 'contacts', 'counter', 'dates', 'dump', 'example-client',
                  'hello', 'library', 'marks', 'mvbank', 'mvcsv', 'mvdict', 'mvtoken', 'embedded', 'selftest', 'storetest', 'modeltest', 'browsertest', 'test_mvmini',
                  'mvbrowser') | ForEach-Object { "$_.exe" }
    $dlls = @('libmvmini.dll', 'libcrypto-3-x64.dll', 'libssl-3-x64.dll', 'lua54.dll', 'LICENSE-OpenSSL.txt', 'LICENSE-Lua.txt')
    foreach ($f in $programs + $dlls) { if (-not (Test-Path "$out\$f")) { throw "build.ps1: no bin\$f (run .\build-dlls.ps1 for the DLLs)" } }
    $pins = Get-Content "$here\build-dlls.ps1" -Raw
    foreach ($p in @(@('libcrypto-3-x64.dll', "OpenSslVersion = '([^']+)'", 'OpenSSL '), @('lua54.dll', "LuaVersion = '([^']+)'", 'Lua '))) {
        if ($pins -notmatch $p[1]) { throw "build.ps1: build-dlls.ps1 pins no version for $($p[0])" }
        $want = $p[2] + $Matches[1] + ' '
        $text = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes("$out\$($p[0])"))
        if (-not $text.Contains($want)) { throw "build.ps1: bin\$($p[0]) is not '$($want.Trim())', which build-dlls.ps1 pins: run it again" }
    }
    # the programs come from the working tree: it must be what HEAD holds
    Push-Location $here
    $dirty = git status --porcelain -- @($dirs + $files)
    $commit = git rev-parse --short HEAD
    Pop-Location
    if ($dirty) { throw "build.ps1: commit first; uncommitted changes in what goes into the zip:`n$($dirty -join "`n")" }

    $stage = Join-Path ([IO.Path]::GetTempPath()) "mvmini-release-$PID"
    if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
    $dst = Join-Path $stage $name
    New-Item -ItemType Directory -Force "$dst\bin" | Out-Null
    try {
        Push-Location $here
        git archive --format=tar -o "$stage\src.tar" HEAD -- @($dirs + $files)
        Pop-Location
        if ($LASTEXITCODE -ne 0) { throw 'build.ps1: git archive failed' }
        tar -x -f "$stage\src.tar" -C $dst
        if ($LASTEXITCODE -ne 0) { throw 'build.ps1: tar failed' }
        Remove-Item "$stage\src.tar"
        $tiko = Join-Path $dst 'clients\tiko\bin'
        if (Test-Path $tiko) { Remove-Item $tiko -Recurse -Force }
        foreach ($f in $programs + $dlls) { Copy-Item "$out\$f" "$dst\bin" }

        New-Item -ItemType Directory -Force (Join-Path $here 'dist') | Out-Null
        $zip = Join-Path $here "dist\$name.zip"
        if (Test-Path $zip) { Remove-Item $zip }
        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        $za = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
        try {
            Get-ChildItem $stage -Recurse -File | Sort-Object FullName | ForEach-Object {
                $entry = $_.FullName.Substring($stage.Length + 1).Replace('\', '/')     # '/' in names, as unzip expects
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($za, $_.FullName, $entry,
                                                                             [IO.Compression.CompressionLevel]::Optimal)
            }
        } finally { $za.Dispose() }
        # every entry made on Unix (version made by: 3), mode 0644, or 0755 for a .sh script, in the central directory
        $zb = [IO.File]::ReadAllBytes($zip)
        $eocd = $zb.Length - 22
        while ($eocd -ge 0 -and [BitConverter]::ToUInt32($zb, $eocd) -ne 0x06054b50) { $eocd-- }
        if ($eocd -lt 0) { throw 'build.ps1: the zip has no end record' }
        $at = [int][BitConverter]::ToUInt32($zb, $eocd + 16)
        for ($i = 0; $i -lt [BitConverter]::ToUInt16($zb, $eocd + 10); $i++) {
            if ([BitConverter]::ToUInt32($zb, $at) -ne 0x02014b50) { throw 'build.ps1: bad central directory in the zip' }
            $nlen = [BitConverter]::ToUInt16($zb, $at + 28)
            $en = [Text.Encoding]::UTF8.GetString($zb, $at + 46, $nlen)
            $mode = [uint32]$(if ($en.EndsWith('.sh')) { 0x81ED } else { 0x81A4 })       # -rwxr-xr-x / -rw-r--r--
            $zb[$at + 5] = 3
            [BitConverter]::GetBytes([uint32](($mode -shl 16) -bor [uint32]0x20)).CopyTo($zb, $at + 38)   # + DOS archive bit
            $at += 46 + $nlen + [BitConverter]::ToUInt16($zb, $at + 30) + [BitConverter]::ToUInt16($zb, $at + 32)
        }
        [IO.File]::WriteAllBytes($zip, $zb)

        # the checks, on the zip as written
        $bad = @()
        $za = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            $names = $za.Entries | ForEach-Object FullName
            foreach ($n in $names) {
                $rel = $n.Substring($name.Length + 1)
                if ($n.Contains('\')) { $bad += "backslash in $n" }
                if (-not $n.StartsWith("$name/")) { $bad += "outside $name/: $n" }
                if ($rel.StartsWith('tests/') -and -not $rel.EndsWith('.pas')) { $bad += "not a test source: $n" }
                if ($rel.StartsWith('bin/') -and $rel.Substring(4) -notin ($programs + $dlls)) { $bad += "not a release program: $n" }
                if ($rel -match '(\.mvf|\.mvj|\.mvx|\.token|\.key|\.o|\.ppu|\.compiled|\.sock|mvmini\.lock|\.pfx|\.p12)$') { $bad += "not for release: $n" }
            }
            # this machine's user, home folder and name, as ASCII or UTF-16, in any file (programs included)
            $needles = @($env:USERPROFILE, "\Users\$env:USERNAME\", "/Users/$env:USERNAME/", "/home/$env:USERNAME/",
                         $env:COMPUTERNAME) | Where-Object { $_ }
            foreach ($e in $za.Entries) {
                $ms = New-Object IO.MemoryStream
                $s = $e.Open(); $s.CopyTo($ms); $s.Dispose()
                $bytes = $ms.ToArray()
                $texts = @([Text.Encoding]::GetEncoding(28591).GetString($bytes),
                           [Text.Encoding]::Unicode.GetString($bytes))
                if ($bytes.Length -gt 1) { $texts += [Text.Encoding]::Unicode.GetString($bytes, 1, $bytes.Length - 1) }
                foreach ($t in $texts) {
                    foreach ($nd in $needles) {
                        if ($t.IndexOf($nd, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $bad += "$($e.FullName) holds '$nd'" }
                    }
                }
            }
            $ch = $za.GetEntry("$name/CHANGES.md")
            if ($ch) {
                $rd = New-Object IO.StreamReader($ch.Open())
                $heads = @($rd.ReadToEnd() -split "`n" | Where-Object { $_ -match '^## ' })
                $rd.Dispose()
                if ($heads.Count -ne 1 -or -not $heads[0].Contains($ver)) {
                    $bad += "CHANGES.md should hold one release, $ver, not: $($heads -join ' / ')"
                }
            } else { $bad += 'no CHANGES.md' }
            $count = $za.Entries.Count
        } finally { $za.Dispose() }
        if ($bad) {
            Remove-Item $zip
            throw "build.ps1: the zip failed its checks, and was removed:`n$(($bad | Sort-Object -Unique) -join "`n")"
        }
        $sha = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
        Write-Host "release: $zip ($count files, $([math]::Round((Get-Item $zip).Length / 1MB, 1)) MB), from commit $commit"
        Write-Host "sha256:  $sha"
    } finally {
        if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
    }
}
