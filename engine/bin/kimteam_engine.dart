// 김팀장 엔진 실행 파일 (kimteam-engine.exe)
//
// 같은 프로그램을 두 이름으로 배포한다.
//   kimteam-engine.exe   창 없이 도는 엔진 (윈도우 GUI 서브시스템으로 표시만 바꿈)
//   kimteam.exe          명령창용: set-gemini-key, connect-gpt, status, meeting, watch
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';

const version = '0.3.0';
// 릴리스 빌드 번호 (CI가 --define=KIM_BUILD=N 으로 넣음)
const build = String.fromEnvironment('KIM_BUILD', defaultValue: 'dev');

Future<void> main(List<String> args) async {
  final paths = KimPaths.standard()..ensure();
  final cmd = args.isEmpty ? 'serve' : args.first;
  switch (cmd) {
    case 'serve':
      await serve(paths);
    case 'set-gemini-key':
      await setGeminiKey(paths);
    case 'connect-gpt':
      await connectGpt(paths);
    case 'connect-agy':
      await connectAgy(paths);
    case 'use-gemini':
      final r = args.length > 1 ? args[1] : '';
      if (r != 'agy' && r != 'key') {
        stdout.writeln('사용법: kimteam.exe use-gemini agy  (구독)  또는  kimteam.exe use-gemini key  (무료 키)');
        exitCode = 2;
      } else {
        setGeminiRoute(Vault(paths), r);
        stdout.writeln(r == 'agy' ? 'Gemini 경로: 구독(agy). 준비 상태는 kimteam.exe status 로 확인하세요.' : 'Gemini 경로: 무료 키. 무료 키로 보낸 회의 내용은 구글의 모델 개선에 쓰일 수 있어요.');
      }
    case 'disconnect-gpt':
      final auth = GptAuth(vault: Vault(paths));
      final previous = auth.session;
      auth.forget(); // 먼저 로컬에서 새 생성 요청을 막는다
      final revoked = await auth.revoke(previous); // 그다음 이전 세션을 원격 폐기
      stdout.writeln('이 PC의 ChatGPT 로그인 정보와 앱 한도 확인을 지웠어요. 진행 중인 GPT 요청도 곧 멈춰요.');
      stdout.writeln(revoked ? 'ChatGPT 쪽 로그인 세션도 폐기했어요.' : 'ChatGPT 쪽 세션 폐기는 확인되지 않았어요. 필요하면 ChatGPT 설정 > 보안 > 로그인 연결에서 해제하세요.');
      stdout.writeln('같은 계정으로 다시 연결하면 기존 등록을 그대로 써서 앱 한도 목록에 새 항목이 생기지 않아요.');
    case 'meeting':
      await startMeeting(paths, args.skip(1).toList());
    case 'status':
      await status(paths);
    case 'list':
      await listMeetings(paths);
    case 'watch':
      await watch(paths, args.length > 1 ? args[1] : 'latest');
    case 'self-test':
      // DPAPI 암호화 왕복 확인 (CI용, 실제 키는 건드리지 않음)
      final v = Vault(paths)..write('selftest', '김팀장-확인');
      final ok = v.read('selftest') == '김팀장-확인';
      v.delete('selftest');
      stdout.writeln(ok ? 'SELFTEST OK' : 'SELFTEST FAIL');
      if (!ok) exitCode = 1;
    case 'self-test-agy':
      // CI 전용: 가짜 agy.exe로 마감 시 부모·자식 프로세스 종료, 임시 폴더 삭제, 재호출 0건 확인
      await selfTestAgy(paths, args.length > 1 ? args[1] : '');
    default:
      stdout.writeln('사용법: kimteam.exe [set-gemini-key | connect-gpt | disconnect-gpt | connect-agy | use-gemini agy|key | status | meeting "안건" [라운드] | list | watch [회의ID]]');
      exitCode = 2;
  }
}

void _log(KimPaths p, String line) {
  try {
    p.log.writeAsStringSync('${DateTime.now().toIso8601String()} $line\n', mode: FileMode.append);
  } catch (_) {}
}

