// Gemini 구독(agy) 어댑터 시험. 실제 agy 대신 가짜 실행 파일(셸 스크립트)을 쓴다. 리눅스 CI에서만 실행.
@TestOn('linux || mac-os')
library;

import 'dart:convert';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

TurnTask agyTask(Duration budget, {String agenda = '회의실 대관안 비교', String? model}) {
  final meeting = Meeting(id: 'a', agenda: agenda, order: ['agy:1']);
  final member = Member(id: 'agy:1', name: 'Gemini', model: model);
  final turn = Turn(id: 7, meetingId: 'a', round: 1, memberId: member.id, kind: TurnKind.speech, attemptId: 'x');
  return TurnTask.snapshot(meeting: meeting, turn: turn, member: member, members: {member.id: member}, deadline: DateTime.now().add(budget));
}


void main() {
  late Directory root;
  late Directory bin;
  late Directory home;
  late KimPaths paths;
  late AgySetup setup;
  final logs = <String>[];

  void mode(String m) => File('${bin.path}/mode').writeAsStringSync(m);

  setUp(() {
    logs.clear();
    AgySetup.clearHelpCache();
    root = Directory.systemTemp.createTempSync('kim agy ');
    bin = Directory('${root.path}/가 나 bin')..createSync();
    home = Directory('${root.path}/home')..createSync();
    paths = KimPaths(Directory('${root.path}/김팀장 데이터 폴더'))..ensure();
    final script = File('${bin.path}/agy')..writeAsStringSync(File('test/fixtures/fake_agy.sh').readAsStringSync());
    Process.runSync('chmod', ['+x', script.path]);
    setup = AgySetup(paths, env: {'KIMTEAM_AGY': script.path, 'HOME': home.path, 'PATH': '/usr/bin:/bin'});
    setup.confirm(true);
    mode('ok');
  });
  tearDown(() => root.deleteSync(recursive: true));

  AgyAdapter adapter() => AgyAdapter(setup: setup, log: logs.add);

  test('정상: 인자 배열로 한글·공백 경로를 그대로 넘기고, 격리 폴더에서 실행한 뒤 지운다', () async {
    final r = await adapter().perform(agyTask(const Duration(seconds: 10), agenda: '한글 안건 "따옴표" & 특수문자 \$HOME'));
    expect(r, isA<Spoke>());
    expect((r as Spoke).text, 'Gemini 구독 답변입니다');
    final prompt = File('${bin.path}/last_prompt').readAsStringSync();
    expect(prompt, contains('한글 안건 "따옴표" & 특수문자 \$HOME')); // 셸 해석 없이 그대로
    final args = File('${bin.path}/last_args').readAsStringSync();
    expect(args, contains('--output-format\njson'));
    expect(args, contains('--sandbox'));
    expect(args, isNot(contains('--dangerously-skip-permissions')));
    final cwd = File('${bin.path}/last_cwd').readAsStringSync().trim();
    expect(cwd, startsWith(paths.scratch.path));
    expect(Directory(cwd).existsSync(), isFalse); // 끝나면 지움
    expect(paths.scratch.listSync(), isEmpty);
  });

  test('한도 오류는 LimitHit, 로그인 필요는 재연결 필요, 진단 로그에 종료 코드와 stderr를 남긴다', () async {
    mode('limit');
    final r = await adapter().perform(agyTask(const Duration(seconds: 10)));
    expect(r, isA<LimitHit>());
    expect(logs.single, contains('종료 코드 1'));
    expect(logs.single, contains('quota exhausted'));
    mode('auth');
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>());
  });

  test('빈 출력은 저장하지 않고, 결과 없이 비정상 종료하면 확인 필요로 둔다', () async {
    mode('empty');
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Failed>());
    mode('crash');
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Uncertain>());
    expect(paths.scratch.listSync(), isEmpty);
  });

  test('마감이 지나면 자식 프로세스까지 종료하고 확인 필요로 두며 격리 폴더를 지운다', () async {
    mode('hang');
    final sw = Stopwatch()..start();
    final r = await adapter().perform(agyTask(const Duration(milliseconds: 800)));
    expect(r, isA<Uncertain>());
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    final child = int.parse(File('${bin.path}/child_pid').readAsStringSync().trim());
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(Directory('/proc/$child').existsSync() && File('/proc/$child/stat').readAsStringSync().split(' ')[2] != 'Z', isFalse,
        reason: '자식 프로세스가 남아 구독 한도를 쓰면 안 된다');
    expect(paths.scratch.listSync(), isEmpty);
  });

  test('agy 설정에서 크레딧 사용이 켜져 있거나 사용자 확인이 없으면 실행하지 않는다', () async {
    Directory('${home.path}/.gemini/antigravity-cli').createSync(recursive: true);
    File('${home.path}/.gemini/antigravity-cli/settings.json').writeAsStringSync('{"useG1Credits": true}');
    expect(setup.ready, isFalse);
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);

    File('${home.path}/.gemini/antigravity-cli/settings.json').writeAsStringSync('{"useG1Credits": false}');
    expect(setup.ready, isTrue);
    setup.confirm(false);
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
  });

  test('마감이 이미 지났으면 실행 0건', () async {
    final t = agyTask(const Duration(milliseconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(await adapter().perform(t), isA<Failed>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
  });

  test('이번 실행에만 모든 도구를 금지하고 크레딧을 끄는 설정을 넘기며, 종량제 API 키 변수는 넘기지 않는다', () async {
    final r = await AgyAdapter(setup: setup).perform(agyTask(const Duration(seconds: 10)));
    expect(r, isA<Spoke>());
    final args = File('${bin.path}/last_args').readAsStringSync().split('\n');
    final i = args.indexOf('--settings');
    expect(i, greaterThan(0));
    final settings = jsonDecode(args[i + 1]) as Map;
    expect(settings['useG1Credits'], isFalse);
    expect((settings['permissions'] as Map)['deny'], containsAll(['read_file(*)', 'write_file(*)', 'command(*)', 'read_url(*)']));
    expect(args, contains('--disable-slash-commands'));
    expect(args, isNot(contains('--mode'))); // agy 1.5.26에는 default 모드가 없다 (auto로 떨어짐)
    final env = File('${bin.path}/last_env').readAsStringSync();
    for (final k in AgyAdapter.scrubbedEnv) {
      expect(env, isNot(contains('$k=')));
    }
  });

  test('명령줄 한도를 넘는 회의록은 실행하지 않는다', () async {
    final long = '긴 안건 ' * 6000; // 약 30,000자 초과
    expect(await adapter().perform(agyTask(const Duration(seconds: 10), agenda: long)), isA<Failed>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
  });

  test('구독 로그인이 아닌 방식, 넓은 허용 규칙, always-proceed면 실행하지 않는다', () async {
    final dir = Directory('${home.path}/.gemini/antigravity-cli')..createSync(recursive: true);
    final f = File('${dir.path}/settings.json');
    for (final bad in [
      '{"modelProvider": "gemini"}',
      '{"permissions": {"allow": ["read_file(*)"]}}',
      '{"toolPermission": "always-proceed"}',
    ]) {
      f.writeAsStringSync(bad);
      setup.confirm(true);
      expect(setup.ready, isFalse, reason: bad);
      expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>(), reason: bad);
    }
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
  });

  test('연결 점검: agy --help에 --settings가 없으면 모델 호출 없이 Gemini(구독) 팀원을 끈다 (M3)', () async {
    expect(setup.settingsSupported, isTrue);
    expect(File('${bin.path}/last_args').existsSync(), isFalse); // --help는 모델 호출이 아님
    AgySetup.clearHelpCache();
    mode('nosettings');
    expect(setup.settingsSupported, isFalse);
    expect(setup.ready, isFalse);
    expect(setup.blocker, contains('--settings'));
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
  });

  test('모델 목록: agy models에서 Gemini 모델만 읽고(모델 호출 없음), 고른 모델은 --model로 넘긴다 (build-36)', () async {
    expect(setup.listModels().map((m) => m.id), ['gemini-4-neon-high', 'gemini-4-neon-low']);
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
    final r = await adapter().perform(agyTask(const Duration(seconds: 10), model: 'gemini-4-neon-low'));
    expect(r, isA<Spoke>());
    expect((r as Spoke).model, 'gemini-4-neon-low');
    final args = File('${bin.path}/last_args').readAsLinesSync();
    expect(args[args.indexOf('--model') + 1], 'gemini-4-neon-low');
  });

  test('목록에 없는 모델을 고르면 다른 모델로 바꾸지 않고 실행 0건으로 멈춘다', () async {
    final r = await adapter().perform(agyTask(const Duration(seconds: 10), model: 'gemini-9-ultra'));
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('자동 전환하지 않아요'));
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
  });

  test('목록 파싱: 앞쪽 제어 문자·다른 회사 모델·오케스트레이터를 걸러낸다', () {
    final l = AgySetup.parseModels('\x1B[Kgemini-4-neon-high          Gemini 4 Neon (High)\r\nclaude-opus-5-5-low   Claude Opus 5.5 (Low)\ngemini-pro-orchestrator   Orchestrator (Carbon)\n');
    expect(l.map((m) => m.id), ['gemini-4-neon-high']);
    expect(l.first.label, 'Gemini 4 Neon (High)');
  });

  test('목록 파싱: 실제 agy 출력(탭 구분, 윈도우 줄바꿈)을 읽는다 (build-40)', () {
    const real = 'gemini-4-neon-high\tGemini Neon (High)\r\n'
        'gemini-4-neon-xhigh\tGemini Neon (XHigh)\r\n'
        'gemini-4-neon-medium\tGemini Neon (Medium)\r\n'
        'gemini-4-neon-low\tGemini Neon (Low)\r\n'
        'gemini-4-carbon-medium\tGemini Carbon (Medium)\r\n'
        'gemini-helium-high\tGemini Helium (High)\r\n'
        'gemini-4-hydrogen-low\tGemini Hydrogen (Low)\r\n'
        'gemini-pro-orchestrator-neon\tOrchestrator (Neon)\r\n'
        'gemini-pro-orchestrator\tOrchestrator (Carbon)\r\n'
        'claude-opus-5-5-low\tClaude Opus 5.5 (Low)\r\n'
        'claude-sonnet-5-5-high\tClaude Sonnet 5.5 (High)\r\n';
    final l = AgySetup.parseModels(real);
    expect(l.map((m) => m.id), [
      'gemini-4-neon-high', 'gemini-4-neon-xhigh', 'gemini-4-neon-medium', 'gemini-4-neon-low',
      'gemini-4-carbon-medium', 'gemini-helium-high', 'gemini-4-hydrogen-low',
    ]);
    expect(l[3].label, 'Gemini Neon (Low)');
    // 간격 없이 붙어 나와도 대문자로 시작하는 설명에서 나눈다
    expect(AgySetup.parseModels('gemini-4-neon-lowGemini Neon (Low)').single.id, 'gemini-4-neon-low');
    // 설명 없이 이름만 있어도 읽는다
    expect(AgySetup.parseModels('gemini-4-neon-low\n').single.label, 'gemini-4-neon-low');
    // 안내 문구는 모델로 읽지 않는다
    expect(AgySetup.parseModels('Fetching available models...\n'), isEmpty);
  });

  test('계정이 바뀌면 기존 Never 확인을 다시 받는다', () async {
    Directory('${home.path}/.gemini').createSync(recursive: true);
    final accounts = File('${home.path}/.gemini/google_accounts.json')..writeAsStringSync('{"active": "a@example.com"}');
    setup.confirm(true);
    expect(setup.ready, isTrue);
    expect(setup.activeAccount, 'a@example.com');
    accounts.writeAsStringSync('{"active": "b@example.com"}');
    expect(setup.ready, isFalse);
    expect(setup.blocker, contains('다시 확인'));
  });

  test('실행 옵션 오류는 결과 모름이 아니라 설정 문제로 멈추고, 크레딧 설정은 agy가 아는 키만 쓴다', () async {
    mode('badopt');
    final r = await adapter().perform(agyTask(const Duration(seconds: 10)));
    expect(r, isA<Unavailable>());
    expect((r as Unavailable).reason, contains('실행 옵션'));
    expect(AgyAdapter.sessionSettings.containsKey('useAiCredits'), isFalse);
    expect(AgyAdapter.sessionSettings['useG1Credits'], isFalse);
  });

  test('Google Cloud 인증(AGY_ADC_AUTH)이 켜져 있거나 설정 파일이 깨져 있으면 모델 호출 0건', () async {
    final adc = AgySetup(paths, env: {...setup.env, 'AGY_ADC_AUTH': 'true'});
    adc.confirm(true);
    expect(adc.ready, isFalse);
    expect(adc.blocker, contains('AGY_ADC_AUTH'));
    expect(await AgyAdapter(setup: adc).perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);

    Directory('${home.path}/.gemini/antigravity-cli').createSync(recursive: true);
    File('${home.path}/.gemini/antigravity-cli/settings.json').writeAsStringSync('{ 깨진 json');
    setup.confirm(true);
    expect(setup.ready, isFalse);
    expect(setup.blocker, contains('읽을 수 없'));
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
    expect(AgyAdapter.scrubbedEnv, contains('AGY_ADC_AUTH'));
  });

  test('계정 파일이 없으면 개인 계정·플랜 확인이 사용자 확인 기준임을 표시한다', () {
    expect(setup.activeAccount, isNull);
    expect(setup.accountBasis, contains('사용자 확인 기준'));
  });

  test('사용자 취소: 실행 중인 agy와 자식 프로세스를 끝내고, 저장 0·재호출 0', () async {
    mode('hang');
    final task = agyTask(const Duration(seconds: 30));
    final run = adapter().perform(task);
    // 자식 프로세스가 실제로 뜰 때까지 기다린 뒤 취소
    final childFile = File('${bin.path}/child_pid');
    for (var i = 0; i < 50 && !childFile.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(childFile.existsSync(), isTrue);
    task.cancel();
    final r = await run;
    expect(r, isA<Uncertain>());
    final child = int.parse(childFile.readAsStringSync().trim());
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(Directory('/proc/$child').existsSync() && File('/proc/$child/stat').readAsStringSync().split(' ')[2] != 'Z', isFalse);
    expect(paths.scratch.listSync(), isEmpty);
    expect(File('${bin.path}/last_args').readAsStringSync().isNotEmpty, isTrue); // 실행은 1회뿐
  });
}
