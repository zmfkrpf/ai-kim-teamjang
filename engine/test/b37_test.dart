// build-37: 독립 1라운드 · 맥락 예산 · 6항목 결론 · 회의 방식 · 활동 기록 · 앱 화면으로 돌아오기
import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late EngineServer server;
  late EngineClient client;
  late FakeAdapter gpt;
  late FakeAdapter gem;

  Future<void> boot() async {
    gpt = FakeAdapter('GPT');
    gem = FakeAdapter('Gemini');
    server = EngineServer(
      store: SqliteStore.memory(),
      adapterFor: (kind, id) => switch (kind) { 'gpt' => gpt, 'gemini' => gem, _ => null },
    );
    await server.start();
    client = EngineClient(port: server.port, token: server.token, clientId: 'kim-app');
  }

  tearDown(() async {
    client.close();
    await server.close();
  });

  Future<Map<String, dynamic>> waitFor(String id, bool Function(Map<String, dynamic>) ok, {int seconds = 8}) async {
    final until = DateTime.now().add(Duration(seconds: seconds));
    while (true) {
      final v = Map<String, dynamic>.from(await client.get('/meetings/$id'));
      if (ok(v)) return v;
      if (DateTime.now().isAfter(until)) fail('기다리는 상태가 오지 않음: ${v['status']}');
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
  }

  Future<Map<String, dynamic>> submitHost(String id, Map<String, dynamic> v, String text) async {
    final cur = v['current'] as Map;
    final r = await client.post('/meetings/$id/submit', {'turnId': cur['turnId'], 'attemptId': cur['attemptId'], 'text': text});
    expect(r['outcome'], 'accepted');
    return Map<String, dynamic>.from(r['meeting']);
  }

  const members = [
    {'kind': 'host', 'name': 'Claude'},
    {'kind': 'gpt', 'name': 'GPT'},
    {'kind': 'gemini', 'name': 'Gemini'},
  ];

  test('독립 1라운드: 자동 AI 먼저, Claude 마지막. 1라운드에서는 서로의 1라운드 의견을 못 보고, 2라운드부터 모두 본다', () async {
    await boot();
    final created = await client.post('/meetings', {
      'agenda': '점심 메뉴 하나',
      'rounds': 2,
      'style': 'quick',
      'independentFirstRound': true,
      'members': members,
    });
    final id = created['id'] as String;
    var v = await waitFor(id, (v) => v['status'] == 'waitingHost');

    // 1라운드: GPT → Gemini → Claude 순서, 서로 보지 않음
    expect([for (final e in v['entries']) if (e['kind'] == 'speech') e['memberName']], ['GPT', 'Gemini']);
    expect(gpt.tasks.single.instructions, contains('독립 의견 차례'));
    expect(gem.tasks.single.instructions, isNot(contains('GPT 1라운드 의견')));
    final hostR1 = '${v['current']['instructions']}';
    expect(hostR1, isNot(contains('GPT 1라운드 의견')));
    expect(hostR1, isNot(contains('Gemini 1라운드 의견')));
    expect(hostR1, contains('핵심만 5줄')); // 빠르게
    expect(v['blindActive'], isTrue);

    // Claude 커넥터의 회의록 조회도 남의 1라운드 의견을 빼고 보여 준다 (앱 화면에는 모두 보임)
    final m = McpConnector(engine: () async => client, waitStep: const Duration(seconds: 1));
    final seen = (await m.call('get_meeting', {'meeting_id': id}))['content'][0]['text'] as String;
    expect(seen, isNot(contains('GPT 1라운드 의견')));
    expect(seen, isNot(contains('Gemini 1라운드 의견')));

    // 2라운드: PM(Claude)이 먼저, 1라운드 의견을 모두 본다
    v = await submitHost(id, v, 'Claude 1라운드 의견');
    v = await waitFor(id, (v) => v['status'] == 'waitingHost');
    expect(v['blindActive'], isFalse);
    final hostR2 = '${v['current']['instructions']}';
    expect(hostR2, allOf(contains('GPT 1라운드 의견'), contains('Gemini 1라운드 의견'), contains('2라운드 당신 차례')));

    // 2라운드 GPT·Gemini는 Claude 2라운드까지 보고, 결론은 6항목
    v = await submitHost(id, v, 'Claude 2라운드 의견');
    v = await waitFor(id, (v) => v['status'] == 'waitingHost' && v['current']['kind'] == 'conclusion');
    expect(gpt.tasks.last.instructions, contains('Claude 2라운드 의견'));
    final concl = '${v['current']['instructions']}';
    for (final (title, _) in conclusionSections) {
      expect(concl, contains(title));
    }
    expect(concl, contains('## 6. 재검토 조건'));
    v = await submitHost(id, v, '## 1. 최종 결론\n김치찌개');
    expect(v['status'], 'done');

    // 활동 기록: 시각과 팀원 이름이 붙는다
    final act = [for (final a in await client.get('/meetings/$id/activity')) Map<String, dynamic>.from(a)];
    expect(act.map((a) => a['kind']), containsAll(['meeting_started', 'completed', 'meeting_done']));
    expect(act.every((a) => a['at'] != null), isTrue);
    expect(act.where((a) => a['kind'] == 'completed').map((a) => a['memberName']), containsAll(['GPT', 'Gemini', 'Claude']));
  });

  test('독립 1라운드를 요청하지 않은 회의는 예전 순서와 보기 그대로다', () async {
    await boot();
    final created = await client.post('/meetings', {'agenda': '예전 방식', 'rounds': 1, 'members': members});
    final v = await waitFor(created['id'] as String, (v) => v['status'] == 'waitingHost');
    expect([for (final e in v['entries']) if (e['kind'] == 'speech') e], isEmpty); // Claude(PM)가 먼저
    expect(v['blindFirstRound'], isFalse);
    expect('${v['current']['instructions']}', contains('15줄')); // 보통
  });

  group('맥락 예산', () {
    Meeting longMeeting({int rounds = 4, int size = 5000}) {
      final m = Meeting(id: 'mb', agenda: '긴 회의', order: ['a', 'b'], rounds: rounds + 1);
      m.members['a'] = Member(id: 'a', name: 'A');
      m.members['b'] = Member(id: 'b', name: 'B');
      final at = DateTime(2026, 12, 20);
      m.entries.add(Entry(kind: EntryKind.interjection, text: '예산은 30만 원 안쪽', round: 1, at: at));
      for (var r = 1; r <= rounds; r++) {
        for (final who in ['a', 'b']) {
          m.entries.add(Entry(kind: EntryKind.speech, text: '$who-$r ${'가' * size}', memberId: who, round: r, at: at));
        }
      }
      return m;
    }

    Turn turn(int round) => Turn(id: 99, meetingId: 'mb', round: round, memberId: 'a', kind: TurnKind.speech);

    test('넘치면 오래된 발언부터 빼고, 지시는 남기고, 뺐다는 사실을 알린다', () {
      final m = longMeeting();
      final t = selectTranscript(meeting: m, turn: turn(5), member: m.members['a']!, members: m.members);
      expect(t.text.length, lessThanOrEqualTo(transcriptBudget + 200));
      expect(t.dropped, greaterThan(0));
      expect(t.text, contains('예산은 30만 원 안쪽'));
      expect(t.text, contains('생략했어요'));
      expect(t.text, contains('a-4')); // 직전 라운드는 그대로
      expect(t.text, isNot(contains('a-1 ')));
      final full = buildInstructions(meeting: m, turn: turn(5), member: m.members['a']!, members: m.members);
      expect(full, contains('발언 ${t.dropped}개를 생략'));
      expect(full.length, lessThan(AgyAdapter.maxPromptChars));
    });

    test('직전 라운드만으로도 넘치면 긴 발언을 앞뒤만 남기고 줄인다', () {
      final m = longMeeting(rounds: 2, size: 9000);
      final t = selectTranscript(meeting: m, turn: turn(2), member: m.members['a']!, members: m.members);
      expect(t.shortened, greaterThan(0));
      expect(t.text, contains('…(중략)…'));
      expect(t.text.length, lessThanOrEqualTo(transcriptBudget + 200));
    });

    test('예산 안이면 아무것도 줄이지 않는다', () {
      final m = longMeeting(rounds: 2, size: 100);
      final t = selectTranscript(meeting: m, turn: turn(3), member: m.members['a']!, members: m.members);
      expect(t.dropped + t.shortened, 0);
      expect(t.text, contains('a-1 '));
    });
  });

  group('앱 화면으로 돌아오기', () {
    Future<(String, List<int>, McpConnector)> setup({required bool returnToApp}) async {
      await boot();
      await client.post('/hello', {'pid': 4242});
      final created = await client.post('/meetings', {
        'agenda': '돌아오기',
        'rounds': 1,
        'independentFirstRound': true,
        'returnToApp': returnToApp,
        'members': members,
      });
      final id = created['id'] as String;
      await client.post('/meetings/$id/claude-opened');
      final calls = <int>[];
      final m = McpConnector(
        engine: () async => client,
        waitStep: const Duration(seconds: 1),
        toFront: (pid) {
          calls.add(pid);
          return ReturnResult.front;
        },
      );
      return (id, calls, m);
    }

    test('Claude가 처음 참여할 때 한 번만 앱 화면을 앞으로 가져오고 결과를 활동 기록에 남긴다', () async {
      final (id, calls, m) = await setup(returnToApp: true);
      await m.call('wait_next', {'meeting_id': id});
      await m.call('get_meeting', {'meeting_id': id});
      expect(calls, [4242]);
      final act = [for (final a in await client.get('/meetings/$id/activity')) Map<String, dynamic>.from(a)];
      expect(act.where((a) => a['kind'] == 'app_return').single['detail'], 'front');
    });

    test('끄면 앱 화면을 건드리지 않는다', () async {
      final (id, calls, m) = await setup(returnToApp: false);
      await m.call('wait_next', {'meeting_id': id});
      expect(calls, isEmpty);
    });
  });
}