Future<void> serve(KimPaths paths) async {
  // 단일 실행 잠금: 운영체제 파일 잠금이라 엔진이 비정상 종료돼도 자동으로 풀린다
  final lock = paths.lockFile.openSync(mode: FileMode.write);
  try {
    lock.lockSync(FileLock.exclusive);
  } on FileSystemException {
    _log(paths, '다른 엔진이 이미 실행 중이라 종료');
    lock.closeSync();
    return;
  }

  // 새 빌드가 처음 켜질 때 회의 DB를 열기 전에 백업한다 (로그인 정보는 복사하지 않음)
  final backup = backupDatabase(paths, build);
  if (backup != null) _log(paths, '회의 DB 백업: $backup');
  final store = SqliteStore.open(paths.database);
  final vault = Vault(paths);
  final geminiByMember = <String, Adapter>{};
  final gptAuth = GptAuth(vault: vault);
  Adapter? gpt;
  final agySetup = AgySetup(paths);
  Adapter? agy;
  final cliSetup = ClaudeCliSetup(paths);
  Adapter? cli;

  Adapter? adapterFor(String kind, String memberId) {
    // CI 점검 전용: 실제 공급자 없이 성공 경로를 확인한다
    if (kind == 'gemini' && Platform.environment['KIMTEAM_FAKE_GEMINI'] == '1') return _FakeGemini();
    if (kind == 'gpt') {
      // 로그인·구독 사용 동의·앱 한도 확인이 모두 끝난 경우에만 (하나라도 빠지면 생성 요청 0건)
      if (!gptAuth.ready) return null;
      return gpt ??= _Delayed(GptAdapter(auth: gptAuth), paths);
    }
    if (kind == 'agy') {
      // 사용자가 구독 경로를 골랐고, 설치·크레딧 끔 확인이 끝났고, 설정상 문제가 없을 때만
      if (geminiRoute(vault) != 'agy' || !agySetup.ready) return null;
      return agy ??= _Delayed(AgyAdapter(setup: agySetup, log: (l) => _log(paths, l)), paths);
    }
    if (kind == 'claude-cli') {
      // 선택형: 사용자가 켜고(고지·Usage credits 꺼짐 확인) 연결 점검을 통과한 경우에만. 로그인은 차례마다 확인
      if (!cliSetup.ready) return null;
      return cli ??= _Delayed(ClaudeCliAdapter(setup: cliSetup, log: (l) => _log(paths, l)), paths);
    }
    if (kind == 'gemini') {
      // 사용자가 무료 키 경로를 직접 골랐고, 무료 등급·결제 미연결을 확인한 키만 쓴다
      if (geminiRoute(vault) != 'key' || !geminiKeyUsable(vault)) return null;
      return geminiByMember.putIfAbsent(memberId, () => _Delayed(GeminiAdapter(key: () => vault.read('gemini_key')!), paths));
    }
    return null;
  }

  late EngineServer server;
  var stopping = false;
  Future<void> shutdown() async {
    if (stopping) return;
    stopping = true;
    try {
      final info = paths.engineInfo;
      if (info.existsSync() && (jsonDecode(info.readAsStringSync())['pid'] == pid)) info.deleteSync();
    } catch (_) {}
    await server.close();
    store.close();
    try {
      lock.unlockSync();
      lock.closeSync();
    } catch (_) {}
    _log(paths, '엔진 종료');
    exit(0);
  }

  server = EngineServer(
    store: store,
    adapterFor: adapterFor,
    log: (l) => _log(paths, l),
    onIdleExit: shutdown,
    build: build,
    claudeCli: (action, body) async {
      switch (action) {
        case 'enable':
          try {
            await cliSetup.enable(acceptedNotice: body['acceptedNotice'] == true, creditsOff: body['creditsOff'] == true);
          } on StateError catch (e) {
            return {...await cliSetup.status(), 'error': e.message};
          }
          _log(paths, 'Claude Code 자동 참여 켬 (고지·Usage credits 꺼짐 확인, 계정은 해시로만 저장)');
        case 'login':
          final why = await cliSetup.openLogin(onClosed: () => _log(paths, 'Claude Code 로그인 창 닫힘 → 상태 다시 확인'));
          if (why != null) return {...await cliSetup.status(checkAuth: false), 'error': why};
          return cliSetup.status(checkAuth: false);
        case 'disable':
          cliSetup.disable();
          _log(paths, 'Claude Code 자동 참여 끔');
        case 'selftest':
          final r = await cliSetup.selfTest();
          _log(paths, 'Claude Code 연결 점검: ${r['ok'] == true ? '통과' : '실패'}');
          return {...r, 'status': await cliSetup.status(checkAuth: false)};
      }
      return cliSetup.status();
    },
    models: () async {
      final out = <String, dynamic>{};
      if (gptAuth.ready) {
        try {
          out['gpt'] = {'models': await GptAdapter(auth: gptAuth).availableModels()};
        } catch (e) {
          out['gpt'] = {'models': null, 'why': '모델 목록을 확인하지 못했어요 (구독 기본값 사용): $e'};
        }
      }
      // agy: 설치된 agy의 `models` 목록 중 Gemini 모델만 (모델 호출 없음)
      if (agySetup.ready) {
        final l = agySetup.listModels();
        out['agy'] = l.isEmpty
            ? {'models': null, 'why': '${agySetup.modelsWhy ?? 'agy 모델 목록을 읽지 못했어요'} — 구독 기본값을 써요'}
            : {
                'models': [for (final m in l) m.id],
                'labels': {for (final m in l) m.id: m.label},
              };
      }
      out['host'] = {'models': null, 'why': 'Claude 모델은 Claude 데스크톱에서 골라요'};
      out['claude-cli'] = {'models': null, 'why': 'Claude(자동) 모델은 Claude Code 설정(/model)을 따라요'};
      return out;
    },
    whyNotReady: (kind) {
      final route = geminiRoute(vault);
      switch (kind) {
        case 'gpt':
          return gptAuth.blocker;
        case 'agy':
          if (route == 'key') return 'Gemini는 무료 키 경로로 선택돼 있어요 (구독으로 바꾸려면 kimteam.exe use-gemini agy)';
          if (route == null) return 'Gemini 경로를 아직 고르지 않았어요 (kimteam.exe connect-agy 또는 set-gemini-key)';
          return agySetup.blocker;
        case 'claude-cli':
          return cliSetup.blocker;
        case 'gemini':
          if (route == 'agy') return 'Gemini는 구독(agy) 경로로 선택돼 있어요. 구독이 준비되지 않아도 무료 키로 자동 전환하지 않아요';
          if (route == null) return 'Gemini 경로를 아직 고르지 않았어요 (kimteam.exe connect-agy 또는 set-gemini-key)';
          return geminiKeyUsable(vault) ? null : '무료 키가 없거나 무료 등급 확인이 안 됐어요 (kimteam.exe set-gemini-key)';
      }
      return null;
    },
  );
  await server.start();

  // 접속 정보는 사용자 폴더에만 쓴다 (토큰은 로그에 쓰지 않음)
  final info = paths.engineInfo;
  final tmp = File('${info.path}.tmp')
    ..writeAsStringSync(jsonEncode({'port': server.port, 'token': server.token, 'pid': pid, 'version': version, 'build': build}), flush: true);
  tmp.renameSync(info.path);
  _log(paths, '엔진 시작 v$version build-$build (포트 ${server.port}, pid $pid)');
  for (final w in devWarnings(paths)) {
    _log(paths, w);
  }

  ProcessSignal.sigint.watch().listen((_) => shutdown());
  if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen((_) => shutdown());
}

