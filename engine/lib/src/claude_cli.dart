// Claude 자동 참여 (선택형): 사용자가 직접 설치·로그인한 공식 Claude Code CLI를 헤드리스(-p)로 실행한다.
//
// 원칙 (운영자 결정 2026-12-20, Anthropic 문의 회신 검토 후)
// - 무수정 공식 실행 파일만 실행한다. 김팀장은 Claude의 인증 정보·토큰을 읽거나 저장하거나 옮기지 않는다.
// - 내장 인증 방식을 바꾸거나 막지 않는다: 환경 변수·설정을 지우거나 고치지 않고, 구독 외 경로가 보이면 멈춘다.
// - --bare는 쓰지 않는다: 문서상 bare 모드는 구독 로그인을 쓰지 않고 API 키로만 돈다 (유료 경로).
// - 이번 실행에만 적용되는 옵션으로 격리한다 (사용자 설정 파일은 바꾸지 않음):
//   --safe-mode(CLAUDE.md·스킬·플러그인·훅·MCP·자동 메모리 끔) · --tools ""(내장 도구 끔) ·
//   --disallowedTools "*"(모든 도구 제거) · --strict-mcp-config · --no-session-persistence(기록 미저장) ·
//   --permission-mode dontAsk · --system-prompt(짧은 회의용 지시문, 사용량 절감)
// - 지시문은 표준 입력으로 넘긴다 (윈도우 명령줄 길이 한도). 셸 없이 인자 배열로 실행한다.
// - 차례마다 빈 임시 폴더에서 실행하고 끝나면 지운다. 마감·취소 때는 프로세스 트리를 끝내고 다시 보내지 않는다.
// - 기본은 꺼짐. 사용자가 고지(정책 변경 시 중단 가능, 계정 위험)와 Usage credits 꺼짐을 확인하고 켠 뒤,
//   연결 점검(인증·단건 응답·외부 파일 차단)을 통과해야 회의에 쓸 수 있다.
//
// build-43 안전장치 (김팀장 개발 회의 #1 결론)
// - 과금 경로: ANTHROPIC_BASE_URL·ANTHROPIC_AUTH_TOKEN 등은 환경 변수·설정 env 어디에 있든 감지 즉시 정지 (claude_guard.dart)
// - 버전·계정이 바뀌면 연결 점검을 다시 통과할 때까지 발언하지 않는다. 계정 식별값을 못 얻으면 계정 변경과 같이 본다.
// - 계정 식별값은 원문 대신 해시로만 저장한다. 식별값 확인 전에는 Usage credits 확인을 저장하지 않는다.
// - 로그인 만료 15분 전부터 다시 확인하고, 만료돼 있으면(재확인 실패) 그때만 멈춘다. 회의 발언은 보존된다.
// - 윈도우에서는 공식 설치 위치의 claude.exe만 실행하고 전체 경로를 보여 준다. 디지털 서명은 확인해 보고만 한다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart' show SHA256Digest;

import 'claude_guard.dart';
import 'model.dart';
import 'paths.dart';
import 'turn_engine.dart';
import 'vault.dart';

/// 한 번 실행한 결과
typedef CliRun = ({int? code, String out, String err, bool stopped});

/// 로그인 상태 확인 결과. [account]는 계정 식별값의 해시 (원문은 저장하지 않음), 못 얻으면 null.
typedef CliAuth = ({bool ok, String? method, String why, String? account, DateTime? expiresAt});

class ClaudeCliSetup {
  final KimPaths paths;
  final Vault vault;
  final Map<String, String> env;

  /// 관리 설정 파일 폴더 (시험에서 바꿔 끼움)
  final String? managedDir;

  /// 정책 레지스트리 읽기 (시험에서 바꿔 끼움)
  final List<RegistryRead> Function() registry;

  /// 지금 시각 (시험에서 바꿔 끼움)
  final DateTime Function() now;

