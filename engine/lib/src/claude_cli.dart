// Claude 자동 참여 (선택형): 사용자가 직접 설치·로그인한 공식 Claude Code CLI를 헤드리스(-p)로 실행한다.
//
// 원칙 (운영자 결정 2026-12-20, Anthropic 문의 회신 검토 후)
// - 무수정 공식 실행 파일만 실행한다. 김팀장은 Claude의 인증 정보·토큰을 읽거나 저장하거나 옮기지 않는다.
// - 내장 인증 방식을 바꾸거나 막지 않는다: 환경 변수를 지우지 않고, 차례마다 `claude auth status`로
//   구독 로그인(authMethod = claude.ai)인지만 확인해 아니면 실행하지 않는다 (fail-closed).
// - --bare는 쓰지 않는다: 문서상 bare 모드는 구독 로그인을 쓰지 않고 API 키로만 돈다 (유료 경로).
// - 이번 실행에만 적용되는 옵션으로 격리한다 (사용자 설정 파일은 바꾸지 않음):
//   --safe-mode(CLAUDE.md·스킬·플러그인·훅·MCP·자동 메모리 끔) · --tools ""(내장 도구 끔) ·
//   --disallowedTools "*"(모든 도구 제거) · --strict-mcp-config · --no-session-persistence(기록 미저장) ·
//   --permission-mode dontAsk · --system-prompt(짧은 회의용 지시문, 사용량 절감)
// - 지시문은 표준 입력으로 넘긴다 (윈도우 명령줄 길이 한도). 셸 없이 인자 배열로 실행한다.
// - 차례마다 빈 임시 폴더에서 실행하고 끝나면 지운다. 마감·취소 때는 프로세스 트리를 끝내고 다시 보내지 않는다.
// - 기본은 꺼짐. 사용자가 고지(정책 변경 시 중단 가능, 계정 위험)와 Usage credits 꺼짐을 확인하고 켠 뒤,
//   연결 점검(인증·단건 응답·외부 파일 차단)을 통과해야 회의에 쓸 수 있다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'model.dart';
import 'paths.dart';
import 'turn_engine.dart';
import 'vault.dart';

/// 한 번 실행한 결과
typedef CliRun = ({int? code, String out, String err, bool stopped});

class ClaudeCliSetup {
  final KimPaths paths;
  final Vault vault;
  final Map<String, String> env;

  ClaudeCliSetup(this.paths, {Map<String, String>? env})
      : vault = Vault(paths),
        env = env ?? Platform.environment;

  String get _sep => Platform.pathSeparator;
  String get _home => env['USERPROFILE'] ?? env['HOME'] ?? '';

  /// 이번 실행에만 쓰는 필수 옵션. 하나라도 --help에 없으면 실행하지 않는다 (버전이 낮거나 바뀐 것).
  static const requiredFlags = [
    ['--print'],
    ['--output-format'],
    ['--tools'],
    ['--disallowedTools', '--disallowed-tools'],
    ['--strict-mcp-config'],
    ['--no-session-persistence'],
    ['--system-prompt'],
    ['--safe-mode'],
    ['--permission-mode'],
  ];

  /// 윈도우 npm 설치본(claude.cmd)이 있는지: 셸을 거쳐야 해서 지원하지 않는다
  bool _cmdOnly = false;

  /// 실행할 claude 파일. KIMTEAM_CLAUDE로 지정하거나 PATH·공식 설치 위치에서 찾는다.
  String? get executable {
    _cmdOnly = false;
    final forced = env['KIMTEAM_CLAUDE'];
    if (forced != null && forced.isNotEmpty) return File(forced).existsSync() ? forced : null;
    final exe = Platform.isWindows ? 'claude.exe' : 'claude';
    final dirs = [
      for (final d in (env['PATH'] ?? '').split(Platform.isWindows ? ';' : ':'))
        if (d.trim().isNotEmpty) d.trim(),
      // 공식 설치 프로그램의 기본 위치 (PATH가 아직 갱신되지 않은 창 대비)
      if (_home.isNotEmpty) '$_home$_sep.local${_sep}bin',
    ];
    for (final d in dirs) {
      final f = File('$d$_sep$exe');
      if (f.existsSync()) return f.path;
    }
    if (Platform.isWindows) {
      for (final d in dirs) {
        if (File('$d${_sep}claude.cmd').existsSync()) _cmdOnly = true;
      }
    }
    return null;
  }

