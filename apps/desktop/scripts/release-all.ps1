# Build every NyaDesk package from one command.
#
# Windows is assembled here from the real toolchain: Go (apps/network), Rust
# (apps/core workspace + apps/desktop/shell) and Flutter (apps/nyadesk_ui -> the
# Rust shell is installed by the Flutter Windows build), then dist.sh packs the
# ZIP and make-installer.sh builds the Inno Setup installer. Ubuntu, macOS and
# Android are delegated to their own builders and skipped with a stated reason
# when the build host is unreachable, so a release run never stalls on a machine
# that is off or on another network.
#
#   pwsh apps/desktop/scripts/release-all.ps1                  # everything reachable
#   pwsh apps/desktop/scripts/release-all.ps1 -Targets windows,android
#   pwsh apps/desktop/scripts/release-all.ps1 -DryRun          # show the plan only
#   pwsh apps/desktop/scripts/release-all.ps1 -Publish         # ... then the Release
#   pwsh apps/desktop/scripts/release-all.ps1 -HttpProxy http://192.168.31.60:10808
#
# Dependency downloads honour -HttpProxy (else $env:NYADESK_PROXY, else the
# ambient HTTPS_PROXY) for every tool that reads it: git, Go, cargo, apt inside
# WSL, Gradle and the remote macOS build.
#
# Exit codes: 0 every requested target produced its packages, 1 at least one target
# failed, 2 nothing was built (every target was skipped).
[CmdletBinding()]
param(
    [string[]]$Targets = @('windows', 'linux', 'macos', 'android'),
    [string]$Version = '',
    [string]$WslDistro = 'Debian-13',
    [string]$MacHost = '192.168.31.234',
    [string]$MacUser = 'bilicapr',
    [string]$MacProxy = '',
    [string]$HttpProxy = '',
    [string]$FlutterPath = 'C:\flutter\bin\flutter.bat',
    [string]$JdkDir = '',
    [switch]$NoBump,
    [switch]$SkipTests,
    [switch]$Publish,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$desktop = Join-Path $repo 'apps\desktop'
$distDir = Join-Path $desktop 'dist'
$androidDist = Join-Path $repo 'apps\android\dist'

# One proxy for every dependency fetch. An explicit -HttpProxy wins, then
# NYADESK_PROXY, then whatever the shell already exports.
if (-not $HttpProxy) { $HttpProxy = if ($env:NYADESK_PROXY) { $env:NYADESK_PROXY } else { '' } }
if (-not $MacProxy) { $MacProxy = if ($HttpProxy) { $HttpProxy } else { $env:MAC_PROXY } }
if ($HttpProxy) {
    Write-Host "proxy: $HttpProxy" -ForegroundColor DarkGray
    $env:HTTP_PROXY = $HttpProxy
    $env:HTTPS_PROXY = $HttpProxy
    $env:ALL_PROXY = $HttpProxy
    $env:http_proxy = $HttpProxy
    $env:https_proxy = $HttpProxy
    $env:GOPROXY = if ($env:GOPROXY) { $env:GOPROXY } else { 'https://proxy.golang.org,direct' }
}

function Get-RepoVersion {
    $file = Join-Path $desktop 'VERSION'
    if (-not (Test-Path -LiteralPath $file)) { throw 'Cannot read the version from apps/desktop/VERSION' }
    $text = (Get-Content -Raw -LiteralPath $file).Trim()
    if ($text -notmatch '^\d+\.\d+\.\d+$') { throw 'apps/desktop/VERSION does not contain a version' }
    return $text
}

function Invoke-Logged {
    param([string]$File, [string[]]$Arguments, [string]$WorkDir)
    if (-not $File) { throw "no executable for '$($Arguments -join ' ')'" }
    if ($Arguments) { Write-Host "  > $(Split-Path $File -Leaf) $($Arguments -join ' ')" -ForegroundColor DarkGray }
    else { Write-Host "  > $(Split-Path $File -Leaf)" -ForegroundColor DarkGray }
    Push-Location -LiteralPath $WorkDir
    try {
        if ($File -like '*.ps1') {
            # Route scripts through a fresh host so their parameters bind exactly as
            # on the command line instead of through the current scope.
            & pwsh -NoProfile -File $File @Arguments
        }
        else {
            & $File @Arguments
        }
        if ($LASTEXITCODE -ne 0) { throw "$(Split-Path $File -Leaf) exited with $LASTEXITCODE" }
    }
    finally { Pop-Location }
}

$results = [ordered]@{}

function Add-Result {
    param([string]$Target, [string]$Status, [string[]]$Artifacts = @(), [string]$Detail = '')
    $results[$Target] = [pscustomobject]@{ Target = $Target; Status = $Status; Artifacts = $Artifacts; Detail = $Detail }
    $color = switch ($Status) { 'ok' { 'Green' } 'skipped' { 'Yellow' } default { 'Red' } }
    Write-Host ("[{0}] {1}{2}" -f $Target, $Status, $(if ($Detail) { " - $Detail" } else { '' })) -ForegroundColor $color
    foreach ($a in $Artifacts) { Write-Host "        $a" }
}

$version = if ($Version) { $Version } else { Get-RepoVersion }
Write-Host "NyaDesk $version -> $distDir`n" -ForegroundColor Cyan

# ---------------------------------------------------------------- windows
function Test-WindowsBuildable {
    $missing = @()
    foreach ($tool in 'go', 'cargo') {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { $missing += $tool }
    }
    if (-not (Test-Path -LiteralPath $FlutterPath)) {
        $missing += "Flutter (pass -FlutterPath, currently $FlutterPath)"
    }
    if (-not (Get-Command bash -ErrorAction SilentlyContinue) -and
        -not (Test-Path -LiteralPath 'E:\Program Files\Git\bin\bash.exe')) { $missing += 'Git Bash' }
    return $missing
}

function ConvertTo-GitBashPath {
    # Git for Windows mounts C:\ as /c/.
    param([string]$WindowsPath)
    $p = $WindowsPath -replace '\\', '/'
    if ($p -match '^([A-Za-z]):(.*)$') { return "/$($Matches[1].ToLower())$($Matches[2])" }
    return $p
}

function ConvertTo-WslPath {
    # WSL mounts C:\ as /mnt/c/.
    param([string]$WindowsPath)
    $p = $WindowsPath -replace '\\', '/'
    if ($p -match '^([A-Za-z]):(.*)$') { return "/mnt/$($Matches[1].ToLower())$($Matches[2])" }
    return $p
}

function Build-Windows {
    $missing = Test-WindowsBuildable
    if ($missing.Count -gt 0) { Add-Result windows 'skipped' -Detail ("missing " + ($missing -join ', ')); return }

    $networkDir = Join-Path $repo 'apps\network'
    $coreDir = Join-Path $repo 'apps\core'
    $uiDir = Join-Path $repo 'apps\nyadesk_ui'
    # dist.sh expects core/target/release/nyadesk-net.exe, nyadesk-host.exe and
    # nyadesk_core.dll; the Go daemon and the Rust core/host come from here.
    # ../../core/target/release is relative to apps/network.
    Invoke-Logged 'go' @('build', '-trimpath', '-ldflags', '-s -w', '-o', '../../core/target/release/nyadesk-net.exe', './cmd/nyadesk-net') $networkDir
    Invoke-Logged 'go' @('build', '-trimpath', '-ldflags', '-s -w', '-o', '../../core/target/release/net-cli.exe', './cmd/net-cli') $networkDir
    Invoke-Logged 'cargo' @('build', '--locked', '--release', '-p', 'nyadesk-core', '-p', 'nyadesk-host') $coreDir
    # The Flutter Windows build installs the already-built Rust shell from
    # apps/desktop/shell/target/release/nyadesk.exe into the runner bundle.
    Invoke-Logged 'cargo' @('build', '--locked', '--release', '--manifest-path', (Join-Path $desktop 'shell\Cargo.toml')) $desktop
    Invoke-Logged $FlutterPath @('build', 'windows', '--release') $uiDir

    $gitBash = 'E:\Program Files\Git\bin\bash.exe'
    if (-not (Test-Path -LiteralPath $gitBash)) { $gitBash = (Get-Command bash -ErrorAction SilentlyContinue).Source }
    if (-not $gitBash) { throw 'bash is required for scripts/dist.sh (Git for Windows provides it)' }
    $posix = ConvertTo-GitBashPath $desktop
    Invoke-Logged $gitBash @('-lc', "cd '$posix' && CONFIG=Release bash scripts/dist.sh") $desktop
    $iscc = (Get-Command ISCC -ErrorAction SilentlyContinue).Source
    if (-not $iscc) {
        $isccCandidates = @()
        foreach ($base in $env:ProgramFiles, ${env:ProgramFiles(x86)}, 'E:\Users\Administrator\InnoSetup') {
            if ($base) { $isccCandidates += (Join-Path $base 'Inno Setup 6\ISCC.exe'); $isccCandidates += (Join-Path $base 'ISCC.exe') }
        }
        foreach ($p in $isccCandidates) {
            if (Test-Path -LiteralPath $p) { $iscc = $p; break }
        }
    }
    if (-not $iscc) { Add-Result windows 'failed' -Detail 'Inno Setup (ISCC.exe) not found'; return }
    Invoke-Logged $gitBash @('-lc', "cd '$posix' && ISCC='$($iscc -replace '\\','/')' bash scripts/make-installer.sh") $desktop

    $artifacts = @(
        (Join-Path $distDir "NyaDesk-Setup-$version.exe"),
        (Join-Path $distDir "NyaDesk-win64-$version.zip")
    ) | Where-Object { Test-Path -LiteralPath $_ }
    Add-Result windows 'ok' -Artifacts $artifacts
}

# ------------------------------------------------------------------ linux
function Test-WslReady {
    if (-not (Get-Command wsl -ErrorAction SilentlyContinue)) { return 'wsl is not installed' }
    # wsl.exe reports the list as UTF-16 on some builds, which surfaces here as
    # interleaved NUL bytes.
    $distros = & wsl -l -q 2>$null | ForEach-Object { ($_ -replace "`0", '').Trim() } | Where-Object { $_ }
    if ($distros -notcontains $WslDistro) { return "no WSL distro named $WslDistro (have: $($distros -join ', '))" }
    $job = Start-Job -ScriptBlock { param($d) & wsl -d $d -- true; $LASTEXITCODE } -ArgumentList $WslDistro
    if (-not (Wait-Job $job -Timeout 30)) { Stop-Job $job; Remove-Job $job -Force; return "$WslDistro did not answer within 30s" }
    $rc = Receive-Job $job; Remove-Job $job -Force
    if ($rc -ne 0) { return "$WslDistro returned $rc for 'true'" }
    return ''
}

function Build-Linux {
    $why = Test-WslReady
    if ($why) { Add-Result linux 'skipped' -Detail $why; return }
    $posix = ConvertTo-WslPath $repo
    $script = "$posix/apps/desktop/scripts/build-linux-wsl.sh"
    Write-Host "  > wsl -d $WslDistro -- bash $script" -ForegroundColor DarkGray
    if ($HttpProxy) {
        & wsl -d $WslDistro -- env "HTTPS_PROXY=$HttpProxy" "HTTP_PROXY=$HttpProxy" "ALL_PROXY=$HttpProxy" "https_proxy=$HttpProxy" "http_proxy=$HttpProxy" bash $script $posix $version
    }
    else {
        & wsl -d $WslDistro -- bash $script $posix $version
    }
    if ($LASTEXITCODE -ne 0) { Add-Result linux 'failed' -Detail "build-linux-wsl.sh exited with $LASTEXITCODE"; return }
    $deb = Join-Path $distDir "nyadesk_${version}_amd64.deb"
    if (-not (Test-Path -LiteralPath $deb)) { Add-Result linux 'failed' -Detail "expected $deb"; return }
    Add-Result linux 'ok' -Artifacts @($deb)
}

# ------------------------------------------------------------------ macos
function Build-MacOS {
    # SSH authentication is key-based (--identity / MAC_IDENTITY, default ~/.ssh/id_ed25519,
    # or the ssh-agent). The host key must be in ~/.ssh/known_hosts or --known-hosts
    # (MAC_KNOWN_HOSTS); for a first connection pin SHA256:... via MAC_HOST_FINGERPRINT.
    # No plaintext password is read here or by build-macos-remote.py.
    $py = Get-Command python -ErrorAction SilentlyContinue
    if (-not $py) { Add-Result macos 'skipped' -Detail 'python (with paramiko) is needed to drive the Mac'; return }
    & $py.Source -c 'import paramiko' 2>$null
    if ($LASTEXITCODE -ne 0) { Add-Result macos 'skipped' -Detail 'paramiko is not installed for python (pip install paramiko)'; return }
    $script = Join-Path $PSScriptRoot 'build-macos-remote.py'
    $macArgs = @('--host', $MacHost, '--user', $MacUser, '--root', $repo, '--version', $version)
    if ($MacProxy) { $macArgs += @('--proxy', $MacProxy) }
    Write-Host "  > python $script --host $MacHost --root $repo" -ForegroundColor DarkGray
    & $py.Source $script @macArgs
    switch ($LASTEXITCODE) {
        0 { }
        3 { Add-Result macos 'skipped' -Detail "$MacHost is unreachable, its SSH host key is not trusted, or key login was refused"; return }
        default { Add-Result macos 'failed' -Detail "build-macos-remote.py exited with $LASTEXITCODE"; return }
    }
    $artifacts = @(Get-ChildItem -LiteralPath $distDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "NyaDesk-$version-macos-*.dmg" -or $_.Name -like "NyaDesk-$version-macos-*.zip" } |
        Sort-Object Name | Select-Object -ExpandProperty FullName)
    if ($artifacts.Count -eq 0) { Add-Result macos 'failed' -Detail 'the remote build reported success but no bundle came back'; return }
    Add-Result macos 'ok' -Artifacts $artifacts
}

