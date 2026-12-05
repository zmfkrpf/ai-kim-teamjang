import 'dart:io';
import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';
import 'gpt_test.dart' show MockOpenAI, gptTask;

void main() {
  test('an old account A percentage prompt cannot approve account B', () async {
    final directory = Directory.systemTemp.createTempSync('kimteam-cap-');
    final mock = MockOpenAI();
    await mock.start();
    try {
      GptAuth openWindow() => GptAuth(
            vault: Vault(KimPaths(directory)),
            authBase: Uri.parse(mock.base),
            issuer: mock.base,
          );
      final firstWindow = openWindow();
      final secondWindow = openWindow();
      final a = await firstWindow.signIn(openBrowser: mock.browser, port: 0);
      // First window displays A and pauses for the user's percentage input.
      mock.sub = 'user-2';
      mock.accountId = 'workspace-2';
      mock.issuedClient = 'oaiapp_test2';
      final b = await secondWindow.signIn(
          openBrowser: mock.browser, port: 0, newAccount: true);
      expect(a.binding, isNot(b.binding));
      expect(secondWindow.ready, isFalse);
      // This is exactly the call the first window makes when the user enters 90 for A.
      firstWindow.confirmLimitPercent(90);
      final adapter =
          GptAdapter(auth: secondWindow, apiBase: Uri.parse('${mock.base}/v1'));
      await adapter.perform(gptTask(const Duration(seconds: 5)));
      expect(mock.responseBodies, isEmpty,
          reason:
              'B never received a limit confirmation. Its status is ${secondWindow.confirmedPercent}%.');
    } finally {
      await mock.close();
      directory.deleteSync(recursive: true);
    }
  });
}