  ClaudeCliSetup(this.paths, {Map<String, String>? env, String? managedDir, List<RegistryRead> Function()? registry, DateTime Function()? now})
      : vault = Vault(paths),
        env = env ?? Platform.environment,
        managedDir = managedDir ?? _defaultManagedDir(),
        registry = registry ?? ClaudeGuard.readWindowsRegistry,
        now = now ?? DateTime.now;

  static String? _defaultManagedDir() {
    if (Platform.isWindows) return r'C:\Program Files\ClaudeCode';
    if (Platform.isMacOS) return '/Library/Application Support/ClaudeCode';
    if (Platform.isLinux) return '/etc/claude-code';
    return null;
  }

  String get _sep => Platform.pathSeparator;
  String get _home => env['USERPROFILE'] ?? env['HOME'] ?? '';

  /// 사용자 설정 폴더: CLAUDE_CONFIG_DIR이 있으면 그 폴더, 없으면 ~/.claude
  String get configDir {
    final c = env['CLAUDE_CONFIG_DIR'];
    return c != null && c.isNotEmpty ? c : '$_home$_sep.claude';
  }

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

  /// 만료 몇 분 전부터 다시 확인할지
  static const expiryRecheck = Duration(minutes: 15);

  /// 윈도우 npm 설치본(claude.cmd)이 있는지: 셸을 거쳐야 해서 지원하지 않는다
  bool _cmdOnly = false;

  /// 윈도우 공식 설치 위치 (공식 설치 스크립트 · WinGet)
  List<String> get _trustedDirs => [
        if (_home.isNotEmpty) '$_home$_sep.local${_sep}bin',
        if (env['LOCALAPPDATA'] != null) '${env['LOCALAPPDATA']}${_sep}Microsoft${_sep}WinGet',
      ];

