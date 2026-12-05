import 'dart:async';
import 'dart:io';
import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';
import 'gpt_test.dart' show MockOpenAI, gptTask;

void main() {
  test('a pending remote revocation immediately blocks local generation',
      () async {
    final dir = Directory.systemTemp.createTempSync('kimteam-logout-');
    final provider = MockOpenAI();
    await provider.start();
    final discovery = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final waiting = Completer<void>();
    final release = Completer<void>();
    discovery.listen((request) async {
      if (!waiting.isCompleted) waiting.complete();
      await release.future;
      request.response.write('{}');
      await request.response.close();
    });
    Process? cli;
    try {
      final auth = GptAuth(
          vault: Vault(KimPaths(dir)),
          authBase: Uri.parse(provider.base),
          issuer: provider.base);
      await auth.signIn(openBrowser: provider.browser, port: 0);
      auth.confirmLimitPercent(90);
      final entry = File('bin/kimteam_engine.dart').absolute.uri;
      final pkg = File('.dart_tool/package_config.json').absolute.path;
      final driver = File('${dir.path}/disconnect_driver.dart');
      // Read the engine's unmodified CLI. All discovery requests go to our loopback server.
      await driver.writeAsString("""
import 'dart:io';
import '$entry' as cli;
class LocalDiscovery implements HttpClient {
  final HttpClient inner;
  LocalDiscovery(this.inner);
  @override
  Future<HttpClientRequest> getUrl(Uri uri) =>
      inner.getUrl(Uri.parse('http://127.0.0.1:${discovery.port}/discovery'));
  @override
  dynamic noSuchMethod(Invocation call) => super.noSuchMethod(call);
}
Future<void> main() async {
  final local = LocalDiscovery(HttpClient());
  await HttpOverrides.runZoned(() => cli.main(['disconnect-gpt']), createHttpClient: (_) => local);
  local.inner.close(force: true);
}
""");
      cli = await Process.start(
          Platform.resolvedExecutable, ['--packages=$pkg', driver.path],
          environment: {'KIMTEAM_HOME': dir.path});
      await waiting.future.timeout(const Duration(seconds: 15));
      final adapter =
          GptAdapter(auth: auth, apiBase: Uri.parse('${provider.base}/v1'));
      await adapter.perform(gptTask(const Duration(seconds: 4)));
      final countWhileDisconnecting = provider.responseBodies.length;
      release.complete();
      await cli.exitCode.timeout(const Duration(seconds: 10));
      expect(auth.ready, isFalse);
      expect(countWhileDisconnecting, 0);
    } finally {
      if (!release.isCompleted) release.complete();
      cli?.kill();
      await discovery.close(force: true);
      await provider.close();
      dir.deleteSync(recursive: true);
    }
  });
}
