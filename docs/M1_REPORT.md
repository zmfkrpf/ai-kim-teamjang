# AI김팀장 M1 완료 보고 (엔진 안정화 + 무료 Claude 자동 회의)

2026-12-02 · 작성 Claude · 검토 GPT·Gemini · 실기 Jeff

## 결과 요약

- 자동 테스트 **26건 통과** (Linux, `dart analyze --fatal-infos` 무결점). 기존 6건은 새 API에 맞춰 유지·보강하고, GPT 회귀 5건과 호스트 결론 개입·상한 타임아웃을 정규 테스트로 편입했다.
- 윈도우 실행 점검 통과 (GitHub Actions windows-latest): DPAPI 암호화 왕복, 엔진 두 번 실행 시 1개만 유지, 커넥터→엔진 연결, 도구 응답에 토큰 미노출.
- 배포물: 최신 릴리스에 `ai-kim-teamjang-windows-build-N.zip`(앱+엔진)과 `ai-kim-teamjang-build-N.mcpb`(Claude 데스크톱 확장, N은 빌드 번호) 포함.

## 구현 내용

| 영역 | 내용 | 코드 |
|---|---|---|
| 차례 선점 | 외부 AI 호출 전 SQLite 트랜잭션으로 `ready→running` 선점, 실패하면 발송 안 함 | `engine/lib/src/turn_engine.dart` `step()`, `store.dart` `claimTurn()` |
| 제출 검증 | `meetingId + turnId + attemptId` 대조. 같은 재전송은 `duplicate`, 다른 내용은 `conflict`, 다른 차례는 `outOfTurn` | `submitHostTurn()` |
| 결론 중 개입 | 결론 완료 시점에 대기 지시가 있으면 초안은 `draftConclusion`으로 보존하고 새 결론 차례 생성 (자동 PM·Claude 호스트 공통) | `_accept()` |
| 결론 실패 | `needsAttention`(재개 가능)으로 기록, 유효한 결론이 저장될 때만 `done` | `_apply()`, `resume()` |
| 지시문 스냅샷 | 발송 순간의 지시문과 회의록 버전을 차례에 저장, 이후 불변 | `TurnTask.snapshot`, `Turn.prompt/versionAtDispatch` |
| 저장 | SQLite WAL, 회의·차례·이벤트를 한 트랜잭션으로 확정, 이벤트 번호 재조회, 재시작 시 실행 중 차례를 `review`로 복원하고 자동 재발송 금지 | `store.dart`, `TurnEngine.restore()` |
| 초기화 시각 | 5시간 추정 제거. 공급자가 시각을 줄 때만 자동 복귀, 아니면 "초기화 시각 미확인" + 사용자가 `resumeMember` | `Member.isPausedAt()` |
| 상한 타임아웃 | 외부 AI 한 차례 150초 상한 → 실패 확정 후 다음 팀원으로 | `adapterTimeout` |
| 단일 엔진 | 운영체제 파일 잠금(`LockFileEx`)으로 1개만 실행. 비정상 종료 시 자동 해제 | `bin/kimteam_engine.dart` |
| 수명주기 | 커넥터·화면이 15초마다 접속 신호, 모두 45초 이상 없고 실행 중 요청이 없으면 종료. 커넥터는 `explorer.exe`로 엔진을 띄워 Claude 프로세스 묶음 밖에서 실행 | `server.dart` `_checkIdle()`, `bin/kimteam_mcp.dart` |
| 로컬 보안 | 127.0.0.1 전용, 실행마다 새 토큰(Bearer), `Origin` 헤더 요청 거부, 토큰은 URL·로그·회의록·보드에 없음 | `server.dart` |
| 인증정보 | Gemini 키는 DPAPI(현재 윈도우 사용자 범위)로 암호화 보관 | `vault.dart` |
| Gemini 무료 키 | 모델 자동 선택(4-hydrogen 우선), 429를 일시 속도 제한(1회 재시도)과 한도 소진(멈춤)으로 구분, 시작 시 학습 활용 고지 | `gemini.dart` |
| Claude 커넥터 | `start_meeting`, `submit_turn_and_wait`(최대 50초), `wait_next`(같은 작업 결과만 조회, 연속 6회 상한), `add_instruction`, `get_meeting` | `mcp.dart` |
| 대화창 보드 | MCP Apps 지원 호스트에만 `show_board`·`board_data`(앱 전용)·리소스 공개. 현재·다음 발언자, 회의록, 지시 입력. 엔진 토큰 없음 | `board_html.dart` |
| 운영 | `release.needs`에 `engine-test`, MIT `LICENSE`, `sqlite3` Dart 2.9.4 + SQLite 3.54.1 win-x64 DLL | `.github/workflows` |

