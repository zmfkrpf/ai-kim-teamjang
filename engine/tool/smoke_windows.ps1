# 윈도우 실제 실행 점검
#  1) DPAPI 왕복  2) 엔진 단일 실행  3) 키 없을 때 회의 시작은 '키 등록 필요' 오류(응답 ID 3)
#  4) 모의 Gemini로 회의 시작 성공: 회의 ID·Claude 첫 차례·저장 확인  5) 토큰 미노출
param([Parameter(Mandatory)] [string]$Out)
$ErrorActionPreference = "Stop"
$Out = [System.IO.Path]::GetFullPath($Out)
$env:KIMTEAM_HOME = "$env:RUNNER_TEMP\kimhome"
Remove-Item $env:KIMTEAM_HOME -Recurse -Force -ErrorAction SilentlyContinue
$info = "$env:KIMTEAM_HOME\engine.json"

function Invoke-Mcp([string[]]$lines) {
  $raw = ($lines -join "`n") | & "$Out/kimteam-mcp.exe"
  $byId = @{}
  foreach ($l in ($raw -split "`n")) {
    if ($l.Trim() -eq '') { continue }
    $o = $l | ConvertFrom-Json
    $byId[[string]$o.id] = $o
  }
  return @{ raw = ($raw -join "`n"); byId = $byId }
}
function Wait-Engine {
  for ($i = 0; $i -lt 60 -and -not (Test-Path $info); $i++) { Start-Sleep -Milliseconds 250 }
  if (-not (Test-Path $info)) { throw 'engine did not start' }
  Start-Sleep -Seconds 1
}
function Stop-Engine {
  Get-Process kimteam-engine -ErrorAction SilentlyContinue | Stop-Process -Force
  Start-Sleep -Seconds 1
  Remove-Item $info -ErrorAction SilentlyContinue
}
$init = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}'
$list = '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
$start = '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"start_meeting","arguments":{"agenda":"smoke","rounds":1}}}'

# 1) DPAPI
$self = & "$Out/kimteam.exe" self-test
Write-Output $self
if (-not ($self -match 'SELFTEST OK')) { throw 'DPAPI self-test failed' }

# 1-b) agy 마감 시 프로세스 트리 종료 (가짜 agy.exe가 자식 ping을 띄운 뒤 대기)
$fakeDir = "$env:RUNNER_TEMP\가짜 agy 폴더"
New-Item -ItemType Directory -Force -Path $fakeDir | Out-Null
& dart compile exe "$PSScriptRoot/fake_agy.dart" -o "$fakeDir/agy.exe"
$agy = & "$Out/kimteam.exe" self-test-agy "$fakeDir/agy.exe"
Write-Output $agy
if (-not ($agy -match 'AGY SELFTEST OK')) { throw 'agy process-tree self-test failed' }
$env:KIMTEAM_SELFTEST_CANCEL = '1'
$agyc = & "$Out/kimteam.exe" self-test-agy "$fakeDir/agy.exe"
Remove-Item Env:KIMTEAM_SELFTEST_CANCEL
Write-Output $agyc
if (-not ($agyc -match 'AGY SELFTEST OK \(CANCEL\)')) { throw 'agy user-cancel self-test failed' }

# 2) 단일 실행
Start-Process "$Out/kimteam-engine.exe"
Start-Process "$Out/kimteam-engine.exe"
Wait-Engine
$engines = @(Get-Process kimteam-engine -ErrorAction SilentlyContinue)
Write-Output "engine processes: $($engines.Count)"
if ($engines.Count -ne 1) { throw "expected exactly one engine, got $($engines.Count)" }

# 3) 키 없음 → 응답 3은 오류이고 키 등록 안내
$r = Invoke-Mcp @($init, $list, $start)
$names = @($r.byId['2'].result.tools | ForEach-Object { $_.name })
if (-not ($names -contains 'submit_turn_and_wait')) { throw 'connector did not list tools' }
$r3 = $r.byId['3'].result
if (-not $r3.isError) { throw 'start_meeting without key should fail' }
if (-not ($r3.content[0].text -match 'set-gemini-key')) { throw "unexpected error: $($r3.content[0].text)" }
Write-Output 'no-key path: OK'
Stop-Engine

# 4) 모의 Gemini → 회의 시작 성공
$env:KIMTEAM_FAKE_GEMINI = '1'
Start-Process "$Out/kimteam-engine.exe"
Wait-Engine
$r = Invoke-Mcp @($init, $start)
$r3 = $r.byId['3'].result
if ($r3.isError) { throw "start_meeting failed: $($r3.content[0].text)" }
$sc = $r3.structuredContent
if (-not ($sc.meeting_id -match '^m')) { throw 'no meeting id' }
if ($sc.status -ne 'waitingHost') { throw "expected waitingHost, got $($sc.status)" }
if (-not ($r3.content[0].text -match 'submit_turn_and_wait\(')) { throw 'no next action for Claude' }
$listed = & "$Out/kimteam.exe" list
Write-Output $listed
if (-not (($listed -join "`n") -match [regex]::Escape($sc.meeting_id))) { throw 'meeting not stored' }
Write-Output "meeting started: $($sc.meeting_id)"

# 5) 토큰 미노출
$token = (Get-Content $info -Raw | ConvertFrom-Json).token
if ($r.raw -match $token) { throw 'token leaked' }
Remove-Item Env:KIMTEAM_FAKE_GEMINI
Stop-Engine
Write-Output 'SMOKE OK'