Future<void> setGeminiKey(KimPaths paths) async {
  final existing = Vault(paths).has('gemini_key');
  stdout.writeln('Gemini 무료 키를 붙여넣고 Enter를 누르세요 (화면에는 보이지 않아요).');
  if (existing) stdout.writeln('이미 등록된 키를 그대로 쓰고 무료 등급 확인만 하려면 아무것도 입력하지 말고 Enter를 누르세요.');
  stdout.writeln('키 발급: https://aistudio.google.com/apikey  ※ 결제 정보는 넣지 마세요.');
  String? key;
  try {
    stdin.echoMode = false;
    key = stdin.readLineSync()?.trim();
  } finally {
    try {
      stdin.echoMode = true;
    } catch (_) {}
  }
  stdout.writeln();
  if ((key == null || key.isEmpty) && existing) key = Vault(paths).read('gemini_key');
  if (key == null || key.isEmpty) {
    stdout.writeln('키가 비어 있어요.');
    exitCode = 1;
    return;
  }
  stdout.writeln('키를 확인하는 중…');
  String model;
  try {
    model = await GeminiAdapter(key: () => key!).pickModel();
  } catch (e) {
    stdout.writeln('키 확인 실패: $e');
    exitCode = 1;
    return;
  }
  // 키만으로는 무료 등급인지 알 수 없어서 사용자가 직접 확인해야 등록한다
  stdout.writeln();
  stdout.writeln('키는 정상이에요. 마지막으로 무료 등급인지 확인해 주세요.');
  stdout.writeln('  1) https://aistudio.google.com 에서 이 키의 프로젝트를 열고');
  stdout.writeln('  2) 요금 등급이 "Free"이고 결제 계정(Billing)이 연결되어 있지 않은지 확인하세요.');
  stdout.writeln('  결제가 연결된 키는 사용량만큼 요금이 나올 수 있어 김팀장에 등록하지 않아요.');
  stdout.write('무료 등급이고 결제가 연결되지 않은 키가 맞나요? (y/N): ');
  final yes = (stdin.readLineSync() ?? '').trim().toLowerCase();
  if (yes != 'y' && yes != 'yes' && yes != '네' && yes != 'ㅇ') {
    final same = Vault(paths).read('gemini_key') == key;
    recordGeminiFreeAnswer(Vault(paths), key, free: false);
    stdout.writeln(same
        ? '이 키의 무료 등급 확인을 취소했어요. 다시 확인할 때까지 회의에 쓰지 않아요.'
        : '새 키는 등록하지 않았어요. 기존 키 설정은 그대로예요.');
    stdout.writeln('결제가 연결되지 않은 무료 프로젝트의 키로 다시 시도해 주세요.');
    exitCode = 1;
    return;
  }
  recordGeminiFreeAnswer(Vault(paths), key, free: true);
  final route = geminiRoute(Vault(paths));
  if (route == null) {
    setGeminiRoute(Vault(paths), 'key');
    stdout.writeln('Gemini는 이제 무료 키로 회의에 참여해요.');
  } else if (route == 'agy') {
    stdout.writeln('지금 Gemini는 구독(agy)을 쓰도록 선택돼 있어요. 무료 키로 바꾸려면: kimteam.exe use-gemini key');
  }
  stdout.writeln('등록했어요. 사용할 모델: $model (무료 등급은 사용자 확인 기준)');
}

