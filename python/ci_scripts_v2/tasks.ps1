#!/usr/bin/env pwsh
#
# tasks.ps1 - Windows task executors for the Couchbase Python SDK (PowerShell Core).
#
# Mirror of tasks.sh for Windows. pwsh is cross-platform, so this is not strictly
# Windows-locked if ever needed elsewhere. The vendor pipeline invokes:
#   pwsh ./tasks.ps1 <stage> [args...]
#
# Keep stage names and behavior in lockstep with tasks.sh, the POSIX reference.

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Stage,

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Args
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Engine = Join-Path $ScriptDir "engine.py"
$Python = if ($env:CBCI_PYTHON) { $env:CBCI_PYTHON } else { "python" }
$ProjectRoot = if ($env:CBCI_PROJECT_ROOT) { $env:CBCI_PROJECT_ROOT } else { (Get-Location).Path }

function Write-Log($msg) { Write-Host "[$(Get-Date -Format o)] [tasks] $msg" }
function Stop-Task($msg) { Write-Error "[tasks] ERROR: $msg"; exit 1 }

# Suffixes that make a wheel entry a compiled artifact rather than payload. A denylist and
# not an allowlist of text files: the point is to notice a binary nobody expected, and the
# Python payload's own suffix set is open ended (.py, .pyi, .typed, .json, ...).
$WheelBinarySuffixes = @(".pyd", ".pdb", ".exe", ".dll", ".lib", ".exp", ".ilk", ".obj",
                         ".so", ".dylib", ".a")

# First dot-separated token of a file name. MSVC names the linker .pdb after its target's
# output name, so this is what pairs "_core.pdb" with "_core.pyd" (or with the tagged
# "_core.cp311-win_amd64.pyd", where Extension/BaseName would not line up).
function Get-ModuleToken($name) { return ($name -split '\.')[0] }

# Apply KEY=VALUE facts from engine.py into the process environment so child pythons
# inherit them. engine's _emit_pairs (project-env / validate-env / build-env) prints
# ALL pairs on ONE space-separated line, so tokenize on whitespace - iterating the raw
# lines and Split("=",2) sets only the FIRST pair and swallows the rest (this was the
# `KeyError: 'CBCI_VALIDATE_IMPORT'` in validate/test). Values are space-free by the
# _emit_pairs contract. NOT for wheel-env: it uses _emit_lines precisely because its
# CIBW_* values may contain spaces, so that consumer must stay one-pair-per-line.
function Import-EngineEnvPairs([string[]]$lines) {
    if (-not $lines) { return }
    foreach ($pair in (($lines -join " ") -split '\s+')) {
        if ($pair -notlike "*=*") { continue }
        $parts = $pair.Split("=", 2)
        [System.Environment]::SetEnvironmentVariable($parts[0], $parts[1])
    }
}

# Pick the wheel under wheelhouse\dist compatible with interpreter $vpy. Mirrors
# tasks.sh's _select_wheel: normally there's exactly one wheel (a per-cell unstash only
# ever brings its own unit's wheel), but the copy-artifacts test-only rerun fetches
# EVERY platform's wheel into every cell's wheelhouse\dist indiscriminately, so a naive
# "first file" pick can grab the wrong platform's wheel. Let pip's own compatibility
# check be the oracle instead of reimplementing wheel tag matching.
#
# A LONE candidate goes through the same check rather than being taken on trust: one wheel
# for the wrong interpreter is what an upstream build-unit/stash mismatch looks like, and
# passing it straight to pip reports it as pip's bare "not a supported wheel on this
# platform", naming neither the interpreter that rejected it nor what else was on offer.
function Select-Wheel($vpy) {
    # Cheap first, because it is the one failure this function cannot describe from pip's output:
    # if the interpreter itself is gone, every candidate below gets rejected for a reason that has
    # nothing to do with wheel tags, and the message at the bottom would blame the wheels.
    if (-not (Test-Path $vpy)) {
        Stop-Task "install: interpreter $vpy is not on disk; the workspace was removed underneath this run"
    }
    $candidates = @(Get-ChildItem "wheelhouse\dist\*.whl" -ErrorAction SilentlyContinue | Sort-Object Name)
    if ($candidates.Count -eq 0) { return $null }
    foreach ($w in $candidates) {
        # try/catch, not just the *>$null redirect: with $ErrorActionPreference = "Stop"
        # (top of script), a native command's stderr output gets promoted to a TERMINATING
        # error before the redirect can suppress it. An incompatible wheel is the expected,
        # non-fatal case here (that's how we detect it), so swallow the exception and fall
        # through to the exit-code check, exactly like tasks.sh's `if ... ; then` guard.
        try {
            & $vpy -m pip install --dry-run --no-deps $w.FullName *>$null
        } catch {
            # non-fatal: this candidate isn't compatible with $vpy; try the next one
        }
        if ($LASTEXITCODE -eq 0) { return $w.FullName }
    }
    # Every candidate was rejected and every reason went to *>$null. Re-run the LAST one with its
    # output kept so the log carries pip's own words, because the message below describes only the
    # symptom and reads as a wheel-tag mismatch no matter what actually went wrong. An abi3 wheel
    # that IS installable here has been reported by that message as incompatible, when the real
    # cause was the workspace being deleted mid-run.
    $last = $candidates[-1]
    Write-Host "install: no candidate was accepted; re-running pip on $($last.Name) to show why"
    try {
        & $vpy -m pip install --dry-run --no-deps $last.FullName 2>&1 | Out-Host
    } catch {
        Write-Host "install: pip probe of $($last.Name) raised: $($_.Exception.Message)"
    }
    Stop-Task "install: none of $($candidates.Count) wheels under wheelhouse\dist are compatible with this interpreter/platform: $($candidates.FullName -join ', ')"
}

function Get-BuiltArtifactPath($vpy) {
    $itype = if ($env:CBCI_INSTALL_TYPE) { $env:CBCI_INSTALL_TYPE } else { "wheel" }
    $artifact = $null
    if ($itype -eq "wheel") {
        $path = Select-Wheel $vpy
        if ($path) { $artifact = Get-Item $path }
    } elseif ($itype -eq "sdist") {
        $artifact = Get-ChildItem "dist\*.tar.gz" | Select-Object -First 1
    } else {
        Stop-Task "install: unknown install_type: $itype (wheel|sdist)"
    }
    if (-not $artifact) { Stop-Task "No $itype artifact found (build it first?)" }
    return $artifact.FullName
}

# Install the package under test into venv python $vpy: the artifact this run BUILT, or,
# with CBCI_PACKAGING_INDEX set, the published package of that name from PyPI/Test PyPI.
# The index branch is what turns `validate` into a release-verify check: it installs by
# PACKAGE NAME so pip picks the matching wheel off the index itself, which is why nothing
# here looks in wheelhouse\dist (a verify cell never built anything, and the "No wheel
# artifact found" it would otherwise die on names the wrong problem). CBCI_INSTALL_TYPE
# only picks wheel-only (default) or sdist-only. Mirrors _install_built_artifact in tasks.sh; the two must stay in step, since
# one release-verify run fans out over both.
function Install-SdkPackage($vpy) {
    $index = $env:CBCI_PACKAGING_INDEX
    if ([string]::IsNullOrWhiteSpace($index)) {
        $artifact = Get-BuiltArtifactPath $vpy
        Write-Log "artifact = $artifact"
        & $vpy -m pip install $artifact
        return
    }
    $pkg = $env:CBCI_VALIDATE_PACKAGE
    if ([string]::IsNullOrWhiteSpace($pkg)) {
        Stop-Task "install: CBCI_PACKAGING_INDEX=$index but CBCI_VALIDATE_PACKAGE is empty (engine validate-env did not run?)"
    }
    # Pinned when CBCI_VERSION is set: verifying a release means installing THAT version, not
    # whatever the index currently calls latest.
    $spec = $pkg
    if (-not [string]::IsNullOrWhiteSpace($env:CBCI_VERSION)) { $spec = "$pkg==$($env:CBCI_VERSION)" }
    # Built by += on a plain @(), never from an if-expression: PowerShell unwraps a
    # single-element array returned that way, and the next += would concatenate strings.
    $pipArgs = @()
    switch ($index.ToUpper()) {
        # Stated even for PyPI: a stale pip.ini index-url or PIP_INDEX_URL on the agent
        # would otherwise decide where the release under verification comes from.
        "PYPI" { $pipArgs += @("-i", "https://pypi.org/simple") }
        "TEST_PYPI" {
            # Test PyPI carries the SDK only; its dependencies still resolve from real PyPI.
            $pipArgs += @("-i", "https://test.pypi.org/simple/", "--extra-index-url", "https://pypi.org/simple")
        }
        default { Stop-Task "install: unknown CBCI_PACKAGING_INDEX: $index (PYPI|TEST_PYPI)" }
    }
    # By default wheels only: with no wheel for this platform pip would build the sdist,
    # which is exactly the degraded install a verify exists to catch. CBCI_INSTALL_TYPE=sdist
    # is the opt-in reverse, building the published sdist on this host.
    $itype = "wheel"
    if (-not [string]::IsNullOrWhiteSpace($env:CBCI_INSTALL_TYPE)) { $itype = $env:CBCI_INSTALL_TYPE.ToLower() }
    switch ($itype) {
        "wheel" { $pipArgs += @("--only-binary", $pkg) }
        "sdist" { $pipArgs += @("--no-binary", $pkg) }
        default { Stop-Task "install: unknown install_type: $itype (wheel|sdist)" }
    }
    $pipArgs += $spec
    Write-Log "index install ($index) = $spec ($itype only)"
    if ([string]::IsNullOrWhiteSpace($env:CBCI_VERSION)) {
        & $vpy -m pip install @pipArgs
        return
    }
    Install-PinnedFromIndex -vpy $vpy -version $env:CBCI_VERSION -pipArgs $pipArgs
}

