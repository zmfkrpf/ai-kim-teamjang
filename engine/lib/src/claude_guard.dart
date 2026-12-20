// Claude Code 실행 전 과금 경로 점검 (build-43, 김팀장 개발 회의 #1 결론).
//
// - 구독(claude.ai) 외 경로로 요청이 나갈 수 있는 설정이 보이면 실행하지 않는다 (fail-closed).
// - 환경 변수·설정은 "이름"만 본다. 값은 읽어도 쓰지 않고, 화면·로그·보고 어디에도 남기지 않는다.
// - 김팀장은 아무것도 지우거나 고치지 않는다 (내장 인증 방식을 건드리지 않음). 감지되면 멈추고 이름만 알려 준다.
// - 관리 설정(회사 PC)은 존재만으로 막지 않는다: 인증·과금 항목이 있으면 정지, 없으면 안내, 읽지 못하면 정지.
library;

import 'dart:convert';
import 'dart:io';

/// 점검 결과. [stop]이 하나라도 있으면 실행하지 않는다. [notice]는 안내만.
class GuardResult {
  final List<String> stop;
  final List<String> notice;
  const GuardResult(this.stop, this.notice);
  bool get ok => stop.isEmpty;
}

/// 레지스트리 정책 한 곳을 읽은 결과 (윈도우)
typedef RegistryRead = ({bool found, bool failed, List<String> values});

class ClaudeGuard {
  /// 감지 즉시 정지하는 환경 변수 (구독 외 인증·게이트웨이·클라우드 경로)
  static const stopEnv = {
    'ANTHROPIC_BASE_URL',
    'ANTHROPIC_AUTH_TOKEN',
    'ANTHROPIC_API_KEY',
    'ANTHROPIC_CUSTOM_HEADERS',
    'ANTHROPIC_BEDROCK_BASE_URL',
    'ANTHROPIC_VERTEX_BASE_URL',
    'ANTHROPIC_VERTEX_PROJECT_ID',
    'ANTHROPIC_FOUNDRY_BASE_URL',
    'ANTHROPIC_FOUNDRY_RESOURCE',
    'ANTHROPIC_FOUNDRY_API_KEY',
    'CLAUDE_CODE_USE_BEDROCK',
    'CLAUDE_CODE_USE_VERTEX',
    'CLAUDE_CODE_USE_FOUNDRY',
    'CLAUDE_CODE_OAUTH_TOKEN',
    'CLAUDE_CODE_SIMPLE', // bare 모드: 구독 로그인을 쓰지 않음
    'AWS_BEARER_TOKEN_BEDROCK',
  };

  /// ANTHROPIC_·CLAUDE_CODE_ 이름 중 과금 경로와 무관하다고 확인한 것 (모델 이름·편의 설정).
  /// 이 목록에 없는 ANTHROPIC_·CLAUDE_CODE_ 변수는 모르는 변수로 보고 정지한다 (새 우회 변수 대비).
  static const safeEnv = {
    'ANTHROPIC_MODEL',
    'ANTHROPIC_DEFAULT_OPUS_MODEL',
    'ANTHROPIC_DEFAULT_SONNET_MODEL',
    'ANTHROPIC_DEFAULT_HAIKU_MODEL',
    'ANTHROPIC_SMALL_FAST_MODEL',
    'CLAUDE_CODE_GIT_BASH_PATH',
    'CLAUDE_CODE_USE_POWERSHELL_TOOL',
    'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC',
    'CLAUDE_CODE_MAX_OUTPUT_TOKENS',
  };

  /// 설정 파일에서 구독 외 인증·과금 경로를 여는 항목
  static const riskyKeys = {'apiKeyHelper', 'awsAuthRefresh', 'awsCredentialExport', 'gcpAuthRefresh'};

  static bool _prefixed(String n) => n.startsWith('ANTHROPIC_') || n.startsWith('CLAUDE_CODE_');

  /// 위험한 환경 변수 이름 (대소문자 구분 없이, 정렬)
  static List<String> riskyEnvNames(Iterable<String> names) {
    final out = <String>{};
    for (final raw in names) {
      final n = raw.toUpperCase();
      if (stopEnv.contains(n) || (_prefixed(n) && !safeEnv.contains(n))) out.add(n);
    }
    return out.toList()..sort();
  }

  /// 설정 JSON 하나에서 위험한 항목 이름
  static List<String> riskySettings(Map<String, dynamic> j) {
    final out = <String>[];
    final e = j['env'];
    if (e is Map) out.addAll(riskyEnvNames(e.keys.map((k) => '$k')).map((n) => 'env.$n'));
    for (final k in riskyKeys) {
      if (j.containsKey(k)) out.add(k);
    }
    final f = j['forceLoginMethod'];
    if (f != null && f != 'claudeai') out.add('forceLoginMethod');
    return out;
  }

