import 'dart:convert';
import 'dart:io';

/// Claude 데스크톱에 AI김팀장 업무 게시판(로컬 커넥터)을 등록한다. 윈도우 전용.
class DesktopSetup {
  static const serverName = 'ai-kim-teamjang';

  static String get boardExePath {
    final dir = File(Platform.resolvedExecutable).parent.path;
    return '$dir${Platform.pathSeparator}board_server.exe';
  }

  static File? get configFile {
    final appData = Platform.environment['APPDATA'];
    if (appData == null || appData.isEmpty) return null;
    return File('$appData\\Claude\\claude_desktop_config.json');
  }

  static String get snippet => const JsonEncoder.withIndent('  ').convert({
        'mcpServers': {
          serverName: {'command': boardExePath, 'args': <String>[]}
        }
      });

  static Future<bool> isConnected() async {
    final f = configFile;
    if (f == null || !await f.exists()) return false;
    try {
      final j = jsonDecode(await f.readAsString());
      return (j['mcpServers'] ?? {})[serverName] != null;
    } catch (_) {
      return false;
    }
  }

  /// 설정 파일에 커넥터를 추가한다. 실패하면 이유를 돌려준다.
  static Future<String?> connect() async {
    if (!Platform.isWindows) return '윈도우에서만 쓸 수 있어요';
    if (!await File(boardExePath).exists()) {
      return '게시판 프로그램(board_server.exe)을 찾을 수 없어요. 설치 파일 압축을 모두 푼 폴더에서 앱을 실행해 주세요.';
    }
    final f = configFile;
    if (f == null) return 'APPDATA 폴더를 찾을 수 없어요';
    Map<String, dynamic> j = {};
    if (await f.exists()) {
      final text = await f.readAsString();
      if (text.trim().isNotEmpty) {
        try {
          j = Map<String, dynamic>.from(jsonDecode(text));
        } catch (_) {
          return 'Claude 설정 파일 형식이 올바르지 않아 건드리지 않았어요. 아래 "직접 붙여넣기" 방법을 써 주세요.';
        }
        await File('${f.path}.bak').writeAsString(text);
      }
    } else {
      await f.parent.create(recursive: true);
    }
    final servers = Map<String, dynamic>.from(j['mcpServers'] ?? {});
    servers[serverName] = {'command': boardExePath, 'args': <String>[]};
    j['mcpServers'] = servers;
    await f.writeAsString(const JsonEncoder.withIndent('  ').convert(j));
    return null;
  }
}
