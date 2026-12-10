// GPT 구독 연동(Sign in with ChatGPT · plan usage) 시험. 실제 OpenAI 대신 로컬 모의 서버만 쓴다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:pointycastle/export.dart';
import 'package:test/test.dart';

import 'support.dart';

String b64url(List<int> b) => base64Url.encode(b).replaceAll('=', '');

Uint8List bigBytes(BigInt v) {
  final out = <int>[];
  while (v > BigInt.zero) {
    out.insert(0, (v & BigInt.from(0xff)).toInt());
    v = v >> 8;
  }
  return Uint8List.fromList(out);
}

AsymmetricKeyPair<RSAPublicKey, RSAPrivateKey> newKey() {
  final rnd = FortunaRandom()..seed(KeyParameter(Uint8List.fromList(List.generate(32, (_) => Random.secure().nextInt(256)))));
  final gen = RSAKeyGenerator()..init(ParametersWithRandom(RSAKeyGeneratorParameters(BigInt.from(65537), 1024, 64), rnd));
  final p = gen.generateKeyPair();
  return AsymmetricKeyPair(p.publicKey as RSAPublicKey, p.privateKey as RSAPrivateKey);
}

String signJwt(Map<String, dynamic> claims, RSAPrivateKey key, {String kid = 'k1'}) {
  final h = b64url(utf8.encode(jsonEncode({'alg': 'RS256', 'kid': kid, 'typ': 'JWT'})));
  final c = b64url(utf8.encode(jsonEncode(claims)));
  final s = RSASigner(SHA256Digest(), '0609608648016503040201')..init(true, PrivateKeyParameter<RSAPrivateKey>(key));
  final sig = s.generateSignature(Uint8List.fromList(ascii.encode('$h.$c')));
  return '$h.$c.${b64url(sig.bytes)}';
}

