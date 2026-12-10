// ChatGPT 구독 연동 (Sign in with ChatGPT · ChatGPT plan usage, 오픈소스·로컬 앱용 공식 경로)
//
// 원칙
// - 사용자의 ChatGPT Plus·Pro 요금제 사용량만 쓴다. 유료 API·다른 결제 경로로 자동 전환하지 않는다.
// - 앱별 주간 한도를 100% 미만으로 둔 것을 사용자가 확인해야 생성 요청을 보낸다(크레딧 사용 차단).
//   확인은 발급된 client_id·계정·워크스페이스에 묶이며, 새 등록이면 다시 확인한다.
// - 토큰은 Vault(윈도우 DPAPI)에만 저장하고 로그·회의록·URL에 남기지 않는다.
// - 리프레시 토큰은 갱신마다 교체되므로 갱신은 한 번에 하나만(single-flight) 하고 즉시 원자적으로 저장한다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'model.dart';
import 'turn_engine.dart';
import 'vault.dart';

/// 로그인 세션 (Vault에 JSON으로 저장)
class GptSession {
  final String clientId;
  final String sub;
  final String email;
  final String accountId;
  final String idToken;
  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;
  final List<String> scopes;
  final String hostId;

  const GptSession({
    required this.clientId,
    required this.sub,
    required this.email,
    required this.accountId,
    required this.idToken,
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    required this.scopes,
    required this.hostId,
  });

  /// 구독 사용 동의 여부
  bool get planUse => scopes.contains(GptAuth.planScope);

  /// 한도 확인이 묶이는 대상: 발급된 client_id + 계정 + 워크스페이스
  String get binding => '$clientId|$sub|$accountId';

  GptSession copyWith({String? accessToken, String? refreshToken, DateTime? expiresAt, List<String>? scopes, String? idToken}) => GptSession(
        clientId: clientId,
        sub: sub,
        email: email,
        accountId: accountId,
        idToken: idToken ?? this.idToken,
        accessToken: accessToken ?? this.accessToken,
        refreshToken: refreshToken ?? this.refreshToken,
        expiresAt: expiresAt ?? this.expiresAt,
        scopes: scopes ?? this.scopes,
        hostId: hostId,
      );

  Map<String, dynamic> toJson() => {
        'clientId': clientId,
        'sub': sub,
        'email': email,
        'accountId': accountId,
        'idToken': idToken,
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
        'scopes': scopes,
        'hostId': hostId,
      };

  factory GptSession.fromJson(Map<String, dynamic> j) => GptSession(
        clientId: j['clientId'],
        sub: j['sub'],
        email: j['email'] ?? '',
        accountId: j['accountId'] ?? '',
        idToken: j['idToken'] ?? '',
        accessToken: j['accessToken'],
        refreshToken: j['refreshToken'] ?? '',
        expiresAt: DateTime.parse(j['expiresAt']),
        scopes: List<String>.from(j['scopes'] ?? const []),
        hostId: j['hostId'] ?? '',
      );
}

/// 인증 오류. [terminal]이면 저장된 토큰을 더 쓸 수 없어 다시 로그인해야 한다.
class GptAuthError implements Exception {
  final String code;
  final String message;
  final bool terminal;

  /// 토큰 교환이 invalid_grant로 실패했을 때, 그 시도에서 발급된 client_id (다시 로그인할 때 쓴다)
  final String? issuedClientId;
  const GptAuthError(this.code, this.message, {this.terminal = false, this.issuedClientId});
  @override
  String toString() => '$message ($code)';
}

class GptAuth {
  static const appName = 'AI김팀장';
  static const planScope = 'chatgpt.tokens.use.direct';
  static const scope = 'openid profile email offline_access resource.invoke $planScope';
  static const resource = 'https://api.openai.com/v1';
  static const _terminalRefresh = {
    'invalid_grant',
    'invalid_refresh_token',
    'token_expired',
    'refresh_token_expired',
    'refresh_token_invalidated',
    'refresh_token_reused',
  };

  final Vault vault;
  final Uri authBase;
  final String issuer;
  final HttpClient http;
  final DateTime Function() now;

  GptAuth({required this.vault, Uri? authBase, String? issuer, HttpClient? http, DateTime Function()? now})
      : authBase = authBase ?? Uri.parse('https://auth.openai.com'),
        issuer = issuer ?? 'https://auth.openai.com',
        http = http ?? HttpClient(),
        now = now ?? DateTime.now;

  // ───────────── 저장 ─────────────

  GptSession? get session {
    final raw = vault.read('gpt_session');
    if (raw == null) return null;
    try {
      return GptSession.fromJson(Map<String, dynamic>.from(jsonDecode(raw)));
    } catch (_) {
      return null;
    }
  }

  /// 세션 저장 (Vault는 임시 파일 → 이름 바꾸기로 원자적으로 쓴다)
  void saveSession(GptSession s) => vault.write('gpt_session', jsonEncode(s.toJson()));

