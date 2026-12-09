# Test and package the versioned Flutter Android debug APK.
[CmdletBinding()]
param(
    [switch]$Offline,
    [string]$FlutterPath = ""
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$flutterRoot = Join-Path $root 'flutter'
if (-not $FlutterPath) {
    $flutterCommand = Get-Command flutter -CommandType Application -ErrorAction SilentlyContinue
    if (-not $flutterCommand) { throw 'Set -FlutterPath or add flutter/bin to PATH.' }
    $FlutterPath = $flutterCommand.Source
}
$flutter = (Resolve-Path -LiteralPath $FlutterPath).Path

Push-Location -LiteralPath $root
try {
    $abis = 'arm64-v8a', 'armeabi-v7a', 'x86_64'
    foreach ($abi in $abis) {
        if (-not (Test-Path -LiteralPath "app/src/main/jniLibs/$abi/libnyadesk_net.so")) {
            throw "Missing native transport for $abi. Run scripts/build-go-net.ps1 first."
        }
    }
    $appGradle = Get-Content -Raw -LiteralPath 'app/build.gradle.kts'
    $nameMatch = [regex]::Match($appGradle, '(?m)^\s*val nyadeskVersionName\s*=\s*"(\d+\.\d+\.\d+)"')
    $codeMatch = [regex]::Match($appGradle, '(?m)^\s*val nyadeskVersionCode\s*=\s*(\d+)')
    if (-not $nameMatch.Success -or -not $codeMatch.Success) { throw 'Cannot read the app/build.gradle.kts version.' }
    $versionName = $nameMatch.Groups[1].Value
    $versionCode = $codeMatch.Groups[1].Value
    $pubspec = Get-Content -Raw -LiteralPath 'flutter/pubspec.yaml'
    $pubVersion = [regex]::Match($pubspec, '(?m)^version:[ \t]*(\S+)[ \t\r]*$').Groups[1].Value
    if ($pubVersion -ne "$versionName+$versionCode") {
        throw "Set flutter/pubspec.yaml version to $versionName+$versionCode to match app/build.gradle.kts."
    }

    $tasks = @(':app:testDebugUnitTest')
    if ($Offline) { $tasks += '--offline' }
    & .\gradlew.bat @tasks
    if ($LASTEXITCODE -ne 0) { throw 'Android native unit tests failed.' }

    Push-Location -LiteralPath $flutterRoot
    try {
        $pubArgs = @('get', '--enforce-lockfile')
        if ($Offline) { $pubArgs += '--offline' }
        & $flutter pub @pubArgs
        if ($LASTEXITCODE -ne 0) { throw 'Flutter dependency resolution failed.' }
        & $flutter analyze --no-pub
        if ($LASTEXITCODE -ne 0) { throw 'Flutter analysis failed.' }
        & $flutter test --no-pub
        if ($LASTEXITCODE -ne 0) { throw 'Flutter tests failed.' }

        $buildArgs = @('apk', '--debug', '--no-pub', '--build-name', $versionName, '--build-number', $versionCode)
        if ($Offline) { $buildArgs += '--config-only' }
        & $flutter build @buildArgs
        if ($LASTEXITCODE -ne 0) { throw 'Flutter Android build failed.' }
        if ($Offline) {
            Push-Location -LiteralPath 'android'
            try {
                & .\gradlew.bat :app:assembleDebug '-Ptarget-platform=android-arm,android-arm64,android-x64' --offline
                if ($LASTEXITCODE -ne 0) { throw 'Flutter Android offline build failed.' }
            } finally { Pop-Location }
        }
    } finally { Pop-Location }

    $source = Join-Path $flutterRoot 'build/app/outputs/apk/debug/app-debug.apk'
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "APK missing at $source" }
    $localProperties = Get-Content -Raw -LiteralPath 'flutter/android/local.properties'
    $sdkDir = [regex]::Match($localProperties, '(?m)^sdk\.dir=(.+?)[\r]*$').Groups[1].Value -replace '\\([\\: =])', '$1'
    if (-not $sdkDir) { throw 'Android SDK path missing from flutter/android/local.properties.' }
    $aapt2 = Get-ChildItem -LiteralPath (Join-Path $sdkDir 'build-tools') -Directory |
        Sort-Object Name -Descending |
        ForEach-Object { Join-Path $_.FullName 'aapt2.exe' } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        Select-Object -First 1
    if (-not $aapt2) { throw "Android Build Tools with aapt2.exe are required in $sdkDir." }
    $badging = & $aapt2 dump badging $source
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the built APK manifest.' }
    $package = $badging | Where-Object { $_.StartsWith('package:') } | Select-Object -First 1
    if ($package -notlike "package: name='com.nyadesk.android' versionCode='$versionCode' versionName='$versionName'*") {
        throw "APK manifest does not match com.nyadesk.android $versionName+$versionCode. Found: $package"
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($source)
    try {
        foreach ($abi in $abis) {
            foreach ($library in 'libnyadesk_net.so', 'libnyadesk_jni.so', 'libflutter.so') {
                if ($null -eq $archive.GetEntry("lib/$abi/$library")) { throw "APK missing $abi/$library." }
            }
        }
    } finally { $archive.Dispose() }

    $name = "NyaDesk-Android-$versionName-debug.apk"
    $null = New-Item -Path dist -ItemType Directory -Force
    $target = Join-Path dist $name
    $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
    if ((Test-Path -LiteralPath $target) -and ((Get-FileHash -LiteralPath $target).Hash -ne $hash)) {
        throw "A different APK already exists at $target. Preserve it and verify which build is intended."
    }
    Copy-Item -LiteralPath $source -Destination $target -Force
    "$hash *$name" | Set-Content -LiteralPath "$target.sha256" -Encoding ascii
    Write-Host "Packaged $target"
    Write-Host $package
} finally { Pop-Location }