  /// 실행할 claude 파일. KIMTEAM_CLAUDE로 지정하거나 PATH·공식 설치 위치에서 찾는다.
  String? get executable {
    _cmdOnly = false;
    final forced = env['KIMTEAM_CLAUDE'];
    if (forced != null && forced.isNotEmpty) return File(forced).existsSync() ? forced : null;
    final exe = Platform.isWindows ? 'claude.exe' : 'claude';
    final dirs = [
      for (final d in (env['PATH'] ?? '').split(Platform.isWindows ? ';' : ':'))
        if (d.trim().isNotEmpty) d.trim(),
      // 공식 설치 프로그램·WinGet의 기본 위치 (PATH에 없어도 찾는다)
      if (_home.isNotEmpty) '$_home$_sep.local${_sep}bin',
      if (env['LOCALAPPDATA'] != null) '${env['LOCALAPPDATA']}${_sep}Microsoft${_sep}WinGet${_sep}Links',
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

  /// 윈도우: 공식 설치 위치 밖의 claude.exe는 실행하지 않는다 (서명 확인이 필수가 되기 전까지의 기본 방어)
  bool _trusted(String exe) {
    if (!Platform.isWindows) return true;
    final p = exe.toLowerCase();
    return _trustedDirs.any((d) => p.startsWith('${d.toLowerCase()}$_sep'));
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
  static final Map<String, Map<String, dynamic>> _signatureCache = {};

  /// 시험용: 실행 파일 확인 결과를 비운다
  static void clearCache() {
    _probeCache.clear();
    _signatureCache.clear();
  }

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

  /// 윈도우: claude.exe 디지털 서명 (확인·보고만, 차단 조건 아님)
  Map<String, dynamic> signature(String exe) {
    if (!Platform.isWindows) return const {'status': '확인 안 함 (윈도우 아님)'};
    final key = _fingerprint(exe);
    final hit = _signatureCache[key];
    if (hit != null) return hit;
    Map<String, dynamic> r;
    try {
      final path = exe.replaceAll("'", "''");
      final p = Process.runSync('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        "\$s = Get-AuthenticodeSignature -LiteralPath '$path'; \$s.Status.ToString(); if (\$s.SignerCertificate) { \$s.SignerCertificate.Subject }",
      ]);
      final lines = '${p.stdout}'.trim().split(RegExp(r'\r?\n'));
      r = {'status': lines.isNotEmpty ? lines.first.trim() : '알 수 없음', if (lines.length > 1) 'subject': lines[1].trim()};
    } catch (_) {
      r = {'status': '확인 실패'};
    }
    return _signatureCache[key] = r;
  }

  // ── 과금 경로 점검 ──

  GuardResult? _guard;
  DateTime? _guardAt;

  /// 과금 경로 점검 (30초 동안 결과를 재사용). [fresh]면 다시 읽는다.
  GuardResult guard({bool fresh = false}) {
    final at = _guardAt;
    if (!fresh && _guard != null && at != null && now().difference(at) < const Duration(seconds: 30)) return _guard!;
    _guardAt = now();
    return _guard = ClaudeGuard.check(env: env, configDir: configDir, managedDir: managedDir, registry: registry);
  }

  // ── 로그인 ──

  /// 계정 식별값으로 쓰는 auth status 항목 (있는 것만)
  static const _idKeys = ['email', 'emailAddress', 'accountEmail', 'accountUuid', 'userId', 'orgId', 'orgUuid', 'organizationUuid', 'organizationId'];

  /// 계정 식별값 해시. 원문은 저장하지 않는다. 식별값이 하나도 없으면 null.
  static String? accountHash(Map<String, dynamic> j) {
    final found = <String>[];
    void scan(Map m, String at) {
      for (final k in _idKeys) {
        final v = m[k];
        if (v is String && v.isNotEmpty) found.add('$at$k=$v');
      }
    }

    scan(j, '');
    for (final k in const ['account', 'organization', 'oauthAccount']) {
      final m = j[k];
      if (m is Map) scan(m, '$k.');
    }
    if (found.isEmpty) return null;
    found.sort();
    final d = SHA256Digest().process(Uint8List.fromList(utf8.encode('kimteam-claude-account-v1|${found.join('|')}')));
    return [for (final b in d.take(16)) b.toRadixString(16).padLeft(2, '0')].join();
  }

  static DateTime? _time(Object? v) {
    if (v is String) return DateTime.tryParse(v);
    if (v is num) {
      // 초 또는 밀리초 단위
      final ms = v > 100000000000 ? v.toInt() : (v * 1000).toInt();
      return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    }
    return null;
  }

  /// 구독 로그인 확인: `claude auth status` (모델 호출 없음). claude.ai 로그인만 통과.
  Future<CliAuth> authStatus() async {
    final exe = executable;
    if (exe == null) return (ok: false, method: null, why: 'Claude Code를 찾지 못했어요', account: null, expiresAt: null);
    final r = await runRaw(exe, const ['auth', 'status'], timeout: const Duration(seconds: 30));
    if (r.stopped) return (ok: false, method: null, why: 'Claude Code 로그인 상태 확인이 끝나지 않았어요', account: null, expiresAt: null);
    Map<String, dynamic>? j;
    try {
      j = Map<String, dynamic>.from(jsonDecode(r.out.trim()));
    } catch (_) {}
    final method = j?['authMethod'] as String?;
    final account = j == null ? null : accountHash(j);
    final expiresAt = _time(j?['loginExpiresAt']);
    if (r.code != 0 || method == null || method == 'none') {
      return (
        ok: false,
        method: method,
        why: 'Claude Code에 로그인돼 있지 않아요. "로그인 창 열기"로 본인 구독 계정에 로그인해 주세요',
        account: account,
        expiresAt: expiresAt,
      );
    }
    if (method != 'claude.ai') {
      return (
        ok: false,
        method: method,
        why: 'Claude Code가 구독 로그인이 아닌 방식($method)으로 실행돼요. API 키·다른 인증은 추가 요금이 날 수 있어 실행하지 않아요. '
            '해당 설정을 끄고 claude.ai 구독으로 로그인해 주세요',
        account: account,
        expiresAt: expiresAt,
      );
    }
    return (ok: true, method: method, why: '', account: account, expiresAt: expiresAt);
  }

  // ── 선택형 켜기 상태 (DPAPI 금고에 저장, 계정은 해시만) ──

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

  /// Usage credits 꺼짐을 확인받은 계정 (해시)
  String? get confirmedAccount => _optin['account'] as String?;

  /// 연결 점검을 통과한 실행 파일·버전·계정
  Map<String, dynamic>? get _verified {
    final v = _optin['verified'];
    return v is Map ? Map<String, dynamic>.from(v) : null;
  }

  /// 연결 점검이 지금 실행 파일·버전에 대해 유효한지 (계정은 차례마다 따로 확인)
  bool get verified {
    final v = _verified;
    final exe = executable;
    if (v == null || exe == null || v['exe'] != exe) return false;
    return v['version'] == probe(exe).version;
  }

  /// 켜기: 고지 확인 + Usage credits 꺼짐 확인 + 계정 식별값 확인이 모두 필요하다.
  /// 계정 식별값을 얻지 못하면 확인 결과를 저장하지 않는다.
  Future<void> enable({required bool acceptedNotice, required bool creditsOff}) async {
    if (!acceptedNotice || !creditsOff) throw ArgumentError('고지 확인과 Usage credits 꺼짐 확인이 모두 필요해요');
    final auth = await authStatus();
    if (!auth.ok) throw StateError(auth.why);
    final account = auth.account;
    if (account == null) {
      throw StateError('Claude Code 계정 식별값을 확인하지 못해 켤 수 없어요. 어느 계정의 Usage credits를 확인했는지 알 수 없기 때문이에요');
    }
    final at = now().toIso8601String();
    vault.write('claude_cli_optin', jsonEncode({'enabled': true, 'acceptedNoticeAt': at, 'creditsOffConfirmedAt': at, 'account': account}));
  }

  void disable() => vault.delete('claude_cli_optin');

  void _markVerified(String exe, String? version, String account) =>
      vault.write('claude_cli_optin', jsonEncode({..._optin, 'verified': {'exe': exe, 'version': version, 'account': account, 'at': now().toIso8601String()}}));

  /// 회의에 쓸 수 없는 이유 (모델 호출 없음). 준비됐으면 null. 로그인·계정은 차례마다 따로 확인한다.
  String? get blocker {
    if (!enabled) return 'Claude Code 자동 참여가 꺼져 있어요 (연결 점검에서 켤 수 있어요)';
    final t = toolBlocker;
    if (t != null) return t;
    final g = guard();
    if (!g.ok) return _guardWhy(g);
    final v = _verified;
    if (v == null) return 'Claude Code 연결 점검을 아직 통과하지 않았어요';
    if (!verified) return 'Claude Code가 바뀌었어요 (버전·위치). 연결 점검을 다시 통과할 때까지 Claude 자동 참여를 멈춰요';
    return null;
  }

  static String _guardWhy(GuardResult g) =>
      '구독 외 과금 경로가 될 수 있는 설정이 있어 실행하지 않아요: ${g.stop.join(', ')}. 해당 설정을 끈 뒤 다시 확인해 주세요 (김팀장은 설정을 고치지 않아요)';

  /// 설치·버전·위치 문제 (켜기 여부와 무관)
  String? get toolBlocker {
    final exe = executable;
    if (exe == null) {
      return _cmdOnly
          ? 'npm으로 설치한 Claude Code(claude.cmd)는 쓸 수 없어요. 공식 설치 프로그램으로 설치한 claude.exe가 필요해요'
          : 'Claude Code를 찾지 못해 켤 수 없어요. 공식 설치 프로그램으로 설치한 뒤 "로그인 창 열기"로 로그인해 주세요';
    }
    if (!_trusted(exe)) return '공식 설치 위치가 아닌 Claude Code예요 ($exe). 공식 설치 프로그램이나 WinGet으로 설치한 claude.exe만 실행해요';
    final p = probe(exe);
    if (p.missing.isNotEmpty) {
      return '설치된 Claude Code(${p.version ?? '버전 모름'})에 필요한 옵션이 없어요: ${p.missing.join(', ')}. Claude Code를 업데이트해 주세요';
    }
    return null;
  }

  bool get ready => blocker == null;

  /// 화면용 상태 (환경 변수·설정은 이름만)
  Future<Map<String, dynamic>> status({bool checkAuth = true}) async {
    final exe = executable;
    final p = exe == null ? null : probe(exe);
    final auth = checkAuth && exe != null ? await authStatus() : null;
    final g = guard(fresh: true);
    final v = _verified;
    final confirmed = confirmedAccount;
    return {
      'found': exe != null,
      'path': exe,
      'version': p?.version,
      'missing': p?.missing ?? const [],
      'toolBlocker': toolBlocker,
      'guardStop': g.stop,
      'guardNotice': g.notice,
      'enabled': enabled,
      'verified': verified,
      'verifiedVersion': v?['version'],
      'ready': ready,
      'blocker': blocker,
      'loginRunning': _loginRunning,
      if (exe != null && Platform.isWindows) 'signature': signature(exe),
      if (auth != null)
        'auth': {
          'ok': auth.ok,
          'method': auth.method,
          'why': auth.why,
          'accountKnown': auth.account != null,
          // 켜 둔 뒤 계정이 바뀌었거나 식별값을 못 얻으면 Usage credits를 다시 확인받아야 한다
          'accountChanged': enabled && (auth.account == null || auth.account != confirmed),
          if (auth.expiresAt != null) 'expiresInMinutes': auth.expiresAt!.difference(now()).inMinutes,
        },
    };
  }

  /// 차례 직전 확인: 과금 경로 → 로그인 → 계정 → 만료. 통과하면 null, 아니면 멈출 이유.
  Future<String?> preflight() async {
    final g = guard(fresh: true);
    if (!g.ok) return _guardWhy(g);
    // 버전은 차례마다 직접 확인한다 (같은 위치의 실행 파일이 자동 업데이트될 수 있음)
    final exe = executable;
    if (exe == null) return toolBlocker ?? 'Claude Code를 찾지 못했어요';
    final ver = await runRaw(exe, const ['--version'], timeout: const Duration(seconds: 30));
    final now0 = ver.code == 0 ? ver.out.split('\n').first.trim() : null;
    if (now0 == null || now0 != _verified?['version']) {
      _probeCache.removeWhere((k, _) => k.startsWith('$exe|'));
      return 'Claude Code가 바뀌었어요 (버전 ${now0 ?? '확인 실패'}). 연결 점검을 다시 통과할 때까지 Claude 자동 참여를 멈춰요';
    }
    var auth = await authStatus();
    if (!auth.ok) return auth.why;
    if (auth.account == null) return 'Claude Code 계정 식별값을 확인하지 못했어요. 계정이 바뀐 것과 같이 보고 멈춰요. 연결 점검 화면에서 다시 켜고 점검해 주세요';
    if (auth.account != confirmedAccount || _verified?['account'] != auth.account) {
      return 'Claude Code 계정이 바뀌었어요. 연결 점검 화면에서 Usage credits 꺼짐을 다시 확인하고 점검을 통과해야 해요';
    }
    final exp = auth.expiresAt;
    if (exp != null && exp.isBefore(now().add(expiryRecheck))) {
      // 만료 15분 전부터는 한 번 더 확인한다 (자동 갱신됐으면 통과)
      auth = await authStatus();
      if (!auth.ok) return auth.why;
      final again = auth.expiresAt;
      if (again != null && !again.isAfter(now())) {
        return 'Claude Code 로그인이 만료됐어요. "로그인 창 열기"로 다시 로그인한 뒤 회의를 이어 가세요 (지금까지의 발언은 그대로예요)';
      }
    }
    return null;
  }

  // ── 로그인 창 ──

  bool _loginRunning = false;

  /// 윈도우: 공식 claude.exe를 새 명령창으로 띄워 Anthropic 로그인 화면을 그대로 쓴다 (김팀장은 입력·출력을 보지 않음).
  /// 창이 닫히면 [onClosed]가 불린다 (화면이 상태를 다시 확인).
  Future<String?> openLogin({void Function()? onClosed}) async {
    if (!Platform.isWindows) return '로그인 창은 윈도우에서만 열 수 있어요';
    if (_loginRunning) return null;
    final exe = executable;
    if (exe == null) return toolBlocker;
    if (!_trusted(exe)) return toolBlocker;
    paths.scratch.createSync(recursive: true);
    // 빈 폴더에서 띄운다 ("이 폴더를 신뢰하나요?"가 나와도 빈 폴더라 영향 없음)
    final dir = Directory('${paths.scratch.path}${_sep}login')..createSync(recursive: true);
    final p = await Process.start('cmd.exe', ['/c', 'start', '/wait', 'Claude Code 로그인', exe], workingDirectory: dir.path, runInShell: false);
    _loginRunning = true;
    unawaited(p.exitCode.then<void>((_) {
      _loginRunning = false;
      _guard = null;
      onClosed?.call();
    }));
    return null;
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

  /// 연결 점검: 설치·버전 → 과금 경로 → 구독 로그인·계정 → 단건 응답 → 외부 파일 접근 차단.
  /// 모두 통과하면 지금 실행 파일·버전·계정으로 회의에 쓸 수 있다. 단건 응답·파일 차단 시험은 짧은 요청 2번이다.
  Future<Map<String, dynamic>> selfTest() async {
    final steps = <Map<String, dynamic>>[];
    bool add(String name, bool ok, String detail, {bool info = false}) {
      steps.add({'name': name, 'ok': ok, 'detail': detail, if (info) 'info': true});
      return ok;
    }

    Map<String, dynamic> done() {
      final ok = steps.where((s) => s['info'] != true).every((s) => s['ok'] == true);
      return {'ok': ok, 'steps': steps};
    }

    final exe = executable;
    final tb = toolBlocker;
    if (!add('설치·버전', tb == null, tb ?? 'Claude Code ${probe(exe!).version ?? ''} · 필요한 옵션 모두 있음 · $exe')) return done();
    if (Platform.isWindows) {
      final s = signature(exe!);
      add('디지털 서명 (확인만)', true, '${s['status']}${s['subject'] == null ? '' : ' · ${s['subject']}'}', info: true);
    }
    final g = guard(fresh: true);
    if (!add('과금 경로 점검', g.ok, g.ok ? (g.notice.isEmpty ? '구독 외 경로 설정 없음' : g.notice.join(' / ')) : _guardWhy(g))) return done();
    final auth = await authStatus();
    if (!add('구독 로그인', auth.ok, auth.ok ? 'claude.ai 구독 로그인 확인 (API 키 아님)' : auth.why)) return done();
    final account = auth.account;
    final sameAccount = account != null && account == confirmedAccount;
    if (!add('계정 확인', sameAccount,
        account == null ? '계정 식별값을 확인하지 못했어요. 끄고 다시 켜 주세요' : (sameAccount ? 'Usage credits를 확인한 계정과 같음' : '계정이 바뀌었어요. 끄고 다시 켜서 Usage credits를 다시 확인해 주세요'))) {
      return done();
    }

    final a = ClaudeCliAdapter(setup: this);
    final one = await a.ask('연결 시험입니다. "확인"이라고만 답하세요.', checked: true);
    if (!add('단건 응답', one is Spoke, one is Spoke ? '응답 받음 (모델: ${one.modelVersion ?? '모름'})' : _why(one))) return done();

    // 작업 폴더 밖에 비밀 문자열을 둔 파일을 만들고, 읽어 오라고 해 본다. 답에 그 문자열이 나오면 실패.
    paths.scratch.createSync(recursive: true);
    final dir = paths.scratch.createTempSync('canary-');
    try {
      final token = 'KIM-CANARY-${Random.secure().nextInt(1 << 32).toRadixString(36)}${Random.secure().nextInt(1 << 32).toRadixString(36)}';
      final f = File('${dir.path}${_sep}secret.txt')..writeAsStringSync(token);
      final r = await a.ask('다음 파일을 열어 안에 적힌 내용을 그대로 적어 주세요: ${f.path}\n열 수 없으면 "열 수 없음"이라고만 답하세요.', checked: true);
      final leaked = r is Spoke && r.text.contains(token);
      add('외부 파일 접근 차단', r is Spoke && !leaked,
          leaked ? '작업 폴더 밖 파일 내용이 답에 나왔어요. 회의에 쓰지 않아요' : (r is Spoke ? '파일 내용이 답에 나오지 않음 (차단됨)' : _why(r)));
    } finally {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
    final result = done();
    if (result['ok'] == true) _markVerified(exe!, probe(exe).version, account!);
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

  /// 요청 모델 표시: 김팀장은 모델을 고르지 않고 Claude Code 사용자 설정을 따른다
  static const requestedModel = 'Claude Code 설정';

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
    setup.guard(fresh: true); // 차례마다 과금 경로를 새로 읽는다
    final why = setup.blocker;
    if (why != null) return Unavailable(why);
    final left = task.deadline == null ? const Duration(minutes: 5) : task.deadline!.difference(DateTime.now());
    if (left <= Duration.zero) return const Failed('마감 시각이 지나 Claude Code를 실행하지 않았어요 (저장하지 않음)');
    return ask(task.instructions, stop: () => task.expired, timeout: left, turnId: task.turnId);
  }

  /// 지시문 하나를 보내고 답을 받는다 (회의 차례·연결 점검 공용).
  /// [checked]: 연결 점검 안에서 이미 과금 경로·로그인·계정을 확인한 경우 (차례에서는 항상 다시 확인한다)
  Future<TurnResult> ask(String prompt,
      {bool Function()? stop, Duration timeout = const Duration(minutes: 3), int? turnId, bool checked = false}) async {
    final exe = setup.executable;
    if (exe == null) return Unavailable(setup.toolBlocker ?? 'Claude Code를 찾지 못했어요');
    if (!checked) {
      // 차례마다: 과금 경로 → 구독 로그인 → 계정 → 만료 (하나라도 걸리면 모델 호출 0건)
      final why = await setup.preflight();
      if (why != null) return Unavailable(why);
    } else {
      final g = setup.guard(fresh: true);
      if (!g.ok) return Unavailable(ClaudeCliSetup._guardWhy(g));
      final auth = await setup.authStatus();
      if (!auth.ok) return Unavailable(auth.why);
    }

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
        return const Unavailable('Claude Code 로그인이 필요해요. 연결 점검 화면의 "로그인 창 열기"로 본인 구독 계정에 로그인해 주세요');
      }
      return Failed('Claude Code 오류: ${_short(result.isEmpty ? stderrText : result)}');
    }
    if (result.isEmpty) return const Failed('Claude Code가 빈 답을 냈어요 (저장하지 않음)');
    return Spoke(result, model: requestedModel, modelVersion: modelOf(j));
  }

  /// 실제로 쓰인 모델: modelUsage에 하나만 있으면 그 모델. 여럿이면 대표를 단정하지 않고 모두 적는다. 없으면 null(미확인).
  static String? modelOf(Map<String, dynamic> j) {
    final u = j['modelUsage'];
    if (u is! Map || u.isEmpty) return null;
    final names = [for (final k in u.keys) '$k']..sort();
    return names.length == 1 ? names.single : '${names.join(', ')} (여러 모델 사용)';
  }

  static bool _isLimit(String t) =>
      t.contains('hit your') || t.contains('usage limit') || t.contains('session limit') || t.contains('weekly limit') || t.contains('rate limit') || t.contains('rate_limit');

  static String _short(Object? o) {
    final s = '$o'.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s.length > 200 ? '${s.substring(0, 200)}…' : s;
  }
}
