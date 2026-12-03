// Gemini 어댑터: 일시 오류(503) 재시도와 다른 무료 모델로 전환, 마감 준수. 로컬 모의 공급자만 사용.
import 'dart:convert';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

class LocalProviderClient implements HttpClient {
  final int port;
  final client = HttpClient();
  LocalProviderClient(this.port);
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => client.openUrl(method, Uri.http('127.0.0.1:$port', url.path));
  @override
  void close({bool force = false}) => client.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

TurnTask task(Duration budget) {
  final meeting = Meeting(id: 'g', agenda: '시험', order: ['gemini:1']);
  final member = Member(id: 'gemini:1', name: 'Gemini');
  final turn = Turn(id: 1, meetingId: 'g', round: 1, memberId: member.id, kind: TurnKind.speech, attemptId: 'a');
  return TurnTask.snapshot(meeting: meeting, turn: turn, member: member, members: {member.id: member}, deadline: DateTime.now().add(budget));
}

void main() {
  late HttpServer provider;
  late LocalProviderClient client;
  final calls = <String>[];
  late int Function(String model) status;

  setUp(() async {
    calls.clear();
    provider = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    client = LocalProviderClient(provider.port);
    provider.listen((req) async {
      await req.drain<void>();
      final path = req.uri.path;
      if (req.method == 'GET') {
        req.response.write(jsonEncode({
          'models': [
            for (final n in ['gemini-4-hydrogen', 'gemini-3.8-flash'])
              {
                'name': 'models/$n',
                'supportedGenerationMethods': ['generateContent']
              }
          ]
        }));
      } else {
        final model = path.split('/').last.split(':').first;
        calls.add(model);
        final code = status(model);
        req.response.statusCode = code;
        req.response.write(jsonEncode(code == 200
            ? {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': '$model 답변'}
                      ]
                    }
                  }
                ]
              }
            : {
                'error': {'message': 'This model is currently experiencing high demand.'}
              }));
      }
      await req.response.close();
    });
  });
  tearDown(() async {
    client.close(force: true);
    await provider.close(force: true);
  });

  GeminiAdapter adapter() => GeminiAdapter(key: () => 'local-test-only', http: client, transientDelays: const [Duration(milliseconds: 20), Duration(milliseconds: 20)]);

  test('503이 한 번 나면 잠시 뒤 같은 모델로 다시 보내 정상 발언을 받는다', () async {
    var n = 0;
    status = (m) => n++ == 0 ? 503 : 200;
    final r = await adapter().perform(task(const Duration(seconds: 10)));
    expect(r, isA<Spoke>());
    expect(calls, ['gemini-4-hydrogen', 'gemini-4-hydrogen']);
  });

  test('같은 모델이 계속 붐비면 다른 무료 모델로 넘어가 답을 받는다', () async {
    status = (m) => m == 'gemini-4-hydrogen' ? 503 : 200;
    final g = adapter();
    final r = await g.perform(task(const Duration(seconds: 10)));
    expect((r as Spoke).text, 'gemini-3.8-flash 답변');
    expect(calls, ['gemini-4-hydrogen', 'gemini-4-hydrogen', 'gemini-4-hydrogen', 'gemini-3.8-flash']);
    expect(g.model, 'gemini-3.8-flash'); // 다음 차례도 덜 붐비는 모델로
  });

  test('모든 모델이 붐비면 실패로 정리하고, 마감 뒤에는 새 요청을 보내지 않는다', () async {
    status = (m) => 503;
    final r = await adapter().perform(task(const Duration(seconds: 10)));
    expect(r, isA<Failed>());
    expect(calls.length, 6); // 모델당 1회 + 재시도 2회

    calls.clear();
    final slow = GeminiAdapter(key: () => 'x', model: 'gemini-4-hydrogen', http: client, transientDelays: const [Duration(seconds: 5)]);
    final r2 = await slow.perform(task(const Duration(seconds: 1)));
    expect(r2, isA<Failed>());
    expect(calls.length, 1); // 5초 기다리면 마감을 넘기므로 재시도하지 않음
  });
}
