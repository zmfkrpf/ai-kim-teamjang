// Gemini 구독 연동: 공식 Antigravity CLI(agy)의 헤드리스 모드(agy -p)에 완결된 과업 단위로 위임한다.
//
// 원칙
// - 김팀장은 agy의 인증 정보를 읽거나 재사용하지 않는다. 사용자가 직접 설치·로그인한 공식 agy만 실행한다.
// - 셸을 거치지 않고 인자 배열로 실행한다 (한글·공백·특수문자 보호).
// - 차례마다 임시 격리 폴더를 만들어 그 차례에 넘길 회의록만 넣고, 그 폴더를 작업 폴더로 준다.
//   김팀장 데이터 폴더(회의 DB·인증 정보)는 넘기지 않으며, 끝나면(성공·실패·취소 모두) 지운다.
// - 크레딧(추가 결제) 사용 설정이 켜져 있으면 실행하지 않는다. 사용자 확인 없이는 실행하지 않는다.
// - 마감·취소 때는 자식 프로세스 트리까지 종료하고, 이미 시작한 차례는 다시 보내지 않고 '확인 필요'로 둔다.
// - 종료 코드가 0이 아니거나 출력이 비면 발언으로 저장하지 않는다. 진단용으로 종료 코드와 stderr 일부를 로그에 남긴다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'model.dart';
import 'paths.dart';
import 'turn_engine.dart';
import 'vault.dart';

class AgySetup {
  final KimPaths paths;
  final Vault vault;
  final Map<String, String> env;

  AgySetup(this.paths, {Map<String, String>? env})
      : vault = Vault(paths),
        env = env ?? Platform.environment;

  String get _home => env['USERPROFILE'] ?? env['HOME'] ?? '';
  String get _sep => Platform.pathSeparator;
  String get _gemini => env['GEMINI_HOME'] ?? '$_home$_sep.gemini';

  /// 실행할 agy 파일. KIMTEAM_AGY로 지정하거나 PATH에서 찾는다 (윈도우는 agy.exe만: .cmd는 셸이 필요해 쓰지 않음).
  String? get executable {
    final forced = env['KIMTEAM_AGY'];
    if (forced != null && forced.isNotEmpty) return File(forced).existsSync() ? forced : null;
    final names = Platform.isWindows ? const ['agy.exe'] : const ['agy'];
    for (final dir in (env['PATH'] ?? '').split(Platform.isWindows ? ';' : ':')) {
      if (dir.trim().isEmpty) continue;
      for (final n in names) {
        final f = File('${dir.trim()}$_sep$n');
        if (f.existsSync()) return f.path;
      }
    }
    // 공식 설치 스크립트의 기본 위치 (PATH가 아직 갱신되지 않은 창 대비)
    final local = env['LOCALAPPDATA'];
    if (Platform.isWindows && local != null) {
      final f = File('$local${_sep}agy${_sep}bin${_sep}agy.exe');
      if (f.existsSync()) return f.path;
    }
    return null;
  }

  /// agy 설정에서 크레딧 사용이 켜져 있는지 (켜져 있으면 실행하지 않는다)
  String? get creditsOnReason {
    final files = ['$_gemini${_sep}antigravity-cli${_sep}settings.json', '$_gemini${_sep}config${_sep}config.json'];
    for (final p in files) {
      final f = File(p);
      if (!f.existsSync()) continue;
      try {
        final j = jsonDecode(f.readAsStringSync());
        bool on(dynamic m) =>
            m is Map && (m['useG1Credits'] == true || m['useAiCredits'] == true || (m['userSettings'] is Map && on(m['userSettings'])));
        if (on(j)) return 'agy 설정에서 AI 크레딧 사용이 켜져 있어요 ($p). agy에서 /config → Use AI Credits를 끄세요';
      } catch (_) {
        // 판별할 수 없으면 실행하지 않는다 (fail-closed)
        return 'agy 설정 파일을 읽을 수 없어 크레딧·인증 설정을 확인할 수 없어요 ($p). 파일을 고치거나 agy /config로 다시 저장해 주세요';
      }
    }
    return null;
  }

