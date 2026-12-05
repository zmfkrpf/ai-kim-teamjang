// build-22 (de39ecb). engine/test/에 넣고 engine/에서 실행하세요.
// dart test test/build22_gpt_regression_test.dart
// 기존 테스트의 루프백 서버와 임시 저장소만 사용합니다.
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'gpt_test.dart' show MockOpenAI, gptTask;

void main() {
  late MockOpenAI provider;
  late Directory temp;
  late GptAuth auth;

  setUp(() async {
    provider = MockOpenAI();
    await provider.start();
    temp = Directory.systemTemp.createTempSync('kimteam-b22-review-');
    auth = GptAuth(
      vault: Vault(KimPaths(temp)),
      authBase: Uri.parse(provider.base),
      issuer: provider.base,
    );
  });

  tearDown(() async {
    await provider.close();
    temp.deleteSync(recursive: true);
  });

  Future<void> connect() async {
    await auth.signIn(openBrowser: provider.browser, port: 0);
    auth.confirmLimit(true);
  }

  GptAdapter adapter() => GptAdapter(
    auth: auth,
    apiBase: Uri.parse('${provider.base}/v1'),
    unavailableDelays: const [Duration(milliseconds: 25)],
  );

  test('신규 등록 중 코드 교환을 한 번 재시도해도 신규 등록 안내를 유지한다', () async {
    provider.failExchanges = 1;
    await auth.signIn(openBrowser: provider.browser, port: 0);
    expect(provider.authorizeParams.map((params) => params['client_id']), [
      'dynamic_agent_client',
      provider.issuedClient,
    ]);
    expect(auth.lastSignInWasNewRegistration, isTrue);
  });

  test('로그아웃 전에 시작된 갱신이 늦게 끝나도 세션을 되살리지 않는다', () async {
    await connect();
    provider.refreshDelay = const Duration(milliseconds: 350);
    final refresh = auth.accessToken(stale: auth.session!.accessToken);
    Future<void> waitForRefreshRequest() async {
      while (provider.refreshCount == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    await waitForRefreshRequest().timeout(const Duration(seconds: 3));
    auth.forget();
    // 갱신을 취소하거나 완료를 버리는 두 구현 모두 허용한다.
    await refresh.then<void>((_) {}, onError: (Object _) {});
    expect(auth.session, isNull);
    expect(auth.ready, isFalse);
  });

  test('503 이후 한도 확인을 철회하면 추가 생성 요청을 보내지 않는다', () async {
    await connect();
    provider.responses = (request, count) async {
      if (count == 1) {
        auth.confirmLimit(false);
        MockOpenAI.error(
          request,
          503,
          'subscription_sharing_usage_unavailable',
        );
        return;
      }
      await MockOpenAI.sse(request, ['재전송에 응답']);
    };
    final result = await adapter().perform(gptTask(const Duration(seconds: 5)));
    expect(provider.responseBodies, hasLength(1));
    expect(result, isNot(isA<Spoke>()));
  });

  test('공급자가 본문을 받고 응답 전에 연결이 끊기면 같은 차례를 자동 재발송하지 않는다', () async {
    await connect();
    provider.responses = (request, count) async {
      // 이 콜백 시점에 기존 MockOpenAI가 이미 전체 요청 본문을 읽어 기록했다.
      if (count == 1) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      }
      await MockOpenAI.sse(request, ['재전송에 응답']);
    };
    final result = await adapter().perform(gptTask(const Duration(seconds: 5)));
    expect(provider.responseBodies, hasLength(1));
    expect(result, isNot(isA<Spoke>()));
  });
}
