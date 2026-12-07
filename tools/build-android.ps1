# build-android.ps1 — Build an Android native library (.so) from Sig source.
#
# The Android NDK is used only as a sysroot reference (Bionic headers, libc
# stubs, crtbegin/crtend objects). It never compiles anything: every object is
# produced by `sig` (see compiler/SBPF_SOLANA_TARGET.md §8.4 for the same
# reference-tool exemption).
#
# Usage:
#   .\tools\build-android.ps1 -Entry app.sig
#   .\tools\build-android.ps1 -Entry app.sig -Name game -Abi arm64-v8a -Lib EGL,GLESv3
#
# Output layout (ready to drop into an APK):
#   <OutDir>/lib/<abi>/lib<Name>.so
#
# Parameters:
#   -Entry     Root .sig module (e.g. exporting ANativeActivity_onCreate).
#   -Name      Library name; output is lib<Name>.so (default: app).
#   -OutDir    Output root (default: zig-out/android).
#   -Abi       Android ABIs to build (default: arm64-v8a, x86_64).
#              Supported: arm64-v8a, x86_64, x86, armeabi-v7a.
#   -ApiLevel  Minimum Android API level (default: 29 — native TLS).
#   -Optimize  Debug | ReleaseSafe | ReleaseFast | ReleaseSmall (default: ReleaseSmall).
#   -Lib       Extra NDK system libraries to link, e.g. EGL,GLESv3
#              (always linked: c, log, android).
#   -Ndk       NDK root (default: $env:ANDROID_NDK_HOME, $env:ANDROID_NDK_ROOT,
#              or the newest NDK under $env:ANDROID_HOME/ndk).
#   -Sig       sig compiler (default: $env:SIG_COMPILER, else `sig` on PATH).
#   -Dep       "name=path" modules the entry can @import.
#   -Strip     Strip debug info and symbols (-fstrip): ~10x smaller with
#              ReleaseSafe. Keep it off for Debug builds.
#
# Every library is linked with -z max-page-size=16384 (16 KB page devices;
# required by Google Play for apps targeting Android 15+) and the result's
# PT_LOAD alignment is checked when the NDK's llvm-readelf is available.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $Entry,
    [string]   $Name     = "app",
    [string]   $OutDir   = "zig-out/android",
    [string[]] $Abi      = @("arm64-v8a", "x86_64"),
    [int]      $ApiLevel = 29,
    [ValidateSet("Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall")]
    [string]   $Optimize = "ReleaseSmall",
    [string[]] $Lib      = @(),
    [string]   $Ndk      = "",
    [string]   $Sig      = "",
    [string[]] $Dep      = @(),
    [switch]   $Strip
)

$ErrorActionPreference = 'Stop'