  /// 기본으로 쓸 발급 client_id (마지막으로 쓴 계정 등록)
  String? get savedClientId => vault.read('gpt_client_id');

  /// 이 PC에 저장된 계정 등록 목록 (client_id·계정·워크스페이스·이메일). 연결 해제해도 남겨 같은 계정은 재사용한다.
  List<Map<String, dynamic>> get accounts {
    final raw = vault.read('gpt_accounts');
    if (raw == null) return [];
    try {
      return [for (final x in jsonDecode(raw) as List) Map<String, dynamic>.from(x)];
    } catch (_) {
      return [];
    }
  }

  void _rememberAccount(GptSession s) {
    final list = accounts.where((a) => a['clientId'] != s.clientId).toList();
    list.insert(0, {'clientId': s.clientId, 'sub': s.sub, 'accountId': s.accountId, 'email': s.email});
    vault.write('gpt_accounts', jsonEncode(list));
  }

  /// 세션 세대. 로그아웃·새 로그인 때 바뀌며, 그 전에 시작된 토큰 갱신 결과는 버린다.
  int get epoch => int.tryParse(vault.read('gpt_epoch') ?? '') ?? 0;
  void _bumpEpoch() => vault.write('gpt_epoch', '${epoch + 1}');

  /// 호스트마다 고정된 불투명 ID (urn:uuid). 이메일 등 개인 정보는 쓰지 않는다.
  String hostId() {
    final h = vault.read('gpt_host_id');
    if (h != null && h.isNotEmpty) return h;
    final id = 'urn:uuid:${_uuidV4()}';
    vault.write('gpt_host_id', id);
    return id;
  }

  // ───────────── 준비 단계 (로그인 → 구독 사용 동의 → 앱 한도 확인) ─────────────

  /// 지금 세션에 묶인 한도 확인이 있는지. 예전 형식(y만 받던 기록)은 인정하지 않아 한 번 다시 확인하게 한다.
  bool get limitConfirmed {
    final s = session;
    final c = vault.read('gpt_limit_confirmed');
    if (s == null || c == null) return false;
    try {
      final j = jsonDecode(c);
      return j['v'] == 2 && j['binding'] == s.binding;
    } catch (_) {
      return false;
    }
  }

  /// 확인한 앱 한도 % (모르면 null)
  int? get confirmedPercent {
    try {
      return limitConfirmed ? (jsonDecode(vault.read('gpt_limit_confirmed')!)['percent'] as num?)?.toInt() : null;
    } catch (_) {
      return null;
    }
  }

  /// 이 창(인스턴스)이 로그인해 사용자에게 보여 준 계정 등록과 세션 세대. 한도 입력은 여기에 묶인다.
  String? _shownBinding;
  int? _shownEpoch;

  /// 사용자가 ChatGPT 설정에 저장한 앱 한도 %를 기록한다. 1~99만 인정하고, 그 밖이면 기존 확인도 지운다.
  /// 이 창이 보여 준 계정·워크스페이스·client_id·세션 세대가 지금 활성 세션과 다르면(입력 중 계정 전환)
  /// 입력을 버리고, 새 계정의 확인 기록은 건드리지 않는다.
  bool confirmLimitPercent(int percent) {
    final s = session;
    if (s != null && _shownBinding != null && (_shownBinding != s.binding || _shownEpoch != epoch)) return false;
    if (s == null || percent < 1 || percent >= 100) {
      vault.delete('gpt_limit_confirmed');
      return false;
    }
    vault.write('gpt_limit_confirmed', jsonEncode({'v': 2, 'binding': s.binding, 'percent': percent, 'at': now().toIso8601String()}));
    return true;
  }

  /// 시험·내부용: 확인 기록을 남기거나 지운다 (명령창은 [confirmLimitPercent]를 쓴다)
  void confirmLimit(bool yes) {
    final s = session;
    if (yes && s != null) {
      vault.write('gpt_limit_confirmed', jsonEncode({'v': 2, 'binding': s.binding, 'at': now().toIso8601String()}));
    } else {
      vault.delete('gpt_limit_confirmed');
    }
  }

  /// 생성 요청을 보낼 수 없는 이유. 준비됐으면 null.
  String? get blocker {
    final s = session;
    if (s == null || s.refreshToken.isEmpty) return 'ChatGPT 로그인이 필요해요 (명령창에서 kimteam.exe connect-gpt)';
    if (!s.planUse) return 'ChatGPT 구독 사용 동의가 없어요 (kimteam.exe connect-gpt 로 다시 연결)';
    if (!limitConfirmed) return 'ChatGPT 앱 한도 100% 미만 확인이 필요해요 (kimteam.exe connect-gpt)';
    return null;
  }

  bool get ready => blocker == null;