# pip install of a pinned release from an index, retried while this agent is served a copy
# of the index page that predates the release. Mirrors _pip_install_pinned_from_index in
# tasks.sh: retries only when pip's "(from versions: ...)" list lacks the version, fails at
# once otherwise, bounded by CBCI_INDEX_WAIT_SECS (default 480, 0 disables).
function Install-PinnedFromIndex($vpy, $version, $pipArgs) {
    # Local to this function: under "Stop", PowerShell 5.1 turns pip's redirected stderr into
    # a terminating error before the exit code can be read.
    $ErrorActionPreference = "Continue"
    $waitSecs = 480
    if (-not [string]::IsNullOrWhiteSpace($env:CBCI_INDEX_WAIT_SECS)) { $waitSecs = [int]$env:CBCI_INDEX_WAIT_SECS }
    $interval = 30
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $notFound = '^ERROR: Could not find a version that satisfies the requirement .*\(from versions: (.*)\)$'
    while ($true) {
        # --no-cache-dir: a long-lived agent's pip HTTP cache is one more stale copy.
        $lines = @(& $vpy -m pip install --no-cache-dir @pipArgs 2>&1 | ForEach-Object { "$_" })
        $rc = $LASTEXITCODE
        $lines | Out-Host
        if ($rc -eq 0) { return }
        $hit = @($lines | Where-Object { $_ -match $notFound } | Select-Object -First 1)
        if ($hit.Count -eq 0) { Stop-Task "install: pip failed for a reason other than a missing version (see above)" }
        $null = $hit[0] -match $notFound
        $listed = @($Matches[1] -split ',\s*')
        if ($listed -contains $version) { Stop-Task "install: $version is on the index but no distribution matches this platform" }
        $elapsed = [int]$clock.Elapsed.TotalSeconds
        if ($elapsed -ge $waitSecs) { Stop-Task "install: the index this agent sees still lists no installable $version for this platform after ${waitSecs}s (not yet visible here, or not published for it)" }
        Write-Log "install: $version not on this agent's view of the index yet, retrying in ${interval}s (${elapsed}s elapsed)"
        Start-Sleep -Seconds $interval
    }
}

function Invoke-DisplayInfo {
    Write-Log "project=$($env:CBCI_PROJECT_TYPE) sha=$($env:CBCI_SHA) version=$($env:CBCI_VERSION)"
    & $Python $Engine validate-config
}

function Invoke-Lint   { Stop-Task "lint: not implemented on Windows (use tasks.sh)" }
function Invoke-Sdist  { Stop-Task "sdist: not implemented on Windows (use tasks.sh)" }

function Invoke-Wheel {
    # Resolve the project facts here rather than trusting the adapter to have exported
    # them: this file has no load_project_env equivalent, so CBCI_IS_PURE_PYTHON is
    # otherwise unset on a Windows node and the guard below would silently not fire.
    # engine's project-env is the same call tasks.sh makes, so the values agree by
    # construction, and the wheel-env/build-env calls below already need the engine.
    Import-EngineEnvPairs (& $Python $Engine project-env)

    # A pure-Python project produces one py3-none-any wheel, built once on Linux by
    # tasks.sh; there is no per-platform Windows build to run. Refuse explicitly rather
    # than letting cibuildwheel run and emit a second wheel that would race the real one
    # at aggregate time. Windows still runs validate and test for these projects, which is
    # the point of a universal wheel.
    if ($env:CBCI_IS_PURE_PYTHON -eq "true") {
        Stop-Task "wheel: this project is pure Python. The single py3-none-any wheel is built on Linux (tasks.sh wheel); Windows runs validate/test only"
    }

    Write-Log "building wheel with cibuildwheel"

    # Set up cibuildwheel env variables
    $env:CIBW_PLATFORM = "windows"
    $cibwEnvLines = & $Python $Engine wheel-env
    foreach ($line in $cibwEnvLines) {
        if ($line -like "*=*") {
            $parts = $line.Split("=", 2)
            [System.Environment]::SetEnvironmentVariable($parts[0], $parts[1])
        }
    }

    # Find target sdist if available
    $target = "."
    $sdistArgs = @()
    if (Test-Path "dist") {
        $sdist = Get-ChildItem "dist\*.tar.gz" | Select-Object -First 1
        if ($sdist) { $target = $sdist.FullName; $sdistArgs = @("--from-sdist") }
    }

    # Read project build env (like PYCBC_USE_OPENSSL, PYCBC_BUILD_TYPE)
    $buildEnvLines = & $Python $Engine build-env wheel @sdistArgs
    if ($LASTEXITCODE -ne 0) { Stop-Task "wheel: build-env wheel failed" }
    Import-EngineEnvPairs $buildEnvLines

    & $Python -m pip install --upgrade pip
    $cibw = if ($env:CBCI_CIBUILDWHEEL_VERSION) { "cibuildwheel==$($env:CBCI_CIBUILDWHEEL_VERSION)" } else { "cibuildwheel" }
    & $Python -m pip install $cibw wheel
    if ($LASTEXITCODE -ne 0) { Stop-Task "wheel: failed to install build deps" }

    # cibuildwheel builds on the host here, so the build inherits this environment.
    Set-CibwBuildBase
    Set-MsvcToolset
    Assert-Nasm

    # The repair hook runs inside cibuildwheel's build venv, whose python lacks `wheel` and
    # the engine's deps, so it gets this interpreter and project root by absolute path.
    $env:CBCI_PYTHON = (Get-Command $Python).Source
    $env:CBCI_PROJECT_ROOT = $ProjectRoot
    $exe = (Get-Process -Id $PID).Path
    $env:CIBW_REPAIR_WHEEL_COMMAND_WINDOWS =
        "`"$exe`" -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" _wheel-repair `"{wheel}`" `"{dest_dir}`""

    $distDir = Join-Path $ProjectRoot "wheelhouse\dist"
    New-Item -ItemType Directory -Force -Path $distDir, (Join-Path $ProjectRoot "wheelhouse\dist_debug") | Out-Null

    Write-Log "target = $target"
    & $Python -m cibuildwheel --output-dir $distDir $target
    if ($LASTEXITCODE -ne 0) { Stop-Task "wheel: cibuildwheel failed" }

    # Fatal: a wheel that fails the CA bundle policy must not be uploaded.
    $caFacts = Test-CaBundleWheels $distDir
    try { Write-BuildInfo $buildEnvLines $caFacts } catch { Write-Log "build-info: not recorded (non-fatal): $_" }
}

# Static boringssl on x64 Windows builds its assembly with nasm, and CMake only finds nasm on
# PATH. Without it the build fails deep in configure ("No CMAKE_ASM_NASM_COMPILER could be
# found"), so check up front. The NASM installer's default directory is added when present.
function Assert-Nasm {
    if ($env:PYCBC_USE_OPENSSL -eq "ON") { return }
    if ($env:CIBW_ARCHS -eq "ARM64") { return }
    $nasm = Get-Command nasm -ErrorAction SilentlyContinue
    if (-not $nasm) {
        $dir = Join-Path $env:ProgramFiles "NASM"
        if (Test-Path (Join-Path $dir "nasm.exe")) {
            $env:PATH = "$dir;$env:PATH"
            $nasm = Get-Command nasm -ErrorAction SilentlyContinue
        }
    }
    if (-not $nasm) {
        Stop-Task "wheel: nasm not found on PATH or in $env:ProgramFiles\NASM; static boringssl needs it to build on x64 Windows"
    }
    $ver = (& $nasm.Source -v 2>&1 | Out-String).Trim()
    Write-Log "wheel: nasm = $($nasm.Source) ($ver)"
}

# MSVC toolset the cibuildwheel path builds with. v142 is MSVC 14.29: a 14.40+ build links a
# constexpr std::mutex that crashes at exit against an older msvcp140.dll, which a wheel cannot
# bundle. CBCI_MSVC_TOOLSET overrides it.
$MsvcToolsetDefault = "v142"