# ---------------------------------------------------------------- android
# Gradle's Kotlin DSL cannot parse the java.version of a JDK newer than it knows
# ("25.0.2" aborts the build), so the Android step is pinned to a JDK it supports
# instead of whatever is first on PATH.
function Find-GradleJdk {
    if ($JdkDir) { return $JdkDir }
    $roots = @("$env:USERPROFILE\jdk21", 'E:\Users\Administrator\jdk21', "$env:USERPROFILE\.jdks",
        'C:\Program Files\Java', 'C:\Program Files\Eclipse Adoptium', 'C:\Program Files\Microsoft', 'C:\Program Files\Zulu')
    $dirs = @()
    if ($env:JAVA_HOME) { $dirs += $env:JAVA_HOME }
    foreach ($root in $roots) {
        if (Test-Path -LiteralPath $root) {
            $dirs += Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty FullName
        }
    }
    $best = $null
    $bestMajor = 0
    foreach ($dir in $dirs) {
        $java = Join-Path $dir 'bin\java.exe'
        if (-not (Test-Path -LiteralPath $java)) { continue }
        $out = "$(& $java -version 2>&1 | Select-Object -First 1)"
        $m = [regex]::Match($out, 'version "(\d+)')
        if (-not $m.Success) { continue }
        $major = [int]$m.Groups[1].Value
        # Gradle 8.x understands 17-23; a newer JVM aborts its Kotlin DSL.
        if ($major -ge 17 -and $major -le 23 -and $major -gt $bestMajor) { $best = $dir; $bestMajor = $major }
    }
    return $best
}