  /// 로그아웃: 토큰과 한도 확인을 지우고 세대를 올린다. 계정 등록(client_id)과 호스트 ID는 남겨
  /// 같은 계정으로 다시 연결할 때 재사용한다(새 앱 항목이 생기지 않게). 공식 폐기는 [revoke]를 먼저 부른다.
  void forget() {
    _bumpEpoch();
    vault.delete('gpt_session');
    vault.delete('gpt_limit_confirmed');
  }

  /// 공식 세션 폐기 (revocation_endpoint, 리프레시 토큰). 빈 200이면 성공. 실패해도 로컬 정리는 진행한다.
  Future<bool> revoke([GptSession? previous]) async {
    final s = previous ?? session;
    if (s == null || s.refreshToken.isEmpty) return true;
    final (cs, conf) = await _getJson(authBase.replace(path: '/.well-known/openid-configuration'));
    final ep = cs == 200 ? conf['revocation_endpoint'] : null;
    if (ep is! String) return false;
    for (var i = 0; i < 3; i++) {
      try {
        final req = await http.postUrl(Uri.parse(ep));
        req.headers.contentType = ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
        req.add(utf8.encode(Uri(queryParameters: {'token': s.refreshToken, 'token_type_hint': 'refresh_token', 'client_id': s.clientId}).query));
        final res = await req.close();
        await res.drain<void>();
        if (res.statusCode == 200) return true;
        if (res.statusCode < 500) return false;
      } on IOException {
        // 네트워크 오류: 잠시 뒤 다시
      }
      await Future<void>.delayed(Duration(milliseconds: 300 * (i + 1)));
    }
    return false;
  }

  // ───────────── 로그인 ─────────────

  /// 브라우저 로그인. [openBrowser]가 시스템 브라우저로 인증 주소를 연다.
  /// 성공하면 세션을 저장해 돌려준다. 구독 사용 동의가 없으면 세션은 저장하되 [GptSession.planUse]가 false다.
  ///
  /// 토큰 교환이 invalid_grant로 실패하면 공식 안내대로 그 code는 버리고,
  /// 그 시도에서 발급된 client_id로 로그인을 한 번 더 한다([onRetry]로 사용자에게 알림).
  ///
  /// [clientId]: 저장된 계정 등록 중 고른 것(같은 계정은 재사용). [newAccount]: 다른 계정을 새로 등록.
  /// 둘 다 없으면 마지막으로 쓴 등록을 쓴다.
  Future<GptSession> signIn({
    required Future<void> Function(Uri url) openBrowser,
    int port = 1455,
    Duration timeout = const Duration(minutes: 5),
    void Function()? onRetry,
    String? clientId,
    bool newAccount = false,
  }) async {
    final previous = savedClientId;
    final start = newAccount ? null : (clientId ?? previous);
    final isNew = start == null;
    try {
      final s = await _signInOnce(openBrowser: openBrowser, port: port, timeout: timeout, start: start);
      lastSignInWasNewRegistration = isNew;
      return s;
    } on GptAuthError catch (e) {
      if (e.code != 'invalid_grant' || e.issuedClientId == null) rethrow;
      onRetry?.call();
      try {
        final s = await _signInOnce(openBrowser: openBrowser, port: port, timeout: timeout, start: e.issuedClientId);
        lastSignInWasNewRegistration = isNew; // 재시도는 같은 등록 과정의 일부
        return s;
      } catch (_) {
        // 다시 시도도 실패·취소: 그 시도에서 받은 등록 정보는 쓰지 않고 이전 상태 그대로 둔다
        if (previous == null) {
          vault.delete('gpt_client_id');
        } else {
          vault.write('gpt_client_id', previous);
        }
        rethrow;
      }
    }
  }

  /// 이번 로그인이 새 앱 등록이었는지 (ChatGPT 앱 한도 목록에 새 항목이 생길 수 있음)
  bool lastSignInWasNewRegistration = false;

