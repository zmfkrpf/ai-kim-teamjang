// Place next to gpt_test.dart. Uses the project's loopback mock provider only.
import 'dart:async';
import 'dart:io';
import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';
import 'gpt_test.dart' show MockOpenAI, gptTask;

void main() {
  late MockOpenAI provider;
  late Directory tmp;
  late GptAuth auth;
  late GptAdapter adapter;
  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('kimteam-b23-transport-');
    provider = MockOpenAI();
    await provider.start();
    auth = GptAuth(
        vault: Vault(KimPaths(tmp)),
        authBase: Uri.parse(provider.base),
        issuer: provider.base);
    await auth.signIn(openBrowser: provider.browser, port: 0);
    expect(auth.confirmLimitPercent(90), isTrue);
    adapter = GptAdapter(
        auth: auth,
        apiBase: Uri.parse('${provider.base}/v1'),
        unavailableDelays: const [Duration(milliseconds: 20)]);
  });
  tearDown(() async {
    await provider.close();
    tmp.deleteSync(recursive: true);
  });

  test('첫 응답 헤더를 기다리는 중 한도 확인을 철회하면 늦은 완료를 채택하지 않는다', () async {
    final received = Completer<void>();
    final sendReply = Completer<void>();
    provider.responses = (req, _) async {
      received.complete();
      await sendReply.future;
      await MockOpenAI.sse(req, ['늦게 도착한 발언']);
    };
    final result = adapter.perform(gptTask(const Duration(seconds: 10)));
    await received.future;
    auth.confirmLimitPercent(0);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    sendReply.complete();
    final outcome = await result;
    expect(provider.responseBodies, hasLength(1));
    expect(auth.ready, isFalse);
    expect(outcome, isNot(isA<Spoke>()));
  });

  test('본문을 받은 뒤 받은 일반 게이트웨이 504는 재발송하지 않고 검토 상태로 돌려준다', () async {
    provider.responses = (req, n) async {
      if (n == 1) {
        req.response.statusCode = HttpStatus.gatewayTimeout;
        req.response.write('upstream timed out');
        return;
      }
      await MockOpenAI.sse(req, ['재전송 결과']);
    };
    final outcome = await adapter.perform(gptTask(const Duration(seconds: 10)));
    expect(provider.responseBodies.length, 1);
    expect(outcome, isA<Uncertain>());
  });
}