  String get _settingsPath => '$_gemini${_sep}antigravity-cli${_sep}settings.json';

  /// 파일이 없으면 빈 설정, 있는데 읽을 수 없으면 null (판별 불가 → 실행하지 않음)
  Map<String, dynamic>? _json(String path) {
    final f = File(path);
    if (!f.existsSync()) return const {};
    try {
      final j = jsonDecode(f.readAsStringSync());
      return j is Map ? Map<String, dynamic>.from(j) : null;
    } catch (_) {
      return null;
    }
  }

  static bool _truthy(String? v) => v != null && const {'1', 'true', 'yes', 'on'}.contains(v.trim().toLowerCase());

  /// Google Cloud ADC(종량제 클라우드 인증) 사용이 켜져 있으면 그 이유
  String? get adcReason {
    if (_truthy(env['AGY_ADC_AUTH'])) {
      return 'AGY_ADC_AUTH가 켜져 있어 agy가 Google Cloud 인증(종량제)을 쓸 수 있어요. 구독 경로만 쓰도록 이 환경 변수를 끄세요';
    }
    return null;
  }

  /// 구독(Google 로그인) 경로가 아닌 설정이면 그 이유. 종량제 API 키·클라우드 프로젝트 경로로는 실행하지 않는다.
  String? get notSubscriptionReason {
    final s = _json(_settingsPath);
    if (s == null) return 'agy 설정 파일을 읽을 수 없어 인증 방식을 확인할 수 없어요 ($_settingsPath)';
    if (s['useAdc'] == true || s['adcAuth'] == true) return 'agy가 Google Cloud 인증(ADC)을 쓰도록 설정돼 있어요';
    final provider = s['modelProvider'];
    if (provider is String && provider.isNotEmpty && provider != 'google' && provider != 'oauth') {
      return 'agy가 구독 로그인이 아닌 방식(modelProvider: $provider)으로 설정돼 있어요. 개인 Google 계정 로그인(Google OAuth)으로 바꿔 주세요';
    }
    if (s['useVertexAi'] == true || s['vertexai'] == true) return 'agy가 Google Cloud 프로젝트(종량제) 방식으로 설정돼 있어요';
    return null;
  }

  /// 폴더 밖 접근을 넓게 허용하는 설정이면 그 이유 (회의 실행은 작업 폴더 안만 허용해야 한다)
  String? get broadAccessReason {
    final s = _json(_settingsPath);
    if (s == null) return 'agy 설정 파일을 읽을 수 없어 권한 설정을 확인할 수 없어요 ($_settingsPath)';
    if (s['toolPermission'] == 'always-proceed' || s['agentMode'] == 'always-proceed') {
      return 'agy 도구 권한이 always-proceed(모두 자동 승인)로 설정돼 있어요. /config에서 request-review 또는 기본값으로 바꿔 주세요';
    }
    final perms = s['permissions'];
    final allow = perms is Map ? perms['allow'] : null;
    if (allow is List) {
      for (final r in allow) {
        final rule = '$r'.replaceAll(' ', '');
        if (rule == 'read_file(*)' || rule == 'write_file(*)' || rule.startsWith('command(*') || rule == 'unsandboxed(*)') {
          return 'agy 권한 설정에 넓은 허용 규칙($r)이 있어요. 회의 실행이 폴더 밖 파일에 닿을 수 있어 실행하지 않아요';
        }
      }
    }
    return null;
  }

  /// 확인이 묶이는 인증 상태: 실행 파일 + 인증 방식 + (알 수 있으면) 활성 계정.
  /// 바뀌면 기존 Never 확인을 다시 받는다.
  String get authFingerprint {
    final s = _json(_settingsPath) ?? const {};
    final accounts = _json('$_gemini${_sep}google_accounts.json') ?? const {};
    return jsonEncode({'exe': executable ?? '', 'provider': s['modelProvider'] ?? 'oauth', 'account': accounts['active'] ?? ''});
  }