  Future<GptSession> _signInOnce({
    required Future<void> Function(Uri url) openBrowser,
    required int port,
    required Duration timeout,
    required String? start,
  }) async {
    HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0); // 포트만 바뀔 수 있다
    }
    final redirect = 'http://127.0.0.1:${server.port}/auth/callback';
    final verifier = _randomUrlSafe(64);
    final challenge = _b64url(SHA256Digest().process(Uint8List.fromList(ascii.encode(verifier))));
    final state = _randomUrlSafe(32);
    final nonce = _randomUrlSafe(32);
    final saved = start;
    final host = hostId();

    final got = Completer<Map<String, String>>();
    server.listen((req) async {
      if (req.uri.path != '/auth/callback') {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      req.response.headers.contentType = ContentType.html;
      req.response.write('<!doctype html><meta charset="utf-8"><title>AI김팀장</title>'
          '<p style="font:16px sans-serif">처리했어요. 이 창을 닫고 명령 창으로 돌아가세요.</p>');
      await req.response.close();
      if (!got.isCompleted) got.complete(req.uri.queryParameters);
    });

    final url = authBase.replace(path: '/api/accounts/authorize', queryParameters: {
      'response_type': 'code',
      'client_id': saved ?? 'dynamic_agent_client',
      if (saved == null) 'agent_name_hint': appName,
      'ext_agent_host_id': host,
      'redirect_uri': redirect,
      'scope': scope,
      'resource': resource,
      'state': state,
      'nonce': nonce,
      'code_challenge': challenge,
      'code_challenge_method': 'S256',
    });

    Map<String, String> p;
    try {
      await openBrowser(url);
      p = await got.future.timeout(timeout);
    } on TimeoutException {
      throw const GptAuthError('timeout', '로그인 시간이 초과됐어요');
    } finally {
      await server.close(force: true);
    }

    if (p['state'] != state) throw const GptAuthError('state_mismatch', '로그인 응답의 state가 맞지 않아요');
    if (p['error'] != null) {
      throw GptAuthError(p['error']!, p['error'] == 'access_denied' ? '사용자가 동의하지 않았어요' : '로그인 실패');
    }
    final code = p['code'];
    if (code == null || code.isEmpty) throw const GptAuthError('no_code', '로그인 응답에 code가 없어요');

    String clientId;
    if (saved == null) {
      final issued = p['client_id'];
      if (issued == null || issued.isEmpty || issued == 'dynamic_agent_client') {
        throw const GptAuthError('registration_incomplete', '앱 등록이 끝나지 않았어요 (발급된 client_id 없음)');
      }
      clientId = issued;
    } else {
      if (p['client_id'] != null && p['client_id'] != saved) {
        throw const GptAuthError('client_mismatch', '저장된 앱 등록과 다른 client_id가 돌아왔어요');
      }
      clientId = saved;
    }

    final (status, j) = await _form('/api/accounts/oauth/token', {
      'grant_type': 'authorization_code',
      'client_id': clientId,
      'code': code,
      'code_verifier': verifier,
      'redirect_uri': redirect,
      'resource': resource,
    });
    if (status != 200) {
      throw GptAuthError('${j['error'] ?? status}', '토큰 교환 실패: ${j['error_description'] ?? j['error'] ?? status}',
          issuedClientId: clientId);
    }
    final idToken = '${j['id_token'] ?? ''}';
    final claims = await verifyIdToken(idToken, clientId: clientId, nonce: nonce);
    final scopes = '${j['scope'] ?? ''}'.split(' ').where((x) => x.isNotEmpty).toList();
    final auth = claims['https://api.openai.com/auth'];
    final s = GptSession(
      clientId: clientId,
      sub: '${claims['sub']}',
      email: '${claims['email'] ?? ''}',
      accountId: auth is Map ? '${auth['chatgpt_account_id'] ?? ''}' : '',
      idToken: idToken,
      accessToken: '${j['access_token'] ?? ''}',
      refreshToken: '${j['refresh_token'] ?? ''}',
      expiresAt: now().add(Duration(seconds: (j['expires_in'] as num?)?.toInt() ?? 3600)),
      scopes: scopes,
      hostId: host,
    );
    if (s.accessToken.isEmpty) throw const GptAuthError('no_token', '액세스 토큰을 받지 못했어요');
    // 검증이 끝난 뒤에만 저장한다 (새 로그인은 검증 전까지 기존 계정과 분리)
    _bumpEpoch(); // 이전 세션으로 시작된 갱신 결과가 새 세션을 덮지 못하게
    vault.write('gpt_client_id', clientId);
    saveSession(s);
    _rememberAccount(s);
    _shownBinding = s.binding;
    _shownEpoch = epoch;
    return s;
  }

  /// ID 토큰 검증: 서명(JWKS, RS256), 발급자, 대상(client_id), 만료, nonce
  Future<Map<String, dynamic>> verifyIdToken(String token, {required String clientId, required String nonce}) async {
    final parts = token.split('.');
    if (parts.length != 3) throw const GptAuthError('bad_id_token', 'ID 토큰 형식이 올바르지 않아요');
    final header = Map<String, dynamic>.from(jsonDecode(utf8.decode(_unb64url(parts[0]))));
    final claims = Map<String, dynamic>.from(jsonDecode(utf8.decode(_unb64url(parts[1]))));
    if (header['alg'] != 'RS256') throw const GptAuthError('bad_id_token', 'ID 토큰 서명 방식이 RS256이 아니에요');
    final keys = await _jwks();
    final key = keys.firstWhere((k) => header['kid'] == null || k['kid'] == header['kid'],
        orElse: () => throw const GptAuthError('bad_id_token', 'ID 토큰 서명 키를 찾지 못했어요'));
    final pub = RSAPublicKey(_bigInt(_unb64url('${key['n']}')), _bigInt(_unb64url('${key['e']}')));
    final signer = RSASigner(SHA256Digest(), '0609608648016503040201')..init(false, PublicKeyParameter<RSAPublicKey>(pub));
    bool ok;
    try {
      ok = signer.verifySignature(Uint8List.fromList(ascii.encode('${parts[0]}.${parts[1]}')), RSASignature(_unb64url(parts[2])));
    } catch (_) {
      ok = false;
    }
    if (!ok) throw const GptAuthError('bad_id_token', 'ID 토큰 서명이 올바르지 않아요');
    if (claims['iss'] != issuer) throw const GptAuthError('bad_id_token', 'ID 토큰 발급자가 다르네요');
    final aud = claims['aud'];
    if (!(aud == clientId || (aud is List && aud.contains(clientId)))) throw const GptAuthError('bad_id_token', 'ID 토큰 대상이 다르네요');
    final exp = (claims['exp'] as num?)?.toInt();
    if (exp == null || DateTime.fromMillisecondsSinceEpoch(exp * 1000).isBefore(now())) {
      throw const GptAuthError('bad_id_token', 'ID 토큰이 만료됐어요');
    }
    if (claims['nonce'] != nonce) throw const GptAuthError('bad_id_token', 'ID 토큰 nonce가 맞지 않아요');
    if (claims['sub'] == null) throw const GptAuthError('bad_id_token', 'ID 토큰에 계정 식별자가 없어요');
    return claims;
  }

  Future<List<Map<String, dynamic>>> _jwks() async {
    var uri = authBase.replace(path: '/.well-known/jwks.json');
    final (cs, conf) = await _getJson(authBase.replace(path: '/.well-known/openid-configuration'));
    if (cs == 200 && conf['jwks_uri'] is String) uri = Uri.parse(conf['jwks_uri']);
    final (status, j) = await _getJson(uri);
    if (status != 200) throw GptAuthError('jwks', 'ID 토큰 서명 키를 받지 못했어요 ($status)');
    return [for (final k in (j['keys'] as List? ?? const [])) Map<String, dynamic>.from(k)];
  }

  // ───────────── 토큰 갱신 (single-flight) ─────────────

  Future<String>? _refreshing;

  /// 쓸 수 있는 액세스 토큰. 만료가 가까우면 갱신한다.
  /// [stale]: 401을 받은 토큰. 그 사이 이미 바뀌었으면 새 토큰을 바로 돌려주고, 같으면 갱신한다.
  Future<String> accessToken({String? stale}) async {
    final s = session;
    if (s == null) throw const GptAuthError('no_session', 'ChatGPT 로그인이 필요해요', terminal: true);
    final needs = stale != null ? s.accessToken == stale : !s.expiresAt.isAfter(now().add(const Duration(seconds: 60)));
    if (!needs) return s.accessToken;
    return _refreshing ??= _refresh().whenComplete(() => _refreshing = null);
  }

  Future<String> _refresh() async {
    final s = session;
    if (s == null || s.refreshToken.isEmpty) throw const GptAuthError('no_session', 'ChatGPT 로그인이 필요해요', terminal: true);
    final startEpoch = epoch;
    // 갱신 응답을 기다리는 사이 로그아웃·계정 전환이 있었으면 결과를 버린다
    bool superseded() {
      final cur = session;
      return epoch != startEpoch || cur == null || cur.clientId != s.clientId || cur.refreshToken != s.refreshToken;
    }

    (int, Map<String, dynamic>) r;
    try {
      r = await _form('/api/accounts/oauth/token', {
        'grant_type': 'refresh_token',
        'client_id': s.clientId,
        'refresh_token': s.refreshToken,
        'resource': resource,
      });
    } on IOException catch (e) {
      throw GptAuthError('network', '토큰 갱신 중 네트워크 오류: $e'); // 일시 오류: 토큰을 지우지 않는다
    }
    final (status, j) = r;
    if (superseded()) throw const GptAuthError('superseded', '로그아웃 또는 계정 전환으로 갱신 결과를 버렸어요', terminal: true);
    if (status == 200 && j['access_token'] is String) {
      final next = s.copyWith(
        accessToken: j['access_token'],
        refreshToken: (j['refresh_token'] as String?) ?? s.refreshToken,
        expiresAt: now().add(Duration(seconds: (j['expires_in'] as num?)?.toInt() ?? 3600)),
        scopes: j['scope'] is String ? '${j['scope']}'.split(' ').where((x) => x.isNotEmpty).toList() : s.scopes,
        idToken: j['id_token'] as String?,
      );
      saveSession(next); // 교체된 리프레시 토큰을 즉시 저장
      return next.accessToken;
    }
    final code = '${j['error'] ?? status}';
    if (_terminalRefresh.contains(code)) {
      // 더 쓸 수 없는 토큰: 토큰만 지우고 발급된 client_id는 남겨 같은 등록으로 다시 로그인하게 한다
      vault.delete('gpt_session');
      throw GptAuthError(code, 'ChatGPT 연결이 만료됐어요. 다시 로그인해 주세요', terminal: true);
    }
    if (code == 'invalid_client') throw GptAuthError(code, 'ChatGPT 앱 등록 정보가 올바르지 않아요', terminal: true);
    throw GptAuthError(code, '토큰 갱신 실패 ($status)');
  }

  // ───────────── HTTP ─────────────

  Future<(int, Map<String, dynamic>)> _form(String path, Map<String, String> fields) async {
    final req = await http.postUrl(authBase.replace(path: path));
    req.headers.contentType = ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
    req.add(utf8.encode(Uri(queryParameters: fields).query));
    return _read(await req.close());
  }

  Future<(int, Map<String, dynamic>)> _getJson(Uri uri) async {
    try {
      final req = await http.getUrl(uri);
      return await _read(await req.close());
    } on IOException {
      return (0, <String, dynamic>{});
    }
  }

  static Future<(int, Map<String, dynamic>)> _read(HttpClientResponse res) async {
    final text = await res.transform(utf8.decoder).join();
    try {
      return (res.statusCode, Map<String, dynamic>.from(jsonDecode(text)));
    } catch (_) {
      return (res.statusCode, <String, dynamic>{'raw': text});
    }
  }
}