Future<void> connectGpt(KimPaths paths) async {
  final auth = GptAuth(vault: Vault(paths));
  stdout.writeln('ChatGPT 구독 연결을 시작해요. 브라우저가 열리면 로그인하고, "구독 사용"에 동의해 주세요.');
  stdout.writeln('※ ChatGPT Plus·Pro 요금제 사용량을 씁니다. 김팀장은 API 키나 추가 결제를 쓰지 않아요.');
  // 저장된 계정 등록이 있으면 고르게 한다 (같은 계정은 재사용해 앱 한도 목록에 새 항목이 생기지 않게)
  String? chosen;
  var newAccount = false;
  final saved = auth.accounts;
  if (saved.isNotEmpty) {
    stdout.writeln('이 PC에 저장된 ChatGPT 계정:');
    for (var i = 0; i < saved.length; i++) {
      stdout.writeln('  ${i + 1}) ${saved[i]['email']}');
    }
    stdout.writeln('  ${saved.length + 1}) 다른 계정 추가');
    stdout.write('번호를 입력하세요 (Enter = 1): ');
    final pick = int.tryParse((stdin.readLineSync() ?? '').trim()) ?? 1;
    if (pick >= 1 && pick <= saved.length) {
      chosen = '${saved[pick - 1]['clientId']}';
      stdout.writeln('브라우저에서 ${saved[pick - 1]['email']} 계정으로 로그인해 주세요.');
    } else {
      newAccount = true;
    }
  }
  GptSession s;
  try {
    s = await auth.signIn(
      clientId: chosen,
      newAccount: newAccount,
      openBrowser: _openBrowser,
      onRetry: () => stdout.writeln('\n로그인 확인이 한 번 더 필요해요. 브라우저가 다시 열리면 같은 계정으로 계속해 주세요.'),
    );
  } on GptAuthError catch (e) {
    stdout.writeln('연결하지 못했어요: ${e.message}');
    exitCode = 1;
    return;
  }
  stdout.writeln();
  stdout.writeln('1) 로그인 완료: ${s.email.isEmpty ? '(이메일 정보 없음)' : s.email}');
  if (!s.planUse) {
    stdout.writeln('2) 구독 사용 동의: 없음 → GPT 팀원을 쓸 수 없어요. 다시 실행해 동의해 주세요.');
    exitCode = 1;
    return;
  }
  stdout.writeln('2) 구독 사용 동의: 있음');
  stdout.writeln();
  stdout.writeln('3) 추가 결제를 막기 위해 앱 한도를 확인해 주세요.');
  if (auth.lastSignInWasNewRegistration) {
    stdout.writeln('   ※ 이번에 새로 등록했어요. 앱 한도 목록에 AI김팀장 항목이 새로 생겼을 수 있고, 새 항목은 보통 100%예요.');
    stdout.writeln('     예전에 설정했더라도 목록을 다시 열어 모든 AI김팀장 항목이 100% 미만인지 확인해 주세요.');
  }
  stdout.writeln('   https://chatgpt.com 에서 설정 > 사용량(Usage) > 앱 한도(App limits)를 열고');
  stdout.writeln('   목록의 "${GptAuth.appName}"을 100% 미만(예: 90%)으로 저장하세요.');
  stdout.writeln('   100% 미만이면 한도를 다 써도 크레딧(추가 결제)을 쓰지 않아요.');
  stdout.writeln('   같은 워크스페이스에 AI김팀장 항목이 여러 개 보이면, 어느 것이 지금 연결인지 구별하기 어려우니 모두 같은 값으로 저장하세요.');
  stdout.writeln('   ※ "한도 도달 후 다른 앱에서 크레딧 사용 허용"은 다른 앱에도 함께 적용되는 계정 전체 설정이에요. 꺼 두세요.');
  stdout.writeln('   ※ 김팀장은 ChatGPT 설정을 읽을 수 없어요. 100% 미만 유지와 크레딧 허용 해제는 계정 설정에 의존해요.');
  stdout.write('   AI김팀장에 저장한 %를 숫자로 입력하세요 (예: 90): ');
  final pct = int.tryParse((stdin.readLineSync() ?? '').replaceAll('%', '').trim()) ?? 0;
  if (!auth.confirmLimitPercent(pct)) {
    stdout.writeln('   1~99 사이로 저장한 경우에만 GPT 팀원이 요청을 보내요. 설정한 뒤 connect-gpt 를 다시 실행해 주세요.');
    exitCode = 1;
    return;
  }
  stdout.writeln('   앱 한도 $pct% 확인을 이 계정 등록에 기록했어요.');
  stdout.writeln();
  stdout.writeln('준비 완료! 회의 시작 예: kimteam.exe meeting "회의실 대관안 A와 B를 비교해 주세요"');
}