# Pins the Visual Studio generator, instance and toolset. Left alone, CMake takes the newest
# Visual Studio and that instance's own toolset. A preset generator is left alone.
function Set-MsvcToolset {
    if ($env:PYCBC_CMAKE_SET_GENERATOR -or $env:CMAKE_GENERATOR) {
        Write-Log "wheel: generator preset, toolset left alone ($($env:PYCBC_CMAKE_SET_GENERATOR)$($env:CMAKE_GENERATOR))"
        return
    }
    $toolset = if ($env:CBCI_MSVC_TOOLSET) { $env:CBCI_MSVC_TOOLSET } else { $MsvcToolsetDefault }
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) { Stop-Task "wheel: vswhere.exe not found at $vswhere" }
    $props = @(& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
        -property installationPath; & $vswhere -latest -products * `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationVersion)
    if ($props.Count -lt 2 -or -not $props[0]) { Stop-Task "wheel: vswhere found no Visual Studio with the x64 C++ tools" }
    $vsInstall = $props[0].Trim()
    $vsVersion = $props[1].Trim()
    $generators = @{ "16" = "Visual Studio 16 2019"; "17" = "Visual Studio 17 2022" }
    $major = $vsVersion.Split('.')[0]
    if (-not $generators.ContainsKey($major)) { Stop-Task "wheel: no CMake generator known for Visual Studio $vsVersion" }

    # A non-default toolset has its own version file; the instance's default has the bare one.
    $auxDir = Join-Path $vsInstall "VC\Auxiliary\Build"
    $verFile = Join-Path $auxDir "Microsoft.VCToolsVersion.$toolset.default.txt"
    if (-not (Test-Path $verFile)) { $verFile = Join-Path $auxDir "Microsoft.VCToolsVersion.default.txt" }
    $tools = if (Test-Path $verFile) { (Get-Content $verFile -TotalCount 1).Trim() } else { "" }

    $env:CMAKE_GENERATOR = $generators[$major]
    $env:CMAKE_GENERATOR_INSTANCE = $vsInstall
    $env:CMAKE_GENERATOR_TOOLSET = $toolset
    $env:CBCI_BUILD_VS_VERSION = $vsVersion
    if ($tools) { $env:CBCI_BUILD_MSVC_TOOLSET = $tools }
    Write-Log "wheel: CMAKE_GENERATOR=$($env:CMAKE_GENERATOR) toolset=$toolset ($tools) instance=$vsInstall"
}

# Pins only PYCBC_BUILD_BASE: cibuildwheel builds every interpreter in one run, and setuptools
# derives a per-interpreter temp.<plat>-<tag> and lib.<plat>-<tag> under it. The base outlives
# pip's temporary copy of the sdist, so the .pdb files are still there for the repair hook.
function Set-CibwBuildBase {
    if ($env:PYCBC_BUILD_BASE -or $env:PYCBC_BUILD_TEMP -or $env:PYCBC_BUILD_LIB) {
        Write-Log "wheel: PYCBC_BUILD_* preset, left alone (base=$($env:PYCBC_BUILD_BASE))"
        return
    }
    $base = Join-Path $ProjectRoot ".cbci"
    if (Test-Path $base) { Remove-Item -Recurse -Force $base -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Force -Path $base | Out-Null
    # Longest derived name: a free-threaded interpreter's temp.win-amd64-cpython-314t.
    Assert-BuildTempFits (Join-Path $base "temp.win-amd64-cpython-314t")
    $env:PYCBC_BUILD_BASE = $base
    Write-Log "wheel: PYCBC_BUILD_BASE=$base"
}

# CIBW_REPAIR_WHEEL_COMMAND_WINDOWS: moves the extension's .pdb into wheelhouse\dist_debug,
# enforces the stray gate, and lands the release wheel in cibuildwheel's dest_dir.
function Invoke-WheelRepairHook([string[]]$hookArgs) {
    if (@($hookArgs).Count -lt 2) { Stop-Task "_wheel-repair: usage: _wheel-repair <wheel> <dest_dir>" }
    $debugDir = Join-Path $ProjectRoot "wheelhouse\dist_debug"
    New-Item -ItemType Directory -Force -Path $hookArgs[1], $debugDir | Out-Null
    Save-WheelSymbols -wheelPath $hookArgs[0] -distDir $hookArgs[1] -debugDir $debugDir | Out-Null
}

# Splits one built wheel into the release wheel (in $distDir) and its .pdb (in $debugDir,
# named after the wheel stem). Returns 1 when symbols were saved, else 0.
#
# A .pdb is bound to one exact binary by a signature GUID, and the linker names them all after
# the CMake target, so left unrenamed every Python version emits the same "_core.pdb" and the
# last build to land silently overwrites the rest. Two places can hold it:
# Invoke-WheelSymbolSplit takes the one already inside the wheel, and the search below covers
# the build tree, which is where a correctly configured build leaves it. Neither finding
# anything stays non-fatal: the release wheel stands on its own.
function Save-WheelSymbols($wheelPath, $distDir, $debugDir) {
    $name = Split-Path -Leaf $wheelPath
    Write-Log "wheel: release wheel $name"
    # Also the step that lands the wheel in dist, repacked or copied as needed.
    $payload = Invoke-WheelSymbolSplit -vpy $Python -wheelPath $wheelPath `
        -distDir $distDir -debugDir $debugDir
    if ($payload.SymbolsRecovered) { return 1 }

    # The module name comes from the wheel's own .pyd rather than being hardcoded, so the
    # match cannot drift if the extension is renamed.
    $modNames = $payload.ModuleNames
    if ($modNames.Count -eq 0) {
        Write-Log "wheel: $name holds no .pyd, no symbols to pair"
        return 0
    }

    $pdbRoots = @()
    if ($env:PYCBC_BUILD_TEMP) { $pdbRoots += $env:PYCBC_BUILD_TEMP }
    if ($env:PYCBC_BUILD_BASE) { $pdbRoots += $env:PYCBC_BUILD_BASE }
    $pdbRoots += (Join-Path $ProjectRoot "build")
    $pdbMatches = @(foreach ($r in ($pdbRoots | Select-Object -Unique)) {
        if (Test-Path $r) { Get-ChildItem -Path $r -Recurse -Filter *.pdb -ErrorAction SilentlyContinue }
    }) | Where-Object { $modNames -contains (Get-ModuleToken $_.Name) } |
        Sort-Object LastWriteTime -Descending
    $pdbMatches = @($pdbMatches)
    if ($pdbMatches.Count -eq 0) {
        Write-Log "wheel: no .pdb matching [$($modNames -join ', ')] for $name"
        return 0
    }
    # Newest wins: under cibuildwheel it is the interpreter that just built.
    if ($pdbMatches.Count -gt 1) {
        Write-Log "wheel: $($pdbMatches.Count) candidate .pdb(s) for $name, taking newest"
    }
    $destName = [System.IO.Path]::GetFileNameWithoutExtension($name) + ".pdb"
    Copy-Item $pdbMatches[0].FullName -Destination (Join-Path $debugDir $destName) -Force -ErrorAction SilentlyContinue
    Write-Log "wheel: symbols $($pdbMatches[0].Name) -> $destName"
    return 1
}

# Longest PYCBC_BUILD_TEMP that MSVC can build underneath. Windows caps a path at 260 chars
# INCLUDING the terminating NUL, so 259 is the longest usable string, and cl.exe has no
# long-path support for the files it generates itself. Past the limit it reports
#     fatal error C1083: Cannot open compiler generated file: '': Invalid argument
# with an EMPTY filename, blamed on the .cxx it was compiling, so the failure reads as a
# compiler or source problem rather than a path-length one. It also only bites the single
# deepest object path in the tree, so a build stays green until one filename tips it over.
#
# The deepest object path the cxx-client generates sits 160 chars below the build temp dir:
#     \deps\couchbase-cxx-client\CMakeFiles\couchbase_cxx_client_static_intermediate.dir
#     \core\impl\transaction_get_multi_replicas_from_preferred_server_group_spec.obj
# and distutils appends \Release to build_temp on Windows (build_ext.finalize_options), so
# both come out of the same budget: 259 - 160 - 8 = 91.
$BuildTempMaxLen = 91

# Fail BEFORE the compile rather than 40 minutes into it with C1083 and no filename.
#
# Windows only, and not merely because that is where CI builds: MAX_PATH is a Win32 limit, so
# on a POSIX host (pwsh runs there too) this would reject a perfectly buildable deep checkout.
# $env:OS rather than $IsWindows, which does not exist in PowerShell 5.1.
function Assert-BuildTempFits($temp) {
    if (-not $temp) { return }
    if ($env:OS -ne "Windows_NT") { return }
    if ($temp.Length -le $BuildTempMaxLen) {
        Write-Log "wheel-native: build temp path is $($temp.Length)/$BuildTempMaxLen chars"
        return
    }
    Stop-Task ("wheel-native: build temp path is $($temp.Length) chars, " +
        "$($temp.Length - $BuildTempMaxLen) over the $BuildTempMaxLen-char MAX_PATH budget: $temp. " +
        'MSVC does not fail on this path itself, it fails mid-compile with C1083 (cannot open ' +
        'compiler generated file) and an EMPTY filename, on whichever object path is deepest. ' +
        'Set PYCBC_BUILD_TEMP, together with PYCBC_BUILD_BASE and PYCBC_BUILD_LIB, to something ' +
        'shorter, or move the workspace nearer the drive root.')
}

