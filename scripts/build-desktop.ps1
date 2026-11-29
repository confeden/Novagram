param(
    [ValidateSet("Debug", "Release")]
    [string]$Config = "Release",

    [switch]$Prepare,

    # Retained for callers of earlier bases. Upstream now pins Qt 6 for every build.
    [switch]$Qt6,

    [switch]$ForceConfigure,

    [string[]]$PrepareStage = @(),

    [switch]$PrepareOnly,

    # Six of the eight cores. Ninja is what actually spends them, and the
    # final link is single threaded, so a higher number shortens the compile
    # phase without touching the peak memory of the link.
    [ValidateRange(1, 16)]
    [int]$MaxParallelJobs = 6,

    # Fall back to MSVC link.exe. Kept as an escape hatch: lld-link is the
    # default below because it is several times faster on the final link, but
    # a linker is exactly the kind of thing that can produce a binary which
    # builds and then misbehaves, so there has to be a way back without
    # editing this file.
    [switch]$MsvcLink
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$desktopRoot = Join-Path $root "desktop\novagram-desktop"
$telegramRoot = Join-Path $desktopRoot "Telegram"
$buildDir = Join-Path $desktopRoot "out"
$toolchainRoot = "D:\Programs\BuildTools"
$llvmRoot = "D:\Programs\LLVM-22.1.7"
$lldLink = Join-Path $llvmRoot "bin\lld-link.exe"

& (Join-Path $PSScriptRoot "check-upstream.ps1") -Project Desktop

function Assert-File($path, $name) {
    if (!(Test-Path -LiteralPath $path)) {
        throw "$name not found: $path"
    }
}

function Quote-Cmd($value) {
    '"' + ($value -replace '"', '\"') + '"'
}

$portablePaths = @(
    # vcvars64.bat calls vswhere.exe by bare name, so the Visual Studio
    # Installer directory has to be reachable. An interactive developer shell
    # usually already has it; a shell started by tooling does not, and vcvars
    # then fails with "'vswhere.exe' is not recognized".
    "C:\Program Files (x86)\Microsoft Visual Studio\Installer",
    (Join-Path $llvmRoot "bin"),
    (Join-Path $toolchainRoot "Python310"),
    (Join-Path $toolchainRoot "Python310\Scripts"),
    (Join-Path $toolchainRoot "cmake-3.31.12-windows-x86_64\bin"),
    (Join-Path $toolchainRoot "ninja"),
    (Join-Path $toolchainRoot "nasm-3.01"),
    (Join-Path $toolchainRoot "yasm"),
    "D:\Programs\Microsoft\MSBuild\Current\Bin\amd64",
    "D:\Programs\Microsoft\MSBuild\Current\Bin",
    "C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\MSBuild\Current\Bin\amd64",
    "C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\MSBuild\Current\Bin"
)

foreach ($path in $portablePaths) {
    if (Test-Path -LiteralPath $path) {
        $env:PATH = "$path;$env:PATH"
    }
}

$vcvarsCandidates = @(
    "D:\Programs\Microsoft\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
)
$vcvars = $vcvarsCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if ([string]::IsNullOrWhiteSpace($vcvars)) {
    throw "Visual Studio 2026 Build Tools vcvars64.bat not found."
}

$msvcToolsRoot = Split-Path -Parent (Split-Path -Parent $vcvars)
$msvcToolsRoot = Join-Path (Split-Path -Parent $msvcToolsRoot) "Tools\MSVC"
$msvcVersion = Get-ChildItem -LiteralPath $msvcToolsRoot -Directory -ErrorAction SilentlyContinue |
    Sort-Object { [version]$_.Name } -Descending |
    Select-Object -First 1 -ExpandProperty Name
if ([string]::IsNullOrWhiteSpace($msvcVersion)) {
    throw "No MSVC toolset found under $msvcToolsRoot"
}
$msvcFamily = ([version]$msvcVersion).ToString(2)

Assert-File (Join-Path $toolchainRoot "Python310\python.exe") "Python 3.10"
Assert-File (Join-Path $toolchainRoot "cmake-3.31.12-windows-x86_64\bin\cmake.exe") "CMake"
Assert-File (Join-Path $toolchainRoot "ninja\ninja.exe") "Ninja"
Assert-File $lldLink "LLVM lld-link 22.1.7"

if (Test-Path (Join-Path $root ".novagram.local.ps1")) {
    . (Join-Path $root ".novagram.local.ps1")
}

$apiId = $env:NOVA_TELEGRAM_API_ID
$apiHash = $env:NOVA_TELEGRAM_API_HASH
if ([string]::IsNullOrWhiteSpace($apiId) -or [string]::IsNullOrWhiteSpace($apiHash)) {
    throw "Set NOVA_TELEGRAM_API_ID and NOVA_TELEGRAM_API_HASH in .novagram.local.ps1 or environment."
}

$env:NOVA_TELEGRAM_API_ID = $apiId
$env:NOVA_TELEGRAM_API_HASH = $apiHash

$cmdLines = @(
    "@echo off",
    "call $(Quote-Cmd $vcvars) 10.0.26100.0 -vcvars_ver=$msvcFamily",
    "set `"PATH=$($portablePaths -join ';');%PATH%`"",
    "set `"X8664=x64`"",
    "set `"CC=cl`"",
    "set `"CXX=cl`"",
    "set `"CMAKE_BUILD_PARALLEL_LEVEL=$MaxParallelJobs`"",
    "set `"MSBUILDDISABLENODEREUSE=1`"",
    "set `"MSBuildDisableNodeReuse=1`"",
    "cd /d $(Quote-Cmd $telegramRoot)"
)

if ($Prepare) {
    $prepareArgs = @("silent")
    $prepareArgs += $PrepareStage
    $cmdLines += "call build\prepare\win.bat $($prepareArgs -join ' ')"
    # exit, not exit /b: the batch is the top level of cmd /c, and with /b the
    # failure did not reach PowerShell - a build that stopped on a linker error
    # reported success, which is the worst possible way for a build to fail.
    $cmdLines += "if errorlevel 1 exit %errorlevel%"
    $cmdLines += "cd /d $(Quote-Cmd $telegramRoot)"
}

$configureArgs = @(
    "-GNinja Multi-Config",
    "-DCMAKE_C_COMPILER=cl",
    "-DCMAKE_CXX_COMPILER=cl"
)
if ($MsvcLink) {
    $configureArgs += "-DCMAKE_LINKER_TYPE=DEFAULT"
} else {
    # CMAKE_LINKER alone does nothing here - it was set for a long time and
    # build.ninja still called MSVC link.exe, with not one mention of lld in
    # it. CMAKE_LINKER_TYPE is the knob CMake actually reads (3.29+), and it
    # is what makes the final link use lld-link.
    $configureArgs += "-DCMAKE_LINKER_TYPE=LLD"
    $configureArgs += "-DCMAKE_LINKER=$lldLink"
}
if ($ForceConfigure) { $configureArgs += "force" }
$configureArgs += @(
    "-DTDESKTOP_API_ID=%NOVA_TELEGRAM_API_ID%",
    "-DTDESKTOP_API_HASH=%NOVA_TELEGRAM_API_HASH%",
    "-DDESKTOP_APP_DISABLE_AUTOUPDATE=ON",
    "-DDESKTOP_APP_DISABLE_CRASH_REPORTS=ON",
    "-DCMAKE_SYSTEM_VERSION=10.0.26100.0",
    "-DCMAKE_VS_WINDOWS_TARGET_PLATFORM_VERSION=10.0.26100.0",
    # No debug information in anything but Debug. Upstream asks for Embedded
    # (-Z7) everywhere else, which put 23 GB of it into the object files and
    # made lld-link spend most of its fifteen minutes, and 19 GB of memory,
    # merging that into a 3.8 GB PDB that nothing here reads: crash reports are
    # disabled two lines above and the project has no symbol server. Empty for
    # the non-Debug configs also flips options_win.cmake to /DEBUG:NONE.
    #
    # Quoted for cmd.exe: the generated .cmd would read the < and > of the
    # generator expression as redirection.
    '"-DCMAKE_MSVC_DEBUG_INFORMATION_FORMAT=$<$<CONFIG:Debug>:ProgramDatabase>"'
)
if (!$PrepareOnly) {
    $cmdLines += "call $(Quote-Cmd (Join-Path $telegramRoot 'configure.bat')) $($configureArgs -join ' ')"
    # exit, not exit /b: the batch is the top level of cmd /c, and with /b the
    # failure did not reach PowerShell - a build that stopped on a linker error
    # reported success, which is the worst possible way for a build to fail.
    $cmdLines += "if errorlevel 1 exit %errorlevel%"
    $cmdLines += "cmake --build $(Quote-Cmd $buildDir) --config $Config --target Telegram --parallel $MaxParallelJobs"
    # exit, not exit /b: the batch is the top level of cmd /c, and with /b the
    # failure did not reach PowerShell - a build that stopped on a linker error
    # reported success, which is the worst possible way for a build to fail.
    $cmdLines += "if errorlevel 1 exit %errorlevel%"
}

# The bundled snapshot of the forbidden-content list (beside the exe). It cannot fail the
# build: offline, the copy from the last build stays.
if (!$PrepareOnly) {
    & (Join-Path $PSScriptRoot "fetch-forbidden-list.ps1") -BuildDir $buildDir
}

$cmdPath = Join-Path $env:TEMP ("novagram-desktop-build-" + [guid]::NewGuid().ToString("N") + ".cmd")
try {
    Set-Content -LiteralPath $cmdPath -Value ($cmdLines -join "`r`n") -Encoding ASCII
    # CMake, ninja and the compilers all write ordinary warnings to the error
    # stream, and with ErrorActionPreference = Stop PowerShell turns the first
    # such line from a native command into a terminating NativeCommandError.
    # The build then dies on a warning and blames this line instead of saying
    # anything about the build - it survived this long only because a warm tree
    # never reconfigures, and the first merge that forced a reconfigure killed
    # it. Same family as G5 and G37: believe the exit code, nothing else.
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        & cmd.exe /d /c (Quote-Cmd $cmdPath)
    } finally {
        $ErrorActionPreference = $previousErrorAction
    }
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
} finally {
    Remove-Item -LiteralPath $cmdPath -Force -ErrorAction SilentlyContinue
}

# A build that succeeded keeps what the next one reuses and loses what no build reads any
# more: outputs build.ninja stopped producing, and week-old logs. Housekeeping must not turn
# a good build into a failed one, so a failure here only warns.
if (!$PrepareOnly) {
    try {
        & (Join-Path $PSScriptRoot "prune-build-garbage.ps1") -Scope Desktop, Logs
    } catch {
        Write-Warning "Build garbage was not pruned: $($_.Exception.Message)"
    }
}