Future<void> connectAgy(KimPaths paths) async {
  final setup = AgySetup(paths);
  stdout.writeln('Gemini 구독(Antigravity CLI) 연결을 확인해요.');
  final exe = setup.executable;
  if (exe == null) {
    stdout.writeln('1) agy를 찾지 못했어요. Antigravity CLI를 설치하고, 명령창에서 agy 를 한 번 실행해 로그인한 뒤 다시 실행하세요.');
    stdout.writeln('   (윈도우는 PATH에 있는 agy.exe를 찾아요. 다른 위치면 KIMTEAM_AGY 환경변수로 지정할 수 있어요)');
    exitCode = 1;
    return;
  }
  stdout.writeln('1) agy 찾음: $exe');
  stdout.writeln('   ※ 로그인은 김팀장이 대신하지 않아요. 아직이면 명령창에서 agy 를 실행해 로그인한 뒤 닫으세요.');
  stdout.writeln('   개인 계정·플랜 확인: ${setup.accountBasis}');
  final c = setup.adcReason ?? setup.creditsOnReason ?? setup.notSubscriptionReason ?? setup.broadAccessReason;
  if (c != null) {
    stdout.writeln('2) $c');
    setup.confirm(false);
    exitCode = 1;
    return;
  }
  stdout.writeln('2) agy 설정: AI 크레딧 사용 꺼짐, 구독 로그인 방식, 넓은 자동 허용 규칙 없음');
  stdout.writeln('   ※ 회의 실행 때는 모든 도구(파일·명령·웹)를 금지하고 크레딧 사용을 끈 설정을 그 실행에만 적용해요. 종량제 API 키 변수도 넘기지 않아요.');
  stdout.writeln();
  stdout.writeln('3) 추가 결제를 막기 위해 직접 확인해 주세요.');
  stdout.writeln('   - agy 안에서 /config → Use AI Credits 가 off 인지');
  stdout.writeln('   - Antigravity 앱을 쓰신다면 설정 > Models > AI Credit Overages 가 Never 인지');
  stdout.writeln('   ※ 김팀장은 앱 설정을 읽을 수 없어요. 앱 쪽 설정은 사용자 확인에 의존해요.');
  stdout.write('   두 설정이 꺼짐(Never)으로 되어 있나요? 맞으면 never 라고 입력하세요: ');
  final ans = (stdin.readLineSync() ?? '').trim().toLowerCase();
  final ok = ans == 'never';
  setup.confirm(ok);
  if (!ok) {
    stdout.writeln('   확인 전에는 Gemini 구독 팀원을 쓰지 않아요.');
    exitCode = 1;
    return;
  }
  stdout.writeln();
  setGeminiRoute(setup.vault, 'agy');
  stdout.writeln('준비 완료! 이제 회의에서 Gemini는 구독(agy)을 써요. 구독이 준비되지 않으면 무료 키로 바꾸지 않고 Gemini를 빼고 알려 드려요.');
  stdout.writeln('무료 키로 바꾸려면: kimteam.exe use-gemini key');
}

