<#
.SYNOPSIS
    Cross-compiles the shared Go network stack (apps/network/mobile/capi) into libnyadesk_net.so for Android ABIs.

.DESCRIPTION
    Builds Go c-shared native libraries for arm64-v8a, armeabi-v7a, and x86_64 into
    app/src/main/jniLibs/<abi>/libnyadesk_net.so using the Android NDK LLVM toolchain,
    and saves the generated CGo reference header into app/src/main/cpp/include/libnyadesk_net.h.

.EXAMPLE
    .\scripts\build-go-net.ps1
    .\scripts\build-go-net.ps1 -Abis @("arm64-v8a")
    .\scripts\build-go-net.ps1 -NdkDir "C:\Android\Sdk\ndk\28.2.13676358"
#>
[CmdletBinding()]
param(
    [string]$GoNetDir = "",
    [string]$NdkDir = "",
    [int]$ApiLevel = 26,
    [string[]]$Abis = @("arm64-v8a", "armeabi-v7a", "x86_64")
)

$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if ([string]::IsNullOrWhiteSpace($GoNetDir)) {
    $GoNetDir = (Resolve-Path (Join-Path $RepoRoot "..\network")).Path
}
if (-not (Test-Path (Join-Path $GoNetDir "go.mod"))) {
    throw "Go module not found at: $GoNetDir (pass -GoNetDir to override)"
}

function Resolve-AndroidNdk {
    param([string]$Explicit)
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        if (Test-Path $Explicit) { return (Resolve-Path $Explicit).Path }
        throw "Specified -NdkDir does not exist: $Explicit"
    }
    foreach ($envVar in @("ANDROID_NDK_HOME", "ANDROID_NDK_ROOT", "NDK_HOME")) {
        $val = [Environment]::GetEnvironmentVariable($envVar)
        if (-not [string]::IsNullOrWhiteSpace($val) -and (Test-Path $val)) {
            return (Resolve-Path $val).Path
        }
    }

    $sdkCandidates = New-Object System.Collections.Generic.List[string]
    foreach ($envVar in @("ANDROID_HOME", "ANDROID_SDK_ROOT")) {
        $val = [Environment]::GetEnvironmentVariable($envVar)
        if (-not [string]::IsNullOrWhiteSpace($val)) { $sdkCandidates.Add($val) }
    }
    $localProps = Join-Path $RepoRoot "local.properties"
    if (Test-Path $localProps) {
        foreach ($line in Get-Content $localProps) {
            if ($line -match '^\s*sdk\.dir\s*=\s*(.+)$') {
                $raw = $Matches[1].Trim() -replace '\\\\', '\' -replace '\\:', ':'
                $sdkCandidates.Add($raw)
            }
        }
    }
    $sdkCandidates.Add("C:\Android\Sdk")
    if ($env:LOCALAPPDATA) {
        $sdkCandidates.Add((Join-Path $env:LOCALAPPDATA "Android\Sdk"))
    }

    foreach ($sdk in ($sdkCandidates | Select-Object -Unique)) {
        $ndkRoot = Join-Path $sdk "ndk"
        if (Test-Path $ndkRoot) {
            $versions = Get-ChildItem -Directory $ndkRoot | Sort-Object Name -Descending
            if ($versions.Count -gt 0) {
                return $versions[0].FullName
            }
        }
        $legacy = Join-Path $sdk "ndk-bundle"
        if (Test-Path $legacy) { return $legacy }
    }
    throw "Android NDK not found. Install NDK via SDK Manager or pass -NdkDir / set ANDROID_NDK_HOME."
}

$ResolvedNdk = Resolve-AndroidNdk -Explicit $NdkDir
$ToolchainBin = Join-Path $ResolvedNdk "toolchains\llvm\prebuilt\windows-x86_64\bin"
if (-not (Test-Path $ToolchainBin)) {
    throw "NDK LLVM toolchain bin directory not found at: $ToolchainBin"
}

