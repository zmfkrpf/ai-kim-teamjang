// 김팀장 엔진 실행 파일 (kimteam-engine.exe)
//
// 같은 프로그램을 두 이름으로 배포한다.
//   kimteam-engine.exe   창 없이 도는 엔진 (윈도우 GUI 서브시스템으로 표시만 바꿈)
//   kimteam.exe          명령창용: set-gemini-key(키 등록), status(상태 확인)
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';

const version = '0.3.0';

Future<void> main(List<String> args) async {
  final paths = KimPaths.standard()..ensure();
  final cmd = args.isEmpty ? 'serve' : args.first;
  switch (cmd) {
    case 'serve':
      await serve(paths);
    case 'set-gemini-key':
      await setGeminiKey(paths);
    case 'status':
      await status(paths);
    case 'self-test':
      // DPAPI 암호화 왕복 확인 (CI용, 실제 키는 건드리지 않음)
      final v = Vault(paths)..write('selftest', '김팀장-확인');
      final ok = v.read('selftest') == '김팀장-확인';
      v.delete('selftest');
      stdout.writeln(ok ? 'SELFTEST OK' : 'SELFTEST FAIL');
      if (!ok) exitCode = 1;
    default:
      stdout.writeln('사용법: kimteam.exe [serve | set-gemini-key | status]');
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

  final store = SqliteStore.open(paths.database);
  final vault = Vault(paths);
  final geminiByMember = <String, GeminiAdapter>{};

  Adapter? adapterFor(String kind, String memberId) {
    if (kind == 'gemini') {
      if (!vault.has('gemini_key')) return null;
      return geminiByMember.putIfAbsent(memberId, () => GeminiAdapter(key: () => vault.read('gemini_key')!));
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
  );
  await server.start();

  // 접속 정보는 사용자 폴더에만 쓴다 (토큰은 로그에 쓰지 않음)
  final info = paths.engineInfo;
  final tmp = File('${info.path}.tmp')
    ..writeAsStringSync(jsonEncode({'port': server.port, 'token': server.token, 'pid': pid, 'version': version}), flush: true);
  tmp.renameSync(info.path);
  _log(paths, '엔진 시작 v$version (포트 ${server.port}, pid $pid)');

  ProcessSignal.sigint.watch().listen((_) => shutdown());
  if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen((_) => shutdown());
}

Future<void> setGeminiKey(KimPaths paths) async {
  stdout.writeln('Gemini 무료 키를 붙여넣고 Enter를 누르세요 (화면에는 보이지 않아요).');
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
  if (key == null || key.isEmpty) {
    stdout.writeln('키가 비어 있어요.');
    exitCode = 1;
    return;
  }
  stdout.writeln('키를 확인하는 중…');
  try {
    final model = await GeminiAdapter(key: () => key!).pickModel();
    Vault(paths).write('gemini_key', key);
    stdout.writeln('등록했어요. 사용할 모델: $model');
  } catch (e) {
    stdout.writeln('키 확인 실패: $e');
    exitCode = 1;
  }
}

Future<void> status(KimPaths paths) async {
  stdout.writeln('데이터 폴더: ${paths.root.path}');
  stdout.writeln('Gemini 키: ${Vault(paths).has('gemini_key') ? '등록됨' : '없음'}');
  final c = await EngineClient.connect(paths, clientId: 'status');
  stdout.writeln('엔진: ${c == null ? '꺼져 있음' : '실행 중 (포트 ${c.port})'}');
  c?.close();
}