Future<void> selfTestAgy(KimPaths paths, String fakeExe) async {
  final home = Directory.systemTemp.createTempSync('kim-agy-home');
  final setup = AgySetup(paths, env: {...Platform.environment, 'KIMTEAM_AGY': fakeExe, 'USERPROFILE': home.path, 'HOME': home.path});
  setup.confirm(true);
  final dir = File(fakeExe).parent.path;
  final sep = Platform.pathSeparator;
  var starts = 0;
  final meeting = Meeting(id: 'selftest', agenda: '시험', order: ['agy:1']);
  final member = Member(id: 'agy:1', name: 'Gemini');
  final turn = Turn(id: 1, meetingId: 'selftest', round: 1, memberId: member.id, kind: TurnKind.speech, attemptId: 'x');
  final cancelMode = Platform.environment['KIMTEAM_SELFTEST_CANCEL'] == '1';
  final task = TurnTask.snapshot(
      meeting: meeting,
      turn: turn,
      member: member,
      members: {member.id: member},
      deadline: DateTime.now().add(Duration(seconds: cancelMode ? 60 : 4)));
  for (final f in ['fake_parent.pid', 'fake_child.pid', 'fake_cwd.txt']) {
    final x = File('${File(fakeExe).parent.path}${Platform.pathSeparator}$f');
    if (x.existsSync()) x.deleteSync();
  }
  final running = AgyAdapter(setup: setup, log: (l) {
    stdout.writeln('log: $l');
  }).perform(task);
  if (cancelMode) {
    // 자식 프로세스가 실제로 뜬 뒤 사용자 취소
    final childFile = File('${File(fakeExe).parent.path}${Platform.pathSeparator}fake_child.pid');
    for (var i = 0; i < 100 && !childFile.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    stdout.writeln('cancel: 자식 시작 확인 ${childFile.existsSync()} → 취소');
    task.cancel();
  }
  final r = await running;
  starts = File('$dir${sep}fake_parent.pid').existsSync() ? 1 : 0;
  await Future<void>.delayed(const Duration(seconds: 1));
  Future<bool> alive(String file) async {
    final f = File('$dir$sep$file');
    if (!f.existsSync()) return false;
    final id = f.readAsStringSync().trim();
    if (Platform.isWindows) {
      final out = await Process.run('tasklist', ['/FI', 'PID eq $id', '/NH']);
      return '${out.stdout}'.contains(' $id ');
    }
    return Directory('/proc/$id').existsSync();
  }
  final parentAlive = await alive('fake_parent.pid');
  final childAlive = await alive('fake_child.pid');
  final cwd = File('$dir${sep}fake_cwd.txt').existsSync() ? File('$dir${sep}fake_cwd.txt').readAsStringSync() : '';
  final cwdGone = cwd.isNotEmpty && !Directory(cwd).existsSync();
  final scratchEmpty = !paths.scratch.existsSync() || paths.scratch.listSync().isEmpty;
  final ok = r is Uncertain && starts == 1 && !parentAlive && !childAlive && cwdGone && scratchEmpty;
  stdout.writeln('result: ${r.runtimeType} · 실행 $starts회 · 부모 생존 $parentAlive · 자식 생존 $childAlive · 임시 폴더 삭제 $cwdGone · scratch 비움 $scratchEmpty');
  stdout.writeln(ok ? 'AGY SELFTEST OK${cancelMode ? ' (CANCEL)' : ''}' : 'AGY SELFTEST FAIL');
  setup.confirm(false);
  home.deleteSync(recursive: true);
  if (!ok) exitCode = 1;
}

Future<void> _openBrowser(Uri url) async {
  final u = url.toString();
  stdout.writeln('브라우저가 열리지 않으면 아래 주소를 브라우저에 붙여넣으세요:');
  stdout.writeln(u);
  try {
    if (Platform.isWindows) {
      await Process.start('rundll32', ['url.dll,FileProtocolHandler', u], mode: ProcessStartMode.detached);
    } else if (Platform.isMacOS) {
      await Process.start('open', [u], mode: ProcessStartMode.detached);
    } else {
      await Process.start('xdg-open', [u], mode: ProcessStartMode.detached);
    }
  } catch (_) {}
}

/// Claude 없이 엔진만으로 회의 (GPT가 PM, 준비된 AI 팀원이 모두 자동으로 발언)
Future<void> startMeeting(KimPaths paths, List<String> rest) async {
  if (rest.isEmpty || rest.first.trim().isEmpty) {
    stdout.writeln('사용법: kimteam.exe meeting "안건" [라운드 수 1~5]');
    exitCode = 2;
    return;
  }
  final agenda = rest.first.trim();
  final rounds = rest.length > 1 ? (int.tryParse(rest[1]) ?? 2).clamp(1, 5) : 2;
  final c = await _ensureEngine(paths, 'meeting-$pid');
  if (c == null) {
    stdout.writeln('엔진을 시작하지 못했어요.');
    exitCode = 1;
    return;
  }
  final ready = Map<String, dynamic>.from(await c.get('/readiness'));
  final gpt = ready['gpt'] == true;
  final agy = ready['agy'] == true;
  final gemini = !agy && ready['gemini'] == true;
  final why = ready['why'] is Map ? ready['why'] as Map : const {};
  if (!agy && !gemini) {
    stdout.writeln('Gemini는 이번 회의에서 빠져요: ${why['agy'] ?? why['gemini'] ?? '연결 안 됨'}');
  }
  if (!gpt) {
    stdout.writeln('GPT가 준비되지 않았어요. kimteam.exe connect-gpt 를 먼저 실행해 주세요.');
    c.close();
    exitCode = 1;
    return;
  }
  final v = await c.post('/meetings', {
    'agenda': agenda,
    'rounds': rounds,
    'members': [
      {'kind': 'gpt', 'name': 'GPT'},
      if (agy) {'kind': 'agy', 'name': 'Gemini'},
      if (gemini) {'kind': 'gemini', 'name': 'Gemini'},
    ],
    'notices': [GptAdapter.usageNotice, if (agy) AgyAdapter.usageNotice, if (gemini) GeminiAdapter.dataUseNotice],
  });
  try {
    await c.post('/bye');
  } catch (_) {}
  c.close();
  stdout.writeln('회의를 시작했어요: ${v['id']} (GPT${agy ? ' + Gemini 구독(agy)' : gemini ? ' + Gemini 무료 키' : ''}, $rounds라운드)');
  await watch(paths, '${v['id']}');
}

/// 시험용 지연·오류 주입 파일이 켜져 있으면 경고 문구 (실기 결과가 오염되지 않게)
List<String> devWarnings(KimPaths paths) {
  final f = File('${paths.root.path}${Platform.pathSeparator}test-delay.txt');
  if (!f.existsSync()) return const [];
  final sec = int.tryParse(f.readAsStringSync().trim()) ?? 0;
  return ['⚠ 시험용 지연 파일(test-delay.txt)이 켜져 있어요: 모든 AI 차례가 $sec초씩 늦어져요. 시험이 끝났으면 지우세요.'];
}

Future<void> status(KimPaths paths) async {
  for (final w in devWarnings(paths)) {
    stdout.writeln(w);
  }
  stdout.writeln('데이터 폴더: ${paths.root.path}');
  final v = Vault(paths);
  final confirmed = v.read('gemini_free_confirmed');
  stdout.writeln('Gemini 키: ${!v.has('gemini_key') ? '없음' : confirmed != null ? '등록됨 (무료 등급 사용자 확인 $confirmed)' : '등록됨, 무료 등급 확인 안 됨 → 회의에 쓰지 않아요. kimteam.exe set-gemini-key 에서 Enter로 확인해 주세요'}');
  final g = GptAuth(vault: v).session;
  final ga = GptAuth(vault: v);
  final pct = ga.confirmedPercent;
  stdout.writeln('ChatGPT: ${g == null ? '연결 안 됨' : '로그인됨 (${g.email})'}'
      '${g == null ? '' : ' · 구독 사용 동의 ${g.planUse ? '있음' : '없음'} · 앱 한도 확인 ${ga.limitConfirmed ? '됨${pct == null ? '' : ' ($pct%)'}' : '안 됨 (connect-gpt 에서 % 입력)'}'}');
  final agySetup = AgySetup(paths);
  final route = geminiRoute(v);
  stdout.writeln('Gemini 경로(사용자 선택): ${route == 'agy' ? '구독(agy)' : route == 'key' ? '무료 키' : '선택 안 함 → Gemini 없이 회의'}');
  stdout.writeln('Gemini 구독(agy): ${agySetup.ready ? '준비됨 (${agySetup.executable})' : '준비 안 됨 · ${agySetup.blocker}'}');
  stdout.writeln('   개인 계정·플랜 확인: ${agySetup.accountBasis}');
  final c = await EngineClient.connect(paths, clientId: 'status');
  stdout.writeln('엔진: ${c == null ? '꺼져 있음' : '실행 중 (포트 ${c.port})'}');
  c?.close();
}

/// 실기 시험용 지연: 데이터 폴더에 test-delay.txt(초)가 있으면 그만큼 늦게 답한다.
class _Delayed implements Adapter {
  final Adapter inner;
  final KimPaths paths;
  _Delayed(this.inner, this.paths);
  @override
  Future<TurnResult> perform(TurnTask task) async {
    final f = File('${paths.root.path}${Platform.pathSeparator}test-delay.txt');
    if (f.existsSync()) {
      final sec = int.tryParse(f.readAsStringSync().trim()) ?? 0;
      if (sec > 0) await Future<void>.delayed(Duration(seconds: sec.clamp(0, 600)));
    }
    return inner.perform(task);
  }
}

Future<EngineClient?> _ensureEngine(KimPaths paths, String clientId) async {
  var c = await EngineClient.connect(paths, clientId: clientId);
  if (c != null) return c;
  final dir = File(Platform.resolvedExecutable).parent.path;
  final exe = '$dir${Platform.pathSeparator}kimteam-engine${Platform.isWindows ? '.exe' : ''}';
  if (!File(exe).existsSync()) return null;
  if (Platform.isWindows) {
    await Process.start('explorer.exe', [exe], mode: ProcessStartMode.detached);
  } else {
    await Process.start(exe, const [], mode: ProcessStartMode.detached);
  }
  for (var i = 0; i < 40 && c == null; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 250));
    c = await EngineClient.connect(paths, clientId: clientId);
  }
  return c;
}

