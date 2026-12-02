import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

/// 정해진 답을 돌려주는 가짜 AI. 받은 과업을 기록해 둔다.
class FakeAdapter implements Adapter {
  final String name;
  final List<TurnTask> tasks = [];
  final List<TurnResult> Function(int call)? script;
  FakeAdapter(this.name, {this.script});

  @override
  Future<TurnResult> perform(TurnTask task) async {
    tasks.add(task);
    final n = tasks.length;
    if (script != null) {
      final s = script!(n);
      if (s.isNotEmpty) return s.first;
    }
    return Spoke(task.conclude ? '$name 결론' : '$name ${task.meeting.round}라운드 의견');
  }
}

class HostAdapter implements Adapter {
  @override
  Future<TurnResult> perform(TurnTask task) async => const WaitForHost();
}

void main() {
  final t0 = DateTime.utc(2026, 12, 2, 9);
  late DateTime clock;
  setUp(() => clock = t0);

  TurnEngine make(Map<String, Adapter> adapters, {int rounds = 2, List<Member>? members}) {
    final ms = members ?? [for (final id in adapters.keys) Member(id: id, name: id)];
    final meeting = Meeting(id: 'm1', agenda: '하이닉스 전망', order: [for (final m in ms) m.id], rounds: rounds);
    return TurnEngine(meeting: meeting, members: ms, adapters: adapters, now: () => clock);
  }

  test('두 AI가 복붙 없이 라운드를 돌고 PM이 결론을 낸다', () async {
    final gpt = FakeAdapter('GPT'), gem = FakeAdapter('Gemini');
    final e = make({'gpt': gpt, 'gemini': gem});
    await e.runUntilBlocked();

    expect(e.meeting.status, MeetingStatus.done);
    final speeches = e.meeting.entries.where((x) => x.kind == EntryKind.speech).map((x) => x.text).toList();
    expect(speeches, ['GPT 1라운드 의견', 'Gemini 1라운드 의견', 'GPT 2라운드 의견', 'Gemini 2라운드 의견']);
    expect(e.meeting.entries.last.kind, EntryKind.conclusion);
    expect(e.meeting.entries.last.memberId, 'gpt'); // 첫 팀원 = PM

    // 뒷사람은 앞사람 발언을 회의록으로 받는다
    expect(gem.tasks.first.instructions, contains('GPT 1라운드 의견'));
  });

  test('사용자 개입은 다음 차례 직전에 들어가고 다음 AI가 받는다', () async {
    final gpt = FakeAdapter('GPT'), gem = FakeAdapter('Gemini');
    final e = make({'gpt': gpt, 'gemini': gem});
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
    final e = make({'gpt': gpt, 'gemini': gem}, rounds: 2);
    await e.runUntilBlocked();

    expect(e.meeting.status, MeetingStatus.done);
    expect(gem.tasks.length, 1); // 멈춘 뒤에는 다시 부르지 않음
    expect(e.meeting.entries.where((x) => x.kind == EntryKind.notice && x.memberId == 'gemini').length, 2); // 한도 알림 + 건너뜀 알림
    expect(e.meeting.entries.where((x) => x.kind == EntryKind.speech && x.memberId == 'gpt').length, 2);
  });

  test('리셋 시각이 지나면 다시 참여한다', () async {
    final gpt = FakeAdapter('GPT');
    final gem = FakeAdapter('Gemini', script: (n) => n == 1 ? [LimitHit(resetAt: t0.add(const Duration(minutes: 30)))] : []);
    final e = make({'gpt': gpt, 'gemini': gem}, rounds: 2);
    await e.step(); // GPT 1
    await e.step(); // Gemini 한도
    clock = t0.add(const Duration(hours: 1));
    await e.runUntilBlocked();
    expect(e.meeting.entries.any((x) => x.kind == EntryKind.speech && x.text == 'Gemini 2라운드 의견'), isTrue);
  });

  test('모두 한도에 걸리면 회의가 일시정지되고 기록은 보존된다', () async {
    final hit = (int n) => [LimitHit(resetAt: t0.add(const Duration(hours: 5)))];
    final gpt = FakeAdapter('GPT', script: hit), gem = FakeAdapter('Gemini', script: hit);
    final e = make({'gpt': gpt, 'gemini': gem});
    await e.runUntilBlocked();
    expect(e.meeting.status, MeetingStatus.paused);
    expect(e.meeting.entries.first.kind, EntryKind.agenda);
    expect(await e.step(), isFalse);
  });

  test('Claude 데스크톱(호스트) 차례에는 제출을 기다렸다가 이어간다', () async {
    final gem = FakeAdapter('Gemini');
    final members = [Member(id: 'claude', name: 'Claude', mode: MemberMode.host), Member(id: 'gemini', name: 'Gemini')];
    final e = make({'claude': HostAdapter(), 'gemini': gem}, rounds: 1, members: members);
    await e.runUntilBlocked();
    expect(e.meeting.status, MeetingStatus.waitingHost);
    expect(e.currentMember!.id, 'claude');
    expect(() => e.submitHostTurn('gemini', 'x'), throwsStateError);

    e.submitHostTurn('claude', 'Claude 1라운드 의견');
    await e.runUntilBlocked(); // Gemini 발언 → Claude(PM) 결론 대기
    expect(gem.tasks.single.instructions, contains('Claude 1라운드 의견'));
    expect(e.meeting.status, MeetingStatus.waitingHost);

    e.submitHostTurn('claude', 'Claude 결론');
    expect(e.meeting.status, MeetingStatus.done);
    expect(e.meeting.entries.last.kind, EntryKind.conclusion);
  });
}