# Pin setuptools' build tree to a path that outlives the build. pip builds from its OWN
# temporary copy of the sdist and deletes it on the way out, so at the default location the
# compile output, and every .pdb in it, is gone before symbols can be collected.
#
# All THREE vars are set, not only the base. Left to derive, build_temp and build_lib keep
# setuptools' interpreter-tagged names (temp.win-amd64-cpython-311 is 26 chars) and that alone
# is enough to put a normal Jenkins workspace over the budget above; t311 and l311 spend 4.
# They stay one directory per interpreter rather than one shared pair, which build_lib needs:
# it is the directory bdist_wheel packages, so sharing it across versions would ship one
# version's .pyd inside another version's wheel.
#
# An adapter (or a developer) that presets these wins, but the budget is checked either way:
# the point is that nothing can quietly reintroduce a path MSVC cannot build under.
function Set-BuildBase {
    # plat_specifier is how setuptools names the dirs it derives from build_base. Needed to
    # report the default being replaced, and to check a caller that set only the base.
    $tags = @(& $Python -c "import sys, sysconfig; print('%s-%s' % (sysconfig.get_platform(), sys.implementation.cache_tag)); print('%d%d' % sys.version_info[:2])")
    if ($LASTEXITCODE -ne 0 -or $tags.Count -lt 2) {
        Stop-Task "wheel-native: could not read the interpreter tags needed for the build paths"
    }
    $plat = $tags[0]
    $ver = $tags[1]

    if ($env:PYCBC_BUILD_BASE -or $env:PYCBC_BUILD_TEMP -or $env:PYCBC_BUILD_LIB) {
        $effTemp = $env:PYCBC_BUILD_TEMP
        if (-not $effTemp) { $effTemp = Join-Path $env:PYCBC_BUILD_BASE "temp.$plat" }
        Write-Log ("wheel-native: PYCBC_BUILD_* preset, left alone " +
                   "(base=$($env:PYCBC_BUILD_BASE) temp=$($env:PYCBC_BUILD_TEMP) lib=$($env:PYCBC_BUILD_LIB))")
        Assert-BuildTempFits $effTemp
        return
    }

    $base = Join-Path $ProjectRoot ".cbci"
    $temp = Join-Path $base "t$ver"
    $lib = Join-Path $base "l$ver"
    Assert-BuildTempFits $temp

    # Clear THIS interpreter's two dirs, not the whole base: a sibling version's tree in the
    # same workspace belongs to a wheel that is already packed, while a stale build_lib is
    # exactly what would ship, since build_lib is what bdist_wheel packages.
    foreach ($d in @($temp, $lib)) {
        if (Test-Path $d) { Remove-Item -Recurse -Force $d -ErrorAction SilentlyContinue }
    }
    New-Item -ItemType Directory -Force -Path $temp, $lib | Out-Null
    $env:PYCBC_BUILD_BASE = $base
    $env:PYCBC_BUILD_TEMP = $temp
    $env:PYCBC_BUILD_LIB = $lib
    Write-Log "wheel-native: PYCBC_BUILD_BASE=$base (default, cleared)"
    Write-Log "wheel-native: PYCBC_BUILD_TEMP=$temp (setuptools default would be temp.$plat)"
    Write-Log "wheel-native: PYCBC_BUILD_LIB=$lib (setuptools default would be lib.$plat)"
}

# Move Windows symbols out of a freshly built wheel and prove what is left belongs there.
# Returns @{ ModuleNames; SymbolsRecovered }.
#
# On Windows the compiler puts debug info in a separate .pdb instead of in the binary, so
# there is no strip step: the release wheel is lean as long as nothing but the extension
# module reaches the package directory. A .pdb sitting INSIDE the wheel therefore means the
# build redirected its output too broadly, and it takes every other executable in the build
# tree along with it.
#
# The extension's own .pdb is a wanted artifact in the wrong place, so it moves to dist_debug
# under the wheel stem - the same name the build-tree collection uses, because a .pdb is bound
# to one exact binary and the linker names them all after the CMake target. Any other binary
# is a stray. The wheel is repacked without either one, and a stray also fails the build,
# since a stray that only warns is a stray that ships. CBCI_WHEEL_ALLOW_STRAYS=true downgrades
# that to a log line, which is what building an SDK branch predating the fix needs.
#
# Repacking goes through `wheel unpack` / `wheel pack` rather than editing the zip so that
# RECORD is regenerated: a wheel whose RECORD lists a file that is no longer in the archive
# fails at install time, not here.
function Invoke-WheelSymbolSplit($vpy, $wheelPath, $distDir, $debugDir) {
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($wheelPath)
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ("cbci-whl-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    try {
        # Out-Host, not bare invocation: a native command's stdout inside a function joins that
        # function's OUTPUT stream, so `wheel` chatter would end up in front of the hashtable
        # this returns and the caller would read a property off an array.
        & $vpy -m wheel unpack $wheelPath -d $work | Out-Host
        if ($LASTEXITCODE -ne 0) { Stop-Task "wheel-native: could not unpack $stem to inspect its payload" }
        $roots = @(Get-ChildItem -Path $work -Directory)
        if ($roots.Count -ne 1) {
            Stop-Task "wheel-native: expected one unpacked tree for $stem, found $($roots.Count)"
        }
        $root = $roots[0].FullName

        # .dist-info holds metadata only; a binary there would be a stray of a different kind
        # and is not this check's business.
        $binaries = @(Get-ChildItem -Path $root -Recurse -File |
            Where-Object { ($WheelBinarySuffixes -contains $_.Extension.ToLower()) -and
                           ($_.Directory.Name -notlike "*.dist-info") })
        $modNames = @($binaries | Where-Object { $_.Extension -ieq ".pyd" } |
            ForEach-Object { Get-ModuleToken $_.Name } | Select-Object -Unique)

        $symbols = @($binaries | Where-Object {
            ($_.Extension -ieq ".pdb") -and ($modNames -contains (Get-ModuleToken $_.Name)) })
        $strays = @($binaries | Where-Object {
            ($_.Extension -ine ".pyd") -and ($symbols -notcontains $_) })

        # More than one extension module would make "<stem>.pdb" ambiguous. Non-fatal, the
        # same way missing symbols are: the release wheel stands on its own either way.
        if ($symbols.Count -gt 1) {
            Write-Log "wheel-native: $($symbols.Count) module .pdb(s) in $stem, cannot name them per wheel stem: $($symbols.Name -join ', ')"
            $strays += $symbols
            $symbols = @()
        }

        $removed = 0
        if ($symbols.Count -eq 1) {
            $srcName = $symbols[0].Name
            $srcMB = [int]($symbols[0].Length / 1MB)
            $destName = $stem + ".pdb"
            Move-Item $symbols[0].FullName -Destination (Join-Path $debugDir $destName) -Force
            Write-Log "wheel-native: symbols $srcName ($srcMB MB) -> $destName, out of the release wheel"
            $removed++
        }
        foreach ($s in $strays) {
            Write-Log "wheel-native: STRAY $($s.Name) ($([int]($s.Length / 1MB)) MB) has no business in a release wheel, dropping"
            Remove-Item $s.FullName -Force
            $removed++
        }

        if ($removed -eq 0) {
            Copy-Item $wheelPath -Destination $distDir -Force
        } else {
            & $vpy -m wheel pack $root -d $distDir | Out-Host
            if ($LASTEXITCODE -ne 0) { Stop-Task "wheel-native: repack of $stem failed" }
            # The repack must not rename the wheel: validate/test and the release upload all
            # address it by the name the build advertised.
            if (-not (Test-Path (Join-Path $distDir ($stem + ".whl")))) {
                Stop-Task "wheel-native: repack produced something other than $stem.whl (dist has: $(@(Get-ChildItem $distDir).Name -join ', '))"
            }
            Write-Log "wheel-native: repacked $stem without $removed file(s)"
        }

        if ($strays.Count -gt 0) {
            $what = "wheel-native: $($strays.Count) stray binary(s) in $stem : $($strays.Name -join ', ')"
            if ($env:CBCI_WHEEL_ALLOW_STRAYS -eq "true") {
                Write-Log "$what (allowed by CBCI_WHEEL_ALLOW_STRAYS; the wheel was repacked without them)"
            } else {
                Stop-Task "$what. The SDK build is redirecting more than the extension module into the package directory. Set CBCI_WHEEL_ALLOW_STRAYS=true to build a branch that predates the fix."
            }
        }

        return @{ ModuleNames = $modNames; SymbolsRecovered = ($symbols.Count -eq 1) }
    } finally {
        Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
    }
}