function Build-Android {
    if (-not (Test-Path -LiteralPath $FlutterPath)) {
        Add-Result android 'skipped' -Detail "flutter not found at $FlutterPath (pass -FlutterPath)"; return
    }
    $jdk = Find-GradleJdk
    if ($jdk) {
        $env:JAVA_HOME = $jdk
        $env:Path = "$jdk\bin;$env:Path"
        Write-Host "  jdk: $jdk" -ForegroundColor DarkGray
    }
    else {
        Add-Result android 'skipped' -Detail 'no JDK 17-23 found for Gradle (pass -JdkDir)'; return
    }
    if ($HttpProxy) {
        $port = ([uri]$HttpProxy).Port
        $hostName = ([uri]$HttpProxy).Host
        $env:GRADLE_OPTS = "-Dhttps.proxyHost=$hostName -Dhttps.proxyPort=$port -Dhttp.proxyHost=$hostName -Dhttp.proxyPort=$port"
    }
    # Flutter shells out to the Android SDK and reads only these variables.
    if (-not $env:ANDROID_HOME) {
        foreach ($sdk in 'C:\Android\Sdk', "$env:LOCALAPPDATA\Android\Sdk", "$env:USERPROFILE\AppData\Local\Android\Sdk") {
            if (Test-Path -LiteralPath (Join-Path $sdk 'platform-tools')) { $env:ANDROID_HOME = $sdk; break }
        }
    }
    if ($env:ANDROID_HOME) {
        $env:ANDROID_SDK_ROOT = $env:ANDROID_HOME
        Write-Host "  sdk: $env:ANDROID_HOME" -ForegroundColor DarkGray
    }
    $androidDir = Join-Path $repo 'apps\android'
    Invoke-Logged (Join-Path $androidDir 'scripts\build-go-net.ps1') @() $androidDir
    Invoke-Logged (Join-Path $androidDir 'scripts\package-debug.ps1') @('-FlutterPath', $FlutterPath) $androidDir
    if (-not (Test-Path -LiteralPath $androidDist)) { Add-Result android 'failed' -Detail "no $androidDist"; return }
    $artifacts = Get-ChildItem -LiteralPath $androidDist -File |
        Where-Object { $_.Name -like "NyaDesk-Android-$version-*" } |
        Sort-Object Name | Select-Object -ExpandProperty FullName
    if (-not $artifacts) { Add-Result android 'failed' -Detail "no APK for $version in $androidDist"; return }
    Add-Result android 'ok' -Artifacts $artifacts
}