  /// 화면 표시용 활성 계정 (알 수 없으면 null)
  String? get activeAccount {
    final a = (_json('$_gemini${_sep}google_accounts.json') ?? const {})['active'];
    return a is String && a.isNotEmpty ? a : null;
  }

  /// 개인 계정·플랜 확인 근거: 계정 파일로 확인했는지, 사용자 확인에만 의존하는지
  String get accountBasis => activeAccount != null ? '계정 파일 기준 ($activeAccount)' : '사용자 확인 기준 (계정 파일 없음 — 계정이 바뀌어도 김팀장이 감지하지 못해요)';

  bool get confirmed {
    final raw = vault.read('agy_confirmed');
    if (raw == null) return false;
    try {
      return jsonDecode(raw)['fingerprint'] == authFingerprint;
    } catch (_) {
      return false; // 예전 형식: 한 번 다시 확인
    }
  }

  void confirm(bool yes) => yes
      ? vault.write('agy_confirmed', jsonEncode({'fingerprint': authFingerprint, 'at': DateTime.now().toIso8601String()}))
      : vault.delete('agy_confirmed');

  static final Map<String, bool> _helpCache = {};

  /// `agy models`로 고를 수 있는 Gemini 모델 목록을 읽는다 (모델 호출 없음).
  /// Gemini 팀원이므로 gemini-* 모델만 (오케스트레이터·다른 회사 모델 제외). 읽지 못하면 빈 목록.
  List<({String id, String label})> listModels() {
    final exe = executable;
    if (exe == null) return const [];
    try {
      final r = Process.runSync(exe, const ['models'],
          environment: Map<String, String>.of(env)..removeWhere((k, _) => AgyAdapter.scrubbedEnv.contains(k.toUpperCase())),
          includeParentEnvironment: false,
          stdoutEncoding: utf8,
          stderrEncoding: utf8);
      if (r.exitCode != 0) {
        modelsWhy = 'agy models가 오류로 끝났어요 (종료 코드 ${r.exitCode})';
        return const [];
      }
      final l = parseModels('${r.stdout}');
      modelsWhy = l.isEmpty ? 'agy models 결과에서 Gemini 모델을 찾지 못했어요' : null;
      return l;
    } catch (e) {
      modelsWhy = 'agy models를 실행하지 못했어요';
      return const [];
    }
  }

  /// 마지막 listModels()가 빈 목록일 때 그 이유 (화면 안내용)
  String? modelsWhy;

  static List<({String id, String label})> parseModels(String out) {
    final ansi = RegExp(r'\x1B\[[0-9;?]*[A-Za-z]');
    // 이름과 설명 사이는 탭 한 칸, 공백 여러 칸, 또는 간격 없이 대문자로 시작하는 설명 (build-40: 실제 agy는 탭)
    final row = RegExp(r'^([a-z0-9][a-z0-9.\-]*?[a-z0-9])(?:(?:\s+|(?=[A-Z]))(.+?))?\s*$');
    final list = <({String id, String label})>[];
    for (final raw in out.replaceAll('\r', '').split('\n')) {
      final line = raw.replaceAll(ansi, '').replaceAll(RegExp(r'^[^a-z0-9]+'), '');
      final m = row.firstMatch(line);
      if (m == null) continue;
      final id = m.group(1)!;
      if (!id.startsWith('gemini-') || id.contains('orchestrator')) continue;
      list.add((id: id, label: m.group(2) ?? id));
    }
    return list;
  }

  /// 시험용: --help 확인 결과 캐시를 비운다
  static void clearHelpCache() => _helpCache.clear();