Future<void> listMeetings(KimPaths paths) async {
  final c = await _ensureEngine(paths, 'cli-$pid');
  if (c == null) {
    stdout.writeln('엔진을 시작하지 못했어요.');
    exitCode = 1;
    return;
  }
  final list = await c.get('/meetings') as List;
  if (list.isEmpty) stdout.writeln('회의가 없어요.');
  for (final m in list) {
    stdout.writeln('${m['id']}  [${m['status']}]  ${m['agenda']}');
  }
  c.close();
}

/// 독립 화면 대용: 회의록을 실시간으로 보여주고, 입력한 줄은 팀장님 지시로 보낸다.
/// 실행 중에는 엔진에 '연결된 화면'으로 잡혀 Claude를 닫아도 엔진이 유지된다.
Future<void> watch(KimPaths paths, String which) async {
  for (final w in devWarnings(paths)) {
    stdout.writeln(w);
  }
  final clientId = 'watch-$pid';
  final c = await _ensureEngine(paths, clientId);
  if (c == null) {
    stdout.writeln('엔진을 시작하지 못했어요.');
    exitCode = 1;
    return;
  }
  var id = which;
  if (id == 'latest') {
    final list = await c.get('/meetings') as List;
    if (list.isEmpty) {
      stdout.writeln('아직 회의가 없어요. Claude에서 회의를 시작한 뒤 다시 실행하세요.');
      return;
    }
    id = list.first['id'];
  }
  stdout.writeln('회의 $id 를 보고 있어요. 지시를 입력하고 Enter를 누르면 다음 발언 전에 반영돼요.');
  stdout.writeln('  /재개          확인 필요 상태의 회의를 이어 가기 (결과 모를 요청은 다시 보내지 않고 건너뜀)');
  stdout.writeln('  /참여 <팀원ID>  한도로 멈춘 팀원을 다시 참여시키기 (예: /참여 gemini:2)');
  stdout.writeln('  끝내기: Ctrl+C');
  var shown = 0;
  var lastStatus = '';
  Future<void> refresh() async {
    final v = await c.get('/meetings/$id');
    final entries = v['entries'] as List;
    for (final e in entries.skip(shown)) {
      final who = switch (e['kind']) {
        'agenda' => '안건',
        'interjection' => '팀장님',
        'notice' => '알림',
        'draftConclusion' => '${e['memberName']} (결론 초안)',
        'conclusion' => '${e['memberName']} (결론)',
        _ => '${e['memberName']}',
      };
      stdout.writeln('\n[${e['round']}라운드] $who\n${e['text']}');
    }
    shown = entries.length;
    final st = '${v['status']}';
    if (st != lastStatus) {
      final cur = v['current'];
      stdout.writeln('── 상태: $st${cur == null ? '' : ' · 현재 ${cur['memberId']}'}${v['next'] == null ? '' : ' · 다음 ${v['next']}'}');
      lastStatus = st;
    }
  }

  await refresh();
  Timer.periodic(const Duration(seconds: 2), (_) => refresh().catchError((Object e) => stdout.writeln('엔진 연결 끊김: $e')));
  final input = WatchInput();
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    try {
      final done = input.awaitingConfirm ? false : (await c.get('/meetings/$id'))['status'] == 'done';
      switch (input.handle(line, meetingDone: done)) {
        case WatchIgnore(:final message):
          if (message.isNotEmpty) stdout.writeln('→ $message');
        case WatchResume():
          await c.post('/meetings/$id/resume');
          stdout.writeln('→ 재개했어요.');
        case WatchRejoin(:final memberId):
          await c.post('/meetings/$id/members/${Uri.encodeComponent(memberId)}/resume');
          stdout.writeln('→ $memberId 다시 참여.');
        case WatchAskReopen():
          stdout.writeln('→ 회의가 이미 끝났어요. 이 지시로 결론을 다시 쓸까요? (y = 다시 쓰기, 그 밖 = 취소)');
        case WatchInterject(:final text):
          await c.post('/meetings/$id/interject', {'text': text});
          stdout.writeln('→ 지시 접수: 다음 발언 전에 반영돼요.');
      }
    } catch (e) {
      stdout.writeln('→ 실패: $e');
    }
  }
}