# Returns why the SDK source at $target (an sdist .tar.gz or a source directory) cannot build
# under Ninja, or "" when it can. Read from the source itself rather than gated on a commit,
# so a backported fix, a cherry-pick or an old tag each get the right answer without a sha
# list to maintain.
#
# The one known blocker is a directory-scope add_definitions(/bigobj). Ninja hands directory
# compile options to every language, including boringssl's ASM_NASM sources, and nasm reads
# the flag as a second input file ("more than one input file specified"). The Visual Studio
# generator never passed it to nasm. A source that cannot be read keeps Ninja, the default.
function Test-NinjaCompatibleSource([string]$target) {
    $probe = @'
import os, re, sys, tarfile

def top_level_cmakelists(path):
    if os.path.isdir(path):
        with open(os.path.join(path, 'CMakeLists.txt'), 'rb') as f:
            return f.read()
    with tarfile.open(path) as tar:
        for m in tar:
            parts = m.name.strip('/').split('/')
            if len(parts) == 2 and parts[1] == 'CMakeLists.txt' and m.isfile():
                return tar.extractfile(m).read()
    raise FileNotFoundError('no top-level CMakeLists.txt in ' + path)

try:
    text = top_level_cmakelists(sys.argv[1]).decode('utf-8', 'replace')
except Exception as exc:
    print('unreadable: ' + repr(exc))
    sys.exit(0)
pattern = re.compile(r'^[ \t]*add_definitions[ \t]*\([^)#]*/bigobj', re.IGNORECASE | re.MULTILINE)
print('blocked' if pattern.search(text) else 'ok')
'@
    $probePath = Join-Path ([System.IO.Path]::GetTempPath()) ("cbci-ninja-probe-" + [System.Guid]::NewGuid().ToString("N") + ".py")
    Set-Content -Path $probePath -Value $probe
    try {
        $verdict = (& $Python $probePath $target 2>&1 | Out-String).Trim()
    } finally {
        Remove-Item -Force $probePath -ErrorAction SilentlyContinue
    }
    if ($verdict -eq "blocked") {
        return "the SDK's CMakeLists.txt applies /bigobj with add_definitions(), which Ninja passes to nasm"
    }
    if ($verdict -ne "ok") {
        Write-Log "wheel-native: could not check the SDK source for Ninja blockers, keeping Ninja ($verdict)"
    }
    return ""
}

