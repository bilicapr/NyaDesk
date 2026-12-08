# Test and package a versioned, usable debug APK. Run after bumping both versions.
[CmdletBinding()]
param([switch]$Offline)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location -LiteralPath $root
try {
    $abis = 'arm64-v8a', 'armeabi-v7a', 'x86_64'
    foreach ($abi in $abis) {
        if (-not (Test-Path -LiteralPath "app/src/main/jniLibs/$abi/libnyadesk_net.so")) {
            throw "Missing native transport for $abi. Run scripts/build-go-net.ps1 first."
        }
    }
    $tasks = @(':app:testDebugUnitTest', ':app:assembleDebug')
    if ($Offline) { $tasks += '--offline' }
    & .\gradlew.bat @tasks
    if ($LASTEXITCODE -ne 0) { throw 'Gradle test/build failed; no distribution produced.' }
    $out = 'app/build/outputs/apk/debug'
    $metadata = Get-Content -Raw -LiteralPath "$out/output-metadata.json" | ConvertFrom-Json
    $item = $metadata.elements[0]
    $name = "NyaDesk-Android-$($item.versionName)-debug.apk"
    $source = Join-Path $out $item.outputFile
    $null = New-Item -Path dist -ItemType Directory -Force
    $target = Join-Path dist $name
    $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
    if ((Test-Path -LiteralPath $target) -and ((Get-FileHash -LiteralPath $target).Hash -ne $hash)) {
        throw "A different APK already uses version $($item.versionName); bump both version fields."
    }
    Copy-Item -LiteralPath $source -Destination $target -Force
    "$hash *$name" | Set-Content -LiteralPath "$target.sha256" -Encoding ascii
    Write-Host "Packaged $target (versionCode $($item.versionCode))"
} finally { Pop-Location }
