// build-43 안전장치 11개 시험 (김팀장 개발 회의 #1 결론의 합격 기준).
// 정지 6: ① ANTHROPIC_BASE_URL ② ANTHROPIC_AUTH_TOKEN ③ 설정 파일 env ④ 버전 변경 ⑤ 계정 변경 ⑥ 로그인 만료
// 정상 5: ⑦ 정상 구독 로그인 ⑧ 무관한 관리 설정 ⑨ 만료 뒤 재로그인 시 발언 보존 ⑩ 관리 설정 읽기 실패(정지) ⑪ 계정 식별값 조회 실패(정지)
// "정지"는 모두 모델 호출(-p 실행) 0건으로 멈추는지, 버전·계정은 재점검 통과 뒤 정상 재개까지 본다.
@TestOn('linux || mac-os')
library;

import 'dart:convert';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'support.dart';

TurnTask cliTask() {
  final meeting = Meeting(id: 'c', agenda: '점심 메뉴 하나', order: ['claude-cli:1']);
  final member = Member(id: 'claude-cli:1', name: 'Claude');
  final turn = Turn(id: 9, meetingId: 'c', round: 1, memberId: member.id, kind: TurnKind.speech, attemptId: 'x');
  return TurnTask.snapshot(
      meeting: meeting, turn: turn, member: member, members: {member.id: member}, deadline: DateTime.now().add(const Duration(seconds: 20)));
}

