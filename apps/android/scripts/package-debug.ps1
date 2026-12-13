# Test and package debug-signed Flutter release APKs, one per Android ABI.
[CmdletBinding()]
param(
    [switch]$Offline,
    [string]$FlutterPath = ""
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
# The Flutter app now lives in the shared project next to apps/android.
$flutterRoot = (Resolve-Path (Join-Path $root '..\nyadesk_ui')).Path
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
    $pubspec = Get-Content -Raw -LiteralPath (Join-Path $flutterRoot 'pubspec.yaml')
    $pubVersion = [regex]::Match($pubspec, '(?m)^version:[ \t]*(\S+)[ \t\r]*$').Groups[1].Value
    if ($pubVersion -ne "$versionName+$versionCode") {
        throw "Set apps/nyadesk_ui/pubspec.yaml version to $versionName+$versionCode to match app/build.gradle.kts."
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

        $buildArgs = @('apk', '--release', '--split-per-abi', '--no-pub', '--build-name', $versionName, '--build-number', $versionCode)
        if ($Offline) { $buildArgs += '--config-only' }
        & $flutter build @buildArgs
        if ($LASTEXITCODE -ne 0) { throw 'Flutter Android build failed.' }
        if ($Offline) {
            Push-Location -LiteralPath 'android'
            try {
                & .\gradlew.bat :app:assembleRelease --offline '-Psplit-per-abi=true' `
                    '-Ptarget-platform=android-arm,android-arm64,android-x64' '-Ptree-shake-icons=true'
                if ($LASTEXITCODE -ne 0) { throw 'Flutter Android offline build failed.' }
            } finally { Pop-Location }
        }
    } finally { Pop-Location }

    $localProperties = Get-Content -Raw -LiteralPath (Join-Path $flutterRoot 'android/local.properties')
    $sdkDir = [regex]::Match($localProperties, '(?m)^sdk\.dir=(.+?)[\r]*$').Groups[1].Value -replace '\\([\\: =])', '$1'
    if (-not $sdkDir) { throw 'Android SDK path missing from apps/nyadesk_ui/android/local.properties.' }
    $buildTools = Get-ChildItem -LiteralPath (Join-Path $sdkDir 'build-tools') -Directory |
        Sort-Object Name -Descending |
        Where-Object {
            (Test-Path -LiteralPath (Join-Path $_.FullName 'aapt2.exe') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $_.FullName 'apksigner.bat') -PathType Leaf)
        } |
        Select-Object -First 1
    if (-not $buildTools) { throw "Android Build Tools with aapt2 and apksigner are required in $sdkDir." }
    $aapt2 = Join-Path $buildTools.FullName 'aapt2.exe'
    $apksigner = Join-Path $buildTools.FullName 'apksigner.bat'

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $dist = Join-Path $root 'dist'
    $apks = foreach ($abi in $abis) {
        $source = Join-Path $flutterRoot "build/app/outputs/flutter-apk/app-$abi-release.apk"
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "APK missing at $source" }
        $badging = & $aapt2 dump badging $source
        if ($LASTEXITCODE -ne 0) { throw "Could not read the $abi APK manifest." }
        $package = $badging | Where-Object { $_.StartsWith('package:') } | Select-Object -First 1
        if ($package -notlike "package: name='com.nyadesk.android' versionCode='$versionCode' versionName='$versionName'*") {
            throw "The $abi APK manifest does not match com.nyadesk.android $versionName+$versionCode. Found: $package"
        }
        $nativeCode = $badging | Where-Object { $_.StartsWith('native-code:') } | Select-Object -First 1
        if ($nativeCode -ne "native-code: '$abi'") {
            throw "The APK for $abi has unexpected architectures. Found: $nativeCode"
        }

        $archive = [IO.Compression.ZipFile]::OpenRead($source)
        try {
            foreach ($library in 'libapp.so', 'libflutter.so', 'libnyadesk_net.so') {
                if ($null -eq $archive.GetEntry("lib/$abi/$library")) { throw "APK missing $abi/$library." }
            }
        } finally { $archive.Dispose() }

        & $apksigner verify $source | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "The $abi APK signature could not be verified." }
        $name = "NyaDesk-Android-$versionName-$abi-debug-signed.apk"
        $target = Join-Path $dist $name
        $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
        if ((Test-Path -LiteralPath $target) -and ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ne $hash)) {
            throw "A different APK already exists at $target. Preserve it and verify which build is intended."
        }

        [pscustomobject]@{ Source = $source; Target = $target; Name = $name; Hash = $hash; Package = $package }
    }

    $null = New-Item -Path $dist -ItemType Directory -Force
    foreach ($apk in $apks) {
        if (-not (Test-Path -LiteralPath $apk.Target -PathType Leaf)) {
            $temporary = "$($apk.Target).$([guid]::NewGuid()).tmp"
            try {
                [IO.File]::Copy($apk.Source, $temporary)
                if ((Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash -ne $apk.Hash) {
                    throw "The APK changed during packaging: $($apk.Source)"
                }
                [IO.File]::Move($temporary, $apk.Target)
            } finally {
                if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
            }
        }
        if ((Get-FileHash -LiteralPath $apk.Target -Algorithm SHA256).Hash -ne $apk.Hash) {
            throw "The APK at $($apk.Target) does not match this build."
        }
        "$($apk.Hash) *$($apk.Name)" | Set-Content -LiteralPath "$($apk.Target).sha256" -Encoding ascii
        Write-Host "Packaged $($apk.Target) ($((Get-Item -LiteralPath $apk.Target).Length) bytes)"
        Write-Host $apk.Package
    }
} finally { Pop-Location }
