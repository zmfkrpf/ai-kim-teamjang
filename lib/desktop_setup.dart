import 'dart:convert';
import 'dart:io';

import 'board_core.dart';

/// Claude 데스크톱에 AI김팀장 업무 게시판(로컬 커넥터)을 등록한다. 윈도우 전용.
///
/// 주의: 스토어판·winget·새 설치 파일로 깐 Claude 데스크톱(MSIX)은
/// %APPDATA%\Claude 가 아니라
/// %LOCALAPPDATA%\Packages\Claude_xxxx\LocalCache\Roaming\Claude 의 설정 파일을 읽는다.
/// 그래서 찾을 수 있는 설정 파일 위치 모두에 등록한다.
class DesktopSetup {
  static const serverName = 'ai-kim-teamjang';

  static String get boardExePath {
    final dir = File(Platform.resolvedExecutable).parent.path;
    return '$dir${Platform.pathSeparator}board_server.exe';
  }

  static String get boardDir => BoardCore.defaultDir().path;

  static Map<String, dynamic> get _entry => {
        'command': boardExePath,
        'args': ['--board', boardDir],
      };

  /// 등록할 설정 파일 후보들
  static List<File> configFiles() {
    final out = <File>[];
    final appData = Platform.environment['APPDATA'];
    if (appData != null && appData.isNotEmpty) {
      out.add(File('$appData\\Claude\\claude_desktop_config.json'));
    }
    final local = Platform.environment['LOCALAPPDATA'];
    if (local != null && local.isNotEmpty) {
      final pk = Directory('$local\\Packages');
      try {
        if (pk.existsSync()) {
          for (final e in pk.listSync()) {
            final name = e.path.split('\\').last;
            if (e is Directory && name.startsWith('Claude_')) {
              out.add(File('${e.path}\\LocalCache\\Roaming\\Claude\\claude_desktop_config.json'));
            }
          }
        }
      } catch (_) {}
    }
    return out;
  }

  /// Claude 데스크톱이 깔려 있는 흔적이 있는지
  static bool get looksInstalled {
    final local = Platform.environment['LOCALAPPDATA'] ?? '';
    final appData = Platform.environment['APPDATA'] ?? '';
    if (configFiles().length > 1) return true; // 스토어판 패키지 폴더가 있음
    return Directory('$local\\AnthropicClaude').existsSync() || Directory('$appData\\Claude').existsSync();
  }

  static String get snippet => const JsonEncoder.withIndent('  ').convert({
        'mcpServers': {serverName: _entry}
      });

  static Future<bool> isConnected() async {
    for (final f in configFiles()) {
      if (!await f.exists()) continue;
      try {
        final j = jsonDecode(await f.readAsString());
        final e = (j['mcpServers'] ?? {})[serverName];
        if (e != null && '${e['command']}' == boardExePath && '${e['args']}'.contains('--board')) return true;
      } catch (_) {}
    }
    return false;
  }

  /// Claude 데스크톱이 커넥터를 마지막으로 실행한 시각
  static Future<DateTime?> lastSeen() => BoardCore(BoardCore.defaultDir()).lastSeen();

  /// 설정 파일에 커넥터를 추가한다. 실패하면 이유를 돌려준다.
  static Future<String?> connect() async {
    if (!Platform.isWindows) return '윈도우에서만 쓸 수 있어요';
    if (!await File(boardExePath).exists()) {
      return '게시판 프로그램(board_server.exe)을 찾을 수 없어요. 설치 파일 압축을 모두 푼 폴더에서 앱을 실행해 주세요.';
    }
    if (!looksInstalled) {
      return 'Claude 데스크톱이 이 PC에 설치되지 않은 것 같아요. claude.ai/download 에서 설치한 뒤 다시 눌러 주세요.';
    }
    await BoardCore(BoardCore.defaultDir()).ensure();
    final files = configFiles();
    var ok = 0;
    final broken = <String>[];
    for (final f in files) {
      Map<String, dynamic> j = {};
      try {
        if (await f.exists()) {
          final text = await f.readAsString();
          if (text.trim().isNotEmpty) {
            try {
              j = Map<String, dynamic>.from(jsonDecode(text));
            } catch (_) {
              broken.add(f.path);
              continue;
            }
            await File('${f.path}.bak').writeAsString(text);
          }
        } else {
          await f.parent.create(recursive: true);
        }
        final servers = Map<String, dynamic>.from(j['mcpServers'] ?? {});
        servers[serverName] = _entry;
        j['mcpServers'] = servers;
        await f.writeAsString(const JsonEncoder.withIndent('  ').convert(j));
        ok++;
      } catch (_) {
        broken.add(f.path);
      }
    }
    if (ok == 0) {
      return 'Claude 설정 파일을 고치지 못했어요. 아래 "직접 붙여넣기" 방법을 써 주세요.';
    }
    if (broken.isNotEmpty) {
      return '일부 설정 파일은 형식이 올바르지 않아 건드리지 않았어요: ${broken.join(', ')}';
    }
    return null;
  }
}