/// 모의 auth.openai.com + api.openai.com
class MockOpenAI {
  late HttpServer server;
  late String base;
  final keys = newKey();
  AsymmetricKeyPair<RSAPublicKey, RSAPrivateKey>? signWith; // 다른 키로 서명(위조) 시험
  String grantedScope = GptAuth.scope;
  String sub = 'user-1';
  String accountId = 'acct-1';
  String issuedClient = 'oaiapp_test1';
  final authorizeParams = <Map<String, String>>[];
  String? lastNonce;
  String? lastChallenge;
  int tokenCount = 0;
  final revoked = <Map<String, String>>[];
  int failExchanges = 0; // 처음 N번의 코드 교환을 invalid_grant로 거절
  int refreshCount = 0;
  String? refreshError; // 예: invalid_grant
  Duration refreshDelay = Duration.zero;
  final responseAuth = <String>[];
  final responseBodies = <Map<String, dynamic>>[];
  int accessSerial = 0;
  int refreshSerial = 0;
  late Future<void> Function(HttpRequest req, int call) responses;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    responses = (req, call) => sse(req, ['안녕하세요, ', 'GPT입니다.'], model: 'gpt-6-2026-11-01');
    server.listen((req) async {
      final path = req.uri.path;
      try {
        if (path == '/.well-known/openid-configuration') {
          req.response.write(jsonEncode({'jwks_uri': '$base/jwks', 'revocation_endpoint': '$base/oauth/revoke'}));
        } else if (path == '/oauth/revoke') {
          revoked.add(Uri.splitQueryString(await utf8.decoder.bind(req).join()));
        } else if (path == '/jwks') {
          final pub = keys.publicKey;
          req.response.write(jsonEncode({
            'keys': [
              {'kty': 'RSA', 'kid': 'k1', 'alg': 'RS256', 'n': b64url(bigBytes(pub.modulus!)), 'e': b64url(bigBytes(pub.publicExponent!))}
            ]
          }));
        } else if (path == '/api/accounts/oauth/token') {
          final f = Uri.splitQueryString(await utf8.decoder.bind(req).join());
          if (f['grant_type'] == 'authorization_code') {
            tokenCount++;
            final verifier = f['code_verifier']!;
            final ch = b64url(SHA256Digest().process(Uint8List.fromList(ascii.encode(verifier))));
            if (failExchanges > 0 || ch != lastChallenge || f['code'] != 'code-1' || f['resource'] != GptAuth.resource) {
              if (failExchanges > 0) failExchanges--;
              req.response.statusCode = 400;
              req.response.write(jsonEncode({'error': 'invalid_grant'}));
            } else {
              final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
              final idt = signJwt({
                'iss': base,
                'aud': f['client_id'],
                'sub': sub,
                'email': 'jeff@example.com',
                'nonce': lastNonce,
                'exp': now + 3600,
                'https://api.openai.com/auth': {'chatgpt_account_id': accountId},
              }, (signWith ?? keys).privateKey);
              req.response.write(jsonEncode({
                'id_token': idt,
                'access_token': 'at-${++accessSerial}',
                'refresh_token': 'rt-${++refreshSerial}',
                'expires_in': 3600,
                'scope': grantedScope,
              }));
            }
          } else {
            refreshCount++;
            await Future<void>.delayed(refreshDelay);
            if (refreshError != null) {
              req.response.statusCode = 400;
              req.response.write(jsonEncode({'error': refreshError}));
            } else if (f['refresh_token'] != 'rt-$refreshSerial') {
              req.response.statusCode = 400;
              req.response.write(jsonEncode({'error': 'refresh_token_reused'}));
            } else {
              req.response.write(jsonEncode({'access_token': 'at-${++accessSerial}', 'refresh_token': 'rt-${++refreshSerial}', 'expires_in': 3600}));
            }
          }
        } else if (path == '/v1/models') {
          req.response.write(jsonEncode({
            'models': [
              {'slug': 'hidden-model', 'visibility': 'hide'},
              {'slug': 'gpt-6', 'visibility': 'list', 'display_name': 'GPT-6'},
            ]
          }));
        } else if (path == '/v1/responses') {
          responseAuth.add(req.headers.value('authorization') ?? '');
          responseBodies.add(Map<String, dynamic>.from(jsonDecode(await utf8.decoder.bind(req).join())));
          await responses(req, responseBodies.length);
        } else {
          req.response.statusCode = 404;
        }
      } finally {
        await req.response.close();
      }
    });
  }

  static Future<void> sse(HttpRequest req, List<String> deltas, {String? model, bool complete = true, Duration gap = Duration.zero}) async {
    req.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    req.response.bufferOutput = false;
    void event(Map<String, dynamic> e) => req.response.write('event: ${e['type']}\ndata: ${jsonEncode(e)}\n\n');
    event({'type': 'response.created'});
    for (final d in deltas) {
      event({'type': 'response.output_text.delta', 'delta': d});
      await req.response.flush();
      if (gap > Duration.zero) await Future<void>.delayed(gap);
    }
    if (complete) {
      event({
        'type': 'response.completed',
        'response': {'model': model}
      });
    }
  }

  static void error(HttpRequest req, int status, String code) {
    req.response.statusCode = status;
    req.response.write(jsonEncode({
      'error': {'code': code, 'message': code}
    }));
  }

  /// 브라우저 대신: 인증 주소를 받아 콜백으로 code를 돌려준다
  Future<void> browser(Uri url, {bool returnClient = true, String? error}) async {
    final q = url.queryParameters;
    authorizeParams.add(q);
    lastNonce = q['nonce'];
    lastChallenge = q['code_challenge'];
    final cb = Uri.parse(q['redirect_uri']!).replace(queryParameters: {
      'state': q['state']!,
      if (error != null) 'error': error else 'code': 'code-1',
      if (returnClient && q['client_id'] == 'dynamic_agent_client') 'client_id': issuedClient,
    });
    final c = HttpClient();
    await (await c.getUrl(cb)).close();
    c.close();
  }

  Future<void> close() => server.close(force: true);
}

TurnTask gptTask(Duration budget, {String? model}) {
  final meeting = Meeting(id: 'g', agenda: '시험', order: ['gpt:1']);
  final member = Member(id: 'gpt:1', name: 'GPT', model: model);
  final turn = Turn(id: 1, meetingId: 'g', round: 1, memberId: member.id, kind: TurnKind.speech, attemptId: 'a');
  return TurnTask.snapshot(meeting: meeting, turn: turn, member: member, members: {member.id: member}, deadline: DateTime.now().add(budget));
}

