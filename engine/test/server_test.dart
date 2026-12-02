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
    expect(text(r), contains('[완료]'));
    expect((await client.get('/meetings/${s['meeting_id']}'))['status'], 'done');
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
    expect(((after['structuredContent'] as Map)['board'] as Map)['pendingInterjections'], ['근거를 표로']);
  });
}