$JniLibsRoot = Join-Path $RepoRoot "app\src\main\jniLibs"
$IncludeDir = Join-Path $RepoRoot "app\src\main\cpp\include"
New-Item -ItemType Directory -Force -Path $IncludeDir | Out-Null

$AbiSpecs = @{
    "arm64-v8a" = @{
        GoArch = "arm64"
        GoArm  = ""
        Clang  = "aarch64-linux-android$ApiLevel-clang.cmd"
    }
    "armeabi-v7a" = @{
        GoArch = "arm"
        GoArm  = "7"
        Clang  = "armv7a-linux-androideabi$ApiLevel-clang.cmd"
    }
    "x86_64" = @{
        GoArch = "amd64"
        GoArm  = ""
        Clang  = "x86_64-linux-android$ApiLevel-clang.cmd"
    }
}

Write-Host "Using Go module : $GoNetDir"
Write-Host "Using Android NDK: $ResolvedNdk (API $ApiLevel)"

$savedEnv = @{
    GOOS        = $env:GOOS
    GOARCH      = $env:GOARCH
    GOARM       = $env:GOARM
    CGO_ENABLED = $env:CGO_ENABLED
    CC          = $env:CC
    CGO_LDFLAGS = $env:CGO_LDFLAGS
}

$headerSaved = $false
try {
    foreach ($abi in $Abis) {
        if (-not $AbiSpecs.ContainsKey($abi)) {
            throw "Unsupported Android ABI: $abi (supported: $($AbiSpecs.Keys -join ', '))"
        }
        $spec = $AbiSpecs[$abi]
        $ccPath = Join-Path $ToolchainBin $spec.Clang
        if (-not (Test-Path $ccPath)) {
            throw "NDK compiler wrapper not found: $ccPath"
        }

        $outDir = Join-Path $JniLibsRoot $abi
        New-Item -ItemType Directory -Force -Path $outDir | Out-Null
        $outSo = Join-Path $outDir "libnyadesk_net.so"
        $outHeader = Join-Path $outDir "libnyadesk_net.h"

        Write-Host "Building libnyadesk_net.so for $abi (GOARCH=$($spec.GoArch))..."

        $env:GOOS = "android"
        $env:GOARCH = $spec.GoArch
        if ($spec.GoArm -ne "") {
            $env:GOARM = $spec.GoArm
        } else {
            Remove-Item Env:GOARM -ErrorAction SilentlyContinue
        }
        $env:CGO_ENABLED = "1"
        $env:CC = $ccPath
        # Explicit SONAME prevents CMake from embedding an absolute host path in DT_NEEDED,
        # and 16 KB page alignment ensures Android 15+ compatibility.
        $env:CGO_LDFLAGS = "-Wl,-soname,libnyadesk_net.so -Wl,-z,max-page-size=16384"

        # -checklinkname=0 is required for Go 1.23+ when targeting GOOS=android
        # because pion/transport -> wlynxg/anet uses //go:linkname into net.zoneCache.
        & go -C $GoNetDir build -buildmode=c-shared -trimpath -ldflags="-s -w -checklinkname=0" -o $outSo ./mobile/capi
        if ($LASTEXITCODE -ne 0) {
            throw "go build failed for ABI $abi (exit code $LASTEXITCODE)"
        }

        if (Test-Path $outHeader) {
            if (-not $headerSaved) {
                Copy-Item -Force $outHeader (Join-Path $IncludeDir "libnyadesk_net.h")
                $headerSaved = $true
            }
            Remove-Item -Force $outHeader
        }

        $sizeKB = [Math]::Round((Get-Item $outSo).Length / 1KB, 1)
        Write-Host "  -> $outSo ($sizeKB KiB)"
    }
}
finally {
    foreach ($kv in $savedEnv.GetEnumerator()) {
        if ($null -eq $kv.Value) {
            Remove-Item "Env:$($kv.Key)" -ErrorAction SilentlyContinue
        } else {
            Set-Item "Env:$($kv.Key)" $kv.Value
        }
    }
}

Write-Host "Done. All requested ABIs built successfully."
