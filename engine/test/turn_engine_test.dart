import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  final t0 = DateTime.utc(2026, 12, 2, 9);
  late DateTime clock;
  setUp(() => clock = t0);

  test('두 AI가 복붙 없이 라운드를 돌고 PM이 결론을 낸다', () async {
    final gpt = FakeAdapter('GPT'), gem = FakeAdapter('Gemini');
    final e = makeEngine({'gpt': gpt, 'gemini': gem}, now: () => clock);
    await e.runUntilBlocked();

    expect(e.meeting.status, MeetingStatus.done);
    expect(speeches(e), ['GPT 1라운드 의견', 'Gemini 1라운드 의견', 'GPT 2라운드 의견', 'Gemini 2라운드 의견']);
    expect(e.meeting.entries.last.kind, EntryKind.conclusion);
    expect(e.meeting.entries.last.memberId, 'gpt'); // 첫 팀원 = PM
    expect(gem.tasks.first.instructions, contains('GPT 1라운드 의견'));
  });

  test('사용자 개입은 다음 발언 전에 들어가고 다음 AI가 받는다', () async {
    final gpt = FakeAdapter('GPT'), gem = FakeAdapter('Gemini');
    final e = makeEngine({'gpt': gpt, 'gemini': gem}, now: () => clock);
    await e.step(); // GPT 1라운드
    e.interject('비용 부분은 다시 논의해');
    await e.step(); // Gemini 1라운드

    final kinds = e.meeting.entries.map((x) => x.kind).toList();
    expect(kinds, [EntryKind.agenda, EntryKind.speech, EntryKind.interjection, EntryKind.speech]);
    expect(gem.tasks.single.instructions, contains('팀장님(사용자): 비용 부분은 다시 논의해'));
  });

  test('한도에 걸린 AI만 멈추고 회의는 계속, 추가 결제 없음', () async {
    final gpt = FakeAdapter('GPT');
    final gem = FakeAdapter('Gemini', script: (n) => n == 1 ? [LimitHit(resetAt: t0.add(const Duration(hours: 5)))] : []);
    final e = makeEngine({'gpt': gpt, 'gemini': gem}, now: () => clock);
    await e.runUntilBlocked();

    expect(e.meeting.status, MeetingStatus.done);
    expect(gem.tasks.length, 1); // 멈춘 뒤에는 다시 부르지 않음
    expect(e.meeting.entries.where((x) => x.kind == EntryKind.notice && x.memberId == 'gemini').length, 2);
    expect(e.meeting.entries.where((x) => x.kind == EntryKind.speech && x.memberId == 'gpt').length, 2);
  });

  test('공급자가 알려준 초기화 시각이 지나면 다시 참여한다', () async {
    final gpt = FakeAdapter('GPT');
    final gem = FakeAdapter('Gemini', script: (n) => n == 1 ? [LimitHit(resetAt: t0.add(const Duration(minutes: 30)))] : []);
    final e = makeEngine({'gpt': gpt, 'gemini': gem}, now: () => clock);
    await e.step(); // GPT 1
    await e.step(); // Gemini 한도
    clock = t0.add(const Duration(hours: 1));
    await e.runUntilBlocked();
    expect(speeches(e), contains('Gemini 2라운드 의견'));
  });

  test('초기화 시각을 모르면 자동 복귀하지 않고 미확인으로 표시한다', () async {
    final gpt = FakeAdapter('GPT');
    final gem = FakeAdapter('Gemini', script: (n) => n == 1 ? [const LimitHit()] : []);
    final e = makeEngine({'gpt': gpt, 'gemini': gem}, rounds: 3, now: () => clock);
    await e.step();
    await e.step(); // Gemini 한도 (시각 모름)
    expect(e.members['gemini']!.resetAt, isNull);
    expect(e.meeting.entries.last.text, contains('초기화 시각 미확인'));

    clock = t0.add(const Duration(days: 3));
    await e.step(); // GPT 2라운드
    await e.step(); // Gemini는 여전히 멈춤 → 건너뜀
    expect(gem.tasks.length, 1);

    e.resumeMember('gemini'); // 사용자가 확인 후 다시 참여
    await e.runUntilBlocked();
    expect(speeches(e), contains('Gemini 3라운드 의견'));
    expect(gem.tasks.length, 2);
  });

  test('모두 한도에 걸리면 회의가 일시정지되고 기록은 보존된다', () async {
    List<TurnResult> hit(int n) => [LimitHit(resetAt: t0.add(const Duration(hours: 5)))];
    final e = makeEngine({'gpt': FakeAdapter('GPT', script: hit), 'gemini': FakeAdapter('Gemini', script: hit)}, now: () => clock);
    await e.runUntilBlocked();
    expect(e.meeting.status, MeetingStatus.paused);
    expect(e.meeting.entries.first.kind, EntryKind.agenda);
    expect(await e.step(), isFalse);
  });

  test('Claude 데스크톱(호스트) 차례에는 제출을 기다렸다가 이어간다', () async {
    final gem = FakeAdapter('Gemini');
    final members = [Member(id: 'claude', name: 'Claude', mode: MemberMode.host), Member(id: 'gemini', name: 'Gemini')];
    final e = makeEngine({'claude': const HostSeat(), 'gemini': gem}, rounds: 1, members: members, now: () => clock);
    await e.runUntilBlocked();
    expect(e.meeting.status, MeetingStatus.waitingHost);
    final first = e.currentTurn!;
    expect(first.memberId, 'claude');
    expect(first.prompt, contains('1라운드 당신 차례'));

    // 다른 차례 ID로는 제출할 수 없다
    expect(e.submitHostTurn(meetingId: 'm1', turnId: 99, attemptId: first.attemptId!, text: 'x'), SubmitOutcome.outOfTurn);
    expect(e.submitHostTurn(meetingId: 'm1', turnId: first.id, attemptId: first.attemptId!, text: 'Claude 1라운드 의견'),
        SubmitOutcome.accepted);
    await e.runUntilBlocked(); // Gemini 발언 → Claude(PM) 결론 대기
    expect(gem.tasks.single.instructions, contains('Claude 1라운드 의견'));
    expect(e.meeting.status, MeetingStatus.waitingHost);

    final c = e.currentTurn!;
    expect(c.kind, TurnKind.conclusion);
    expect(e.submitHostTurn(meetingId: 'm1', turnId: c.id, attemptId: c.attemptId!, text: 'Claude 결론'), SubmitOutcome.accepted);
    expect(e.meeting.status, MeetingStatus.done);
    expect(e.meeting.entries.last.kind, EntryKind.conclusion);
  });
}