## 설계 판단 (검토 요청)

1. **Named Mutex 대신 파일 잠금**: 같은 효과(운영체제 수준, 프로세스 종료 시 자동 해제)이고 FFI가 필요 없다.
2. **작업 스케줄러 대신 `explorer.exe` 경유 실행**: 관리자 권한·작업 등록이 필요 없다. 엔진의 부모가 탐색기가 되어 Claude의 Job 종료에 묶이지 않는 것이 목표다. **실기 확인 필요.**
3. **독립 앱 대용 `kimteam.exe watch`**: Flutter 화면의 엔진 연결은 M3 범위다. M1 실기용으로 콘솔 뷰어가 '연결된 화면'으로 등록되어 엔진을 유지하고, 회의록을 실시간으로 보여 주며, 입력한 줄을 팀장님 지시로 보낸다.
4. **실기용 지연 스위치**: `%USERPROFILE%\AIKimTeamjang\test-delay.txt`에 초를 적으면 Gemini 답을 그만큼 늦춘다 (60초 지연 시험용, 시험 후 삭제).

## 아직 검증하지 못한 것 (Jeff PC 실기 필요)

- 무료 Claude가 사용자 입력 없이 `wait_next`·`submit_turn_and_wait`를 이어 호출하는지 (시나리오 B 핵심)
- 윈도우 Claude 데스크톱에서 보드가 실제로 그려지는지
- `explorer.exe` 경유 엔진이 Claude 종료 뒤에도 살아 있는지
- Gemini 실응답·한도 오류 형식, 무료 계정 연속 도구 호출 제한

## 교차검토 반영 (2026-12-03, GPT·Gemini 지적 6건 + 보완)

| 지적 | 반영 |
|---|---|
| 결론 저장 실패 후 재제출 시 DB 결론 0건 | 모든 상태 변경을 메모리+DB 한 묶음으로 처리. 저장이 실패하면 메모리도 되돌린다 (`_atomic`). 재제출 시 결론 1건 저장 |
| 공백 결론 수락 | 공백 제출은 `invalid`로 거절, 같은 차례 유지 |
| 마감 후 Gemini 재요청 | 과업에 마감 시각·취소 신호 전달, 생성 요청 직전마다 확인. 마감 안에 못 끝날 재시도는 하지 않음 |
| 보드 초기화 규격 | `appInfo` 전송, 호스트 거절·무응답이면 초기화 완료를 보내지 않고 `watch` 안내 표시 |
| CI 커넥터 판정 | 응답 ID별 검사: 키 없음 → id 3 오류("set-gemini-key"), 모의 Gemini → 회의 ID·`waitingHost`·다음 행동·저장 확인 |
| 무료 키 확인 | 등록 마지막에 AI Studio에서 Free 등급·결제 미연결 확인 절차 표시, y 응답 시에만 등록 |
| 재개 경로 | Claude 도구 `resume_meeting`, `watch`의 `/재개`·`/참여 <팀원ID>` |
| 완료 회의 재제출 404 | 메모리에 없는 회의는 저장소에서 다시 열어 기존 결과(`duplicate`) 반환 |
| 유휴 종료 기준 | 마지막 접촉(접속 종료 포함) 시각부터 45초 |
| SQLite 버전 | 3.54.1 고정, DLL SHA-256 기록 |

자동 테스트 32건 통과 (GPT `kimteam_m1_review_test.dart` 3건 포함).
