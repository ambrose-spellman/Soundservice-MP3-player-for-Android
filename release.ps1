#Requires -Version 5.1
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version,

    [int]$BuildNumber = 0
)

$ErrorActionPreference = 'Stop'
# PowerShell 5.1 defaults to TLS 1.0 — force TLS 1.2 for GitHub API and uploads
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

$Root      = $PSScriptRoot
$Pubspec   = Join-Path $Root 'pubspec.yaml'
$IssFile   = Join-Path $Root 'installer.iss'
$IsccPath  = 'C:\Program Files (x86)\Inno Setup 6\ISCC.exe'
$GhToken   = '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'
$RepoOwner = 'ambrose-spellman'
$RepoName  = 'Soundservice-MP3-player-for-Android'

# Auto-increment build number
if ($BuildNumber -eq 0) {
    $line = Select-String -Path $Pubspec -Pattern '^version:' | Select-Object -First 1
    if ($line -match '\+(\d+)') { $BuildNumber = [int]$Matches[1] + 1 } else { $BuildNumber = 1 }
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "  SoundService Release Builder" -ForegroundColor Cyan
Write-Host "  Version: $Version+$BuildNumber" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""

# [1/6] Update pubspec.yaml
Write-Host "[1/6] Updating pubspec.yaml..." -ForegroundColor Yellow
$pub = Get-Content $Pubspec -Raw
$pub = $pub -replace '(?m)^version:.*$', "version: $Version+$BuildNumber"
Set-Content $Pubspec $pub -Encoding utf8 -NoNewline
Write-Host "      version: $Version+$BuildNumber  OK" -ForegroundColor Green

# [2/6] Update installer.iss
Write-Host "[2/6] Updating installer.iss..." -ForegroundColor Yellow
$iss = Get-Content $IssFile -Raw
$iss = $iss -replace '#define MyAppVersion "[\d.]+"', "#define MyAppVersion `"$Version`""
Set-Content $IssFile $iss -Encoding utf8 -NoNewline
Write-Host "      MyAppVersion = $Version  OK" -ForegroundColor Green

# [3/6] Flutter build
Write-Host "[3/6] Running flutter build windows..." -ForegroundColor Yellow
Push-Location $Root
try {
    flutter build windows --release
    if ($LASTEXITCODE -ne 0) { throw "flutter build failed with exit code $LASTEXITCODE" }
} finally {
    Pop-Location
}
Write-Host "      Flutter build  OK" -ForegroundColor Green

# [4/6] Inno Setup
Write-Host "[4/6] Building installer (Inno Setup)..." -ForegroundColor Yellow
if (-not (Test-Path $IsccPath)) { throw "ISCC.exe not found: $IsccPath" }
& $IsccPath $IssFile
if ($LASTEXITCODE -ne 0) { throw "ISCC failed with exit code $LASTEXITCODE" }

$outputDir = Join-Path $Root 'installer_output'
$exeFile   = Get-ChildItem $outputDir -Filter '*.exe' |
             Sort-Object LastWriteTime -Descending |
             Select-Object -First 1
if (-not $exeFile) { throw "Installer .exe not found in $outputDir" }
Write-Host "      Installer: $($exeFile.Name)  OK" -ForegroundColor Green

# Удаляем старые установщики — оставляем только последние 2
$allExes = Get-ChildItem $outputDir -Filter '*.exe' | Sort-Object LastWriteTime -Descending
if ($allExes.Count -gt 2) {
    $allExes | Select-Object -Skip 2 | ForEach-Object {
        Remove-Item $_.FullName -Force
        Write-Host "      Removed old installer: $($_.Name)" -ForegroundColor DarkGray
    }
}

# [5/6] Git commit + tag + push
Write-Host "[5/6] Git commit, tag, push..." -ForegroundColor Yellow
Push-Location $Root
try {
    git add pubspec.yaml installer.iss
    git commit -m "chore: bump version to $Version"
    if ($LASTEXITCODE -ne 0) { throw "git commit failed" }
    git tag "v$Version"
    if ($LASTEXITCODE -ne 0) { throw "git tag failed" }
    git push
    if ($LASTEXITCODE -ne 0) { throw "git push failed" }
    git push origin "v$Version"
    if ($LASTEXITCODE -ne 0) { throw "git push tag failed" }
} finally {
    Pop-Location
}
Write-Host "      Git  OK" -ForegroundColor Green

# [6/6] GitHub Release + upload (Invoke-RestMethod, 10-min timeout)
Write-Host "[6/6] Creating GitHub Release v$Version..." -ForegroundColor Yellow

$headers = @{
    'Authorization' = "Bearer $GhToken"
    'Accept'        = 'application/vnd.github+json'
    'Content-Type'  = 'application/json'
}

# Create release
$releaseBody = @{
    tag_name         = "v$Version"
    name             = "v$Version"
    body             = "Release v$Version"
    draft            = $false
    prerelease       = $false
    make_latest      = "true"
} | ConvertTo-Json

$releaseResp = Invoke-RestMethod `
    -Uri "https://api.github.com/repos/$RepoOwner/$RepoName/releases" `
    -Method Post `
    -Headers $headers `
    -Body $releaseBody

$uploadUrl = $releaseResp.upload_url -replace '\{.*\}', ''
Write-Host "      Release created: $($releaseResp.html_url)" -ForegroundColor Green

# Upload .exe — send raw bytes with application/octet-stream, 10-minute timeout
Write-Host "      Uploading $($exeFile.Name)..." -ForegroundColor Yellow
$uploadHeaders = @{
    'Authorization' = "Bearer $GhToken"
    'Accept'        = 'application/vnd.github+json'
    'Content-Type'  = 'application/octet-stream'
}
$bytes = [System.IO.File]::ReadAllBytes($exeFile.FullName)
$null = Invoke-RestMethod `
    -Uri "${uploadUrl}?name=$($exeFile.Name)" `
    -Method Post `
    -Headers $uploadHeaders `
    -Body $bytes `
    -TimeoutSec 600

Write-Host "      Upload  OK" -ForegroundColor Green

# Done
Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "  DONE!  v$Version" -ForegroundColor Green
Write-Host "  $($releaseResp.html_url)" -ForegroundColor White
Write-Host "  Installer: $($exeFile.FullName)" -ForegroundColor White
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""