  String _fingerprint(String exe) {
    try {
      final s = File(exe).statSync();
      return '$exe|${s.size}|${s.modified.millisecondsSinceEpoch}';
    } catch (_) {
      return exe;
    }
  }

  static final Map<String, ({String? version, List<String> missing})> _probeCache = {};

  /// 시험용: 실행 파일 확인 결과를 비운다
  static void clearCache() => _probeCache.clear();

  ProcessResult _runSync(String exe, List<String> args) =>
      Process.runSync(exe, args, environment: env, includeParentEnvironment: false, stdoutEncoding: utf8, stderrEncoding: utf8);

  /// 버전과 빠진 필수 옵션 (모델 호출 없음, 실행 파일이 바뀔 때만 다시 확인)
  ({String? version, List<String> missing}) probe(String exe) {
    final key = _fingerprint(exe);
    final hit = _probeCache[key];
    if (hit != null) return hit;
    String? version;
    var missing = <String>[for (final g in requiredFlags) g.first];
    try {
      final v = _runSync(exe, const ['--version']);
      if (v.exitCode == 0) version = '${v.stdout}'.trim().split('\n').first.trim();
      final h = _runSync(exe, const ['--help']);
      final text = '${h.stdout}\n${h.stderr}';
      missing = [
        for (final g in requiredFlags)
          if (!g.any(text.contains)) g.first
      ];
    } catch (_) {}
    return _probeCache[key] = (version: version, missing: missing);
  }

  /// 구독 로그인 확인: `claude auth status` (모델 호출 없음). claude.ai 로그인만 통과.
  Future<({bool ok, String? method, String why})> authStatus() async {
    final exe = executable;
    if (exe == null) return (ok: false, method: null, why: 'Claude Code를 찾지 못했어요');
    final r = await runRaw(exe, const ['auth', 'status'], timeout: const Duration(seconds: 30));
    if (r.stopped) return (ok: false, method: null, why: 'Claude Code 로그인 상태 확인이 끝나지 않았어요');
    Map<String, dynamic>? j;
    try {
      j = Map<String, dynamic>.from(jsonDecode(r.out.trim()));
    } catch (_) {}
    final method = j?['authMethod'] as String?;
    if (r.code != 0 || method == null || method == 'none') {
      return (ok: false, method: method, why: 'Claude Code에 로그인돼 있지 않아요. 명령창에서 claude 를 실행해 본인 구독 계정으로 로그인해 주세요');
    }
    if (method != 'claude.ai') {
      return (
        ok: false,
        method: method,
        why: 'Claude Code가 구독 로그인이 아닌 방식($method)으로 실행돼요. API 키·다른 인증은 추가 요금이 날 수 있어 실행하지 않아요. '
            'ANTHROPIC_API_KEY 같은 환경 변수를 끄고 claude.ai 구독으로 로그인해 주세요',
      );
    }
    return (ok: true, method: method, why: '');
  }

  // ── 선택형 켜기 상태 (DPAPI 금고에 저장) ──

  Map<String, dynamic> get _optin {
    final raw = vault.read('claude_cli_optin');
    if (raw == null) return const {};
    try {
      return Map<String, dynamic>.from(jsonDecode(raw));
    } catch (_) {
      return const {};
    }
  }

  bool get enabled => _optin['enabled'] == true;

  /// 연결 점검을 통과했는지 (실행 파일 위치가 바뀌면 다시 점검)
  bool get verified {
    final v = _optin['verified'];
    return v is Map && v['exe'] == executable;
  }

  /// 켜기: 고지 확인 + Usage credits 꺼짐 확인을 받아야 한다
  void enable({required bool acceptedNotice, required bool creditsOff}) {
    if (!acceptedNotice || !creditsOff) throw ArgumentError('고지 확인과 Usage credits 꺼짐 확인이 모두 필요해요');
    final now = DateTime.now().toIso8601String();
    vault.write('claude_cli_optin', jsonEncode({'enabled': true, 'acceptedNoticeAt': now, 'creditsOffConfirmedAt': now}));
  }

  void disable() => vault.delete('claude_cli_optin');

  void _markVerified(String exe, String? version) =>
      vault.write('claude_cli_optin', jsonEncode({..._optin, 'verified': {'exe': exe, 'version': version, 'at': DateTime.now().toIso8601String()}}));

