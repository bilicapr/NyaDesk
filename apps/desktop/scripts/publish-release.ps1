# Publish a GitHub Release for an already pushed tag.
#
# No gh CLI is installed here, so the REST API is used directly. The token comes
# from the git credential store unless -Token is passed. The release is always
# created as a draft, every asset is uploaded and verified, and only then is it
# published — an aborted upload therefore never becomes a public download.
#
#   pwsh scripts/publish-release.ps1 -Version 0.2.76
#   pwsh scripts/publish-release.ps1 -Version 0.2.76 -Notes notes.md -Draft
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$Tag = '',
    [string]$Notes = '',
    [string]$Token = '',
    [string]$Owner = 'bilicapr',
    [string]$Repo = 'NyaDesk',
    [string]$Target = 'main',
    [switch]$Draft,
    [switch]$Stable
)

$ErrorActionPreference = 'Stop'
$desktopDist = (Resolve-Path (Join-Path $PSScriptRoot '..\dist')).Path
$androidDist = (Resolve-Path (Join-Path $PSScriptRoot '..\..\android\dist')).Path
if (-not $Tag) { $Tag = "v$Version" }

if (-not $Token) {
    $cred = "protocol=https`nhost=github.com`n`n" | git credential fill 2>$null
    $Token = ($cred | Where-Object { $_ -like 'password=*' }) -replace '^password=', ''
}
if (-not $Token) { throw 'No GitHub token: pass -Token or store one with git credential (host=github.com).' }

$headers = @{
    Authorization          = "Bearer $Token"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'nyadesk-release'
}

if (-not $Notes) {
    $Notes = @"
### NyaDesk $Version

See the commits for this tag for the change list.

| Platform | File |
| --- | --- |
| Windows x64 installer | ``NyaDesk-Setup-$Version.exe`` |
| Windows x64 portable | ``NyaDesk-win64-$Version.zip`` |
| Ubuntu 24.04 x64 | ``nyadesk_${Version}_amd64.deb`` |
| macOS x86_64 | ``NyaDesk-$Version-macos-x86_64.dmg`` / ``.zip`` |
| Android | ``NyaDesk-Android-$Version-{arm64-v8a,armeabi-v7a,x86_64}-debug-signed.apk`` |
"@
} elseif (Test-Path -LiteralPath $Notes) {
    $Notes = Get-Content -Raw -LiteralPath $Notes
}

# Attach whatever this version actually produced; a platform that was skipped
# during the build simply has no file and must not appear as a broken link.
$candidates = @(
    "$desktopDist\NyaDesk-Setup-$Version.exe"
    "$desktopDist\NyaDesk-win64-$Version.zip"
    "$desktopDist\nyadesk_${Version}_amd64.deb"
    "$desktopDist\NyaDesk-$Version-macos-x86_64.dmg"
    "$desktopDist\NyaDesk-$Version-macos-x86_64.zip"
)
if (Test-Path -LiteralPath $androidDist) {
    $candidates += Get-ChildItem -LiteralPath $androidDist -File |
        Where-Object { $_.Name -like "NyaDesk-Android-$Version-*" } |
        Sort-Object Name | Select-Object -ExpandProperty FullName
}
$assets = $candidates | Where-Object { Test-Path -LiteralPath $_ }
if (-not $assets) { throw "nothing to upload for $Version" }

Write-Host "=== create draft release $Tag ==="
$body = @{
    tag_name         = $Tag
    name             = "NyaDesk $Version"
    body             = $Notes
    draft            = $true
    prerelease       = -not $Stable
    target_commitish = $Target
} | ConvertTo-Json -Depth 5
$release = Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$Owner/$Repo/releases" `
    -Headers $headers -ContentType 'application/json' -Body $body
Write-Host "release id=$($release.id)"

foreach ($path in $assets) {
    $name = Split-Path $path -Leaf
    $size = (Get-Item -LiteralPath $path).Length
    $upload = "https://uploads.github.com/repos/$Owner/$Repo/releases/$($release.id)/assets?name=$([uri]::EscapeDataString($name))"
    Write-Host "--- uploading $name ($([int]($size / 1MB)) MB)"
    $resp = Invoke-RestMethod -Method Post -Uri $upload -Headers $headers `
        -ContentType 'application/octet-stream' -InFile $path -TimeoutSec 1800
    if ($resp.state -ne 'uploaded') { throw "asset $name did not reach state=uploaded (got $($resp.state))" }
}

Write-Host '=== verify on the server ==='
$check = Invoke-RestMethod -Method Get -Uri "https://api.github.com/repos/$Owner/$Repo/releases/$($release.id)" -Headers $headers
foreach ($a in $check.assets) { Write-Host ("  {0,-62} {1,12:N0} {2}" -f $a.name, $a.size, $a.state) }
$bad = @($check.assets | Where-Object state -ne 'uploaded')
if ($bad.Count -gt 0) { throw "assets not uploaded: $($bad.name -join ', ')" }

if ($Draft) {
    Write-Host "left as a draft: $($check.html_url)"
    Write-Host "assets=$($check.assets.Count)"
    return
}

Write-Host '=== publish ==='
$published = Invoke-RestMethod -Method Patch -Uri "https://api.github.com/repos/$Owner/$Repo/releases/$($release.id)" `
    -Headers $headers -ContentType 'application/json' `
    -Body (@{ draft = $false; prerelease = (-not $Stable) } | ConvertTo-Json)
Write-Host "draft=$($published.draft) prerelease=$($published.prerelease) assets=$($published.assets.Count)"
Write-Host "url=$($published.html_url)"