  /// 파일 하나 점검: 없으면 null, 읽지 못하면 ('읽을 수 없음'), 위험 항목이 있으면 그 이름들
  static ({bool exists, bool unreadable, List<String> risky}) checkFile(File f) {
    if (!f.existsSync()) return (exists: false, unreadable: false, risky: const []);
    try {
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return (exists: true, unreadable: true, risky: const []);
      return (exists: true, unreadable: false, risky: riskySettings(Map<String, dynamic>.from(j)));
    } catch (_) {
      return (exists: true, unreadable: true, risky: const []);
    }
  }

  /// 전체 점검
  /// - [env]: claude.exe에 그대로 넘어갈 환경 변수
  /// - [configDir]: 사용자 설정 폴더 (보통 ~/.claude, CLAUDE_CONFIG_DIR이면 그 폴더)
  /// - [managedDir]: 관리 설정 파일 폴더 (윈도우 C:\Program Files\ClaudeCode)
  /// - [registry]: 윈도우 정책 레지스트리 읽기 (HKLM, HKCU)
  static GuardResult check({
    required Map<String, String> env,
    required String configDir,
    required String? managedDir,
    required List<RegistryRead> Function() registry,
  }) {
    final stop = <String>[];
    final notice = <String>[];
    final sep = Platform.pathSeparator;

    for (final n in riskyEnvNames(env.keys)) {
      stop.add('$n (환경 변수)');
    }

    for (final name in const ['settings.json', 'settings.local.json']) {
      final r = checkFile(File('$configDir$sep$name'));
      if (r.unreadable) stop.add('$name (읽을 수 없어 확인 불가)');
      for (final k in r.risky) {
        stop.add('$name: $k');
      }
    }

    var managed = false;
    if (managedDir != null) {
      final files = <File>[File('$managedDir${sep}managed-settings.json')];
      final dropIn = Directory('$managedDir${sep}managed-settings.d');
      if (dropIn.existsSync()) {
        try {
          files.addAll(dropIn.listSync().whereType<File>().where((f) => f.path.toLowerCase().endsWith('.json')));
        } catch (_) {
          stop.add('managed-settings.d (읽을 수 없어 확인 불가)');
        }
      }
      for (final f in files) {
        final r = checkFile(f);
        if (!r.exists) continue;
        managed = true;
        final short = f.path.split(sep).last;
        if (r.unreadable) stop.add('관리 설정 $short (읽을 수 없어 확인 불가)');
        for (final k in r.risky) {
          stop.add('관리 설정 $short: $k');
        }
      }
    }

    for (final r in registry()) {
      if (r.failed) {
        stop.add('관리 정책 레지스트리 (읽을 수 없어 확인 불가)');
        continue;
      }
      if (!r.found) continue;
      managed = true;
      for (final v in r.values) {
        Map<String, dynamic>? j;
        try {
          final d = jsonDecode(v);
          if (d is Map) j = Map<String, dynamic>.from(d);
        } catch (_) {}
        if (j == null) {
          stop.add('관리 정책 레지스트리 (형식을 알 수 없어 확인 불가)');
          continue;
        }
        for (final k in riskySettings(j)) {
          stop.add('관리 정책 레지스트리: $k');
        }
      }
    }

    if (managed && stop.where((s) => s.startsWith('관리')).isEmpty) {
      notice.add('조직 관리 설정이 있어요 (인증·과금 관련 항목은 없음). 회사 정책이 Claude Code 동작에 영향을 줄 수 있어요');
    }
    return GuardResult(stop, notice);
  }

  /// 윈도우 정책 레지스트리 읽기 (HKLM·HKCU\SOFTWARE\Policies\ClaudeCode). 값은 점검에만 쓰고 저장하지 않는다.
  static List<RegistryRead> readWindowsRegistry() {
    if (!Platform.isWindows) return const [];
    final out = <RegistryRead>[];
    for (final hive in const ['HKLM', 'HKCU']) {
      try {
        final r = Process.runSync('reg', ['query', '$hive\\SOFTWARE\\Policies\\ClaudeCode', '/s']);
        final text = '${r.stdout}';
        if (r.exitCode == 1 && text.trim().isEmpty) {
          out.add((found: false, failed: false, values: const []));
          continue;
        }
        if (r.exitCode != 0) {
          out.add((found: false, failed: true, values: const []));
          continue;
        }
        final values = <String>[];
        for (final line in const LineSplitter().convert(text)) {
          final m = RegExp(r'^\s+\S.*?\s{4}REG_(?:SZ|EXPAND_SZ)\s{4}(.*)$').firstMatch(line);
          if (m != null) values.add(m.group(1)!.trim());
        }
        out.add((found: true, failed: false, values: values));
      } catch (_) {
        out.add((found: false, failed: true, values: const []));
      }
    }
    return out;
  }
}