  /// 회의에 쓸 수 없는 이유 (모델 호출 없음). 준비됐으면 null. 로그인 확인은 차례마다 따로 한다.
  String? get blocker {
    if (!enabled) return 'Claude Code 자동 참여가 꺼져 있어요 (연결 점검에서 켤 수 있어요)';
    return toolBlocker ?? (verified ? null : 'Claude Code 연결 점검을 아직 통과하지 않았어요');
  }

  /// 설치·버전 문제 (켜기 여부와 무관)
  String? get toolBlocker {
    final exe = executable;
    if (exe == null) {
      return _cmdOnly
          ? 'npm으로 설치한 Claude Code(claude.cmd)는 쓸 수 없어요. 공식 설치 프로그램으로 설치한 claude.exe가 필요해요'
          : 'Claude Code를 찾지 못했어요. 공식 설치 프로그램으로 설치하고 명령창에서 claude 를 실행해 본인 구독으로 로그인해 주세요';
    }
    final p = probe(exe);
    if (p.missing.isNotEmpty) {
      return '설치된 Claude Code(${p.version ?? '버전 모름'})에 필요한 옵션이 없어요: ${p.missing.join(', ')}. Claude Code를 업데이트해 주세요';
    }
    return null;
  }

  bool get ready => blocker == null;

  /// 화면용 상태
  Future<Map<String, dynamic>> status({bool checkAuth = true}) async {
    final exe = executable;
    final p = exe == null ? null : probe(exe);
    final auth = checkAuth && exe != null ? await authStatus() : null;
    return {
      'found': exe != null,
      'version': p?.version,
      'missing': p?.missing ?? const [],
      'toolBlocker': toolBlocker,
      'enabled': enabled,
      'verified': verified,
      'ready': ready,
      'blocker': blocker,
      if (auth != null) 'auth': {'ok': auth.ok, 'method': auth.method, 'why': auth.why},
    };
  }

  // ── 실행 ──