/// GPT 팀원 어댑터. ChatGPT 구독 사용량으로 Responses API(스트리밍)를 호출한다.
class GptAdapter implements Adapter {
  static const usageNotice = '이 회의의 GPT 팀원은 연결한 ChatGPT 구독 사용량을 씁니다. 한도에 닿으면 추가 결제 없이 멈춰요.';

  final GptAuth auth;
  final Uri apiBase;
  final HttpClient _http;

  /// 503 usage_unavailable 등 일시 오류 때 다시 보내기 전 기다리는 시간 (순서대로)
  final List<Duration> unavailableDelays;

  /// 다음 차례에 먼저 쓸 모델 (요청마다 지역 변수로 고정해 기록한다)
  String? model;

  GptAdapter({required this.auth, Uri? apiBase, HttpClient? http, this.model, this.unavailableDelays = const [Duration(seconds: 3), Duration(seconds: 8)]})
      : apiBase = apiBase ?? Uri.parse(GptAuth.resource),
        _http = http ?? HttpClient();

  Uri _api(String sub) => apiBase.replace(path: '${apiBase.path}/$sub');

  /// 이 계정·인증 경로에서 쓸 수 있는 모델 (서버가 준 순서 그대로, visibility == list만)
  Future<List<String>> listModels(String token) async {
    final req = await _http.getUrl(_api('models'));
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    final (status, j) = await GptAuth._read(await req.close());
    if (status != 200) throw StateError('모델 목록 오류 $status');
    final list = j['models'] as List? ?? const [];
    return [
      for (final m in list)
        if (m is Map && m['visibility'] == 'list' && m['slug'] is String) m['slug'] as String
    ];
  }

