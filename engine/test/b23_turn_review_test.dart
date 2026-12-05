import 'dart:async';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'gpt_test.dart' show MockOpenAI;
import 'support.dart' show makeEngine, FakeAdapter;

void main() {
  late MockOpenAI provider;
  late Directory tmp;
  late GptAdapter gpt;
  setUp(() async {
    provider = MockOpenAI();
    await provider.start();
    tmp = Directory.systemTemp.createTempSync('review23');
    final auth = GptAuth(
        vault: Vault(KimPaths(tmp)),
        authBase: Uri.parse(provider.base),
        issuer: provider.base);
    await auth.signIn(openBrowser: provider.browser, port: 0);
    auth.confirmLimitPercent(90);
    gpt = GptAdapter(
        auth: auth,
        apiBase: Uri.parse('${provider.base}/v1'),
        model: 'gpt-test',
        unavailableDelays: const [Duration.zero]);
  });
  tearDown(() async {
    await provider.close();
    tmp.deleteSync(recursive: true);
  });
  test(
      'request accepted, header connection lost: review persists and no new generation on restart',
      () async {
    provider.responses = (request, count) async {
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
    };
    final store = SqliteStore.open('${tmp.path}/status.db');
    final engine = makeEngine({'gpt': gpt, 'other': FakeAdapter('other')},
        rounds: 1, store: store);
    await engine.runUntilBlocked();
    expect(engine.meeting.status, MeetingStatus.needsAttention);
    expect(engine.currentTurn!.status, TurnStatus.review);
    expect(provider.responseBodies, hasLength(1));
    store.close();
    final restarted = SqliteStore.open('${tmp.path}/status.db');
    final restored = TurnEngine.restore(
        store: restarted,
        meetingId: 'm1',
        adapters: {'gpt': gpt, 'other': FakeAdapter('other')});
    await restored.runUntilBlocked();
    expect(restored.currentTurn!.status, TurnStatus.review);
    expect(restored.meeting.status, MeetingStatus.needsAttention);
    expect(provider.responseBodies, hasLength(1));
    restarted.close();
  });
  test(
      'request body accepted, no header by deadline: preserve uncertain outcome for review',
      () async {
    final release = Completer<void>();
    final got = Completer<void>();
    provider.responses = (request, count) async {
      if (!got.isCompleted) got.complete();
      await release.future;
    };
    final store = SqliteStore.open('${tmp.path}/status.db');
    final engine = makeEngine({'gpt': gpt, 'other': FakeAdapter('other')},
        rounds: 1,
        store: store,
        adapterTimeout: const Duration(milliseconds: 300));
    try {
      final run = engine.step();
      await got.future.timeout(const Duration(seconds: 2));
      await run;
      expect(provider.responseBodies, hasLength(1));
      expect(engine.currentTurn!.status, TurnStatus.review);
      expect(engine.meeting.status, MeetingStatus.needsAttention);
    } finally {
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      store.close();
    }
  });
}
