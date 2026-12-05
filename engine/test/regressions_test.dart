// GPT 코드 검토(커밋 fd02e221)에서 재현된 결함 5건 + 호스트 결론 개입.
// 원본: kimteam_turn_regressions.dart. 제출 API가 차례·시도 ID를 받도록 바뀌어 그에 맞췄다.
import 'dart:async';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('발송 시점의 지시문 보존', () async {
    late TurnTask firstTask;
    late String sent;
    const laterSpeech = '두 번째 팀원만 알고 있는 답변';
    final engine = makeEngine({
      'first': ReviewAdapter((task) async {
        if (!task.conclude) {
          firstTask = task;
          sent = task.instructions;
        }
        return Spoke(task.conclude ? '결론' : '첫 발언');
      }),
      'second': ReviewAdapter((task) async => const Spoke(laterSpeech)),
    }, rounds: 1);
    await engine.runUntilBlocked();
    expect(sent, isNot(contains(laterSpeech)));
    expect(firstTask.instructions, sent);
    // 저장된 스냅샷도 발송 당시 그대로
    expect(engine.meeting.turns.first.prompt, sent);
    expect(engine.meeting.turns.first.versionAtDispatch, 1);
  });

  test('같은 차례의 동시 호출 차단', () async {
    final providerReply = Completer<TurnResult>();
    var firstSpeakerCalls = 0;
    final engine = makeEngine({
      'first': ReviewAdapter((task) {
        firstSpeakerCalls++;
        return providerReply.future;
      }),
      'second': ReviewAdapter((task) async => const Spoke('둘째 의견')),
    }, rounds: 1);
    final firstCommand = engine.step();
    final otherCommand = engine.step();
    providerReply.complete(const Spoke('첫째 의견'));
    await firstCommand;
    expect(await otherCommand, isFalse);
    final stored = engine.meeting.entries.where((x) => x.memberId == 'first' && x.kind == EntryKind.speech);
    expect(firstSpeakerCalls, 1);
    expect(stored.length, 1);
  });

  test('재전송된 Claude 발언의 차례 검증', () async {
    const originalSpeech = 'Claude의 첫 차례에 제출된 내용';
    final members = [Member(id: 'claude', name: 'Claude', mode: MemberMode.host), Member(id: 'gemini', name: 'Gemini')];
    final engine = makeEngine({
      'claude': const HostSeat(),
      'gemini': ReviewAdapter((task) async => const Spoke('Gemini 검토')),
    }, rounds: 1, members: members);
    await engine.runUntilBlocked();
    final first = engine.currentTurn!;
    expect(engine.submitHostTurn(meetingId: 'm1', turnId: first.id, attemptId: first.attemptId!, text: originalSpeech),
        SubmitOutcome.accepted);
    await engine.runUntilBlocked();
    expect(engine.meeting.status, MeetingStatus.waitingHost);

    // 첫 요청 수신 여부를 몰라 같은 요청이 다시 도착한 상황
    expect(engine.submitHostTurn(meetingId: 'm1', turnId: first.id, attemptId: first.attemptId!, text: originalSpeech),
        SubmitOutcome.duplicate);
    // 같은 차례에 다른 내용
    expect(engine.submitHostTurn(meetingId: 'm1', turnId: first.id, attemptId: first.attemptId!, text: '다른 내용'),
        SubmitOutcome.conflict);
    final wrong = engine.meeting.entries.where((x) => x.kind == EntryKind.conclusion && x.text == originalSpeech);
    expect(wrong, isEmpty);
    expect(engine.meeting.status, MeetingStatus.waitingHost);
    expect(engine.currentTurn!.kind, TurnKind.conclusion);
  });

  test('결론 실패 시 완료 처리 방지, 재개하면 결론을 다시 맡긴다', () async {
    var fail = true;
    final engine = makeEngine({
      'pm': ReviewAdapter((task) async {
        if (!task.conclude) return const Spoke('발언');
        return fail ? const Failed('결론 제공자 실패') : const Spoke('최종 결론');
      }),
    }, rounds: 1);
    await engine.step();
    await engine.step();
    expect(engine.meeting.status, MeetingStatus.needsAttention);
    expect(engine.meeting.entries.any((x) => x.kind == EntryKind.conclusion), isFalse);

    fail = false;
    engine.resume();
    await engine.runUntilBlocked();
    expect(engine.meeting.status, MeetingStatus.done);
    expect(engine.meeting.entries.last.text, '최종 결론');
  });

  test('결론 작성 중 사용자 개입 반영', () async {
    const correction = '공개표의 단가 기준으로 다시 판단';
    final conclusionStarted = Completer<void>();
    final initialReply = Completer<TurnResult>();
    final engine = makeEngine({
      'pm': ReviewAdapter((task) async {
        if (!task.conclude) return const Spoke('검토 의견');
        if (!conclusionStarted.isCompleted) {
          conclusionStarted.complete();
          return initialReply.future;
        }
        return Spoke(task.instructions.contains(correction) ? correction : '이전 기준');
      }),
    }, rounds: 1);
    final meetingRun = engine.runUntilBlocked();
    await conclusionStarted.future;
    engine.interject(correction);
    initialReply.complete(const Spoke('이전 기준'));
    await meetingRun;
    final conclusions = engine.meeting.entries.where((x) => x.kind == EntryKind.conclusion);
    expect(engine.meeting.status, MeetingStatus.done);
    expect(conclusions.single.text, contains(correction));
    // 초안은 버리지 않고 보존
    expect(engine.meeting.entries.where((x) => x.kind == EntryKind.draftConclusion).single.text, '이전 기준');
  });

  test('호스트(Claude)가 결론을 제출할 때도 그 사이 개입이 있으면 다시 쓰게 한다', () async {
    const correction = '단가를 다시 봐';
    final members = [Member(id: 'claude', name: 'Claude', mode: MemberMode.host)];
    final engine = makeEngine({'claude': const HostSeat()}, rounds: 1, members: members);
    await engine.runUntilBlocked();
    var t = engine.currentTurn!;
    engine.submitHostTurn(meetingId: 'm1', turnId: t.id, attemptId: t.attemptId!, text: '의견');
    await engine.runUntilBlocked();
    t = engine.currentTurn!;
    expect(t.kind, TurnKind.conclusion);

    engine.interject(correction); // 독립 앱에서 들어온 개입
    expect(engine.submitHostTurn(meetingId: 'm1', turnId: t.id, attemptId: t.attemptId!, text: '옛 결론'),
        SubmitOutcome.needsRewrite);
    expect(engine.meeting.status, isNot(MeetingStatus.done));

    await engine.runUntilBlocked();
    final again = engine.currentTurn!;
    expect(again.id, isNot(t.id));
    expect(again.prompt, contains(correction));
    expect(engine.submitHostTurn(meetingId: 'm1', turnId: again.id, attemptId: again.attemptId!, text: '새 결론'),
        SubmitOutcome.accepted);
    expect(engine.meeting.status, MeetingStatus.done);
  });

  test('외부 AI가 응답하지 않으면 상한 시간 뒤 실패로 확정하고 다음으로 넘어간다', () async {
    final engine = makeEngine({
      'gpt': ReviewAdapter((task) async => const Spoke('의견')),
      'gemini': ReviewAdapter((task) => Completer<TurnResult>().future), // 영영 안 옴
    }, rounds: 1, adapterTimeout: const Duration(milliseconds: 50));
    await engine.runUntilBlocked();
    expect(engine.meeting.turns.firstWhere((t) => t.memberId == 'gemini').status, TurnStatus.failed);
    expect(engine.meeting.status, MeetingStatus.done);
  });

  test('Claude 발언 차례를 기다리는 중 들어온 지시는 Claude의 바로 그 발언부터 반영된다 (실기 시험 4)', () async {
    const order = 'B에는 청소비 3만 원을 더해 주세요';
    final members = [Member(id: 'claude', name: 'Claude', mode: MemberMode.host), Member(id: 'gemini', name: 'Gemini')];
    final engine = makeEngine({
      'claude': const HostSeat(),
      'gemini': ReviewAdapter((task) async => Spoke(task.conclude ? 'G 결론' : 'Gemini 계산')),
    }, rounds: 2, members: members);
    await engine.runUntilBlocked(); // Claude 1라운드 대기
    final r1 = engine.currentTurn!;
    expect(engine.submitHostTurn(meetingId: 'm1', turnId: r1.id, attemptId: r1.attemptId!, text: 'C1'), SubmitOutcome.accepted);
    await engine.runUntilBlocked(); // Gemini 1라운드 → Claude 2라운드 대기
    final stale = engine.currentTurn!;
    expect(stale.status, TurnStatus.waitingHost);
    expect(stale.prompt, isNot(contains(order)));

    engine.interject(order);
    await engine.runUntilBlocked();
    final fresh = engine.currentTurn!;
    expect(fresh.id, isNot(stale.id));
    expect(fresh.status, TurnStatus.waitingHost);
    expect(fresh.round, 2);
    expect(fresh.prompt, contains(order));
    expect(fresh.prompt, allOf(contains('LaTeX'), contains('"가정"')));
    // 지시 전 차례로 제출하면 다시 쓰라고 돌려주고 기록하지 않는다
    expect(engine.submitHostTurn(meetingId: 'm1', turnId: stale.id, attemptId: stale.attemptId!, text: '옛 검산'),
        SubmitOutcome.needsRewrite);
    expect(speeches(engine), isNot(contains('옛 검산')));
    expect(engine.submitHostTurn(meetingId: 'm1', turnId: fresh.id, attemptId: fresh.attemptId!, text: 'C2 청소비 반영'),
        SubmitOutcome.accepted);
    await engine.runUntilBlocked();
    expect(engine.meeting.entries.where((x) => x.kind == EntryKind.interjection).length, 1);
    expect(speeches(engine), ['C1', 'Gemini 계산', 'C2 청소비 반영', 'Gemini 계산']);
  });

  test('연결이 없는 Gemini 차례를 Claude가 대신 써도 Gemini 발언으로 기록되지 않는다 (GPT 검토 1)', () async {
    Adapter? live;
    final members = [Member(id: 'claude', name: 'Claude', mode: MemberMode.host), Member(id: 'gemini', name: 'Gemini')];
    final engine = makeEngine({
      'claude': const HostSeat(),
      'gemini': LazyAdapter(() => live, '재연결 시험'),
    }, rounds: 1, members: members);
    await engine.runUntilBlocked();
    final c1 = engine.currentTurn!;
    engine.submitHostTurn(meetingId: 'm1', turnId: c1.id, attemptId: c1.attemptId!, text: 'Claude 의견');
    await engine.runUntilBlocked();

    final g = engine.currentTurn!;
    expect(g.memberId, 'gemini');
    expect(g.status, TurnStatus.ready); // 아무것도 보내지 않았고 Claude에게 넘기지도 않았다
    expect(engine.meeting.status, MeetingStatus.needsAttention);
    expect(engine.meeting.entries.last.text, contains('재연결 필요'));
    expect(engine.submitHostTurn(meetingId: 'm1', turnId: g.id, attemptId: g.attemptId ?? 'x', text: 'Claude가 쓴 가짜 Gemini 발언'),
        SubmitOutcome.outOfTurn);

    // 연결하고 이어 가면 실제 Gemini 답만 Gemini 이름으로 기록된다
    live = FakeAdapter('Gemini');
    engine.resume();
    await engine.runUntilBlocked();
    final gs = engine.meeting.entries.where((e) => e.kind == EntryKind.speech && e.memberId == 'gemini').map((e) => e.text).toList();
    expect(gs, ['Gemini 1라운드 의견']);
  });

  test('호스트가 아닌 팀원의 차례가 대기 상태가 되어도 호스트는 제출할 수 없다', () async {
    final members = [Member(id: 'claude', name: 'Claude', mode: MemberMode.host), Member(id: 'gemini', name: 'Gemini')];
    // 예전 버그 재현: 연결이 없는 Gemini 자리에 HostSeat가 들어간 경우
    final engine = makeEngine({'claude': const HostSeat(), 'gemini': const HostSeat()}, rounds: 1, members: members);
    await engine.runUntilBlocked();
    final c1 = engine.currentTurn!;
    engine.submitHostTurn(meetingId: 'm1', turnId: c1.id, attemptId: c1.attemptId!, text: 'Claude 의견');
    await engine.runUntilBlocked();
    expect(engine.meeting.status, MeetingStatus.needsAttention);
    expect(engine.currentTurn!.status, isNot(TurnStatus.waitingHost));
    expect(engine.meeting.entries.where((e) => e.memberId == 'gemini' && e.kind == EntryKind.speech), isEmpty);
  });

  test('요청 모델과 공급자가 보고한 응답 버전을 따로 남기고, 바뀌면 다시 알린다 (Gemini 검토 4)', () async {
    var call = 0;
    final engine = makeEngine({
      'gemini': ReviewAdapter((task) async {
        call++;
        if (call == 1) return const Spoke('답', model: 'gemini-4-hydrogen', modelVersion: 'gemini-4-hydrogen-001');
        return const Spoke('답', model: 'gemini-3.8-flash'); // 버전 미보고
      }),
    }, rounds: 3);
    await engine.runUntilBlocked();
    final notes = engine.meeting.entries.where((e) => e.kind == EntryKind.notice).map((e) => e.text).toList();
    expect(notes, contains('gemini 응답 모델: gemini-4-hydrogen-001 (요청 gemini-4-hydrogen)'));
    expect(notes.where((n) => n.contains('→ 응답 버전 미확인 (요청 gemini-3.8-flash)')).length, 1);
    expect(engine.meeting.turns[0].model, 'gemini-4-hydrogen-001');
    expect(engine.meeting.turns[0].requestedModel, 'gemini-4-hydrogen');
    expect(engine.meeting.turns[1].model, '미확인');
  });

  test('운영 안내·응답 모델 알림은 AI 지시문에 넣지 않고, 팀원 오류 알림은 넣는다 (실기 M2-1)', () async {
    final gpt = FakeAdapter('GPT');
    var calls = 0;
    final engine = makeEngine({
      'gpt': gpt,
      'gemini': ReviewAdapter((task) async => ++calls == 1 ? const Spoke('G1', model: 'm', modelVersion: 'm-1') : const Failed('응답 시간 초과')),
    }, rounds: 2);
    engine.addNotice('무료 키로 보낸 회의 내용은 기밀·개인정보는 넣지 마세요');
    await engine.runUntilBlocked();
    final last = gpt.tasks.last.instructions; // 결론 과업
    expect(last, isNot(contains('기밀·개인정보')));
    expect(last, isNot(contains('응답 모델')));
    expect(last, contains('응답 시간 초과'));
  });
}