  /// 선택 화면용: 로그인된 계정의 모델 목록 (모델 호출 없음)
  Future<List<String>> availableModels() async => listModels(await auth.accessToken());

  Future<String> pickModel(String token) async {
    final l = await listModels(token);
    if (l.isEmpty) throw StateError('쓸 수 있는 GPT 모델이 없어요');
    return l.first;
  }

  @override
  Future<TurnResult> perform(TurnTask task) async {
    const late = Failed('마감 시각이 지나 GPT에 새 요청을 보내지 않았어요 (저장하지 않음)');
    if (task.expired) return late;
    final why = auth.blocker;
    if (why != null) return Unavailable(why);

    // 이 차례를 시작할 때의 계정·워크스페이스·client_id. 보내기 직전마다 그대로인지 다시 확인한다.
    final binding = auth.session!.binding;
    bool allowed() => auth.blocker == null && auth.session?.binding == binding;
    String token;
    try {
      token = await auth.accessToken();
    } on GptAuthError catch (e) {
      return e.terminal ? Unavailable('ChatGPT 다시 로그인이 필요해요: ${e.message}') : Failed('ChatGPT 토큰 갱신 실패: ${e.message}');
    }
    if (task.expired) return late;
    final String use;
    final chosen = task.member.model;
    try {
      if (chosen != null) {
        // 사용자가 고른 모델: 지금 허용 목록에 없으면 다른 모델로 바꾸지 않고 멈춘다 (fail-closed)
        if (!(await listModels(token)).contains(chosen)) {
          return Unavailable('선택한 GPT 모델 "$chosen"을(를) 이 계정에서 지금 쓸 수 없어요. 다른 모델로 자동 전환하지 않아요. 새 회의에서 기본 모델을 고르세요');
        }
        use = chosen;
      } else {
        use = model ??= await pickModel(token);
      }
    } catch (e) {
      return Failed('GPT 모델 확인 실패: $e');
    }
    var refreshed = false;
    var waits = 0;
    for (var attempt = 0; attempt < 6; attempt++) {
      if (task.expired) return late;
      if (!allowed()) return Unavailable(auth.blocker ?? 'ChatGPT 계정·워크스페이스가 바뀌어 보내지 않았어요');
      final r = await _stream(task, token, use, allowed);
      switch (r) {
        case _Done(:final text, :final version):
          if (text.trim().isEmpty) return const Failed('GPT가 빈 답을 보냈어요 (저장하지 않음)');
          return Spoke(text.trim(), model: use, modelVersion: version);
        case _Late():
          return late;
        case _Stopped(:final why):
          return Failed('GPT 응답 수신 중 $why로 중단했어요 (이미 처리된 요청이라 다시 보내지 않고 저장하지 않음)');
        case _Blocked():
          return Unavailable(auth.blocker ?? 'ChatGPT 계정·워크스페이스가 바뀌어 보내지 않았어요');
        case _Uncertain(:final why):
          return Uncertain('GPT 요청을 보낸 뒤 결과를 받지 못했어요 ($why). 처리 여부를 알 수 없어 자동으로 다시 보내지 않아요');
        case _Incomplete(:final why):
          return Failed('GPT 응답이 완료 전에 끊겼어요 ($why, 저장하지 않음)');
        case _HttpError(:final status, :final code, :final message):
          if (status == 401) {
            // 401 하나만으로 토큰을 지우지 않는다: 한 번 갱신해 다시 보내고, 그래도 거부되면 재로그인을 안내한다
            if (!refreshed) {
              refreshed = true;
              try {
                token = await auth.accessToken(stale: token);
              } on GptAuthError catch (e) {
                return e.terminal ? Unavailable('ChatGPT 다시 로그인이 필요해요: ${e.message}') : Failed('ChatGPT 토큰 갱신 실패: ${e.message}');
              }
              continue;
            }
            return Unavailable('ChatGPT 인증이 거부됐어요 ($code). 다시 로그인해 주세요');
          }
          if (status == 429 || code == 'subscription_sharing_usage_limit_exceeded') {
            // 앱 한도 또는 요금제 한도. 리셋 시각은 추측하지 않고, 다른 결제 경로로 넘어가지 않는다.
            return LimitHit(detail: 'ChatGPT 사용 한도 ($code). ChatGPT 설정 > 사용량에서 확인하세요');
          }
          if (code == 'subscription_sharing_user_not_eligible') {
            return const Unavailable('이 ChatGPT 계정은 구독 사용 대상이 아니에요 (Plus·Pro 필요할 수 있음)');
          }
          if (status == 500 || status == 502 || status == 504) {
            // 본문을 받은 뒤의 일반 게이트웨이 오류: 처리 여부를 알 수 없으므로 재발송하지 않는다
            return Uncertain('GPT 요청 뒤 $status 오류 ($code). 처리 여부를 알 수 없어 자동으로 다시 보내지 않아요');
          }
          if (status == 503) {
            // 공급자가 처리 전에 명시적으로 일시 거절(usage_unavailable 등): 마감 안에서 제한 재시도
            if (waits < unavailableDelays.length) {
              final wait = unavailableDelays[waits++];
              if (!task.fitsBeforeDeadline(wait)) return Failed('GPT 일시 오류 $status ($code) · 마감 안에 재시도할 수 없어요');
              await Future<void>.delayed(wait);
              continue;
            }
            return Failed('GPT 일시 오류 $status가 계속돼요 ($code)');
          }
          return Failed('GPT 오류 $status: $code $message');
      }
    }
    return const Failed('GPT 요청 실패 (재시도 한도)');
  }

