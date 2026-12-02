import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

// engine/test/에 복사하고, engine/에서 dart test test/kimteam_m1_review_test.dart 실행.
Future<TurnEngine> waitingForConclusion(SqliteStore store) async {
  final host = Member(id: 'host:1', name: 'Claude', mode: MemberMode.host);
  final engine = TurnEngine(
    meeting:
        Meeting(id: 'meeting', agenda: '회의 일정', order: [host.id], rounds: 1),
    adapters: {host.id: const HostSeat()},
    members: [host],
    store: store,
  );
  await engine.runUntilBlocked();
  submit(engine, engine.currentTurn!, '수요일 오후를 제안합니다.');
  await engine.runUntilBlocked();
  expect(engine.currentTurn!.kind, TurnKind.conclusion);
  return engine;
}

SubmitOutcome submit(TurnEngine engine, Turn turn, String text) {
  return engine.submitHostTurn(
    meetingId: engine.meeting.id,
    turnId: turn.id,
    attemptId: turn.attemptId!,
    text: text,
  );
}

// GeminiAdapter에는 실제 제품 코드를 사용한다. HTTP는 이 프로세스 안의 모의 공급자로만 보낸다.
class LocalProviderClient implements HttpClient {
  final int port;
  final client = HttpClient();

  LocalProviderClient(this.port);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    return client.openUrl(method, Uri.http('127.0.0.1:$port', url.path));
  }

  @override
  void close({bool force = false}) => client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('결론 저장이 한 번 실패해도 같은 제출을 다시 보내면 결론 한 건이 저장된다', () async {
    final store = SqliteStore.memory();
    addTearDown(store.close);
    final engine = await waitingForConclusion(store);
    final turn = engine.currentTurn!;
    const answer = '수요일 오후로 확정합니다.';

    store.beforeCommitHook = () => throw StateError('시험용 저장 실패');
    try {
      submit(engine, turn, answer);
    } on StateError catch (e) {
      if (e.message != '시험용 저장 실패') rethrow;
    } finally {
      store.beforeCommitHook = null;
    }
    expect(store.load('meeting')!.status, MeetingStatus.waitingHost);
    submit(engine, turn, answer);
    final saved = store.load('meeting')!;
    final conclusions =
        saved.entries.where((entry) => entry.kind == EntryKind.conclusion);
    expect(conclusions.map((entry) => entry.text), [answer]);
    expect(saved.status, MeetingStatus.done);
  });

  test('빈 최종 제출로 회의가 완료되지 않는다', () async {
    final store = SqliteStore.memory();
    addTearDown(store.close);
    final engine = await waitingForConclusion(store);
    try {
      submit(engine, engine.currentTurn!, '   ');
    } on ArgumentError {
      // 입력 경계에서 거절하는 구현도 허용한다.
    }
    final saved = store.load('meeting')!;
    expect(saved.status, isNot(MeetingStatus.done));
    expect(saved.entries.where((entry) => entry.kind == EntryKind.conclusion),
        isEmpty);
  });

  test('Gemini 차례가 만료된 뒤에는 속도 제한 재시도가 새 생성 요청을 보내지 않는다', () async {
    final provider = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = LocalProviderClient(provider.port);
    final store = SqliteStore.memory();
    addTearDown(() async {
      client.close(force: true);
      await provider.close(force: true);
      store.close();
    });
    var sends = 0;
    final firstRequest = Completer<void>();
    provider.listen((request) async {
      await request.drain<void>();
      sends++;
      if (sends == 1) {
        firstRequest.complete();
        request.response.statusCode = 429;
        request.response.write(jsonEncode({
          'error': {
            'message': 'Temporary rate limit',
            'details': [
              {'retryDelay': '2s'}
            ],
          },
        }));
      } else {
        request.response.write(jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': '모의 답변'}
                ]
              }
            },
          ],
        }));
      }
      await request.response.close();
    });
    final gemini = Member(id: 'gemini:1', name: 'Gemini');
    final engine = TurnEngine(
      meeting: Meeting(
          id: 'timeout', agenda: '회의 일정', order: [gemini.id], rounds: 1),
      members: [gemini],
      adapters: {
        gemini.id: GeminiAdapter(
            key: () => 'local-test-only', model: 'test-model', http: client)
      },
      adapterTimeout: const Duration(seconds: 1),
      store: store,
    );
    final step = engine.step();
    await firstRequest.future.timeout(const Duration(seconds: 2));
    await step;
    expect(engine.currentTurn!.status, TurnStatus.failed);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(sends, 1, reason: '마감 후에는 같은 차례의 새 생성 요청이 없어야 합니다.');
  });
}
