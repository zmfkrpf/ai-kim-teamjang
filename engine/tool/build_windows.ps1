# 김팀장 엔진·커넥터 윈도우 빌드 (GitHub Actions에서 실행)
#   -Out : 실행 파일을 둘 폴더
#   -Mcpb: 만들 .mcpb 경로
param([Parameter(Mandatory)] [string]$Out, [Parameter(Mandatory)] [string]$Mcpb, [string]$Version = "0.3.0")
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $true
$Out = [System.IO.Path]::GetFullPath($Out)
$Mcpb = [System.IO.Path]::GetFullPath($Mcpb)
New-Item -ItemType Directory -Force -Path $Out | Out-Null
Push-Location $PSScriptRoot/..
dart pub get
dart compile exe bin/kimteam_engine.dart -o "$Out/kimteam.exe"
dart compile exe bin/kimteam_mcp.dart -o "$Out/kimteam-mcp.exe"
Pop-Location

# 창 없는 엔진: 같은 실행 파일의 PE 서브시스템 값만 GUI(2)로 바꾼다
Copy-Item "$Out/kimteam.exe" "$Out/kimteam-engine.exe" -Force
$bytes = [System.IO.File]::ReadAllBytes("$Out/kimteam-engine.exe")
$pe = [BitConverter]::ToInt32($bytes, 0x3C)
$sub = $pe + 0x5C
if ([BitConverter]::ToUInt16($bytes, $sub) -ne 3) { throw "unexpected subsystem value" }
$bytes[$sub] = 2; $bytes[$sub + 1] = 0
[System.IO.File]::WriteAllBytes("$Out/kimteam-engine.exe", $bytes)

# SQLite 공식 DLL (x64)
$page = (Invoke-WebRequest https://www.sqlite.org/download.html -UseBasicParsing).Content
$m = [regex]::Match($page, '(\d{4}/sqlite-dll-win-x64-(\d+)\.zip)')
if (-not $m.Success) { throw "sqlite dll link not found" }
Invoke-WebRequest "https://www.sqlite.org/$($m.Groups[1].Value)" -OutFile "$env:RUNNER_TEMP/sqlite.zip"
Expand-Archive "$env:RUNNER_TEMP/sqlite.zip" -DestinationPath "$env:RUNNER_TEMP/sqlite" -Force
Copy-Item "$env:RUNNER_TEMP/sqlite/sqlite3.dll" $Out -Force
"SQLite $($m.Groups[2].Value) (win-x64) from https://www.sqlite.org/$($m.Groups[1].Value) - public domain" | Out-File "$Out/THIRD_PARTY.txt" -Encoding utf8
Write-Output "sqlite: $($m.Groups[1].Value)"

# .mcpb (Claude 데스크톱 확장) = manifest + server 폴더를 묶은 zip
$stage = "$env:RUNNER_TEMP/mcpb"
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path "$stage/server" | Out-Null
(Get-Content "$PSScriptRoot/../packaging/manifest.json" -Raw).Replace("__VERSION__", $Version) | Out-File "$stage/manifest.json" -Encoding utf8NoBOM
Copy-Item "$Out/kimteam-mcp.exe","$Out/kimteam-engine.exe","$Out/sqlite3.dll","$Out/THIRD_PARTY.txt" "$stage/server/"
Copy-Item "$PSScriptRoot/../../LICENSE" "$stage/LICENSE"
Compress-Archive -Path "$stage/*" -DestinationPath "$env:RUNNER_TEMP/kimteam.zip" -Force
Move-Item "$env:RUNNER_TEMP/kimteam.zip" $Mcpb -Force
