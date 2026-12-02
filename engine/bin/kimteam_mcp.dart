// Claude 데스크톱용 김팀장 커넥터 (kimteam-mcp.exe, MCP stdio 서버)
//
// 엔진이 꺼져 있으면 띄운다. 윈도우에서는 탐색기(explorer.exe)를 통해 실행해
// Claude 데스크톱의 프로세스 묶음(Job) 밖에서 돌게 한다 → Claude를 닫아도 엔진과 회의가 유지된다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';

const version = '0.3.0';

Future<void> main() async {
  final paths = KimPaths.standard()..ensure();
  final clientId = 'mcp-$pid';
  EngineClient? client;
  Timer? heartbeat;

  Future<EngineClient> engine() async {
    final c = client;
    if (c != null) {
      try {
        await c.post('/hello');
        return c;
      } catch (_) {
        client = null;
      }
    }
    var found = await EngineClient.connect(paths, clientId: clientId);
    if (found == null) {
      await _launchEngine();
      for (var i = 0; i < 40 && found == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        found = await EngineClient.connect(paths, clientId: clientId);
      }
    }
    if (found == null) throw StateError('김팀장 엔진을 시작하지 못했어요 (kimteam-engine.exe 확인 필요)');
    client = found;
    heartbeat ??= Timer.periodic(const Duration(seconds: 15), (_) => client?.post('/hello').catchError((_) => null));
    return found;
  }

  final mcp = McpConnector(engine: engine);
  final out = stdout;
  final pending = <Future<void>>[];
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.trim().isEmpty) continue;
    Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(line));
    } catch (_) {
      continue;
    }
    // 긴 대기(최대 약 50초) 동안에도 다른 요청(ping 등)을 받을 수 있게 비동기로 처리
    final f = mcp.handle(msg, version: version).then((r) {
      if (r != null) out.writeln(jsonEncode(r));
    });
    pending.add(f);
    unawaited(f.whenComplete(() => pending.remove(f)));
  }
  // 입력이 닫혀도 진행 중인 응답은 마저 보낸다
  await Future.wait(List.of(pending));
  await out.flush();
  heartbeat?.cancel();
  try {
    await client?.post('/bye');
  } catch (_) {}
  exit(0);
}

Future<void> _launchEngine() async {
  final dir = File(Platform.resolvedExecutable).parent.path;
  final exe = '$dir${Platform.pathSeparator}kimteam-engine${Platform.isWindows ? '.exe' : ''}';
  if (!File(exe).existsSync()) throw StateError('엔진 실행 파일이 없어요: $exe');
  if (Platform.isWindows && Platform.environment['KIMTEAM_LAUNCH'] != 'direct') {
    await Process.start('explorer.exe', [exe], mode: ProcessStartMode.detached);
  } else {
    await Process.start(exe, const [], mode: ProcessStartMode.detached);
  }
}
