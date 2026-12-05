import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

class _Gemini implements Adapter {
  int calls = 0;
  @override
  Future<TurnResult> perform(TurnTask task) async {
    calls++;
    return const Spoke('Gemini 모의 어댑터가 반환한 답');
  }
}

void main() {
  test('build-16에 Gemini가 waitingHost로 저장된 회의도 재연결 후 복구된다', () async {
    final store = SqliteStore.memory();
    final host = Member(id: 'host:1', name: 'Claude', mode: MemberMode.host);
    final gemini = Member(id: 'gemini:2', name: 'Gemini');
    final meeting = Meeting(
      id: 'legacy',
      agenda: '요일 선택',
      order: [host.id, gemini.id],
      rounds: 1,
    );
    meeting.members[host.id] = host;
    meeting.members[gemini.id] = gemini;
    // build-16이 연결 끊긴 Gemini를 호스트 자리로 대체한 상태에서 종료했을 때의 저장 형태.
    meeting.status = MeetingStatus.waitingHost;
    const hostReply = '월요일을 검토해 주세요.';
    meeting.entries.add(
      Entry(
        kind: EntryKind.speech,
        text: hostReply,
        memberId: host.id,
        round: 1,
        at: DateTime.utc(2026, 12, 5),
      ),
    );
    meeting.turns.addAll([
      Turn(
        id: 1,
        meetingId: meeting.id,
        memberId: host.id,
        round: 1,
        kind: TurnKind.speech,
        status: TurnStatus.done,
        attemptId: 'old_host',
        result: hostReply,
      ),
      Turn(
        id: 2,
        meetingId: meeting.id,
        memberId: gemini.id,
        round: 1,
        kind: TurnKind.speech,
        status: TurnStatus.waitingHost,
        attemptId: 'old_gemini',
        prompt: '월요일 의견을 검토하세요.',
      ),
    ]);
    store.commit(
      meeting: meeting,
      turns: meeting.turns,
      event: 'waiting_host',
      turnId: 2,
    );

    final realAdapter = _Gemini();
    var connected = false;
    final server = EngineServer(
      store: store,
      adapterFor: (kind, _) =>
          kind == 'gemini' && connected ? realAdapter : null,
    );
    await server.start();
    final client = EngineClient(
      port: server.port,
      token: server.token,
      clientId: 'upgrade-test',
    );
    addTearDown(() async {
      client.close();
      await server.close();
      store.close();
    });
    final mcp = McpConnector(
      engine: () async => client,
      waitStep: const Duration(seconds: 2),
    );

    final rejected = await client.post('/meetings/legacy/submit', {
      'turnId': 2,
      'attemptId': 'old_gemini',
      'text': '호스트가 대신 쓴 답',
    });
    expect(rejected['outcome'], 'outOfTurn');
    connected = true;
    await mcp.call('resume_meeting', {'meeting_id': 'legacy'});
    final saved = store.load('legacy')!;
    final geminiEntries = saved.entries.where(
      (e) => e.kind == EntryKind.speech && e.memberId == gemini.id,
    );
    expect(realAdapter.calls, 1, reason: '복원된 회의가 Gemini 본래 차례를 재개해야 합니다.');
    expect(geminiEntries.map((e) => e.text), ['Gemini 모의 어댑터가 반환한 답']);
    expect(saved.currentTurn?.memberId, host.id);
    expect(saved.currentTurn?.kind, TurnKind.conclusion);
  });
}
