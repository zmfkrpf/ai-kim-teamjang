# 윈도우 실제 실행 점검: DPAPI 왕복, 엔진 단일 실행, 커넥터 도구 목록과 엔진 연결
param([Parameter(Mandatory)] [string]$Out)
$ErrorActionPreference = "Stop"
$Out = [System.IO.Path]::GetFullPath($Out)
$env:KIMTEAM_HOME = "$env:RUNNER_TEMP\kimhome"
Remove-Item $env:KIMTEAM_HOME -Recurse -Force -ErrorAction SilentlyContinue

$self = & "$Out/kimteam.exe" self-test
Write-Output $self
if (-not ($self -match 'SELFTEST OK')) { throw 'DPAPI self-test failed' }

Start-Process "$Out/kimteam-engine.exe"
Start-Process "$Out/kimteam-engine.exe"   # 두 번째는 잠금 때문에 바로 끝나야 함
$info = "$env:KIMTEAM_HOME\engine.json"
for ($i = 0; $i -lt 60 -and -not (Test-Path $info); $i++) { Start-Sleep -Milliseconds 250 }
if (-not (Test-Path $info)) { throw 'engine did not start' }
Start-Sleep -Seconds 2
$engines = @(Get-Process kimteam-engine -ErrorAction SilentlyContinue)
Write-Output "engine processes: $($engines.Count)"
if ($engines.Count -ne 1) { throw "expected exactly one engine, got $($engines.Count)" }

$status = & "$Out/kimteam.exe" status
Write-Output $status
$list = & "$Out/kimteam.exe" list
Write-Output $list

$req = @(
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}',
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}',
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"start_meeting","arguments":{"agenda":"smoke","rounds":1}}}'
) -join "`n"
$out = $req | & "$Out/kimteam-mcp.exe"
Write-Output $out
if (-not ($out -match 'submit_turn_and_wait')) { throw 'connector did not list tools' }
if (-not ($out -match 'gemini')) { throw 'connector did not reach engine' }
if ((Get-Content $info -Raw) -match 'token' -and ($out -match (ConvertFrom-Json (Get-Content $info -Raw)).token)) { throw 'token leaked' }
Get-Process kimteam-engine | Stop-Process
Write-Output 'SMOKE OK'