void main() {
  late MockOpenAI mock;
  late Directory dir;
  late Vault vault;
  late GptAuth auth;

  setUp(() async {
    mock = MockOpenAI();
    await mock.start();
    dir = Directory.systemTemp.createTempSync('kim-gpt');
    vault = Vault(KimPaths(dir));
    auth = GptAuth(vault: vault, authBase: Uri.parse(mock.base), issuer: mock.base);
  });
  tearDown(() async {
    await mock.close();
    dir.deleteSync(recursive: true);
  });

  GptAdapter adapter() => GptAdapter(auth: auth, apiBase: Uri.parse('${mock.base}/v1'), unavailableDelays: const [Duration(milliseconds: 20)]);

  Future<void> connect() async {
    await auth.signIn(openBrowser: mock.browser, port: 0);
    auth.confirmLimit(true);
  }

  group('로그인 → 구독 사용 동의 → 앱 한도 확인', () {
    test('첫 등록은 공식 규격대로 요청하고, 발급된 client_id를 저장한다', () async {
      final s = await auth.signIn(openBrowser: mock.browser, port: 0);
      final q = mock.authorizeParams.single;
      expect(q['client_id'], 'dynamic_agent_client');
      expect(q['agent_name_hint'], 'AI김팀장');
      expect(q['ext_agent_host_id'], startsWith('urn:uuid:'));
      expect(q['scope'], 'openid profile email offline_access resource.invoke chatgpt.tokens.use.direct');
      expect(q['resource'], 'https://api.openai.com/v1');
      expect(q['code_challenge_method'], 'S256');
      expect(q['response_type'], 'code');
      final redirect = Uri.parse(q['redirect_uri']!);
      expect(redirect.host, '127.0.0.1');
      expect(redirect.path, '/auth/callback');
      expect(s.clientId, 'oaiapp_test1');
      expect(s.planUse, isTrue);
      expect(s.email, 'jeff@example.com');
      // 앱 한도 확인 전에는 쓰지 않는다
      expect(auth.ready, isFalse);
      expect(auth.blocker, contains('앱 한도'));
      auth.confirmLimit(true);
      expect(auth.ready, isTrue);

      // 다시 로그인하면 저장된 client_id를 쓰고 이름 힌트는 빼며, 호스트 ID는 같다
      await auth.signIn(openBrowser: mock.browser, port: 0);
      final q2 = mock.authorizeParams.last;
      expect(q2['client_id'], 'oaiapp_test1');
      expect(q2.containsKey('agent_name_hint'), isFalse);
      expect(q2['ext_agent_host_id'], q['ext_agent_host_id']);
      expect(auth.ready, isTrue); // 같은 등록·계정·워크스페이스면 확인 유지
    });

    test('코드 교환이 invalid_grant면 그 code는 버리고, 발급된 client_id로 한 번 더 로그인한다', () async {
      mock.failExchanges = 1;
      var retried = 0;
      final s = await auth.signIn(openBrowser: mock.browser, port: 0, onRetry: () => retried++);
      expect(retried, 1);
      expect(mock.authorizeParams.length, 2);
      expect(mock.authorizeParams[1]['client_id'], 'oaiapp_test1');
      expect(mock.authorizeParams[1].containsKey('agent_name_hint'), isFalse);
      expect(s.clientId, 'oaiapp_test1');
      expect(s.planUse, isTrue);
    });

    test('다시 시도에서 취소되면 그 시도에서 받은 등록 정보를 버리고 이전 상태로 되돌린다', () async {
      mock.failExchanges = 1;
      var n = 0;
      await expectLater(
          auth.signIn(openBrowser: (u) => ++n == 1 ? mock.browser(u) : mock.browser(u, error: 'access_denied'), port: 0),
          throwsA(isA<GptAuthError>()));
      expect(auth.savedClientId, isNull);
      expect(auth.session, isNull);
    });

    test('연결 해제 후 같은 계정으로 다시 연결하면 기존 등록을 재사용한다 (앱 항목 중복 방지)', () async {
      await connect();
      expect(await auth.revoke(), isTrue);
      expect(mock.revoked.single['token_type_hint'], 'refresh_token');
      expect(mock.revoked.single['client_id'], 'oaiapp_test1');
      auth.forget();
      expect(auth.session, isNull);
      expect(auth.ready, isFalse);
      expect(auth.accounts.single['email'], 'jeff@example.com');
      final s = await auth.signIn(openBrowser: mock.browser, port: 0);
      final q = mock.authorizeParams.last;
      expect(q['client_id'], 'oaiapp_test1');
      expect(q.containsKey('agent_name_hint'), isFalse);
      expect(auth.lastSignInWasNewRegistration, isFalse);
      expect(s.clientId, 'oaiapp_test1');
      expect(auth.ready, isFalse); // 로그아웃 때 한도 확인도 지웠으므로 다시 확인
      // 다른 계정을 추가할 때만 새로 등록한다
      mock.issuedClient = 'oaiapp_test2';
      mock.sub = 'user-2';
      await auth.signIn(openBrowser: mock.browser, port: 0, newAccount: true);
      expect(mock.authorizeParams.last['client_id'], 'dynamic_agent_client');
      expect(auth.lastSignInWasNewRegistration, isTrue);
      expect(auth.accounts.map((a) => a['clientId']), ['oaiapp_test2', 'oaiapp_test1']);
    });

    test('앱 한도는 저장한 %를 숫자로 받고 100 이상이면 막는다. 예전 y 기록은 다시 확인하게 한다', () async {
      await auth.signIn(openBrowser: mock.browser, port: 0);
      expect(auth.confirmLimitPercent(100), isFalse);
      expect(auth.ready, isFalse);
      expect(auth.confirmLimitPercent(0), isFalse);
      expect(auth.confirmLimitPercent(90), isTrue);
      expect(auth.ready, isTrue);
      expect(auth.confirmedPercent, 90);
      // build-22 이전 형식 기록
      vault.write('gpt_limit_confirmed', jsonEncode({'binding': auth.session!.binding, 'at': 'old'}));
      expect(auth.ready, isFalse);
    });

    test('서명이 위조된 ID 토큰이면 저장하지 않는다', () async {
      mock.signWith = newKey();
      await expectLater(auth.signIn(openBrowser: mock.browser, port: 0), throwsA(isA<GptAuthError>()));
      expect(auth.session, isNull);
      expect(auth.savedClientId, isNull);
    });

    test('구독 사용 동의 없이 로그인만 되면 GPT 요청을 보내지 않는다', () async {
      mock.grantedScope = 'openid profile email offline_access';
      final s = await auth.signIn(openBrowser: mock.browser, port: 0);
      expect(s.planUse, isFalse);
      auth.confirmLimit(true);
      expect(auth.ready, isFalse);
      final r = await adapter().perform(gptTask(const Duration(seconds: 5)));
      expect(r, isA<Unavailable>());
      expect(mock.responseBodies, isEmpty);
    });

    test('사용자가 동의하지 않으면 코드를 교환하지 않는다', () async {
      await expectLater(auth.signIn(openBrowser: (u) => mock.browser(u, error: 'access_denied'), port: 0), throwsA(isA<GptAuthError>()));
      expect(mock.tokenCount, 0);
    });

    test('발급된 client_id 없이 돌아온 첫 등록은 미완료로 본다', () async {
      await expectLater(auth.signIn(openBrowser: (u) => mock.browser(u, returnClient: false), port: 0), throwsA(isA<GptAuthError>()));
      expect(auth.session, isNull);
    });

    test('앱 한도 확인은 계정·워크스페이스·client_id에 묶인다: 다른 워크스페이스로 다시 로그인하면 다시 확인', () async {
      await connect();
      expect(auth.ready, isTrue);
      mock.accountId = 'acct-2';
      await auth.signIn(openBrowser: mock.browser, port: 0);
      expect(auth.ready, isFalse);
      expect(auth.blocker, contains('앱 한도'));
    });
  });

  group('답변 (Responses API 스트리밍)', () {
    test('response.completed로 끝난 답만 받고, 요청 모델과 응답 버전을 따로 남긴다', () async {
      await connect();
      final r = await adapter().perform(gptTask(const Duration(seconds: 5)));
      expect(r, isA<Spoke>());
      final s = r as Spoke;
      expect(s.text, '안녕하세요, GPT입니다.');
      expect(s.model, 'gpt-6'); // visibility == list 인 첫 모델
      expect(s.modelVersion, 'gpt-6-2026-11-01');
      final body = mock.responseBodies.single;
      expect(body['store'], isFalse);
      expect(body['stream'], isTrue);
      expect(body['input'], isA<List>());
      expect(mock.responseAuth.single, 'Bearer at-1');
    });

    test('completed 전에 끊긴 스트림과 빈 답은 완료 처리하지 않는다', () async {
      await connect();
      mock.responses = (req, n) => MockOpenAI.sse(req, ['절반만'], complete: false);
      expect(await adapter().perform(gptTask(const Duration(seconds: 5))), isA<Failed>());
      mock.responses = (req, n) => MockOpenAI.sse(req, const [], model: 'gpt-6');
      expect(await adapter().perform(gptTask(const Duration(seconds: 5))), isA<Failed>());
    });

    test('429 한도는 다시 보내지 않고 멈춘다 (스트림 중 response.failed로 와도 같음)', () async {
      await connect();
      mock.responses = (req, n) async => MockOpenAI.error(req, 429, 'subscription_sharing_usage_limit_exceeded');
      expect(await adapter().perform(gptTask(const Duration(seconds: 5))), isA<LimitHit>());
      expect(mock.responseBodies.length, 1);

      mock.responses = (req, n) async {
        req.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.write('data: ${jsonEncode({
              'type': 'response.failed',
              'response': {
                'error': {'code': 'subscription_sharing_usage_limit_exceeded', 'message': 'limit'}
              }
            })}\n\n');
      };
      expect(await adapter().perform(gptTask(const Duration(seconds: 5))), isA<LimitHit>());
      expect(mock.responseBodies.length, 2);
    });

    test('503 usage_unavailable은 마감 안에서 한 번 더 보내 답을 받는다', () async {
      await connect();
      mock.responses = (req, n) async {
        if (n == 1) return MockOpenAI.error(req, 503, 'subscription_sharing_usage_unavailable');
        await MockOpenAI.sse(req, ['두 번째에 성공'], model: 'gpt-6');
      };
      final r = await adapter().perform(gptTask(const Duration(seconds: 5)));
      expect((r as Spoke).text, '두 번째에 성공');
      expect(mock.responseBodies.length, 2);
    });

    test('마감이 지났으면 요청 0건, 스트림 중 마감되면 중단하고 저장하지 않는다', () async {
      await connect();
      final expired = gptTask(const Duration(milliseconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(await adapter().perform(expired), isA<Failed>());
      expect(mock.responseBodies, isEmpty);

      mock.responses = (req, n) => MockOpenAI.sse(req, ['느린', '스트림', '입니다'], model: 'gpt-6', gap: const Duration(milliseconds: 400));
      final r = await adapter().perform(gptTask(const Duration(milliseconds: 600)));
      expect(r, isA<Failed>());
    });

    test('이용 대상이 아닌 계정(403 not_eligible)은 재연결 필요로 멈춘다', () async {
      await connect();
      mock.responses = (req, n) async => MockOpenAI.error(req, 403, 'subscription_sharing_user_not_eligible');
      expect(await adapter().perform(gptTask(const Duration(seconds: 5))), isA<Unavailable>());
      expect(mock.responseBodies.length, 1);
    });
  });

  group('토큰 갱신', () {
    test('401이면 한 번 갱신해 다시 보내고, 교체된 리프레시 토큰을 바로 저장한다', () async {
      await connect();
      mock.responses = (req, n) async {
        if (n == 1) return MockOpenAI.error(req, 401, 'subscription_sharing_invalid_user');
        await MockOpenAI.sse(req, ['갱신 뒤 성공'], model: 'gpt-6');
      };
      final r = await adapter().perform(gptTask(const Duration(seconds: 5)));
      expect((r as Spoke).text, '갱신 뒤 성공');
      expect(mock.refreshCount, 1);
      expect(mock.responseAuth, ['Bearer at-1', 'Bearer at-2']);
      expect(auth.session!.refreshToken, 'rt-2');
    });

    test('동시에 갱신이 필요해도 갱신 요청은 한 번만 보낸다 (single-flight)', () async {
      await connect();
      mock.refreshDelay = const Duration(milliseconds: 100);
      final results = await Future.wait([auth.accessToken(stale: 'at-1'), auth.accessToken(stale: 'at-1'), auth.accessToken(stale: 'at-1')]);
      expect(results.toSet(), {'at-2'});
      expect(mock.refreshCount, 1);
      // 이미 바뀐 뒤 늦게 도착한 401은 새 토큰을 그대로 쓴다 (다시 갱신하지 않음)
      expect(await auth.accessToken(stale: 'at-1'), 'at-2');
      expect(mock.refreshCount, 1);
    });

    test('갱신 후에도 401이면 재로그인을 안내하되, 토큰을 지우지 않는다', () async {
      await connect();
      mock.responses = (req, n) async => MockOpenAI.error(req, 401, 'subscription_sharing_invalid_user');
      expect(await adapter().perform(gptTask(const Duration(seconds: 5))), isA<Unavailable>());
      expect(auth.session, isNotNull);
      expect(mock.refreshCount, 1);
    });

    test('리프레시 토큰이 더 쓸 수 없으면(invalid_grant) 토큰만 지우고 client_id는 남긴다', () async {
      await connect();
      mock.refreshError = 'invalid_grant';
      mock.responses = (req, n) async => MockOpenAI.error(req, 401, 'subscription_sharing_invalid_user');
      expect(await adapter().perform(gptTask(const Duration(seconds: 5))), isA<Unavailable>());
      expect(auth.session, isNull);
      expect(auth.savedClientId, 'oaiapp_test1');
      expect(auth.ready, isFalse);
    });
  });

  test('Claude 없이 GPT(PM)와 Gemini만으로 회의가 끝까지 진행되고, GPT 답은 회의록에 정확히 1건씩 저장된다', () async {
    await connect();
    var n = 0;
    mock.responses = (req, call) => MockOpenAI.sse(req, ['GPT 발언 ${++n}'], model: 'gpt-6-2026-11-01');
    final engine = makeEngine({'gpt': adapter(), 'gemini': FakeAdapter('Gemini')}, rounds: 1);
    await engine.runUntilBlocked();
    expect(engine.meeting.status, MeetingStatus.done);
    final gpt = engine.meeting.entries.where((e) => e.memberId == 'gpt' && e.kind == EntryKind.speech).map((e) => e.text).toList();
    expect(gpt, ['GPT 발언 1']);
    final concl = engine.meeting.entries.where((e) => e.kind == EntryKind.conclusion).single;
    expect(concl.memberId, 'gpt');
    expect(concl.text, 'GPT 발언 2');
    expect(engine.meeting.turns.first.model, 'gpt-6-2026-11-01');
    expect(engine.meeting.turns.first.requestedModel, 'gpt-6');
  });

  group('build-36 모델 선택', () {
    test('목록은 visibility=list 모델만 (모델 호출 없음)', () async {
      await connect();
      expect(await adapter().availableModels(), ['gpt-6']);
      expect(mock.responseBodies, isEmpty);
    });

    test('고른 모델이 허용 목록에 있으면 그 모델로, 없으면 다른 모델로 바꾸지 않고 멈춘다', () async {
      await connect();
      final ok = await adapter().perform(gptTask(const Duration(seconds: 20), model: 'gpt-6'));
      expect(ok, isA<Spoke>());
      expect(mock.responseBodies.single['model'], 'gpt-6');
      final no = await adapter().perform(gptTask(const Duration(seconds: 20), model: 'gpt-9-pro'));
      expect(no, isA<Unavailable>());
      expect((no as Unavailable).reason, contains('자동 전환하지 않아요'));
      expect(mock.responseBodies.length, 1); // 요청 0건 추가
    });
  });
}
