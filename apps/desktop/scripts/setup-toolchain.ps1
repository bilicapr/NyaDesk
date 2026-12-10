# NyaDesk dev toolchain bootstrap (Windows)
# Installs: Go, Python, CMake, Ninja, aqtinstall, Qt6 (MSVC 2022 x64)
# Idempotent: existing installs are skipped. No admin rights required.
param(
    [string]$GoVersion = "1.27.4",
    [string]$PythonVersion = "3.13.17",
    [string]$QtVersion = "6.8.3",
    [string]$InstallRoot = "$env:LOCALAPPDATA\Programs\NyaDeskTools",
    [string]$QtRoot = "$env:LOCALAPPDATA\Qt",
    [switch]$SkipQt,
    [switch]$SkipPython
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

function Log([string]$msg) { Write-Host "[setup] $msg" -ForegroundColor Cyan }
function Warn([string]$msg) { Write-Host "[warn ] $msg" -ForegroundColor Yellow }
function Ensure-Dir([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) {
        New-Item -ItemType Directory -Path $p -Force | Out-Null
    }
}
function Add-UserPath([string]$p) {
    $cur = [Environment]::GetEnvironmentVariable("Path", "User")
    if (-not $cur) { $cur = "" }
    $parts = $cur -split ';' | Where-Object { $_ -ne "" }
    if ($parts -notcontains $p) {
        [Environment]::SetEnvironmentVariable("Path", (($parts + $p) -join ';'), "User")
        Log "Added to user PATH: $p"
    }
}
function Refresh-Path {
    $machine = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $user = [Environment]::GetEnvironmentVariable("Path", "User")
    $env:Path = "$machine;$user"
}

New-Item -ItemType Directory -Path $InstallRoot -Force | Out-Null
Ensure-Dir $QtRoot

# ---------------------------------------------------------------- Go
$goDir = Join-Path $InstallRoot "go"
$goExe = Join-Path $goDir "bin\go.exe"
if (-not (Test-Path -LiteralPath $goExe)) {
    Log "Resolving Go $GoVersion ..."
    $meta = Invoke-RestMethod -Uri "https://go.dev/dl/?mode=json&include=all" -UseBasicParsing
    $ver = $meta | Where-Object { $_.version -eq "go$GoVersion" } | Select-Object -First 1
    if (-not $ver) { throw "Go version go$GoVersion not found in go.dev/dl JSON" }
    $file = $ver.files | Where-Object {
        $_.os -eq "windows" -and $_.arch -eq "amd64" -and $_.kind -eq "archive"
    } | Select-Object -First 1
    if (-not $file) { throw "No windows/amd64 archive for go$GoVersion" }
    $dl = Join-Path $env:TEMP $file.filename
    Log "Downloading $($file.filename) ($([math]::Round($file.size/1MB,1)) MB) ..."
    Invoke-WebRequest -Uri "https://go.dev/dl/$($file.filename)" -OutFile $dl -UseBasicParsing
    $actual = (Get-FileHash -LiteralPath $dl -Algorithm SHA256).Hash.ToLower()
    if ($actual -ne $file.sha256.ToLower()) {
        throw "Go checksum mismatch: expected $($file.sha256), got $actual"
    }
    Log "Checksum OK. Extracting ..."
    Expand-Archive -LiteralPath $dl -DestinationPath $InstallRoot -Force
    Remove-Item -LiteralPath $dl -Force
} else {
    Log "Go already present at $goDir"
}
Add-UserPath (Join-Path $goDir "bin")

# ---------------------------------------------------------------- Python (embeddable, no MSI)
$pyDir = Join-Path $InstallRoot "python"
$pyExe = Join-Path $pyDir "python.exe"
if (-not (Test-Path -LiteralPath $pyExe) -and -not $SkipPython) {
    $zip = Join-Path $env:TEMP "python-$PythonVersion-embed-amd64.zip"
    $zipUrls = @(
        "https://registry.npmmirror.com/-/binary/python/$PythonVersion/python-$PythonVersion-embed-amd64.zip",
        "https://www.python.org/ftp/python/$PythonVersion/python-$PythonVersion-embed-amd64.zip"
    )
    $downloaded = $false
    foreach ($u in $zipUrls) {
        try {
            Log "Downloading embeddable Python from $u ..."
            Invoke-WebRequest -Uri $u -OutFile $zip -UseBasicParsing
            if ((Get-Item -LiteralPath $zip).Length -gt 5MB) { $downloaded = $true; break }
            Warn "Downloaded file too small; trying next mirror"
        } catch {
            Warn "Download failed: $($_.Exception.Message)"
        }
    }
    if (-not $downloaded) { throw "Could not download embeddable Python $PythonVersion" }
    Ensure-Dir $pyDir
    Log "Extracting embeddable Python ..."
    Expand-Archive -LiteralPath $zip -DestinationPath $pyDir -Force
    Remove-Item -LiteralPath $zip -Force
    $pth = Get-ChildItem -LiteralPath $pyDir -Filter "python*._pth" | Select-Object -First 1
    if ($pth) {
        $lines = @(Get-Content -LiteralPath $pth.FullName)
        $lines = $lines | ForEach-Object { $_ -replace '^#\s*import site\s*$', 'import site' }
        if (-not ($lines -contains 'Lib\site-packages')) { $lines += 'Lib\site-packages' }
        Set-Content -LiteralPath $pth.FullName -Value $lines -Encoding ASCII
    }
    $getPip = Join-Path $env:TEMP "get-pip.py"
    Log "Bootstrapping pip ..."
    Invoke-WebRequest -Uri "https://bootstrap.pypa.io/get-pip.py" -OutFile $getPip -UseBasicParsing
    & $pyExe $getPip --no-warn-script-location
    Remove-Item -LiteralPath $getPip -Force
}
if (-not (Test-Path -LiteralPath $pyExe)) {
    Warn "python not found; skipping pip packages (CMake/Ninja/aqtinstall)"
} else {
    Log "Using Python: $pyExe"
    Add-UserPath $pyDir
    Add-UserPath (Join-Path $pyDir "Scripts")
    $pipIndex = "https://pypi.tuna.tsinghua.edu.cn/simple"
    & $pyExe -m pip install --upgrade pip --quiet --index-url $pipIndex
    if ($LASTEXITCODE -ne 0) { & $pyExe -m pip install --upgrade pip --quiet }
    Log "Installing cmake, ninja, aqtinstall ..."
    & $pyExe -m pip install --upgrade cmake ninja aqtinstall --quiet --index-url $pipIndex
    if ($LASTEXITCODE -ne 0) {
        & $pyExe -m pip install --upgrade cmake ninja aqtinstall --quiet
    }
    Refresh-Path
}

# ---------------------------------------------------------------- Qt
$qtPrefix = Join-Path $QtRoot "$QtVersion\msvc2022_64"
$qmake = Join-Path $qtPrefix "bin\qmake.exe"
if (-not (Test-Path -LiteralPath $qmake) -and -not $SkipQt) {
    $aqtCmd = Get-Command aqt -ErrorAction SilentlyContinue
    if (-not $aqtCmd) {
        $candidates = @(
            (Join-Path $pyDir "Scripts\aqt.exe"),
            (Join-Path $env:APPDATA "Python\Python313\Scripts\aqt.exe"),
            (Join-Path $env:LOCALAPPDATA "Programs\Python\Python313\Scripts\aqt.exe")
        )
        foreach ($c in $candidates) {
            if (Test-Path -LiteralPath $c) { $aqtCmd = Get-Item -LiteralPath $c; break }
        }
    }
    if (-not $aqtCmd) { throw "aqt not found; cannot install Qt" }
    $aqtExe = $aqtCmd.Source
    $qtMirror = "https://mirrors.tuna.tsinghua.edu.cn/qt/"
    Log "Ensuring Qt $QtVersion win64_msvc2022_64 (this may download ~1-2 GB) ..."
    & $aqtExe install-qt windows desktop $QtVersion win64_msvc2022_64 -O $QtRoot --base $qtMirror
    if (-not (Test-Path -LiteralPath $qmake)) {
        Warn "Qt mirror attempt did not produce qmake; retrying official download.qt.io"
        & $aqtExe install-qt windows desktop $QtVersion win64_msvc2022_64 -O $QtRoot
    }
    if (-not (Test-Path -LiteralPath $qmake)) {
        Warn "Qt $QtVersion failed; trying LTS 6.8.3"
        & $aqtExe install-qt windows desktop 6.8.3 win64_msvc2022_64 -O $QtRoot --base $qtMirror
    }
} else {
    if (Test-Path -LiteralPath $qmake) { Log "Qt already present at $qtPrefix" }
}
$env:QTDIR = $qtPrefix
$env:CMAKE_PREFIX_PATH = $qtPrefix
[Environment]::SetEnvironmentVariable("QTDIR", $qtPrefix, "User")
[Environment]::SetEnvironmentVariable("CMAKE_PREFIX_PATH", $qtPrefix, "User")

# ---------------------------------------------------------------- Verify
Refresh-Path
Log "----- verification -----"
$ok = $true
try { & (Join-Path $goDir "bin\go.exe") version } catch { $ok = $false }
try { & cmake --version | Select-Object -First 1 } catch { $ok = $false }
try { & ninja --version } catch { $ok = $false }
if (Test-Path -LiteralPath $qmake) {
    & $qmake -query QT_VERSION
} else {
    Warn "qmake not found at $qmake"
    $ok = $false
}
if ($ok) { Log "Toolchain setup complete." } else { Warn "Some tools are missing; see above." }