# -------------------------------------------------------------------- run
$builders = @{ windows = ${function:Build-Windows}; linux = ${function:Build-Linux}; macos = ${function:Build-MacOS}; android = ${function:Build-Android} }
foreach ($target in $Targets) {
    if (-not $builders.ContainsKey($target)) { throw "unknown target '$target' (windows, linux, macos, android)" }
}

if ($DryRun) {
    Write-Host "plan for $version`: $($Targets -join ', ')" -ForegroundColor Cyan
    Write-Host "  windows: go (network) + cargo (core/host + shell) + flutter build windows --release, then dist.sh and make-installer.sh"
    Write-Host "  linux:   WSL $WslDistro, scripts/build-linux-wsl.sh"
    Write-Host "  macos:   ssh key $MacUser@$MacHost, scripts/build-macos-remote.py"
    Write-Host "  android: build-go-net.ps1 + package-debug.ps1 with $FlutterPath"
    if ($Publish) { Write-Host '  publish: scripts/publish-release.ps1' }
    return
}

$sw = [Diagnostics.Stopwatch]::StartNew()
foreach ($target in $Targets) {
    Write-Host "`n=== $target ===" -ForegroundColor Cyan
    try { & $builders[$target] }
    catch {
        if (-not $results.Contains($target)) { Add-Result $target 'failed' -Detail $_.Exception.Message }
        else { Add-Result $target 'failed' -Detail $_.Exception.Message }
    }
}
$sw.Stop()