# Pins a Visual Studio generator to the instance vcvarsall set up. Left to its default, CMake
# picks the newest Visual Studio on the agent: a VS2022 17.10+ toolset links a std::mutex that
# crashes (0xC0000005) against an older msvcp140.dll, which is what a VS2019-only machine has.
#
# Passed through CMAKE_GENERATOR and CMAKE_GENERATOR_INSTANCE rather than
# PYCBC_CMAKE_SET_GENERATOR, because setup.py turns that into `cmake -G`, and CMake reads the
# instance from the environment only when the generator comes from there too.
#
# The adapter forwards vcvarsall's PATH and VSCMD_VER (as CBCI_BUILD_VS_VERSION) but not
# VSINSTALLDIR, so the instance is read off the cl.exe on PATH, which sits under
# <instance>\VC\Tools\MSVC\<toolset>\bin.
function Set-VisualStudioGenerator {
    $generators = @{ "16" = "Visual Studio 16 2019"; "17" = "Visual Studio 17 2022" }
    $vsVersion = if ($env:CBCI_BUILD_VS_VERSION) { $env:CBCI_BUILD_VS_VERSION } else { "$env:VSCMD_VER" }
    $major = $vsVersion.Trim().Split('.')[0]
    $cl = Get-Command cl -ErrorAction SilentlyContinue
    $clPath = if ($cl) { $cl.Source } else { "" }
    $at = $clPath.IndexOf('\VC\Tools\MSVC\', [System.StringComparison]::OrdinalIgnoreCase)
    $vsInstall = if ($at -gt 0) { $clPath.Substring(0, $at) } else { "" }
    if (-not $vsInstall -or -not $generators.ContainsKey($major)) {
        Stop-Task ("wheel-native: cannot pin a Visual Studio generator to the vcvarsall environment " +
                   "(VS version '$vsVersion', cl '$clPath')")
    }
    $env:CMAKE_GENERATOR = $generators[$major]
    $env:CMAKE_GENERATOR_INSTANCE = $vsInstall
    Write-Log "wheel-native: CMAKE_GENERATOR=$($env:CMAKE_GENERATOR) CMAKE_GENERATOR_INSTANCE=$vsInstall"
    Write-Log "wheel-native: cl=$clPath"
}

# The CMake generator for the native Windows build. Set explicitly because CMake's default is
# the NEWEST Visual Studio installed on the agent, chosen without reference to the vcvarsall
# environment the adapter set up: on an agent carrying both VS2019 and VS2022 the pipeline
# reports it selected VS2019 and the wheel comes out built by the VS2022 toolset, which is a
# compiler nothing in the fleet was validated against. Ninja compiles with the cl.exe on PATH,
# so the selection the adapter made is the one that actually runs.
#
# PYCBC_CMAKE_SET_ARCH is deliberately not set beside it: setup.py turns it into `cmake -A`,
# a platform specification the Ninja generator rejects outright. The target architecture comes
# from vcvarsall's `amd64` argument instead.
#
# An SDK source that cannot build under Ninja gets a Visual Studio generator instead, pinned
# to the instance vcvarsall set up so the newest-VS default above cannot apply. See
# Test-NinjaCompatibleSource and Set-VisualStudioGenerator.
function Set-CMakeGenerator([string]$target) {
    if ($env:PYCBC_CMAKE_SET_GENERATOR) {
        Write-Log "wheel-native: PYCBC_CMAKE_SET_GENERATOR preset, left alone ($($env:PYCBC_CMAKE_SET_GENERATOR))"
        return
    }
    $reason = Test-NinjaCompatibleSource $target
    if ($reason) {
        Write-Log "wheel-native: not using Ninja: $reason"
        Set-VisualStudioGenerator
        return
    }
    if ($env:PYCBC_CMAKE_SET_ARCH) {
        Stop-Task ("wheel-native: PYCBC_CMAKE_SET_ARCH=$($env:PYCBC_CMAKE_SET_ARCH) is set, which becomes " +
                   "cmake -A and is rejected by the Ninja generator. Unset it, or preset " +
                   "PYCBC_CMAKE_SET_GENERATOR to a Visual Studio generator.")
    }
    # Checked by name rather than left to CMake: cmake reports a missing Ninja from inside the
    # pip build, a long way down the log, and which agents carry it is the open question.
    $ninja = Get-Command ninja -ErrorAction SilentlyContinue
    if (-not $ninja) { Stop-Task "wheel-native: generator is Ninja but ninja is not on PATH" }
    # The cl.exe path carries the toolset version (VC\Tools\MSVC\14.29.30133\...), so this is
    # the build-time record of WHICH compiler the generator will use. Before Ninja that could
    # only be read back afterwards, out of the built wheel's metadata.
    $cl = Get-Command cl -ErrorAction SilentlyContinue
    $clPath = if ($cl) { $cl.Source } else { "<not on PATH>" }
    $env:PYCBC_CMAKE_SET_GENERATOR = "Ninja"
    Write-Log "wheel-native: PYCBC_CMAKE_SET_GENERATOR=Ninja (ninja=$($ninja.Source))"
    Write-Log "wheel-native: cl=$clPath"
}

function Invoke-WheelNative {
    # NATIVE wheel build (no cibuildwheel) - the Jenkins path for Windows. Builds with the
    # on-PATH (cbdep) python + the existing MSVC/cmake/go toolchain env (getEnvStr). Unlike
    # POSIX, Windows debug info lives in separate .pdb files rather than in the .pyd, so there
    # is no strip and no debug wheel: the .pdb IS the debug artifact, and the release wheel is
    # lean once the .pdb is out of it. See engine.py adapter_jenkins_tags.
    Write-Log "wheel-native: building wheel natively (no cibuildwheel)"

    # Export the same PYCBC_* knobs the engine resolves (PYCBC_USE_OPENSSL,
    # PYCBC_BUILD_TYPE=RelWithDebInfo, ...) so the native build matches the planned config.
    # Build from the sdist (CPM cache baked in) when present, else the cwd checkout.
    $target = "."
    $sdistArgs = @()
    if (Test-Path "dist") {
        $sdist = Get-ChildItem "dist\*.tar.gz" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($sdist) { $target = $sdist.FullName; $sdistArgs = @("--from-sdist") }
    }

    $buildEnvLines = & $Python $Engine build-env wheel @sdistArgs
    if ($LASTEXITCODE -ne 0) { Stop-Task "wheel-native: build-env wheel failed" }
    Import-EngineEnvPairs $buildEnvLines
    Set-BuildBase

    & $Python -m pip install --upgrade pip
    & $Python -m pip install wheel
    if ($LASTEXITCODE -ne 0) { Stop-Task "wheel-native: failed to install build deps" }

    Set-CMakeGenerator $target

    $bdist = Join-Path ([System.IO.Path]::GetTempPath()) ("cbci-bdist-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $bdist | Out-Null

    $pipArgs = @("-m", "pip", "wheel", $target, "--no-deps", "-w", $bdist)
    if ($env:CBCI_BUILD_VERBOSITY) { $pipArgs += "-v" }
    Write-Log "wheel-native: building wheel (target=$target)"
    & $Python @pipArgs
    if ($LASTEXITCODE -ne 0) { Stop-Task "wheel-native: pip wheel failed" }

    $distDir = Join-Path $ProjectRoot "wheelhouse\dist"
    $debugDir = Join-Path $ProjectRoot "wheelhouse\dist_debug"
    New-Item -ItemType Directory -Force -Path $distDir, $debugDir | Out-Null

    $wheels = @(Get-ChildItem (Join-Path $bdist "*.whl") -ErrorAction SilentlyContinue)
    if ($wheels.Count -eq 0) { Stop-Task "wheel-native: pip produced no wheel in $bdist" }

    $pdbCount = 0
    foreach ($w in $wheels) {
        $pdbCount += Save-WheelSymbols -wheelPath $w.FullName -distDir $distDir -debugDir $debugDir
    }
    Write-Log "wheel-native: collected $pdbCount .pdb file(s) into dist_debug"

    # Fatal, unlike the record below: a wheel that fails the CA bundle policy must not be
    # stashed. Windows is where an empty bundle hurts most (no usable system CA path).
    $caFacts = Test-CaBundleWheels $distDir

    # AFTER the build, because the record hashes the wheels this unit produced. Diagnostics,
    # so a failure here is swallowed the same way tasks.sh consumes it with `||`.
    try { Write-BuildInfo $buildEnvLines $caFacts } catch { Write-Log "build-info: not recorded (non-fatal): $_" }

    Remove-Item -Recurse -Force $bdist -ErrorAction SilentlyContinue
}

# --- CA bundle -----------------------------------------------------------------
#
# Windows half of tasks.sh's _ca_bundle_check_wheels: check every wheel in $dir against the
# sdist in dist\ (when there is one) and return the last wheel's key=value facts for the
# build record. ca_bundle_check.py holds the logic. An empty policy means a pure-Python
# project, which has no bundle to check.
function Test-CaBundleWheels([string]$dir) {
    $caEnv = & $Python $Engine ca-bundle-env wheel
    if ($LASTEXITCODE -ne 0) { Stop-Task "failed to resolve ca-bundle-env wheel" }
    if (-not ((@($caEnv) -join " ").Trim())) { return @() }
    Import-EngineEnvPairs $caEnv

    $checker = Join-Path $ScriptDir "ca_bundle_check.py"
    $sdist = Get-ChildItem (Join-Path $ProjectRoot "dist\*.tar.gz") -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $sdist) { Write-Log "ca-bundle: no sdist in dist\, wheels are checked without it" }
    $wheels = @(Get-ChildItem (Join-Path $dir "*.whl") -ErrorAction SilentlyContinue)
    if ($wheels.Count -eq 0) { Stop-Task "ca-bundle: no wheels to check in $dir" }

    $facts = @()
    foreach ($w in $wheels) {
        $checkArgs = @($checker, "wheel", $w.FullName)
        if ($sdist) { $checkArgs += @("--sdist", $sdist.FullName) }
        $facts = @(& $Python @checkArgs)
        if ($LASTEXITCODE -ne 0) { Stop-Task "ca-bundle: $($w.Name) failed the policy" }
    }
    return $facts
}

# --- build-info ---------------------------------------------------------------
#
# Windows half of the permanent build record. tasks.sh writes the POSIX half; the keys shared
# with it mean the same thing on both sides, and the release packer (tasks.sh
# build-info-pack) reads either without knowing which wrote it.
#
# Why a release needs it: nothing in the SDK sha pins the toolchain here. The AGENT supplies
# MSVC and the Windows SDK, and the archive holding the only current record of that expires.
#
# Written from wheel-native, the verb an adapter picks when it provisions the interpreter
# itself, which on Windows is every adapter. Invoke-Wheel (cibuildwheel) is left alone.

# Best-effort probe: a missing tool degrades ONE line to "unknown" and never fails a green
# build. $ErrorActionPreference is "Stop" at the top of this file, which promotes a native
# command's stderr to a terminating error, so every probe has to be inside a try.
function Get-BuildInfoProbe($block) {
    try {
        $v = & $block
        if ($null -eq $v) { return "unknown" }
        $s = ([string]$v).Trim()
        if ($s) { return $s }
        return "unknown"
    } catch {
        return "unknown"
    }
}

# The MSVC toolset that compiled this wheel. VCToolsVersion is set only inside a developer
# prompt, and the pipeline does not open one: setuptools locates MSVC through vswhere on its
# own. So ask vswhere the same question rather than recording "unknown" for a toolchain that
# is demonstrably present.
function Get-MsvcToolset {
    # The adapter's value first: it is read out of the vcvarsall the build actually ran, which
    # is the only source that knows WHICH Visual Studio was selected. VCToolsVersion next, for
    # a local run inside a developer shell. The vswhere fallback last, and it is a guess: the
    # newest toolset INSTALLED, which is not the one used on an agent pinned to an older VS.
    if ($env:CBCI_BUILD_MSVC_TOOLSET) { return $env:CBCI_BUILD_MSVC_TOOLSET.Trim() }
    if ($env:VCToolsVersion) { return $env:VCToolsVersion.Trim() }
    $pf = ${env:ProgramFiles(x86)}
    if (-not $pf) { return "unknown" }
    $vswhere = Join-Path $pf "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) { return "unknown" }
    # Out-Null is NOT used here because the value IS the return: keep the capture explicit.
    $install = & $vswhere -latest -products * -property installationPath 2>$null |
        Select-Object -First 1
    if (-not $install) { return "unknown" }
    $verFile = Join-Path $install "VC\Auxiliary\Build\Microsoft.VCToolsVersion.default.txt"
    if (-not (Test-Path $verFile)) { return "unknown" }
    return (Get-Content $verFile -TotalCount 1).Trim()
}

function Get-WindowsSdkVersion {
    if ($env:WindowsSDKVersion) { return $env:WindowsSDKVersion.Trim().TrimEnd('\') }
    $pf = ${env:ProgramFiles(x86)}
    if (-not $pf) { return "unknown" }
    $inc = Join-Path $pf "Windows Kits\10\Include"
    if (-not (Test-Path $inc)) { return "unknown" }
    $dirs = @(Get-ChildItem $inc -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d+(\.\d+)+$' })
    if ($dirs.Count -eq 0) { return "unknown" }
    # Sorted as a VERSION, not as a string: 10.0.9999 sorts above 10.0.10240 lexically.
    return ($dirs | Sort-Object { [version]$_.Name } | Select-Object -Last 1).Name
}

# Records ONE wheel unit, as wheelhouse\build-info\<unit>.txt, matching tasks.sh's format.
#
# $caFacts are the CA bundle check's key=value lines, recorded as returned.
# $buildEnvLines is what the engine handed the build, so abi3 is recorded as the value the
# BUILD CONSUMED rather than re-derived here. That matters: the Jenkins ABI3 parameter is
# three-way (auto/true/false) resolved by a commit gate, so without this nothing records
# which way "auto" fell.
function Write-BuildInfo($buildEnvLines, $caFacts) {
    $prefix = if ($env:CBCI_PROJECT_PREFIX) { $env:CBCI_PROJECT_PREFIX } else { "PYCBC" }

    # build-env prints ALL pairs on ONE space-separated line (engine's _emit_pairs), so
    # tokenize on whitespace exactly like Import-EngineEnvPairs does. Iterating raw lines
    # would see one token and miss the rest.
    $abi3 = "false"
    $abi3Floor = ""
    foreach ($pair in ((@($buildEnvLines) -join " ") -split '\s+')) {
        if ($pair -eq "${prefix}_PY_LIMITED_API=ON") { $abi3 = "true" }
        if ($pair -like "${prefix}_PY_LIMITED_API_VERSION=*") {
            $abi3Floor = $pair.Split("=", 2)[1]
        }
    }

    $platform = if ($env:CBCI_BUILD_PLATFORM) { $env:CBCI_BUILD_PLATFORM } else { "windows" }
    $arch = if ($env:CBCI_BUILD_ARCH) { $env:CBCI_BUILD_ARCH } else { "x86_64" }
    $pyver = $env:CBCI_PYTHON_VERSION

    # <platform>_<arch>_<cpXY|abi3>, the same unit key tasks.sh builds. Unique per unit,
    # which is load-bearing: the adapters union these files from every unit into one
    # directory, and a name collision there overwrites silently rather than reporting.
    if ($abi3 -eq "true") {
        $suffix = "abi3"
    } elseif ($pyver) {
        $suffix = "cp" + ($pyver -replace '\.', '')
    } else {
        $suffix = "all"
    }
    $unit = "${platform}_${arch}_${suffix}"

    $infoDir = Join-Path $ProjectRoot "wheelhouse\build-info"
    New-Item -ItemType Directory -Force -Path $infoDir | Out-Null
    $info = Join-Path $infoDir "$unit.txt"

    # CI identity arrives through NEUTRAL vars the adapter sets (Jenkins NODE_NAME and
    # JOB_NAME #BUILD_NUMBER; GHA runner.name, workflow #run_number, ImageVersion), so this
    # file speaks no CI's vocabulary. The agent falls back to the machine name, which keeps
    # the single most investigation-critical field correct even from a bare local run.
    $agent = if ($env:CBCI_BUILD_AGENT) { $env:CBCI_BUILD_AGENT } else { $env:COMPUTERNAME }
    if (-not $agent) { $agent = "unknown" }
    $buildRef = if ($env:CBCI_BUILD_REF) { $env:CBCI_BUILD_REF } else { "unknown" }
    $runnerImage = if ($env:CBCI_BUILD_IMAGE) { $env:CBCI_BUILD_IMAGE } else { "unknown" }

    # Both shas, because a release is the product of two repos and the release version names
    # only one of them. The adapter's value wins: under CI the wheel is built from an
    # extracted sdist, which ships the C++ core's SOURCE but no .git at all, so the git probes
    # find nothing and every record reads "unknown". The CI that checked the source out is the
    # one place that knows.
    # The git fallback still covers a local run, where ProjectRoot IS a real repo. The
    # submodule is matched by NAME rather than a hardcoded deps\ path, so moving it does not
    # silently record "unknown".
    $sdkSha = if ($env:CBCI_BUILD_SDK_SHA) { $env:CBCI_BUILD_SDK_SHA } else {
        Get-BuildInfoProbe { git -C $ProjectRoot rev-parse HEAD 2>$null | Select-Object -First 1 }
    }
    $cxxSha = if ($env:CBCI_BUILD_CXX_SHA) { $env:CBCI_BUILD_CXX_SHA } else {
        Get-BuildInfoProbe {
            $line = git -C $ProjectRoot submodule status --recursive 2>$null |
                Where-Object { $_ -match 'cxx-client' } | Select-Object -First 1
            if ($line) { ($line.Trim() -split '\s+')[0].TrimStart('+', '-', 'U') }
        }
    }

    $lines = @(
        "unit=$unit"
        "platform=$platform"
        "arch=$arch"
        "python=$(if ($pyver) { $pyver } elseif ($abi3Floor) { $abi3Floor } else { 'all' })"
        "abi3=$abi3"
    )
    if ($abi3 -eq "true") {
        $lines += "abi3_floor=$(if ($abi3Floor) { $abi3Floor } else { 'unknown' })"
    }
    $lines += @(
        "agent=$agent"
        "build=$buildRef"
        "runner_image=$runnerImage"
        "sdk_sha=$sdkSha"
        "cxx_client_sha=$cxxSha"
        "msvc_toolset=$(Get-BuildInfoProbe { Get-MsvcToolset })"
        # Which Visual Studio, spelled out. The toolset above is a directory version
        # (14.29 vs 14.30); this is the number the agent was provisioned by, and the two
        # matter separately because the build picks its VS by AGENT NAME.
        "vs_version=$(Get-BuildInfoProbe {
            if ($env:CBCI_BUILD_VS_VERSION) { $env:CBCI_BUILD_VS_VERSION } else { $env:VSCMD_VER }
        })"
        "windows_sdk=$(Get-BuildInfoProbe { Get-WindowsSdkVersion })"
        # Via cmd, not `cl.exe 2>&1` directly: cl writes its banner to STDERR, and PowerShell
        # turns native stderr into error records, which Get-BuildInfoProbe then catches and
        # reports as "unknown". cmd merges the streams before PowerShell sees them. Worth
        # having even next to msvc_toolset: this is the only field naming the compiler BINARY
        # that ran, rather than the toolchain directory it was selected from.
        "cl=$(Get-BuildInfoProbe {
            # Guarded, so a cl that is not on PATH yields "unknown" rather than cmd's
            # "not recognized" text sitting in the field. ErrorActionPreference is relaxed
            # for the same reason the call goes through cmd: cl exits non-zero when invoked
            # with no arguments, and that must not discard the banner it already printed.
            if (Get-Command cl.exe -ErrorAction SilentlyContinue) {
                $ErrorActionPreference = "Continue"
                (& cmd /c "cl 2>&1") | Select-Object -First 1
            }
        })"
        "runner_os=$([System.Environment]::OSVersion.Version.ToString())"
        "host_arch=$(if ($env:PROCESSOR_ARCHITECTURE) { $env:PROCESSOR_ARCHITECTURE } else { 'unknown' })"
        "cmake=$(Get-BuildInfoProbe { ((cmake --version 2>&1 | Select-Object -First 1) -split '\s+')[-1] })"
    )

    # The wheels this unit produced, with hashes, so a wheel someone downloaded from PyPI can
    # be matched back to the record of what built it. Indexed rather than repeated keys:
    # normally there is exactly one (the adapters fan out one python per unit).
    $dist = Join-Path $ProjectRoot "wheelhouse\dist"
    $built = @(Get-ChildItem (Join-Path $dist "*.whl") -ErrorAction SilentlyContinue |
        Sort-Object Name)
    $lines += "wheel_count=$($built.Count)"
    for ($i = 0; $i -lt $built.Count; $i++) {
        $n = $i + 1
        $lines += "wheel_$n=$($built[$i].Name)"
        $hash = Get-BuildInfoProbe {
            (Get-FileHash -Algorithm SHA256 -LiteralPath $built[$i].FullName).Hash.ToLower()
        }
        $lines += "wheel_${n}_sha256=$hash"
    }
    # The CA bundle facts Test-CaBundleWheels returned (ca_bundle_date, ca_check, ...).
    foreach ($f in @($caFacts)) { if ($f) { $lines += [string]$f } }

    # ASCII + LF, so the file is byte-identical in shape to the ones tasks.sh writes and the
    # packer does not have to care which platform produced which member.
    $text = ($lines -join "`n") + "`n"
    [System.IO.File]::WriteAllText($info, $text, [System.Text.UTF8Encoding]::new($false))
    foreach ($l in $lines) { Write-Log "  build-info: $l" }
}