void main() {
  late Directory root;
  late Directory bin;
  late Directory home;
  late KimPaths paths;
  late String script;
  late String managed;

  File f(String name) => File('${bin.path}/$name');
  int calls() => f('calls').existsSync() ? f('calls').readAsLinesSync().length : 0;
  void authJson(Map<String, dynamic> j) => f('auth_json').writeAsStringSync(jsonEncode(j));

  ClaudeCliSetup make({Map<String, String> extraEnv = const {}}) => ClaudeCliSetup(paths,
      env: {'KIMTEAM_CLAUDE': script, 'HOME': home.path, 'PATH': '/usr/bin:/bin', ...extraEnv},
      managedDir: managed,
      registry: () => const []);

  Future<ClaudeCliSetup> ready({Map<String, String> extraEnv = const {}}) async {
    final s = make(extraEnv: extraEnv);
    await s.enable(acceptedNotice: true, creditsOff: true);
    final r = await s.selfTest();
    expect(r['ok'], isTrue, reason: '$r');
    return s;
  }

  Future<TurnResult> turn(ClaudeCliSetup s) => ClaudeCliAdapter(setup: s).perform(cliTask());

  setUp(() {
    ClaudeCliSetup.clearCache();
    root = Directory.systemTemp.createTempSync('kim b43 ');
    bin = Directory('${root.path}/bin')..createSync();
    home = Directory('${root.path}/home')..createSync();
    managed = '${root.path}/managed';
    paths = KimPaths(Directory('${root.path}/data'))..ensure();
    script = (File('${bin.path}/claude')..writeAsStringSync(File('test/fixtures/fake_claude.sh').readAsStringSync())).path;
    Process.runSync('chmod', ['+x', script]);
    f('mode').writeAsStringSync('ok');
    f('auth').writeAsStringSync('claude.ai');
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('① ANTHROPIC_BASE_URL이 있으면 모델 호출 0건으로 정지하고, 이름만 보여 주고 값은 어디에도 남기지 않는다', () async {
    await ready();
    final before = calls();
    final s = make(extraEnv: {'ANTHROPIC_BASE_URL': 'https://gateway.example/secret-value'});
    final r = await turn(s);
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('ANTHROPIC_BASE_URL'));
    expect(r.reason, isNot(contains('secret-value')));
    expect(calls(), before);
    final st = jsonEncode(await s.status());
    expect(st, contains('ANTHROPIC_BASE_URL'));
    expect(st, isNot(contains('secret-value')));
    // 김팀장은 지우지 않는다: 같은 설정 그대로 두면 계속 정지
    expect(s.env['ANTHROPIC_BASE_URL'], isNotNull);
  });

  test('② ANTHROPIC_AUTH_TOKEN, 그리고 모르는 ANTHROPIC_·CLAUDE_CODE_ 변수도 정지한다', () async {
    await ready();
    final before = calls();
    for (final name in ['ANTHROPIC_AUTH_TOKEN', 'anthropic_auth_token', 'ANTHROPIC_NEW_ROUTE', 'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_SIMPLE']) {
      final r = await turn(make(extraEnv: {name: 'x'}));
      expect(r, isA<Unavailable>(), reason: name);
      expect((r as Unavailable).reason, contains(name.toUpperCase()));
    }
    expect(calls(), before);
  });

  test('③ 사용자 설정·관리 설정의 env·apiKeyHelper도 정지한다 (값은 남기지 않음)', () async {
    final s = await ready();
    final before = calls();
    final cfg = Directory('${home.path}/.claude')..createSync();
    File('${cfg.path}/settings.json').writeAsStringSync(jsonEncode({
      'env': {'ANTHROPIC_BASE_URL': 'https://hidden.example'}
    }));
    var r = await turn(s);
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('settings.json: env.ANTHROPIC_BASE_URL'));
    expect(r.reason, isNot(contains('hidden.example')));
    File('${cfg.path}/settings.json').deleteSync();
    Directory(managed).createSync();
    File('$managed/managed-settings.json').writeAsStringSync(jsonEncode({'apiKeyHelper': 'secret-helper.sh'}));
    r = await turn(s);
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('관리 설정 managed-settings.json: apiKeyHelper'));
    expect(r.reason, isNot(contains('secret-helper')));
    expect(calls(), before);
  });

  test('④ 버전이 바뀌면 재점검 통과 전까지 정지하고, 통과하면 정상 재개한다', () async {
    final s = await ready();
    final before = calls();
    f('version').writeAsStringSync('2.1.360 (Claude Code)');
    final r = await turn(s);
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('2.1.360'));
    expect(calls(), before);
    expect((await s.selfTest())['ok'], isTrue);
    expect(await turn(s), isA<Spoke>());
  });

  test('⑤ 계정이 바뀌면 Usage credits 재확인과 재점검 전까지 정지하고, 둘 다 하면 정상 재개한다', () async {
    final s = await ready();
    final before = calls();
    authJson({'loggedIn': true, 'authMethod': 'claude.ai', 'email': 'other@example.com', 'orgId': 'org-2'});
    final r = await turn(s);
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('계정이 바뀌었어요'));
    expect(calls(), before);
    final st = await s.status();
    expect((st['auth'] as Map)['accountChanged'], isTrue);
    expect(jsonEncode(st), isNot(contains('other@example.com'))); // 원문은 화면에도 없음
    // 점검만 다시 해서는 안 된다 (Usage credits 확인이 다른 계정 것이므로)
    expect((await s.selfTest())['ok'], isFalse);
    expect(calls(), before);
    await s.enable(acceptedNotice: true, creditsOff: true);
    expect((await s.selfTest())['ok'], isTrue);
    expect(await turn(s), isA<Spoke>());
    // 금고에는 해시만 저장
    expect(Vault(paths).read('claude_cli_optin'), isNot(contains('other@example.com')));
  });

  test('⑥ 로그인이 만료됐으면 정지하고, 만료 15분 전이라도 재확인에서 살아 있으면 계속한다', () async {
    final s = await ready();
    final before = calls();
    authJson({
      'loggedIn': true,
      'authMethod': 'claude.ai',
      'email': 'jeff@example.com',
      'orgId': 'org-1',
      'loginExpiresAt': DateTime.now().subtract(const Duration(minutes: 1)).toUtc().toIso8601String(),
    });
    final r = await turn(s);
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('만료'));
    expect(calls(), before);
    authJson({
      'loggedIn': true,
      'authMethod': 'claude.ai',
      'email': 'jeff@example.com',
      'orgId': 'org-1',
      'loginExpiresAt': DateTime.now().add(const Duration(minutes: 5)).toUtc().toIso8601String(),
    });
    expect(await turn(s), isA<Spoke>()); // 임박했지만 재확인에서 유효 → 막지 않음
  });

  test('⑦ 정상 구독 로그인은 막히지 않고, 환경 변수는 지우지 않고 그대로 넘긴다', () async {
    final s = await ready(extraEnv: {'HTTPS_PROXY': 'http://proxy.corp:8080', 'ANTHROPIC_MODEL': 'sonnet'});
    expect(await turn(s), isA<Spoke>());
    final childEnv = f('last_env').readAsStringSync();
    expect(childEnv, contains('HTTPS_PROXY=http://proxy.corp:8080'));
    expect(childEnv, contains('ANTHROPIC_MODEL=sonnet'));
    final st = await s.status();
    expect(st['ready'], isTrue);
    expect(st['guardStop'], isEmpty);
  });

  test('⑧ 인증·과금과 무관한 관리 설정이 있으면 안내만 하고 정상 동작한다', () async {
    Directory(managed).createSync();
    File('$managed/managed-settings.json').writeAsStringSync(jsonEncode({'cleanupPeriodDays': 7, 'forceLoginMethod': 'claudeai'}));
    final s = await ready();
    expect(await turn(s), isA<Spoke>());
    final st = await s.status();
    expect(st['guardStop'], isEmpty);
    expect((st['guardNotice'] as List).single, contains('조직 관리 설정'));
  });

  test('⑨ 회의 중 로그인이 만료되면 회의를 멈추되 발언은 보존하고, 다시 로그인하면 이어 간다', () async {
    final s = await ready();
    final gpt = FakeAdapter('GPT');
    final server = EngineServer(
      store: SqliteStore.memory(),
      adapterFor: (kind, id) => switch (kind) { 'gpt' => gpt, 'claude-cli' => ClaudeCliAdapter(setup: s), _ => null },
    );
    await server.start();
    final client = EngineClient(port: server.port, token: server.token, clientId: 'kim-app');
    try {
      authJson({
        'loggedIn': true,
        'authMethod': 'claude.ai',
        'email': 'jeff@example.com',
        'orgId': 'org-1',
        'loginExpiresAt': DateTime.now().subtract(const Duration(minutes: 1)).toUtc().toIso8601String(),
      });
      final created = await client.post('/meetings', {
        'agenda': '점심',
        'rounds': 1,
        'members': [
          {'kind': 'gpt', 'name': 'GPT'},
          {'kind': 'claude-cli', 'name': 'Claude'},
        ],
      });
      final id = created['id'] as String;
      Future<Map<String, dynamic>> until(bool Function(Map<String, dynamic>) ok) async {
        final end = DateTime.now().add(const Duration(seconds: 15));
        while (true) {
          final v = Map<String, dynamic>.from(await client.get('/meetings/$id'));
          if (ok(v)) return v;
          if (DateTime.now().isAfter(end)) fail('상태가 오지 않음: ${v['status']}');
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      var v = await until((v) => v['status'] == 'needsAttention');
      expect([for (final e in v['entries']) if (e['kind'] == 'speech') e['text']], ['GPT 1라운드 의견']); // 발언 보존
      f('auth_json').deleteSync(); // 다시 로그인
      await client.post('/meetings/$id/resume');
      v = await until((v) => v['status'] == 'done');
      final speeches = [for (final e in v['entries']) if (e['kind'] == 'speech') e['text']];
      expect(speeches, ['GPT 1라운드 의견', 'Claude 자동 답변입니다']);
    } finally {
      client.close();
      await server.close();
    }
  });

  test('⑩ 관리 설정을 읽지 못하면 확인 불가로 정지한다 (파일·레지스트리)', () async {
    final s = await ready();
    final before = calls();
    Directory(managed).createSync();
    File('$managed/managed-settings.json').writeAsStringSync('{ 깨진 JSON');
    var r = await turn(s);
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('확인 불가'));
    File('$managed/managed-settings.json').deleteSync();
    final reg = ClaudeCliSetup(paths,
        env: s.env, managedDir: managed, registry: () => const [(found: false, failed: true, values: <String>[])]);
    r = await turn(reg);
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('레지스트리'));
    final regRisky = ClaudeCliSetup(paths, env: s.env, managedDir: managed, registry: () => [
          (found: true, failed: false, values: [jsonEncode({'env': {'ANTHROPIC_BASE_URL': 'x'}})])
        ]);
    expect(await turn(regRisky), isA<Unavailable>());
    expect(calls(), before);
  });

  test('⑪ 계정 식별값을 얻지 못하면 계정 변경과 같이 정지하고, 켜기(Usage credits 확인 저장)도 하지 않는다', () async {
    final s = await ready();
    final before = calls();
    authJson({'loggedIn': true, 'authMethod': 'claude.ai'}); // 식별값 없음
    final r = await turn(s);
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('식별값'));
    expect(calls(), before);
    final saved = Vault(paths).read('claude_cli_optin');
    await expectLater(s.enable(acceptedNotice: true, creditsOff: true), throwsStateError);
    expect(Vault(paths).read('claude_cli_optin'), saved); // 새로 저장하지 않음
    expect(((await s.status())['auth'] as Map)['accountChanged'], isTrue);
  });
}
