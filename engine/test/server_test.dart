import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'support.dart';

/// 실제 엔진 서버를 띄우고, Claude 커넥터(MCP)가 쓰는 흐름 그대로 시험한다.
void main() {
  late EngineServer server;
  late EngineClient client;
  late Adapter gemini;

  Future<void> boot({Adapter? g, Duration timeout = const Duration(seconds: 150)}) async {
    gemini = g ?? FakeAdapter('Gemini');
    server = EngineServer(
      store: SqliteStore.memory(),
      adapterFor: (kind, id) => kind == 'gemini' ? gemini : null,
      adapterTimeout: timeout,
    );
    await server.start();
    client = EngineClient(port: server.port, token: server.token, clientId: 'test');
  }

  tearDown(() async {
    client.close();
    await server.close();
  });

  test('토큰이 없거나 브라우저(Origin)에서 오면 거부한다', () async {
    await boot();
    final http = HttpClient();
    final r1 = await (await http.getUrl(Uri.parse('http://127.0.0.1:${server.port}/health'))).close();
    expect(r1.statusCode, 403);
    final req = await http.getUrl(Uri.parse('http://127.0.0.1:${server.port}/health'));
    req.headers.set('authorization', 'Bearer ${server.token}');
    req.headers.set('origin', 'https://evil.example');
    expect((await req.close()).statusCode, 403);
    http.close(force: true);
    expect((await client.get('/health'))['ok'], isTrue);
  });

  McpConnector mcp() => McpConnector(engine: () async => client, waitStep: const Duration(seconds: 2), maxPolls: 3);

  String text(Map<String, dynamic> r) => (r['content'] as List).first['text'] as String;

  test('무료 Claude + Gemini: 한 번 시작하면 도구 결과만으로 결론까지 이어진다', () async {
    await boot();
    final m = mcp();
    var r = await m.call('start_meeting', {'agenda': '공개 표 두 개 대조', 'rounds': 1});
    expect(text(r), contains('구글의 모델 개선'));
    expect(text(r), contains('[다음 행동]'));
    var s = r['structuredContent'] as Map<String, dynamic>;
    expect(s['status'], 'waitingHost');

    // Claude 1라운드 발언 → Gemini 발언이 담긴 결론 과업이 바로 돌아온다
    r = await m.call('submit_turn_and_wait', {'meeting_id': s['meeting_id'], 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': 'Claude 의견'});
    expect(text(r), contains('최종 결론'));
    expect(text(r), contains('Gemini 1라운드 의견'));
    s = r['structuredContent'] as Map<String, dynamic>;

    r = await m.call('submit_turn_and_wait', {'meeting_id': s['meeting_id'], 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': '최종 결론'});
    expect(text(r), contains('[완료'));
    expect((await client.get('/meetings/${s['meeting_id']}'))['status'], 'done');
  });

  test('결론 뒤 대기: 앱의 후속 질문은 추가 전송 없이 이어 가고, 회의 종료면 바로 멈춘다 (M3)', () async {
    await boot();
    final m = McpConnector(engine: () async => client, waitStep: const Duration(seconds: 1), maxPolls: 3, idleMax: 3);
    var r = await m.call('start_meeting', {'agenda': '대관안 비교', 'rounds': 1});
    var s = r['structuredContent'] as Map<String, dynamic>;
    final id = s['meeting_id'];
    r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': 'Claude 1R'});
    s = r['structuredContent'] as Map<String, dynamic>;
    r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': '결론 1'});
    expect(text(r), contains('후속 질문 대기'));
    expect(text(r), contains('결론 1'));

    // 앱(Flutter)에서 후속 질문 → Claude의 wait_next가 곧바로 자기 차례를 받는다
    unawaited(Future<void>.delayed(const Duration(milliseconds: 300), () => client.post('/meetings/$id/followup', {'text': 'B안에 청소비 3만 원을 넣으면?'})));
    r = await m.call('wait_next', {'meeting_id': id});
    s = r['structuredContent'] as Map<String, dynamic>;
    expect(s['status'], 'waitingHost');
    expect(text(r), contains('후속 질문: B안에 청소비 3만 원을 넣으면?'));
    r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': 'Claude 2R'});
    s = r['structuredContent'] as Map<String, dynamic>;
    r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': '결론 2'});
    expect(text(r), contains('후속 질문 대기'));

    // 후속 질문 없이 한 번 대기 → 아직 대기 중 안내, 그 사이 앱에서 '회의 종료' → 바로 멈춤
    r = await m.call('wait_next', {'meeting_id': id});
    expect(text(r), contains('남은 대기'));
    unawaited(Future<void>.delayed(const Duration(milliseconds: 200), () => client.post('/meetings/$id/close')));
    final sw = Stopwatch()..start();
    r = await m.call('wait_next', {'meeting_id': id});
    expect(sw.elapsed, lessThan(const Duration(milliseconds: 900)));
    expect(text(r), contains('회의를 종료'));

    final v = await client.get('/meetings/$id');
    final speeches = [for (final e in v['entries']) if (e['kind'] == 'speech') e['memberId']];
    expect(speeches.length, 4); // Claude 2 + Gemini 2 (참가자 답글)
    expect([for (final e in v['entries']) if (e['kind'] == 'conclusion') e].length, 2);
    expect(v['followUps'], 1);
    expect(v['closed'], isTrue);
  });

  test('앱에서 만든 회의에 Claude가 wait_next 한 번으로 참여한다 (딥링크 동선)', () async {
    await boot();
    final v = await client.post('/meetings', {
      'agenda': '앱에서 만든 회의',
      'rounds': 1,
      'members': [
        {'kind': 'gemini', 'name': 'Gemini'},
        {'kind': 'host', 'name': 'Claude'},
      ],
    });
    final id = v['id'];
    final m = mcp();
    var r = await m.call('wait_next', {'meeting_id': id});
    var s = r['structuredContent'] as Map<String, dynamic>;
    expect(s['status'], 'waitingHost');
    r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': 'Claude 의견'});
    expect(text(r), contains('후속 질문 대기')); // Gemini가 PM이라 결론까지 자동
    final after = await client.get('/meetings/$id');
    expect([for (final e in after['entries']) if (e['kind'] == 'conclusion') e].length, 1);
    expect(McpConnector.instructions, contains('김팀장 회의 ID'));
  });

  test('엔진을 다시 열어도 같은 회의의 진행 상태와 접수된 지시가 그대로 복구된다', () async {
    final store = SqliteStore.memory();
    var srv = EngineServer(store: store, adapterFor: (k, id) => null);
    await srv.start();
    var c = EngineClient(port: srv.port, token: srv.token, clientId: 'app');
    final v = await c.post('/meetings', {
      'agenda': '복구 확인',
      'rounds': 1,
      'members': [
        {'kind': 'host', 'name': 'Claude'},
        {'kind': 'host', 'name': 'Claude2'},
      ],
    });
    final id = v['id'];
    await c.post('/meetings/$id/interject', {'text': '비용은 월 단위로 비교'});
    await srv.close();
    c.close();
    srv = EngineServer(store: store, adapterFor: (k, id) => null);
    await srv.start();
    c = EngineClient(port: srv.port, token: srv.token, clientId: 'app');
    final again = await c.get('/meetings/$id');
    expect(again['status'], 'waitingHost');
    final pending = again['pendingInterjections'] as List;
    final applied = [for (final e in again['entries']) if (e['kind'] == 'interjection') e['text']];
    expect([...pending, ...applied].where((t) => '$t'.contains('비용은 월 단위로 비교')).length, 1); // 한 번만
    await srv.close();
    c.close();
  });

  test('참여 문구나 "계속 진행해"를 지시 도구로 보내도 지시로 넣지 않고 Claude 차례를 준다 (build-33 실기)', () async {
    await boot();
    final v = await client.post('/meetings', {
      'agenda': '대관안 비교',
      'rounds': 1,
      'members': [
        {'kind': 'host', 'name': 'Claude'},
        {'kind': 'gemini', 'name': 'Gemini'},
      ],
    });
    final id = v['id'];
    final m = mcp();
    var r = await m.call('add_instruction', {'meeting_id': id, 'text': '김팀장 회의 ID $id 이어서 진행해'});
    var s = r['structuredContent'] as Map<String, dynamic>;
    expect(s['status'], 'waitingHost');
    expect(s['turn_id'], isNotNull);
    r = await m.call('add_instruction', {'meeting_id': id, 'text': '회의 계속 진행해'});
    s = r['structuredContent'] as Map<String, dynamic>;
    expect(s['status'], 'waitingHost');
    var now = await client.get('/meetings/$id');
    expect(now['pendingInterjections'], isEmpty);
    expect([for (final e in now['entries']) if (e['kind'] == 'interjection') e], isEmpty);

    // 진짜 지시는 접수하고, 바로 Claude 차례를 돌려준다
    r = await m.call('add_instruction', {'meeting_id': id, 'text': '비용은 월 단위로 비교'});
    s = r['structuredContent'] as Map<String, dynamic>;
    expect(s['status'], 'waitingHost');
    expect(text(r), contains('비용은 월 단위로 비교'));
    r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': 'Claude 의견'});
    s = r['structuredContent'] as Map<String, dynamic>;
    r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': '결론'});
    expect(text(r), contains('후속 질문 대기'));
    now = await client.get('/meetings/$id');
    expect([for (final e in now['entries']) if (e['kind'] == 'interjection') e].length, 1);

    // 결론 뒤 지시 도구로 온 질문은 후속 질문으로 새 라운드를 연다
    r = await m.call('add_instruction', {'meeting_id': id, 'text': 'B안에 청소비 3만 원을 더하면?'});
    s = r['structuredContent'] as Map<String, dynamic>;
    expect(s['status'], 'waitingHost');
    now = await client.get('/meetings/$id');
    expect(now['followUps'], 1);
  });

  test('참여·계속 문구 판별', () {
    for (final t in ['김팀장 회의 ID mmxg23njf9y 이어서 진행해', "김팀장 회의 ID mmxg23njf9y 에 참여해 주세요 — '출장 비용 비교' (참가자 GPT·Claude·Gemini, PM Claude)", '회의 계속 진행해', '계속 진행해', '이어서 진행해 주세요', '계속해']) {
      expect(McpConnector.isJoinPhrase(t), isTrue, reason: t);
    }
    for (final t in ['비용은 월 단위로 비교', '계속 진행하되 B안 위주로', 'B안에 청소비를 넣으면?']) {
      expect(McpConnector.isJoinPhrase(t), isFalse, reason: t);
    }
  });

  test('build-35: 같은 요청 ID로는 회의가 한 번만 생기고, Claude 열기는 한 번만 허용되며, 참여·경과 시각을 알려 준다', () async {
    await boot();
    final body = {
      'agenda': '출장 비용 비교',
      'rounds': 1,
      'requestId': 'req-1',
      'members': [
        {'kind': 'host', 'name': 'Claude'},
        {'kind': 'gemini', 'name': 'Gemini'},
      ],
    };
    final a = await client.post('/meetings', body);
    final b = await client.post('/meetings', body);
    expect(b['id'], a['id']);
    expect((await client.get('/meetings') as List).length, 1);
    final id = a['id'];

    final o1 = await client.post('/meetings/$id/claude-opened');
    final o2 = await client.post('/meetings/$id/claude-opened');
    expect(o1['first'], isTrue);
    expect(o2['first'], isFalse);
    expect(o2['meeting']['claudeOpenedAt'], isNotNull);

    var v = await client.get('/meetings/$id');
    expect(v['hostJoinedAt'], isNull);
    expect(v['current']['startedAt'], isNotNull);
    expect(v['now'], isNotNull);

    // Claude 커넥터(mcp-*)가 이 회의를 조회하면 참여 완료로 기록
    final host = EngineClient(port: server.port, token: server.token, clientId: 'mcp-77');
    await host.get('/meetings/$id');
    v = await client.get('/meetings/$id');
    expect(v['hostJoinedAt'], isNotNull);
    expect(v['hostSeenSecondsAgo'], isNotNull);
    expect(v['hostActive'], isFalse);

    // 대기 요청이 열려 있는 동안은 hostActive
    final pending = host.get('/meetings/$id/changes?since=${v['lastSeq']}&timeout=2');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    v = await client.get('/meetings/$id');
    expect(v['hostActive'], isTrue);
    await pending;
    host.close();
  });

  test('결론 뒤 대기는 정해진 횟수가 지나면 스스로 끝난다', () async {
    await boot();
    final m = McpConnector(engine: () async => client, waitStep: const Duration(seconds: 1), maxPolls: 3, idleMax: 2);
    var r = await m.call('start_meeting', {'agenda': '짧은 회의', 'rounds': 1});
    var s = r['structuredContent'] as Map<String, dynamic>;
    final id = s['meeting_id'];
    r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': 'C'});
    s = r['structuredContent'] as Map<String, dynamic>;
    await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': '결론'});
    r = await m.call('wait_next', {'meeting_id': id});
    expect(text(r), contains('남은 대기 1회'));
    r = await m.call('wait_next', {'meeting_id': id});
    expect(text(r), contains('대기 시간이 끝났어요'));
  });

  test('앱 화면용 변화 대기: since 뒤 변화가 없으면 기다리고, 있으면 바로 돌려준다', () async {
    await boot();
    final m = mcp();
    final r = await m.call('start_meeting', {'agenda': '변화 대기', 'rounds': 1});
    final id = (r['structuredContent'] as Map)['meeting_id'];
    final v = await client.get('/meetings/$id');
    final sw = Stopwatch()..start();
    final same = await client.get('/meetings/$id/changes?since=${v['lastSeq']}&timeout=1');
    expect(sw.elapsed, greaterThan(const Duration(milliseconds: 800)));
    expect(same['id'], id);
    final quick = await client.get('/meetings/$id/changes?since=0&timeout=5');
    expect(quick['id'], id);
  });

  test('Gemini가 늦으면 wait_next를 하라고 하고, 같은 작업의 결과만 받는다 (재발송 없음)', () async {
    final reply = Completer<TurnResult>();
    var calls = 0;
    await boot(g: ReviewAdapter((task) {
      calls++;
      return task.conclude ? Future.value(const Spoke('결론')) : reply.future;
    }));
    final m = mcp();
    var r = await m.call('start_meeting', {'agenda': '느린 응답 시험', 'rounds': 1});
    var s = r['structuredContent'] as Map<String, dynamic>;
    final submit = {'meeting_id': s['meeting_id'], 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': 'Claude 의견'};
    r = await m.call('submit_turn_and_wait', submit);
    expect(text(r), contains('wait_next'));

    // 통신이 끊겨 Claude가 같은 제출을 다시 보낸 경우
    r = await m.call('submit_turn_and_wait', submit);
    expect(text(r), contains('wait_next'));
    expect(calls, 1);

    reply.complete(const Spoke('늦게 온 Gemini 의견'));
    r = await m.call('wait_next', {'meeting_id': s['meeting_id']});
    expect(text(r), contains('늦게 온 Gemini 의견'));
    expect(calls, 1);
  });

  test('응답이 계속 없으면 최대 폴링 뒤 멈추라고 안내한다', () async {
    await boot(g: ReviewAdapter((task) => Completer<TurnResult>().future));
    final m = mcp();
    final r0 = await m.call('start_meeting', {'agenda': '무응답 시험', 'rounds': 1});
    final s = r0['structuredContent'] as Map<String, dynamic>;
    await m.call('submit_turn_and_wait', {'meeting_id': s['meeting_id'], 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': 'x'});
    Map<String, dynamic> r = {};
    for (var i = 0; i < 3; i++) {
      r = await m.call('wait_next', {'meeting_id': s['meeting_id']});
    }
    expect(text(r), contains('[멈춤]'));
  });

  test('회의 도중 독립 앱의 개입이 Claude의 다음 과업에 들어간다', () async {
    await boot();
    final m = mcp();
    var r = await m.call('start_meeting', {'agenda': '개입 시험', 'rounds': 2});
    var s = r['structuredContent'] as Map<String, dynamic>;
    final id = s['meeting_id'];
    await client.post('/meetings/$id/interject', {'text': '단가 기준으로 다시 봐'}); // 독립 앱에서 입력
    r = await m.call('submit_turn_and_wait', {'meeting_id': id, 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': '의견'});
    expect(text(r), contains('팀장님(사용자): 단가 기준으로 다시 봐'));
  });

  test('GPT가 연결돼 있으면 Claude 회의에 GPT도 들어가고, 아무도 없으면 대신 쓰지 말라며 멈춘다', () async {
    server = EngineServer(store: SqliteStore.memory(), adapterFor: (kind, id) => FakeAdapter(kind == 'gpt' ? 'GPT' : 'Gemini'));
    await server.start();
    client = EngineClient(port: server.port, token: server.token, clientId: 'gpt-ready');
    final r = await mcp().call('start_meeting', {'agenda': '세 AI 회의', 'rounds': 1});
    final id = (r['structuredContent'] as Map)['meeting_id'];
    final v = await client.get('/meetings/$id');
    // Gemini 구독(agy)이 준비돼 있으면 무료 키 대신 그쪽을 쓴다
    expect([for (final m in v['members']) m['kind']], ['host', 'gpt', 'agy']);
    client.close();
    await server.close();

    server = EngineServer(store: SqliteStore.memory(), adapterFor: (kind, id) => null);
    await server.start();
    client = EngineClient(port: server.port, token: server.token, clientId: 'none-ready');
    final none = await mcp().call('start_meeting', {'agenda': '혼자 회의'});
    expect(none['isError'], isTrue);
    expect(text(none), contains('대신 쓰지 마세요'));
  });

  test('MCP 초기화와 도구 목록', () async {
    await boot();
    final m = mcp();
    final init = await m.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}});
    expect(init!['result']['serverInfo']['name'], 'ai-kim-teamjang');
    final list = await m.handle({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'});
    final names = [for (final t in list!['result']['tools']) t['name']];
    expect(names, containsAll(['start_meeting', 'submit_turn_and_wait', 'wait_next', 'add_instruction', 'get_meeting']));
    expect(jsonEncode(list), isNot(contains(server.token)));
  });

  test('보드(MCP Apps): 지원하는 호스트에만 보드 도구·리소스를 알리고, 보드에는 엔진 토큰이 없다', () async {
    await boot();
    final plain = mcp();
    await plain.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {}});
    final l0 = await plain.handle({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'});
    expect([for (final t in l0!['result']['tools']) t['name']], isNot(contains('show_board')));

    final m = mcp();
    final init = await m.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {
        'capabilities': {
          'extensions': {
            'io.modelcontextprotocol/ui': {
              'mimeTypes': ['text/html;profile=mcp-app']
            }
          }
        }
      }
    });
    expect(init!['result']['capabilities'], contains('resources'));
    final list = await m.handle({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'});
    final show = (list!['result']['tools'] as List).firstWhere((t) => t['name'] == 'show_board');
    expect(show['_meta']['ui']['resourceUri'], boardUri);
    final data = (list['result']['tools'] as List).firstWhere((t) => t['name'] == 'board_data');
    expect(data['_meta']['ui']['visibility'], ['app']);

    final res = await m.handle({'jsonrpc': '2.0', 'id': 3, 'method': 'resources/read', 'params': {'uri': boardUri}});
    final html = res!['result']['contents'][0]['text'] as String;
    expect(res['result']['contents'][0]['mimeType'], boardMime);
    expect(html, contains('ui/initialize'));
    expect(html, isNot(contains(server.token)));

    final start = await m.call('start_meeting', {'agenda': '보드 시험', 'rounds': 1});
    expect(text(start), contains('show_board'));
    final id = (start['structuredContent'] as Map)['meeting_id'];
    final b = await m.call('show_board', {'meeting_id': id});
    final board = (b['structuredContent'] as Map)['board'] as Map;
    expect(board['status'], 'waitingHost');
    expect(board['next'], 'Gemini');
    final after = await m.call('add_instruction', {'meeting_id': id, 'text': '근거를 표로'});
    // Claude 차례 대기 중 지시는 Claude의 바로 그 발언부터 반영되도록 즉시 회의록에 들어간다
    final shown = (after['structuredContent'] as Map)['board'] as Map;
    expect(jsonEncode(shown), contains('근거를 표로'));
    expect(shown.toString(), isNot(contains(server.token)));
  });

  test('빈 발언은 받지 않고 같은 차례를 다시 쓰라고 안내한다', () async {
    await boot();
    final m = mcp();
    final r0 = await m.call('start_meeting', {'agenda': '빈 발언 시험', 'rounds': 1});
    final s = r0['structuredContent'] as Map<String, dynamic>;
    final r = await m.call('submit_turn_and_wait', {'meeting_id': s['meeting_id'], 'turn_id': s['turn_id'], 'attempt_id': s['attempt_id'], 'text': '   '});
    expect(text(r), contains('빈 발언'));
    expect((r['structuredContent'] as Map)['turn_id'], s['turn_id']);
  });

  test('완료된 회의도 엔진 재시작 뒤 같은 결론 재제출에 기존 결과(duplicate)를 돌려준다', () async {
    final store = SqliteStore.memory();
    final s1 = EngineServer(store: store, adapterFor: (k, id) => k == 'gemini' ? FakeAdapter('Gemini') : null);
    await s1.start();
    final c1 = EngineClient(port: s1.port, token: s1.token, clientId: 't1');
    final m = McpConnector(engine: () async => c1, waitStep: const Duration(seconds: 2));
    var r = await m.call('start_meeting', {'agenda': '재시작 시험', 'rounds': 1});
    var sc = r['structuredContent'] as Map<String, dynamic>;
    r = await m.call('submit_turn_and_wait', {'meeting_id': sc['meeting_id'], 'turn_id': sc['turn_id'], 'attempt_id': sc['attempt_id'], 'text': '의견'});
    sc = r['structuredContent'] as Map<String, dynamic>;
    final last = {'turnId': sc['turn_id'], 'attemptId': sc['attempt_id'], 'text': '결론'};
    await c1.post('/meetings/${sc['meeting_id']}/submit', last);
    c1.close();
    await s1.close();

    server = EngineServer(store: store, adapterFor: (k, id) => null);
    await server.start();
    client = EngineClient(port: server.port, token: server.token, clientId: 't2');
    final again = await client.post('/meetings/${sc['meeting_id']}/submit', last);
    expect(again['outcome'], 'duplicate');
    expect(again['meeting']['status'], 'done');
  });

  test('유휴 종료는 마지막 화면이 떠난 시각부터 45초를 센다', () async {
    var clock = DateTime.utc(2026, 12, 3, 9);
    server = EngineServer(store: SqliteStore.memory(), adapterFor: (k, id) => null, now: () => clock);
    await server.start();
    client = EngineClient(port: server.port, token: server.token, clientId: 'ui');
    clock = clock.add(const Duration(minutes: 10));
    await client.post('/hello');
    clock = clock.add(const Duration(seconds: 10));
    await client.post('/bye');
    clock = clock.add(const Duration(seconds: 40));
    expect(server.shouldExitIdle(), isFalse);
    clock = clock.add(const Duration(seconds: 6));
    expect(server.shouldExitIdle(), isTrue);
  });
}