  /// 모델을 부르지 않고 `agy --help`만 실행해 --settings(차례별 권한 제한) 지원 여부를 본다.
  /// 같은 실행 파일(경로·크기·수정 시각)이면 다시 실행하지 않는다. 확인할 수 없으면 지원하지 않는 것으로 본다.
  bool get settingsSupported {
    final exe = executable;
    if (exe == null) return false;
    String key;
    try {
      final st = File(exe).statSync();
      key = '$exe|${st.size}|${st.modified.millisecondsSinceEpoch}';
    } catch (_) {
      return false;
    }
    final hit = _helpCache[key];
    if (hit != null) return hit;
    var ok = false;
    try {
      final r = Process.runSync(exe, const ['--help'], environment: Map<String, String>.of(env)..removeWhere((k, _) => AgyAdapter.scrubbedEnv.contains(k.toUpperCase())), includeParentEnvironment: false, stdoutEncoding: utf8, stderrEncoding: utf8);
      ok = '${r.stdout}\n${r.stderr}'.contains('--settings');
    } catch (_) {
      ok = false;
    }
    _helpCache[key] = ok;
    return ok;
  }

  /// 실행할 수 없는 이유. 준비됐으면 null.
  String? get blocker {
    if (executable == null) return 'Antigravity CLI(agy)를 찾지 못했어요. 설치 후 agy를 한 번 실행해 로그인하고, kimteam.exe connect-agy 를 실행하세요';
    final c = adcReason ?? creditsOnReason ?? notSubscriptionReason ?? broadAccessReason;
    if (c != null) return c;
    if (!settingsSupported) return '설치된 agy가 --settings(차례별 권한 제한)를 지원하지 않아 Gemini(구독) 팀원을 끕니다. agy를 최신 버전으로 업데이트하세요';
    if (!confirmed) return 'Antigravity 크레딧 사용 끔(Never) 확인이 필요해요. 계정이나 인증 방식이 바뀌었으면 다시 확인해야 해요 (kimteam.exe connect-agy)';
    return null;
  }

  bool get ready => blocker == null;
}

/// Gemini(구독) 팀원 어댑터 — 공식 agy 헤드리스 모드
class AgyAdapter implements Adapter {
  static const usageNotice = '이 회의의 Gemini(구독) 팀원은 Antigravity 구독 사용량을 씁니다. 한도에 닿으면 추가 결제 없이 멈춰요.';

  /// 윈도우 명령줄 한도(32767자) 안에서 지시문에 쓸 수 있는 길이
  static const maxPromptChars = 30000;

  /// 이번 실행에만 적용되는 설정(--settings, 저장되지 않음): 모든 도구를 금지하고 크레딧 사용을 끈다.
  /// 공식 규칙상 deny가 사용자의 allow보다 우선한다. 회의 발언은 도구 없이 답만 하면 된다.
  /// (실기 확인: agy 1.5.26에서 폴더 밖 파일 읽기가 deny 규칙으로 차단되고 일반 질문에는 정상 답변)
  static const sessionSettings = {
    // agy 1.5.26 실기: --settings는 모르는 키가 있으면 실행을 거부한다 (useAiCredits는 모르는 키)
    'useG1Credits': false,
    'permissions': {
      'deny': ['read_file(*)', 'write_file(*)', 'command(*)', 'unsandboxed(*)', 'read_url(*)', 'execute_url(*)', 'mcp(*)'],
    },
  };

  /// 종량제 API·클라우드 경로로 빠지지 않도록 자식 프로세스에서 지우는 환경 변수
  static const scrubbedEnv = {
    'GEMINI_API_KEY',
    'GOOGLE_API_KEY',
    'GOOGLE_GENAI_API_KEY',
    'GOOGLE_GENAI_USE_VERTEXAI',
    'GOOGLE_APPLICATION_CREDENTIALS',
    'GOOGLE_CLOUD_PROJECT',
    'GOOGLE_CLOUD_LOCATION',
    'GCLOUD_PROJECT',
    'AGY_ADC_AUTH',
    'CLOUDSDK_CONFIG',
  };