/// CI 점검 전용 모의 Gemini (환경 변수 KIMTEAM_FAKE_GEMINI=1일 때만)
class _FakeGemini implements Adapter {
  @override
  Future<TurnResult> perform(TurnTask task) async =>
      Spoke(task.conclude ? '모의 결론' : '모의 Gemini ${task.round}라운드 발언');
}


/// 빌드가 바뀌어 처음 켜질 때 회의 DB(+wal·shm)를 backups 폴더에 복사한다. 최근 5개만 남긴다.
/// 로그인 정보(secrets)는 복사하지 않는다. 백업했으면 파일 이름, 아니면 null.
String? backupDatabase(KimPaths paths, String build) {
  if (build == 'dev') return null;
  try {
    final db = File(paths.database);
    if (!db.existsSync()) return null;
    final sep = Platform.pathSeparator;
    final dir = Directory('${paths.root.path}${sep}backups')..createSync(recursive: true);
    final marker = File('${dir.path}$sep.last-build');
    if (marker.existsSync() && marker.readAsStringSync().trim() == build) return null;
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp = '${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}';
    final name = 'kimteam-before-build-$build-$stamp.sqlite';
    db.copySync('${dir.path}$sep$name');
    for (final ext in const ['-wal', '-shm']) {
      final f = File('${paths.database}$ext');
      if (f.existsSync()) f.copySync('${dir.path}$sep$name$ext');
    }
    marker.writeAsStringSync(build);
    // 오래된 백업 정리 (최근 5개)
    final olds = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.sqlite')).toList()
      ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
    for (final f in olds.skip(5)) {
      for (final ext in const ['', '-wal', '-shm']) {
        final x = File('${f.path}$ext');
        if (x.existsSync()) x.deleteSync();
      }
    }
    return name;
  } catch (_) {
    return null;
  }
}
