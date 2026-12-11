// build-36: 회의방에서 첫 안건 입력, 일시 중지·즉시 중단·회의 취소
import 'dart:async';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'support.dart';

/// 마감·취소 신호(task.expired)를 볼 때까지 오래 걸리는 어댑터
class SlowAdapter implements Adapter {
  final String name;
  final Duration delay;
  int calls = 0;
  final _started = StreamController<void>.broadcast();
  SlowAdapter(this.name, {this.delay = const Duration(seconds: 2)});
  Stream<void> get started => _started.stream;

  @override
  Future<TurnResult> perform(TurnTask task) async {
    calls++;
    _started.add(null);
    final until = DateTime.now().add(delay);
    while (DateTime.now().isBefore(until)) {
      if (task.expired) return const Uncertain('취소됨');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return Spoke(task.conclude ? '$name 결론' : '$name ${task.round}라운드 의견');
  }
}

void main() {
  late EngineServer server;
  late EngineClient client;
  late Adapter gemini;

  Future<void> boot(Adapter g) async {
    gemini = g;
    server = EngineServer(store: SqliteStore.memory(), adapterFor: (kind, id) => kind == 'gemini' ? gemini : null);
    await server.start();
    client = EngineClient(port: server.port, token: server.token, clientId: 'app');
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
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  test('준비 회의: 열기·재진입 때 모델 호출 0건, 첫 안건은 한 번만 시작한다', () async {
    final g = FakeAdapter('Gemini');
    await boot(g);
    final body = {
      'draft': true,
      'requestId': 'r1',
      'rounds': 1,
      'members': [
        {'kind': 'gemini', 'name': 'Gemini'},
        {'kind': 'gemini', 'name': 'Gemini2'},
      ],
    };
    final v = await client.post('/meetings', body);
    final again = await client.post('/meetings', body);
    expect(again['id'], v['id']);
    final id = v['id'];
    expect(v['status'], 'draft');
    await client.get('/meetings/$id');
    await client.get('/meetings/$id/changes?since=0&timeout=1');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(g.tasks, isEmpty);

    final b1 = await client.post('/meetings/$id/begin', {'agenda': '출장 비용 비교'});
    final b2 = await client.post('/meetings/$id/begin', {'agenda': '출장 비용 비교'});
    expect(b1['started'], isTrue);
    expect(b2['started'], isFalse);
    final done = await waitFor(id, (v) => v['status'] == 'done');
    expect(done['agenda'], '출장 비용 비교');
    expect([for (final e in done['entries']) if (e['kind'] == 'agenda') e].length, 1);
    expect(g.tasks.length, 3); // 발언 2 + 결론 1 (안건 중복 시작 없음)
  });

  test('일시 중지: 진행 중 발언은 끝까지 받고 멈춘 뒤, 재개하면 다음 차례부터', () async {
    final g = SlowAdapter('Gemini', delay: const Duration(milliseconds: 600));
    await boot(g);
    final first = g.started.first;
    final v = await client.post('/meetings', {
      'agenda': '안건',
      'rounds': 1,
      'members': [
        {'kind': 'gemini', 'name': 'A'},
        {'kind': 'gemini', 'name': 'B'},
      ],
    });
    final id = v['id'];
    await first;
    final p = await client.post('/meetings/$id/pause');
    expect(p['hold'], isTrue);
    expect(p['status'], 'running'); // 아직 A가 말하는 중
    final held = await waitFor(id, (v) => v['status'] == 'held');
    expect([for (final e in held['entries']) if (e['kind'] == 'speech') e].length, 1); // A 발언은 저장
    expect(g.calls, 1);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(g.calls, 1); // 멈춘 동안 다음 차례를 보내지 않음

    await client.post('/meetings/$id/resume');
    final done = await waitFor(id, (v) => v['status'] == 'done');
    expect([for (final e in done['entries']) if (e['kind'] == 'speech') e].length, 2);
    expect(g.calls, 3);
  });

  test('즉시 중단: 진행 중 요청을 끊고 확인 필요로 남기며 다시 보내지 않는다. 재개는 다음 차례부터', () async {
    final g = SlowAdapter('Gemini', delay: const Duration(seconds: 5));
    await boot(g);
    final first = g.started.first;
    final v = await client.post('/meetings', {
      'agenda': '안건',
      'rounds': 1,
      'members': [
        {'kind': 'gemini', 'name': 'A'},
        {'kind': 'gemini', 'name': 'B'},
      ],
    });
    final id = v['id'];
    await first;
    final sw = Stopwatch()..start();
    await client.post('/meetings/$id/stop');
    final r = await waitFor(id, (v) => v['status'] == 'needsAttention');
    expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
    expect(r['hold'], isTrue);
    expect(g.calls, 1);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(g.calls, 1); // 자동 재전송 0건

    await client.post('/meetings/$id/resume');
    await waitFor(id, (v) => g.calls >= 2);
    final after = await client.get('/meetings/$id');
    expect(after['current']['memberId'], 'gemini:2'); // A는 다시 보내지 않고 B부터
    expect(g.calls, 2);
    await client.post('/meetings/$id/cancel');
  });

  test('회의 취소: 회의록은 남기고, 늦게 온 AI 응답과 Claude 제출은 저장하지 않는다', () async {
    final g = SlowAdapter('Gemini', delay: const Duration(milliseconds: 500));
    await boot(g);
    final v = await client.post('/meetings', {
      'agenda': '안건',
      'rounds': 1,
      'members': [
        {'kind': 'host', 'name': 'Claude'},
        {'kind': 'gemini', 'name': 'Gemini'},
      ],
    });
    final id = v['id'];
    final turn = v['current'];
    final c = await client.post('/meetings/$id/cancel');
    expect(c['cancelled'], isTrue);
    expect(c['closed'], isTrue);
    final s = await client.post('/meetings/$id/submit', {'turnId': turn['turnId'], 'attemptId': turn['attemptId'], 'text': '늦은 Claude 발언'});
    expect(s['outcome'], 'stopped');
    await client.post('/meetings/$id/followup', {'text': '후속'});
    await Future<void>.delayed(const Duration(milliseconds: 800));
    final after = await client.get('/meetings/$id');
    expect([for (final e in after['entries']) if (e['kind'] == 'speech' || e['kind'] == 'conclusion') e], isEmpty);
    expect(g.calls, 0);
    expect(after['followUps'], 0);

    // 진행 중인 AI 요청이 있을 때 취소 → 늦은 응답 버림
    final g2 = g;
    final first = g2.started.first;
    final v2 = await client.post('/meetings', {
      'agenda': '안건2',
      'rounds': 1,
      'members': [
        {'kind': 'gemini', 'name': 'A'},
        {'kind': 'gemini', 'name': 'B'},
      ],
    });
    await first;
    await client.post('/meetings/${v2['id']}/cancel');
    await Future<void>.delayed(const Duration(milliseconds: 800));
    final a2 = await client.get('/meetings/${v2['id']}');
    expect([for (final e in a2['entries']) if (e['kind'] == 'speech' || e['kind'] == 'conclusion') e], isEmpty);
    expect(a2['status'], 'done');
  });

  test('Claude 차례에서 즉시 중단하면 늦은 제출을 저장하지 않고 MCP는 멈추라고 안내한다', () async {
    await boot(FakeAdapter('Gemini'));
    final v = await client.post('/meetings', {
      'agenda': '안건',
      'rounds': 1,
      'members': [
        {'kind': 'host', 'name': 'Claude'},
        {'kind': 'gemini', 'name': 'Gemini'},
      ],
    });
    final id = v['id'];
    final turn = v['current'];
    await client.post('/meetings/$id/stop');
    final m = McpConnector(engine: () async => client, waitStep: const Duration(seconds: 1), maxPolls: 2);
    final r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': turn['turnId'], 'attempt_id': turn['attemptId'], 'text': '늦은 발언'});
    expect(((r['content'] as List).first as Map)['text'], contains('[중단]'));
    final after = await client.get('/meetings/$id');
    expect([for (final e in after['entries']) if (e['kind'] == 'speech') e], isEmpty);
    expect(after['status'], 'needsAttention');
  });

  test('일시 중지 중 Claude는 추가 전송 없이 재개를 기다렸다가 이어 간다', () async {
    final g = SlowAdapter('Gemini', delay: const Duration(milliseconds: 400));
    await boot(g);
    final v = await client.post('/meetings', {
      'agenda': '안건',
      'rounds': 1,
      'members': [
        {'kind': 'gemini', 'name': 'Gemini'},
        {'kind': 'host', 'name': 'Claude'},
      ],
    });
    final id = v['id'];
    final host = EngineClient(port: server.port, token: server.token, clientId: 'mcp-1');
    final m = McpConnector(engine: () async => host, waitStep: const Duration(seconds: 2), maxPolls: 5, idleMax: 3);
    await client.post('/meetings/$id/pause');
    var r = await m.call('wait_next', {'meeting_id': id});
    String text(Map r) => ((r['content'] as List).first as Map)['text'] as String;
    expect(text(r), contains('재개 대기'));
    unawaited(Future<void>.delayed(const Duration(milliseconds: 300), () => client.post('/meetings/$id/resume')));
    final sw = Stopwatch()..start();
    r = await m.call('wait_next', {'meeting_id': id});
    expect(sw.elapsed, lessThan(const Duration(milliseconds: 1500)));
    final s = r['structuredContent'] as Map;
    expect(s['status'], 'waitingHost'); // 재개 뒤 곧바로 Claude 차례
    host.close();
  });
}