Write-Host "`n=== summary ($([int]$sw.Elapsed.TotalMinutes)m$($sw.Elapsed.Seconds)s) ===" -ForegroundColor Cyan
foreach ($r in $results.Values) {
    $color = switch ($r.Status) { 'ok' { 'Green' } 'skipped' { 'Yellow' } default { 'Red' } }
    Write-Host ("{0,-8} {1,-8} {2}" -f $r.Target, $r.Status, $r.Detail) -ForegroundColor $color
    foreach ($a in $r.Artifacts) {
        $hash = (Get-FileHash -LiteralPath $a -Algorithm SHA256).Hash.ToLower()
        Write-Host ("         {0}  {1,12:N0} B  sha256={2}" -f (Split-Path $a -Leaf), (Get-Item -LiteralPath $a).Length, $hash)
    }
}

$report = Join-Path $distDir "BUILD-REPORT-$version.txt"
$lines = @("NyaDesk $version build report", "started $(Get-Date -Format o)", '')
foreach ($r in $results.Values) {
    $lines += "[$($r.Status)] $($r.Target) $($r.Detail)"
    foreach ($a in $r.Artifacts) {
        $hash = (Get-FileHash -LiteralPath $a -Algorithm SHA256).Hash.ToLower()
        $lines += "    $a  $((Get-Item -LiteralPath $a).Length) B  sha256=$hash"
    }
}
Set-Content -LiteralPath $report -Value $lines -Encoding utf8
Write-Host "`nreport: $report"

$failed = @($results.Values | Where-Object Status -eq 'failed')
$ok = @($results.Values | Where-Object Status -eq 'ok')

if ($Publish -and $ok.Count -gt 0) {
    Write-Host "`n=== publish ===" -ForegroundColor Cyan
    $notes = Join-Path $PSScriptRoot "release-notes-$version.md"
    $publishArgs = @{ Version = $version }
    if (Test-Path -LiteralPath $notes) { $publishArgs.Notes = $notes }
    & (Join-Path $PSScriptRoot 'publish-release.ps1') @publishArgs
    if ($LASTEXITCODE -ne 0) { $failed += 'publish' }
}
if ($failed.Count -gt 0) { exit 1 }
if ($ok.Count -eq 0) { exit 2 }
exit 0