  final AgySetup setup;
  final String? model;
  final void Function(String line)? log;

  AgyAdapter({required this.setup, this.model, this.log});

  @override
  Future<TurnResult> perform(TurnTask task) async {
    if (task.expired) return const Failed('마감 시각이 지나 agy를 실행하지 않았어요 (저장하지 않음)');
    final why = setup.blocker;
    if (why != null) return Unavailable(why);
    final exe = setup.executable!;
    // 사용자가 고른 모델: 지금 목록에 없으면 다른 모델로 바꾸지 않고 멈춘다 (fail-closed)
    final chosen = task.member.model ?? model;
    if (task.member.model != null && !setup.listModels().any((m) => m.id == task.member.model)) {
      return Unavailable('선택한 Gemini 모델 "${task.member.model}"을(를) 지금 agy에서 쓸 수 없어요. 다른 모델로 자동 전환하지 않아요. 새 회의에서 기본 모델을 고르세요');
    }
    const head = 'AI김팀장 회의에 참석한 Gemini 팀원으로서 아래 과업을 한국어로 수행하세요. '
        '도구(파일·명령·웹)는 쓰지 말고 답변만 작성하세요.';
    final prompt = '$head\n\n${task.instructions}';
    if (prompt.length > maxPromptChars) {
      // 긴 회의록 전달(표준 입력 방식)은 M3에서 다룬다
      return Failed('회의록이 너무 길어 agy에 넘길 수 없어요 (${prompt.length}자 > $maxPromptChars자)');
    }

    // 차례별 임시 격리 폴더: 이 차례의 지시문만 넣는다. 김팀장 데이터·DB·인증 경로는 넘기지 않는다.
    setup.paths.scratch.createSync(recursive: true);
    final work = setup.paths.scratch.createTempSync('turn-${task.turnId}-');
    Process? p;
    try {
      final left = task.deadline == null ? const Duration(minutes: 5) : task.deadline!.difference(DateTime.now());
      if (left <= Duration.zero) return const Failed('마감 시각이 지나 agy를 실행하지 않았어요 (저장하지 않음)');
      final args = [
        '-p',
        prompt,
        '--output-format',
        'json',
        '--print-timeout',
        '${left.inSeconds.clamp(1, 3600)}s',
        '--sandbox',
        '--disable-slash-commands',
        // 이번 실행에만: 모든 도구 금지 + 크레딧 사용 끔 (사용자의 agy 기본 설정은 바꾸지 않음)
        '--settings',
        jsonEncode(sessionSettings),
        if (chosen != null) ...['--model', chosen],
      ];
      // 종량제 API 키·클라우드 변수는 넘기지 않는다
      final childEnv = Map<String, String>.of(Platform.environment)..removeWhere((k, _) => scrubbedEnv.contains(k.toUpperCase()));
      // 셸 없이 인자 배열로 실행 (runInShell: false)
      p = await Process.start(exe, args,
          workingDirectory: work.path, runInShell: false, environment: childEnv, includeParentEnvironment: false);
      await p.stdin.close();
      final out = p.stdout.transform(utf8.decoder).join();
      final err = p.stderr.transform(utf8.decoder).join();

      // 실행을 시작했다: 이제부터 마감·취소로 끊으면 처리 여부를 알 수 없다.
      int? code;
      unawaited(p.exitCode.then<void>((c) {
        code = c;
      }));
      while (code == null) {
        if (task.expired) {
          await _killTree(p);
          log?.call('agy 차례 ${task.turnId}: 마감으로 프로세스 트리 종료');
          return const Uncertain('agy 실행 중 마감 시각이 지나 종료했어요. 처리 여부를 알 수 없어 다시 보내지 않아요');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final stdoutText = (await out).trim();
      final stderrText = (await err).trim();
      _logExit(task, code!, stderrText);
      return _interpret(code!, stdoutText, stderrText, chosen);
    } on ProcessException catch (e) {
      return Unavailable('agy를 실행하지 못했어요: ${e.message}');
    } finally {
      if (p != null) {
        // 혹시 남은 자식 프로세스가 구독 한도를 계속 쓰지 않게
        await _killTree(p);
      }
      try {
        work.deleteSync(recursive: true);
      } catch (_) {
        // 윈도우에서 파일 잠금이 늦게 풀리는 경우 한 번 더
        await Future<void>.delayed(const Duration(milliseconds: 300));
        try {
          work.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  }

  TurnResult _interpret(int code, String stdoutText, String stderrText, [String? chosen]) {
    Map<String, dynamic>? env;
    try {
      env = Map<String, dynamic>.from(jsonDecode(stdoutText));
    } catch (_) {}
    final status = '${env?['status'] ?? ''}';
    final errorText = '${env?['error'] ?? ''} $stderrText'.toLowerCase();
    if (_isLimit(errorText)) return LimitHit(detail: 'Antigravity 사용 한도 (${_short(env?['error'] ?? stderrText)})');
    if (errorText.contains('authentication required') || errorText.contains('not authenticated') || errorText.contains('login')) {
      if (code != 0 || status == 'ERROR') return const Unavailable('agy 로그인이 필요해요. 명령창에서 agy 를 실행해 로그인해 주세요');
    }
    if (env == null) {
      // 실행 옵션 오류(예: --settings의 모르는 키)는 모델을 부르기 전에 거부된 것: 결과 모름이 아니라 설정 문제로 멈춘다
      final optErr = RegExp(r'^error:\s*--[a-z-]+', caseSensitive: false).firstMatch(stderrText);
      if (code != 0 && optErr != null) {
        return Unavailable('agy가 실행 옵션을 거부했어요 (${_short(stderrText)}). agy 버전이 바뀌었을 수 있어요. 김팀장을 업데이트해 주세요');
      }
      if (code == 0 && stdoutText.isEmpty) return const Failed('agy가 빈 출력을 냈어요 (저장하지 않음)');
      // 결과 형식이 없이 끝남(비정상 종료): 처리 여부를 알 수 없다
      return Uncertain('agy가 결과 없이 종료됐어요 (종료 코드 $code). 처리 여부를 알 수 없어 다시 보내지 않아요');
    }
    if (code != 0 || status != 'SUCCESS') return Failed('agy 오류 (종료 코드 $code, 상태 $status): ${_short(env['error'] ?? stderrText)}');
    final text = '${env['response'] ?? ''}'.trim();
    if (text.isEmpty) return const Failed('agy가 빈 답을 냈어요 (저장하지 않음)');
    return Spoke(text, model: chosen ?? 'agy 기본 모델');
  }

  static bool _isLimit(String t) =>
      t.contains('usage limit') || t.contains('resource_exhausted') || t.contains('quota') || t.contains('rate limit') || t.contains('limit will reset');

  static String _short(Object? o) {
    final s = '$o'.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s.length > 200 ? '${s.substring(0, 200)}…' : s;
  }

  void _logExit(TurnTask task, int code, String stderrText) {
    if (code == 0 && stderrText.isEmpty) return;
    log?.call('agy 차례 ${task.turnId}: 종료 코드 $code · stderr: ${_short(stderrText)}');
  }

  /// 프로세스 트리 종료. 윈도우는 taskkill /T, 그 밖은 자식부터 종료한다.
  static Future<void> _killTree(Process p) async {
    try {
      if (Platform.isWindows) {
        await Process.run('taskkill', ['/PID', '${p.pid}', '/T', '/F']);
      } else {
        await Process.run('pkill', ['-KILL', '-P', '${p.pid}']);
        p.kill(ProcessSignal.sigkill);
      }
    } catch (_) {
      p.kill();
    }
  }
}