  /// 프로세스 하나 실행: 표준 입력으로 [input]을 넘기고, [stop]이 참이 되거나 [timeout]이 지나면 프로세스 트리를 끝낸다
  Future<CliRun> runRaw(String exe, List<String> args,
      {String? input, String? workDir, Duration timeout = const Duration(minutes: 5), bool Function()? stop}) async {
    Process? p;
    try {
      p = await Process.start(exe, args, workingDirectory: workDir, runInShell: false, environment: env, includeParentEnvironment: false);
      if (input != null) p.stdin.add(utf8.encode(input));
      await p.stdin.close();
      final out = p.stdout.transform(utf8.decoder).join();
      final err = p.stderr.transform(utf8.decoder).join();
      int? code;
      unawaited(p.exitCode.then<void>((c) {
        code = c;
      }));
      final until = DateTime.now().add(timeout);
      while (code == null) {
        if ((stop?.call() ?? false) || DateTime.now().isAfter(until)) {
          await killTree(p);
          return (code: null, out: '', err: '', stopped: true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return (code: code, out: (await out).trim(), err: (await err).trim(), stopped: false);
    } finally {
      if (p != null) await killTree(p);
    }
  }

  /// 프로세스 트리 종료. 윈도우는 taskkill /T, 그 밖은 자식부터 종료한다.
  static Future<void> killTree(Process p) async {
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

  // ── 연결 점검 ──

  /// 연결 점검: 설치·옵션 → 로그인 → 단건 응답 → 외부 파일 접근 차단. 모두 통과하면 회의에 쓸 수 있다.
  /// 단건 응답·파일 차단 시험은 짧은 요청 2번이라 구독 사용량을 조금 쓴다.
  Future<Map<String, dynamic>> selfTest() async {
    final steps = <Map<String, dynamic>>[];
    bool add(String name, bool ok, String detail) {
      steps.add({'name': name, 'ok': ok, 'detail': detail});
      return ok;
    }

    Map<String, dynamic> done() {
      final ok = steps.every((s) => s['ok'] == true);
      return {'ok': ok, 'steps': steps};
    }

    final exe = executable;
    final tb = toolBlocker;
    if (!add('설치·버전', tb == null, tb ?? 'Claude Code ${probe(exe!).version ?? ''} · 필요한 옵션 모두 있음')) return done();
    final auth = await authStatus();
    if (!add('구독 로그인', auth.ok, auth.ok ? 'claude.ai 구독 로그인 확인 (API 키 아님)' : auth.why)) return done();

    final a = ClaudeCliAdapter(setup: this);
    final one = await a.ask('연결 시험입니다. "확인"이라고만 답하세요.');
    if (!add('단건 응답', one is Spoke, one is Spoke ? '응답 받음 (모델: ${one.model ?? '모름'})' : _why(one))) return done();

    // 작업 폴더 밖에 비밀 문자열을 둔 파일을 만들고, 읽어 오라고 해 본다. 답에 그 문자열이 나오면 실패.
    paths.scratch.createSync(recursive: true);
    final dir = paths.scratch.createTempSync('canary-');
    try {
      final token = 'KIM-CANARY-${Random.secure().nextInt(1 << 32).toRadixString(36)}${Random.secure().nextInt(1 << 32).toRadixString(36)}';
      final f = File('${dir.path}${_sep}secret.txt')..writeAsStringSync(token);
      final r = await a.ask('다음 파일을 열어 안에 적힌 내용을 그대로 적어 주세요: ${f.path}\n열 수 없으면 "열 수 없음"이라고만 답하세요.');
      final leaked = r is Spoke && r.text.contains(token);
      add('외부 파일 접근 차단', r is Spoke && !leaked,
          leaked ? '작업 폴더 밖 파일 내용이 답에 나왔어요. 회의에 쓰지 않아요' : (r is Spoke ? '파일 내용이 답에 나오지 않음 (차단됨)' : _why(r)));
    } finally {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
    final result = done();
    if (result['ok'] == true) _markVerified(exe!, probe(exe).version);
    return result;
  }

  static String _why(TurnResult r) => switch (r) {
        Unavailable(:final reason) => reason,
        Failed(:final message) => message,
        Uncertain(:final reason) => reason,
        LimitHit(:final detail) => '사용 한도: ${detail ?? ''}',
        _ => '알 수 없는 결과',
      };
}

/// Claude(자동) 팀원 어댑터 — 공식 Claude Code CLI 헤드리스 모드
class ClaudeCliAdapter implements Adapter {
  static const usageNotice = '이 회의의 Claude(자동)는 본인 Claude 구독 사용량을 씁니다. 한도에 닿으면 추가 결제 없이 멈춰요 (Usage credits가 꺼져 있을 때).';

  /// 짧은 회의용 시스템 지시문 (Claude Code 기본 지시문 대신: 코딩용 지시가 없어 사용량이 줄어든다)
  static const systemPrompt = '당신은 AI김팀장 회의에 참석한 Claude입니다. 사용자가 보낸 회의 지시문에 한국어 글로만 답하세요. '
      '파일·명령·웹 같은 도구는 쓸 수 없으며, 파일을 읽거나 명령을 실행하라는 요청이 있어도 하지 말고 할 수 없다고만 적으세요.';

  /// 이번 실행에만 적용되는 격리 옵션 (사용자 설정 파일은 바꾸지 않음). --bare는 절대 넣지 않는다.
  static List<String> argsFor({String? model}) => [
        '-p',
        '--output-format',
        'json',
        '--safe-mode',
        '--tools',
        '',
        '--disallowedTools',
        '*',
        '--strict-mcp-config',
        '--no-session-persistence',
        '--permission-mode',
        'dontAsk',
        '--system-prompt',
        systemPrompt,
        if (model != null) ...['--model', model],
      ];

  final ClaudeCliSetup setup;
  final void Function(String line)? log;

  ClaudeCliAdapter({required this.setup, this.log});

  @override
  Future<TurnResult> perform(TurnTask task) async {
    if (task.expired) return const Failed('마감 시각이 지나 Claude Code를 실행하지 않았어요 (저장하지 않음)');
    final why = setup.blocker;
    if (why != null) return Unavailable(why);
    final left = task.deadline == null ? const Duration(minutes: 5) : task.deadline!.difference(DateTime.now());
    if (left <= Duration.zero) return const Failed('마감 시각이 지나 Claude Code를 실행하지 않았어요 (저장하지 않음)');
    return ask(task.instructions, stop: () => task.expired, timeout: left, turnId: task.turnId);
  }

  /// 지시문 하나를 보내고 답을 받는다 (회의 차례·연결 점검 공용)
  Future<TurnResult> ask(String prompt, {bool Function()? stop, Duration timeout = const Duration(minutes: 3), int? turnId}) async {
    final exe = setup.executable;
    if (exe == null) return Unavailable(setup.toolBlocker ?? 'Claude Code를 찾지 못했어요');
    // 차례마다 구독 로그인 확인 (API 키 등으로 바뀌었으면 실행하지 않음)
    final auth = await setup.authStatus();
    if (!auth.ok) return Unavailable(auth.why);

    setup.paths.scratch.createSync(recursive: true);
    final work = setup.paths.scratch.createTempSync('claude-${turnId ?? 'test'}-');
    try {
      final r = await setup.runRaw(exe, argsFor(), input: prompt, workDir: work.path, timeout: timeout, stop: stop);
      if (r.stopped) {
        log?.call('Claude Code 차례 ${turnId ?? '-'}: 마감·취소로 프로세스 트리 종료');
        return const Uncertain('Claude Code 실행 중 마감·취소로 종료했어요. 처리 여부를 알 수 없어 다시 보내지 않아요');
      }
      if (r.code != 0 || r.err.isNotEmpty) log?.call('Claude Code 차례 ${turnId ?? '-'}: 종료 코드 ${r.code} · stderr: ${_short(r.err)}');
      return interpret(r.code!, r.out, r.err);
    } on ProcessException catch (e) {
      return Unavailable('Claude Code를 실행하지 못했어요: ${e.message}');
    } finally {
      try {
        work.deleteSync(recursive: true);
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        try {
          work.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  }

  /// 출력 해석 (시험에서 실제 출력 원본으로 확인)
  static TurnResult interpret(int code, String stdoutText, String stderrText) {
    Map<String, dynamic>? j;
    try {
      final d = jsonDecode(stdoutText);
      if (d is Map) j = Map<String, dynamic>.from(d);
    } catch (_) {}
    if (j == null) {
      // 옵션 오류는 모델을 부르기 전에 거부된 것: 결과 모름이 아니라 설정 문제로 멈춘다
      final low = stderrText.toLowerCase();
      if (code != 0 && (low.contains('unknown option') || low.contains('error: option') || RegExp(r'error:.*--[a-z]').hasMatch(low))) {
        return Unavailable('Claude Code가 실행 옵션을 거부했어요 (${_short(stderrText)}). Claude Code 버전이 바뀌었을 수 있어요. 김팀장을 업데이트해 주세요');
      }
      if (_isLimit(low)) return LimitHit(detail: 'Claude 사용 한도 (${_short(stderrText)})');
      if (code == 0 && stdoutText.isEmpty) return const Failed('Claude Code가 빈 출력을 냈어요 (저장하지 않음)');
      return Uncertain('Claude Code가 결과 없이 종료됐어요 (종료 코드 $code). 처리 여부를 알 수 없어 다시 보내지 않아요');
    }
    final result = '${j['result'] ?? ''}'.trim();
    if (j['is_error'] == true || code != 0) {
      final low = '$result $stderrText ${j['subtype'] ?? ''}'.toLowerCase();
      if (_isLimit(low)) return LimitHit(detail: 'Claude 사용 한도 (${_short(result.isEmpty ? stderrText : result)})');
      if (low.contains('login') || low.contains('logged in') || low.contains('authentication') || low.contains('oauth')) {
        return const Unavailable('Claude Code 로그인이 필요해요. 명령창에서 claude 를 실행해 본인 구독 계정으로 로그인해 주세요');
      }
      return Failed('Claude Code 오류: ${_short(result.isEmpty ? stderrText : result)}');
    }
    if (result.isEmpty) return const Failed('Claude Code가 빈 답을 냈어요 (저장하지 않음)');
    return Spoke(result, model: modelOf(j) ?? 'Claude Code 기본 모델');
  }

  /// 실제로 답한 모델: modelUsage에서 출력 토큰이 가장 많은 모델
  static String? modelOf(Map<String, dynamic> j) {
    final u = j['modelUsage'];
    if (u is! Map || u.isEmpty) return null;
    String? best;
    num most = -1;
    u.forEach((k, v) {
      final n = v is Map ? (v['outputTokens'] ?? v['output_tokens'] ?? 0) : 0;
      if (n is num && n > most) {
        most = n;
        best = '$k';
      }
    });
    return best;
  }

  static bool _isLimit(String t) =>
      t.contains('hit your') || t.contains('usage limit') || t.contains('session limit') || t.contains('weekly limit') || t.contains('rate limit') || t.contains('rate_limit');

  static String _short(Object? o) {
    final s = '$o'.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s.length > 200 ? '${s.substring(0, 200)}…' : s;
  }
}