  Future<_Result> _stream(TurnTask task, String token, String use, bool Function() allowed) async {
    HttpClientRequest req;
    try {
      req = await _http.postUrl(_api('responses'));
    } on IOException catch (e) {
      return _HttpError(503, 'network', '$e');
    }
    // 연결이 늦게 열려 그 사이 마감·취소됐다면 회의 내용을 보내지 않는다
    if (task.expired) {
      req.abort();
      return const _Late();
    }
    // 본문을 쓰기 직전: 연결·동의·한도 확인·계정이 그대로인지 마지막으로 확인
    if (!allowed()) {
      req.abort();
      return const _Blocked();
    }
    req.headers
      ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
      ..contentType = ContentType.json
      ..set(HttpHeaders.acceptHeader, 'text/event-stream');
    req.add(utf8.encode(jsonEncode({
      'model': use,
      'instructions': 'AI김팀장 회의에 참석한 팀원으로서 아래 과업을 한국어로 수행하세요.',
      'input': [
        {
          'role': 'user',
          'content': [
            {'type': 'input_text', 'text': task.instructions}
          ]
        }
      ],
      'store': false,
      'stream': true,
    })));
    // 본문을 보냈다. 응답 헤더를 기다리는 동안에도 마감·로그아웃·한도 확인 철회를 감지한다.
    // 그때 끊으면 공급자가 처리했는지 알 수 없으므로 '확인 필요'로 돌려주고 늦은 답은 채택하지 않는다.
    HttpClientResponse? got;
    Object? sendError;
    unawaited(req.close().then<void>((r) {
      got = r;
    }, onError: (Object e) {
      sendError = e;
    }));
    while (got == null && sendError == null) {
      if (task.expired) {
        req.abort();
        return const _Uncertain('마감 시각까지 응답 없음');
      }
      if (!allowed()) {
        req.abort();
        return const _Uncertain('보낸 뒤 로그아웃 또는 한도 확인 철회');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (sendError != null) return _Uncertain('$sendError'.split('\n').first);
    final res = got!;
    if (res.statusCode != 200) {
      final (_, j) = await GptAuth._read(res);
      final err = j['error'];
      return _HttpError(res.statusCode, err is Map ? '${err['code'] ?? err['type'] ?? ''}' : '', err is Map ? '${err['message'] ?? ''}' : '${j['detail'] ?? j['raw'] ?? ''}');
    }

    final it = StreamIterator(res.transform(utf8.decoder).transform(const LineSplitter()));
    final text = StringBuffer();
    final data = StringBuffer();
    var lastCheck = DateTime.now();
    try {
      while (true) {
        if (task.expired) return const _Stopped('마감');
        if (DateTime.now().difference(lastCheck) > const Duration(milliseconds: 300)) {
          lastCheck = DateTime.now();
          if (!allowed()) return const _Stopped('로그아웃 또는 한도 확인 철회'); // 스트림을 끊는다
        }
        final left = task.deadline == null ? const Duration(minutes: 3) : task.deadline!.difference(DateTime.now());
        if (left <= Duration.zero) return const _Stopped('마감');
        bool more;
        try {
          more = await it.moveNext().timeout(left);
        } on TimeoutException {
          return const _Stopped('마감');
        }
        if (!more) break;
        final line = it.current;
        if (line.startsWith('data:')) {
          data.writeln(line.substring(5).trimLeft());
          continue;
        }
        if (line.isNotEmpty || data.isEmpty) continue;
        final payload = data.toString().trim();
        data.clear();
        if (payload == '[DONE]') continue;
        Map<String, dynamic> e;
        try {
          e = Map<String, dynamic>.from(jsonDecode(payload));
        } catch (_) {
          continue;
        }
        switch (e['type']) {
          case 'response.output_text.delta':
            text.write(e['delta'] ?? '');
          case 'response.completed':
            final done = e['response'] is Map ? e['response'] as Map : const {};
            var out = text.toString();
            if (out.trim().isEmpty) out = _outputText(done);
            final v = done['model'];
            return _Done(out, v is String && v.isNotEmpty ? v : null);
          case 'response.failed':
          case 'response.incomplete':
          case 'error':
            final failed = e['response'] is Map ? e['response'] as Map : const {};
            final err = failed['error'] ?? e['error'] ?? e;
            final code = err is Map ? '${err['code'] ?? ''}' : '';
            final msg = err is Map ? '${err['message'] ?? ''}' : '';
            if (code == 'subscription_sharing_usage_limit_exceeded') return _HttpError(429, code, msg);
            return _Incomplete('${e['type']} $code $msg'.trim());
        }
      }
      return const _Incomplete('response.completed 없이 스트림 종료');
    } finally {
      await it.cancel(); // 중단 시 연결도 끊는다
    }
  }

  static String _outputText(Map r) {
    final b = StringBuffer();
    for (final o in (r['output'] as List? ?? const [])) {
      if (o is! Map) continue;
      for (final c in (o['content'] as List? ?? const [])) {
        if (c is Map && c['type'] == 'output_text') b.write(c['text'] ?? '');
      }
    }
    return b.toString();
  }
}

sealed class _Result {
  const _Result();
}

class _Done extends _Result {
  final String text;
  final String? version;
  const _Done(this.text, this.version);
}

class _Late extends _Result {
  const _Late();
}

class _Stopped extends _Result {
  final String why;
  const _Stopped(this.why);
}

class _Blocked extends _Result {
  const _Blocked();
}

class _Uncertain extends _Result {
  final String why;
  const _Uncertain(this.why);
}

class _Incomplete extends _Result {
  final String why;
  const _Incomplete(this.why);
}

class _HttpError extends _Result {
  final int status;
  final String code;
  final String message;
  const _HttpError(this.status, this.code, this.message);
}

// ───────────── 도구 ─────────────

final _rnd = Random.secure();

String _randomUrlSafe(int bytes) => _b64url(Uint8List.fromList(List.generate(bytes, (_) => _rnd.nextInt(256))));

String _b64url(List<int> b) => base64Url.encode(b).replaceAll('=', '');

Uint8List _unb64url(String s) => base64Url.decode(s.padRight((s.length + 3) ~/ 4 * 4, '='));

BigInt _bigInt(List<int> bytes) {
  var r = BigInt.zero;
  for (final b in bytes) {
    r = (r << 8) | BigInt.from(b);
  }
  return r;
}

String _uuidV4() {
  final b = List<int>.generate(16, (_) => _rnd.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}
