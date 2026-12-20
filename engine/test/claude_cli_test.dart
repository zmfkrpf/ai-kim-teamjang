// Claude Code 자동 참여(선택형) 시험. 실제 claude 대신 가짜 실행 파일(셸 스크립트)을 쓴다. 리눅스 CI에서만 실행.
@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

TurnTask cliTask(Duration budget, {String agenda = '점심 메뉴 하나'}) {
  final meeting = Meeting(id: 'c', agenda: agenda, order: ['claude-cli:1']);
  final member = Member(id: 'claude-cli:1', name: 'Claude');
  final turn = Turn(id: 9, meetingId: 'c', round: 1, memberId: member.id, kind: TurnKind.speech, attemptId: 'x');
  return TurnTask.snapshot(meeting: meeting, turn: turn, member: member, members: {member.id: member}, deadline: DateTime.now().add(budget));
}

void main() {
  late Directory root;
  late Directory bin;
  late KimPaths paths;
  late ClaudeCliSetup setup;
  final logs = <String>[];

  void mode(String m) => File('${bin.path}/mode').writeAsStringSync(m);
  void auth(String m) => File('${bin.path}/auth').writeAsStringSync(m);
  int calls() => File('${bin.path}/calls').existsSync() ? File('${bin.path}/calls').readAsLinesSync().length : 0;

  setUp(() {
    logs.clear();
    ClaudeCliSetup.clearCache();
    root = Directory.systemTemp.createTempSync('kim claude ');
    bin = Directory('${root.path}/가 나 bin')..createSync();
    final home = Directory('${root.path}/home')..createSync();
    paths = KimPaths(Directory('${root.path}/김팀장 데이터 폴더'))..ensure();
    final script = File('${bin.path}/claude')..writeAsStringSync(File('test/fixtures/fake_claude.sh').readAsStringSync());
    Process.runSync('chmod', ['+x', script.path]);
    setup = ClaudeCliSetup(paths,
        env: {'KIMTEAM_CLAUDE': script.path, 'HOME': home.path, 'PATH': '/usr/bin:/bin'},
        managedDir: '${root.path}/managed',
        registry: () => const []);
    mode('ok');
    auth('claude.ai');
  });
  tearDown(() => root.deleteSync(recursive: true));

  ClaudeCliAdapter adapter() => ClaudeCliAdapter(setup: setup, log: logs.add);

  Future<void> turnOn() async {
    await setup.enable(acceptedNotice: true, creditsOff: true);
    final r = await setup.selfTest();
    expect(r['ok'], isTrue, reason: '$r');
  }

  test('기본은 꺼짐: 켜지 않으면 실행 파일을 부르지 않는다', () async {
    expect(setup.blocker, contains('꺼져'));
    final r = await adapter().perform(cliTask(const Duration(seconds: 10)));
    expect(r, isA<Unavailable>());
    expect(calls(), 0);
  });

  test('켜려면 고지 확인과 Usage credits 꺼짐 확인이 모두 필요하다', () async {
    expect(() => setup.enable(acceptedNotice: true, creditsOff: false), throwsArgumentError);
    expect(() => setup.enable(acceptedNotice: false, creditsOff: true), throwsArgumentError);
    expect(setup.enabled, isFalse);
    await setup.enable(acceptedNotice: true, creditsOff: true);
    expect(setup.enabled, isTrue);
    expect(setup.blocker, contains('연결 점검')); // 점검 전에는 회의에 못 씀
  });

  test('연결 점검: 설치·로그인·단건 응답·외부 파일 차단을 통과하면 회의에 쓸 수 있다', () async {
    await setup.enable(acceptedNotice: true, creditsOff: true);
    final r = await setup.selfTest();
    expect(r['ok'], isTrue);
    expect([for (final s in r['steps'] as List) s['name']], ['설치·버전', '과금 경로 점검', '구독 로그인', '계정 확인', '단건 응답', '외부 파일 접근 차단']);
    expect(calls(), 2); // 짧은 요청 2번
    expect(setup.ready, isTrue);
    expect(paths.scratch.listSync(), isEmpty); // 시험용 파일·폴더는 지움
  });

  test('정상 차례: 격리 옵션으로 실행하고, 지시문은 표준 입력으로, 실제 응답 모델을 기록한다', () async {
    await turnOn();
    final r = await adapter().perform(cliTask(const Duration(seconds: 10), agenda: '한글 안건 "따옴표" & \$HOME'));
    expect(r, isA<Spoke>());
    expect((r as Spoke).text, 'Claude 자동 답변입니다');
    expect(r.model, 'Claude Code 설정'); // 요청: 김팀장은 모델을 고르지 않음
    expect(r.modelVersion, 'claude-haiku-5-5, claude-sonnet-5-5 (여러 모델 사용)'); // 여럿이면 단정하지 않고 모두
    final args = File('${bin.path}/last_args').readAsStringSync();
    expect(args, startsWith('-p\n'));
    for (final f in ['--safe-mode', '--strict-mcp-config', '--no-session-persistence', '--output-format\njson', '--permission-mode\ndontAsk']) {
      expect(args, contains(f));
    }
    expect(args, contains('--tools\n\n--disallowedTools\n*\n')); // 내장 도구 끔 + 모든 도구 제거
    expect(args, isNot(contains('--bare'))); // 구독 로그인을 안 쓰는 모드는 절대 안 씀
    expect(args, isNot(contains('dangerously')));
    expect(args, isNot(contains('한글 안건'))); // 지시문은 명령줄이 아니라
    expect(File('${bin.path}/last_stdin').readAsStringSync(), contains('한글 안건 "따옴표" & \$HOME')); // 표준 입력으로
    final cwd = File('${bin.path}/last_cwd').readAsStringSync().trim();
    expect(cwd, startsWith(paths.scratch.path));
    expect(Directory(cwd).existsSync(), isFalse);
  });

  test('구독 로그인이 아니면(API 키 등) 차례마다 확인해 실행하지 않는다', () async {
    await turnOn();
    final before = calls();
    auth('api_key');
    final r = await adapter().perform(cliTask(const Duration(seconds: 10)));
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('api_key'));
    expect(calls(), before); // 모델 호출 0건
    auth('none');
    expect(await adapter().perform(cliTask(const Duration(seconds: 10))), isA<Unavailable>());
    expect(calls(), before);
  });

  test('한도·로그인·옵션 거부·API 오류·비정상 종료를 구분한다 (어느 것도 다시 보내지 않음)', () async {
    await turnOn();
    Future<TurnResult> run(String m) {
      mode(m);
      return adapter().perform(cliTask(const Duration(seconds: 10)));
    }

    expect(await run('limit'), isA<LimitHit>());
    expect(await run('loginerr'), isA<Unavailable>());
    expect(await run('badopt'), isA<Unavailable>());
    expect(await run('apierr'), isA<Failed>());
    expect(await run('crash'), isA<Uncertain>());
  });

  test('마감이 지나면 프로세스 트리를 끝내고 확인 필요로 둔다', () async {
    await turnOn();
    mode('hang');
    final r = await adapter().perform(cliTask(const Duration(seconds: 1)));
    expect(r, isA<Uncertain>());
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final child = File('${bin.path}/child_pid').readAsStringSync().trim();
    expect(Process.runSync('kill', ['-0', child]).exitCode, isNot(0)); // 자식까지 종료
    expect(paths.scratch.listSync(), isEmpty);
  });

  test('필요한 옵션이 없는 버전이면 켜도 쓰지 않는다', () async {
    mode('nosafe');
    await setup.enable(acceptedNotice: true, creditsOff: true);
    expect(setup.toolBlocker, contains('--safe-mode'));
    final r = await setup.selfTest();
    expect(r['ok'], isFalse);
    expect(calls(), 0);
    expect(setup.ready, isFalse);
  });

  test('도구 차단이 안 되는 CLI면 연결 점검에서 걸러 회의에 쓰지 않는다', () async {
    await setup.enable(acceptedNotice: true, creditsOff: true);
    mode('leak');
    final r = await setup.selfTest();
    expect(r['ok'], isFalse);
    final last = (r['steps'] as List).last as Map;
    expect(last['name'], '외부 파일 접근 차단');
    expect(last['ok'], isFalse);
    expect(setup.verified, isFalse);
    expect(paths.scratch.listSync(), isEmpty);
  });

  test('끄면 점검 기록까지 지우고 다시 켜면 점검부터 다시 한다', () async {
    await turnOn();
    setup.disable();
    expect(setup.enabled, isFalse);
    await setup.enable(acceptedNotice: true, creditsOff: true);
    expect(setup.verified, isFalse);
  });
}