# The GoCAVES binary for this arch, cached under the CI-core dir by version, so it downloads
# once per agent. Fetched here rather than in the smoke: the clean venv has no certifi.
# Mirrors _validate_caves_bin in tasks.sh. Returns the path.
function Get-ValidateCavesBin {
    $version = $env:CBCI_VALIDATE_CAVES_VERSION
    if ([string]::IsNullOrWhiteSpace($version)) { Stop-Task "validate: CBCI_VALIDATE_CAVES_VERSION unset" }
    $asset = "gocaves-windows.exe"
    if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { $asset = "gocaves-windows-arm64.exe" }
    $dir = Join-Path (Join-Path $PSScriptRoot ".gocaves") $version
    $bin = Join-Path $dir $asset
    if ((Test-Path $bin) -and ((Get-Item $bin).Length -gt 0)) { return $bin }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $url = "https://github.com/couchbaselabs/gocaves/releases/download/$version/$asset"
    $partial = "$bin.$PID.partial"
    Write-Log "validate: fetching $url"
    # PowerShell 5.1 defaults to TLS 1.0, which GitHub refuses, and its progress bar slows
    # the download by an order of magnitude.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $savedProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"
    try {
        Invoke-WebRequest -Uri $url -OutFile $partial -UseBasicParsing
    } catch {
        Stop-Task "validate: failed to fetch ${url}: $_"
    } finally {
        $ProgressPreference = $savedProgress
    }
    # A temp name and a rename, so an interrupted fetch never leaves a truncated binary for
    # the next run to trust.
    Move-Item -Force $partial $bin
    return $bin
}