# Accept comma-separated lists too (`-Abi arm64-v8a,x86_64` arrives as one
# string when the script is run with -File, e.g. from bash or CI).
$Abi = @($Abi | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$Lib = @($Lib | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

function Fail([string] $msg) { Write-Host "error: $msg" -ForegroundColor Red; exit 1 }

# ABI name -> (sig target arch-os-abi, NDK sysroot triple, extra sig flags)
$AbiTable = @{
    "arm64-v8a"   = @{ Target = "aarch64-linux-android";   Triple = "aarch64-linux-android";   Flags = @() }
    "x86_64"      = @{ Target = "x86_64-linux-android";    Triple = "x86_64-linux-android";    Flags = @() }
    "x86"         = @{ Target = "x86-linux-android";       Triple = "i686-linux-android";      Flags = @() }
    "armeabi-v7a" = @{ Target = "arm-linux-androideabi";   Triple = "arm-linux-androideabi";   Flags = @("-mcpu", "generic+v7a+neon") }  # ARM (not Thumb) mode: std inline asm is not Thumb-2 clean
}

# ── Locate sig ───────────────────────────────────────────────────────────────
if (-not $Sig) {
    if ($env:SIG_COMPILER) { $Sig = $env:SIG_COMPILER }
    elseif (Get-Command "sig" -ErrorAction SilentlyContinue) { $Sig = "sig" }
    else { Fail "sig compiler not found. Put it on PATH or set `$env:SIG_COMPILER / -Sig." }
}

if (-not (Test-Path $Entry)) { Fail "entry source not found: $Entry" }

# ── Locate the NDK ───────────────────────────────────────────────────────────
if (-not $Ndk) {
    if ($env:ANDROID_NDK_HOME) { $Ndk = $env:ANDROID_NDK_HOME }
    elseif ($env:ANDROID_NDK_ROOT) { $Ndk = $env:ANDROID_NDK_ROOT }
    else {
        $sdk = if ($env:ANDROID_HOME) { $env:ANDROID_HOME } elseif ($env:ANDROID_SDK_ROOT) { $env:ANDROID_SDK_ROOT } else { "" }
        if ($sdk -and (Test-Path "$sdk/ndk")) {
            $newest = Get-ChildItem "$sdk/ndk" -Directory |
                Sort-Object { try { [version]$_.Name } catch { [version]"0.0" } } -Descending |
                Select-Object -First 1
            if ($newest) { $Ndk = $newest.FullName }
        }
    }
}
if (-not $Ndk -or -not (Test-Path $Ndk)) {
    Fail "Android NDK not found. Set `$env:ANDROID_NDK_HOME or pass -Ndk <path>."
}

$hostTag = if ($IsLinux) { "linux-x86_64" } elseif ($IsMacOS) { "darwin-x86_64" } else { "windows-x86_64" }
$prebuilt = Join-Path $Ndk "toolchains/llvm/prebuilt/$hostTag"
$sysroot = Join-Path $prebuilt "sysroot"
if (-not (Test-Path $sysroot)) { Fail "NDK sysroot not found at $sysroot (is this an r19+ NDK?)" }

$readelf = Join-Path $prebuilt ("bin/llvm-readelf" + $(if ($hostTag -like "windows*") { ".exe" } else { "" }))
if (-not (Test-Path $readelf)) { $readelf = $null }

# ── Build each ABI ───────────────────────────────────────────────────────────
$libcDir = Join-Path $OutDir ".libc"
New-Item -ItemType Directory -Force $libcDir | Out-Null

$links = @("c", "log", "android") + ($Lib | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$links = $links | Select-Object -Unique

Write-Host "Building Android library lib$Name.so"
Write-Host "  compiler: $Sig"
Write-Host "  ndk:      $Ndk"
Write-Host "  entry:    $Entry"
Write-Host "  api:      $ApiLevel   optimize: $Optimize"
Write-Host "  libs:     $($links -join ', ')"
Write-Host ""

$built = @()
foreach ($a in $Abi) {
    $info = $AbiTable[$a]
    if (-not $info) { Fail "unsupported ABI '$a' (supported: $($AbiTable.Keys -join ', '))" }

    $crtDir = Join-Path $sysroot "usr/lib/$($info.Triple)/$ApiLevel"
    if (-not (Test-Path (Join-Path $crtDir "crtbegin_so.o"))) {
        Fail "NDK has no API $ApiLevel libraries for $($info.Triple): $crtDir"
    }

    # libc paths file. gcc_dir points at crt_dir because the NDK keeps
    # crtbegin_so.o / crtend_so.o there (no separate GCC directory).
    $fwd = { param($p) $p.Replace('\', '/') }
    $libcFile = Join-Path $libcDir "$($info.Triple)-$ApiLevel.txt"
    @(
        "include_dir=$(& $fwd (Join-Path $sysroot 'usr/include'))"
        "sys_include_dir=$(& $fwd (Join-Path $sysroot "usr/include/$($info.Triple)"))"
        "crt_dir=$(& $fwd $crtDir)"
        "msvc_lib_dir="
        "kernel32_lib_dir="
        "gcc_dir=$(& $fwd $crtDir)"
    ) | Set-Content -Encoding ascii $libcFile

    $abiOut = Join-Path $OutDir "lib/$a"
    New-Item -ItemType Directory -Force $abiOut | Out-Null
    $soPath = Join-Path $abiOut "lib$Name.so"

    $sigArgs = @(
        "build-lib", "-dynamic",
        "-target", "$($info.Target).$ApiLevel"
    ) + $info.Flags + @(
        "-O", $Optimize,
        "--libc", $libcFile,
        "-L", $crtDir,
        "-z", "max-page-size=16384",
        "--name", $Name,
        "-femit-bin=$soPath"
    )
    if ($Strip) { $sigArgs += "-fstrip" }
    foreach ($l in $links) { $sigArgs += "-l$l" }

    # Module wiring: `--dep` flags apply to the next -M module. The root sees
    # every dependency, and every dependency sees all the others, so
    # dependency modules can import each other (e.g. sig_ui -> sig_render).
    if ($Dep.Count -gt 0) {
        $names = @()
        foreach ($d in $Dep) {
            $depName, $depPath = $d -split '=', 2
            if (-not $depPath) { Fail "-Dep entry must be 'name=path': $d" }
            $names += $depName
        }
        foreach ($n in $names) { $sigArgs += @("--dep", $n) }
        $sigArgs += "-M$Name=$Entry"
        foreach ($d in $Dep) {
            $depName, $depPath = $d -split '=', 2
            foreach ($n in $names) { if ($n -ne $depName) { $sigArgs += @("--dep", $n) } }
            $sigArgs += "-M$depName=$depPath"
        }
    } else {
        $sigArgs += $Entry
    }

    Write-Host "[$a] $Sig $($sigArgs -join ' ')"
    & $Sig @sigArgs
    if ($LASTEXITCODE -ne 0) { Fail "[$a] build failed (exit $LASTEXITCODE)" }
    if (-not (Test-Path $soPath)) { Fail "[$a] expected output not produced: $soPath" }

    if ($readelf) {
        $loads = & $readelf -lW $soPath | Select-String '^\s*LOAD\s'
        $bad = $loads | Where-Object { ($_.Line.Trim() -split '\s+')[-1] -notin @('0x4000', '0x10000') }
        if (-not $loads -or $bad) { Fail "[$a] PT_LOAD segments are not 16 KB aligned:`n$($loads -join "`n")" }
    }

    $built += $soPath
    Write-Host "[$a] ok -> $soPath"
    Write-Host ""
}

Write-Host "Done. Built $($built.Count) librar$(if ($built.Count -eq 1) { 'y' } else { 'ies' }) under $(Join-Path $OutDir 'lib')"