function Invoke-Validate {
    Import-EngineEnvPairs (& $Python $Engine validate-env)
    if ($env:CBCI_VALIDATE_KV -eq "true") { $env:CBCI_VALIDATE_CAVES_BIN = Get-ValidateCavesBin }
    $vIndex = if ($env:CBCI_PACKAGING_INDEX) { $env:CBCI_PACKAGING_INDEX } else { "<local>" }
    Write-Log "validate: package=$($env:CBCI_VALIDATE_PACKAGE) ssl=$($env:CBCI_VALIDATE_SSL) index=$vIndex"

    $venvRoot = [System.IO.Path]::GetTempFileName()
    Remove-Item $venvRoot
    New-Item -ItemType Directory -Path $venvRoot -Force | Out-Null
    $venvPath = Join-Path $venvRoot "venv"

    & $Python -m venv $venvPath
    $vpy = Join-Path $venvPath "Scripts\python.exe"
    & $vpy -m pip install --upgrade pip

    Install-SdkPackage $vpy

    # Emitted by the engine and written without a BOM, which python would otherwise read as
    # a stray character ahead of the first import.
    $smokeScript = (& $Python $Engine validate-smoke) -join "`n"
    if ($LASTEXITCODE -ne 0) { Stop-Task "validate: failed to emit the smoke script" }
    $scriptPath = Join-Path $venvRoot "smoke.py"
    [System.IO.File]::WriteAllText($scriptPath, $smokeScript + "`n", [System.Text.UTF8Encoding]::new($false))
    # -X faulthandler: the smoke can print every line above and STILL exit non-zero, because the
    # core's C++ teardown runs after the last print (couchbase registers an atexit hook, and a
    # console logger sink is deliberately left to static teardown). Windows reports that as a
    # bare exit code with no text, so without this the log reads "smoke OK" then a failure with
    # nothing connecting the two.
    & $vpy -X faulthandler $scriptPath
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        # Hex as well: a teardown fault is an NTSTATUS (0xC0000005, 0xC0000409, ...) that is
        # unreadable in decimal, and it is what separates a crash from a Python-level exit.
        $hex = "0x{0:X8}" -f ($exitCode -band 0xFFFFFFFF)
        Write-Log "smoke venv kept for inspection: $venvRoot"
        Stop-Task "Smoke validation failed (python exited $exitCode / $hex)"
    }

    Remove-Item -Recurse -Force $venvRoot
    Write-Log "Validation completed successfully."
}

function Invoke-TestSetup {
    # Build the artifact-isolation test tree under .cbci_test (needs the SDK checkout). CI
    # doesn't call this directly - every fan-out test node gets the SDK checkout (Jenkins
    # stashes it once from a single checkout stage) and builds its own tree inline via
    # Invoke-Test. This exists for local/manual use, mirroring tasks.sh's `test-setup`: run it
    # once and reuse the tree across repeated `tasks.ps1 test` invocations.
    $testDir = Join-Path $ProjectRoot ".cbci_test"
    if (Test-Path $testDir) { Remove-Item -Recurse -Force $testDir }
    New-Item -ItemType Directory -Path $testDir -Force | Out-Null
    $testRoot = Invoke-BuildTestTree $testDir
    if (-not $testRoot) { Stop-Task "Test setup did not produce test tree" }
    Write-Log "test-setup: test tree ready at $testRoot"
}

# Run engine.py test-setup and return the tree root it printed (its LAST stdout line - mirrors
# tasks.sh's `test-setup ... | tail -1`), or $null. NOT `Join-Path $testDir "pycbc_test"` +
# Test-Path: test_setup() creates that directory in its FIRST step (renamed API dirs), then
# generates pytest.ini/requirements-test.txt afterward - so a crash partway through (e.g. a
# pre-3.11 interpreter whose tomli backport didn't actually install) still leaves the directory
# sitting there, and a bare Test-Path would misreport a half-built tree as done. Capturing
# engine.py's own last-line output means a crash before `print(test_root)` yields nothing here,
# so the caller's check below catches it instead of failing later with a confusing "file not
# found" deep inside pip. try/catch (not just checking $LASTEXITCODE): $ErrorActionPreference =
# "Stop" (top of script) promotes the subprocess's stderr into a terminating exception - see
# Select-Wheel's identical guard above.
function Invoke-BuildTestTree($testDir) {
    $lines = $null
    try {
        $lines = & $Python $Engine test-setup $testDir
    } catch {
        # non-fatal here: fall through with $lines unset so the caller reports it clearly
    }
    if (-not $lines) { return $null }
    $root = $lines | Select-Object -Last 1
    if ($root -and (Test-Path $root)) { return $root }
    return $null
}

function Invoke-Test {
    Write-Log "running tests"
    Import-EngineEnvPairs (& $Python $Engine validate-env)

    # Prefer a PRE-BUILT tree staged here (a dev ran Invoke-TestSetup by hand) - otherwise
    # build it inline from the SDK checkout CI already staged under ProjectRoot (Jenkins: one
    # checkout stage stashes it for every fan-out node). The tree is
    # platform/arch/python/install_type independent, so building it per node is cheap and
    # never wrong. Detect by pytest.ini at a tree root under .cbci_test; do NOT delete a
    # pre-built tree.
    $testDir = Join-Path $ProjectRoot ".cbci_test"
    $testRoot = $null
    if (Test-Path $testDir) {
        $testRoot = Get-ChildItem -Path $testDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path (Join-Path $_.FullName "pytest.ini") } |
            Select-Object -First 1 -ExpandProperty FullName
    }
    if ($testRoot) {
        Write-Log "test tree = $testRoot (reusing pre-built)"
    } else {
        if (Test-Path $testDir) { Remove-Item -Recurse -Force $testDir }
        New-Item -ItemType Directory -Path $testDir -Force | Out-Null
        $testRoot = Invoke-BuildTestTree $testDir
        if (-not $testRoot) { Stop-Task "Test setup did not produce test tree" }
        Write-Log "test tree = $testRoot (built)"
    }

    $cmds = & $Python $Engine test-cmds

    $venvRoot = [System.IO.Path]::GetTempFileName()
    Remove-Item $venvRoot
    New-Item -ItemType Directory -Path $venvRoot -Force | Out-Null
    $venvPath = Join-Path $venvRoot "venv"

    & $Python -m venv $venvPath
    $vpy = Join-Path $venvPath "Scripts\python.exe"
    & $vpy -m pip install --upgrade pip

    Install-SdkPackage $vpy
    & $vpy -m pip install -r (Join-Path $testRoot "requirements-test.txt")

    $junitDir = [System.Environment]::GetEnvironmentVariable("CBCI_JUNIT_DIR")
    if ($junitDir -and -not (Test-Path $junitDir)) {
        New-Item -ItemType Directory -Path $junitDir -Force | Out-Null
    }

    Push-Location $testRoot
    $rc = 0
    $origPath = $env:PATH
    $env:PATH = "$(Join-Path $venvPath "Scripts");$origPath"

    try {
        $idx = 1
        foreach ($cmd in $cmds) {
            if ($cmd.Trim()) {
                $fullCmd = $cmd
                if ($junitDir) {
                    if ($cmd -match "pytest" -or $cmd -match "py.test") {
                        $apiname = "override-$idx"
                        if ($cmd -match "acouchbase") {
                            $apiname = "acouchbase"
                        } elseif ($cmd -match "txcouchbase") {
                            $apiname = "txcouchbase"
                        } elseif ($cmd -match "couchbase") {
                            $apiname = "couchbase"
                        }
                        $fullCmd = "$cmd --junitxml=$junitDir\junit-$apiname.xml"
                        $idx++
                    }
                }
                Write-Log "run: $fullCmd"
                cmd /c $fullCmd
                if ($LASTEXITCODE -ne 0) { $rc = $LASTEXITCODE }
            }
        }
    } finally {
        $env:PATH = $origPath
        Pop-Location
        Remove-Item -Recurse -Force $venvRoot
    }

    if ($rc -ne 0) { Stop-Task "pytest failed (rc=$rc)" }
    Write-Log "tests completed successfully."
}

# Optional artifact log (CBCI_LOG_FILE) - on par with tasks.sh: re-invoke this script
# once with output teed to the file the vendor CI archives. Tee-Object (not
# Start-Transcript) so native build output is captured under Windows PowerShell 5.1 too.
# Guarded against recursion; internal hooks (_*) are skipped.
if ($env:CBCI_LOG_FILE -and -not $env:CBCI_LOG_TEEING -and ($Stage -notlike "_*")) {
    $logDir = Split-Path -Parent $env:CBCI_LOG_FILE
    if ($logDir) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
    $env:CBCI_LOG_TEEING = "1"
    $exe = (Get-Process -Id $PID).Path
    $reArgs = @('-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, $Stage)
    if ($Args) { $reArgs += $Args }
    & $exe @reArgs 2>&1 | Tee-Object -FilePath $env:CBCI_LOG_FILE
    exit $LASTEXITCODE
}

# Every stage reads dist\ and wheelhouse\ relative to the project, as tasks.sh does after its
# `cd "${PROJECT_ROOT}"`. A CI that starts outside the checkout would otherwise miss them.
Set-Location $ProjectRoot

switch ($Stage) {
    { $_ -in @("display-info", "display_info") } { Invoke-DisplayInfo; break }
    "lint"                                       { Invoke-Lint; break }
    "sdist"                                      { Invoke-Sdist; break }
    "wheel"                                      { Invoke-Wheel; break }
    "wheel-native"                               { Invoke-WheelNative; break }
    "_wheel-repair"                              { Invoke-WheelRepairHook $Args; break }
    "validate"                                   { Invoke-Validate; break }
    { $_ -in @("test-setup", "test_setup") }     { Invoke-TestSetup; break }
    "test"                                       {
        Invoke-Test
        break
    }
    default { Stop-Task "unknown stage: $Stage" }
}
