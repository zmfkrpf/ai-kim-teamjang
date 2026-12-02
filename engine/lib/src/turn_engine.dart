import 'model.dart';

/// 팀원 하나의 AI 연결부. 과업 하나를 받아 결과 하나를 돌려준다.
abstract class Adapter {
  Future<TurnResult> perform(TurnTask task);
}

/// 회의 진행 규칙. 화면·저장과 분리된 상태 머신.
///
/// 규칙
/// - 라운드 안에서는 정해진 순서대로 말한다. 뒷사람은 회의록 전체를 받는다.
/// - 사용자 개입은 진행 중 발언을 끊지 않고 다음 차례 직전에 들어간다.
/// - 한도에 걸린 팀원만 멈추고 나머지로 계속한다. 모두 멈추면 회의가 일시정지된다.
/// - 호스트 팀원(Claude 데스크톱) 차례에는 제출이 올 때까지 기다린다.
/// - 마지막 라운드가 끝나면 PM(첫 번째 팀원, 멈췄으면 다음 사람)이 결론을 정리한다.
class TurnEngine {
  final Meeting meeting;
  final Map<String, Member> members;
  final Map<String, Adapter> adapters;
  final DateTime Function() now;

  /// 상태가 바뀔 때마다 호출 (저장·화면 갱신용)
  final void Function(Meeting meeting)? onChange;

  TurnEngine({
    required this.meeting,
    required List<Member> members,
    required this.adapters,
    DateTime Function()? now,
    this.onChange,
  })  : members = {for (final m in members) m.id: m},
        now = now ?? DateTime.now;

  bool _concluding = false;

  void _add(EntryKind kind, String text, {String? memberId}) {
    meeting.entries.add(Entry(kind: kind, text: text, memberId: memberId, round: meeting.round, at: now()));
  }

  void _changed() => onChange?.call(meeting);

  void start() {
    if (meeting.status != MeetingStatus.draft) return;
    _add(EntryKind.agenda, meeting.agenda);
    meeting.status = MeetingStatus.running;
    _changed();
  }

  /// 사용자 중간 개입. 언제든 받을 수 있고, 다음 차례 직전에 회의록에 들어간다.
  void interject(String text) {
    final t = text.trim();
    if (t.isEmpty) return;
    meeting.pendingInterjections.add(t);
    // 일시정지·종료 상태에서 개입하면 다시 진행할 수 있게 한다
    if (meeting.status == MeetingStatus.paused) meeting.status = MeetingStatus.running;
    _changed();
  }

  void _flushInterjections() {
    for (final t in meeting.pendingInterjections) {
      _add(EntryKind.interjection, t);
    }
    meeting.pendingInterjections.clear();
  }

  Member? get currentMember {
    if (meeting.status == MeetingStatus.done) return null;
    if (_concluding) return _concluder();
    return members[meeting.order[meeting.cursor]];
  }

  Member? _concluder() {
    for (final id in meeting.order) {
      final m = members[id]!;
      if (!m.isPausedAt(now())) return m;
    }
    return null;
  }

  void _advance() {
    meeting.cursor++;
    if (meeting.cursor >= meeting.order.length) {
      meeting.cursor = 0;
      if (meeting.round >= meeting.rounds) {
        _concluding = true;
      } else {
        meeting.round++;
      }
    }
  }

  bool _allPaused() => meeting.order.every((id) => members[id]!.isPausedAt(now()));

  /// 차례 하나를 진행한다. 진행했으면 true, 더 진행할 수 없으면(대기·멈춤·완료) false.
  Future<bool> step() async {
    if (meeting.status == MeetingStatus.draft) start();
    if (meeting.status == MeetingStatus.done || meeting.status == MeetingStatus.waitingHost) return false;
    if (meeting.status == MeetingStatus.paused) {
      if (_allPaused()) return false;
      meeting.status = MeetingStatus.running;
    }
    if (_allPaused()) {
      meeting.status = MeetingStatus.paused;
      _add(EntryKind.notice, '모든 팀원이 사용 한도에 도달해 회의를 잠시 멈췄어요. 리셋되면 이어서 진행해요.');
      _changed();
      return false;
    }

    final m = _concluding ? _concluder()! : members[meeting.order[meeting.cursor]]!;
    if (!_concluding && m.isPausedAt(now())) {
      _add(EntryKind.notice, '${m.name}은(는) 한도에 걸려 이번 차례를 건너뛰어요.', memberId: m.id);
      _advance();
      _changed();
      return true;
    }

    _flushInterjections();
    final task = TurnTask(meeting: meeting, member: m, conclude: _concluding);
    final r = await adapters[m.id]!.perform(task);
    switch (r) {
      case Spoke(:final text):
        _record(m, text);
      case WaitForHost():
        meeting.status = MeetingStatus.waitingHost;
      case LimitHit(:final resetAt):
        m.pausedUntil = resetAt ?? now().add(const Duration(hours: 5));
        _add(EntryKind.notice, '${m.name}이(가) 사용 한도에 도달했어요. 추가 결제 없이 멈추고 리셋 후 다시 참여해요.', memberId: m.id);
        if (!_concluding) _advance();
      case Failed(:final message):
        _add(EntryKind.notice, '${m.name} 오류: $message (이번 차례는 건너뛰어요)', memberId: m.id);
        if (_concluding) {
          meeting.status = MeetingStatus.done;
        } else {
          _advance();
        }
    }
    _changed();
    return true;
  }

  void _record(Member m, String text) {
    if (_concluding) {
      _add(EntryKind.conclusion, text, memberId: m.id);
      meeting.status = MeetingStatus.done;
      _concluding = false;
    } else {
      _add(EntryKind.speech, text, memberId: m.id);
      _advance();
    }
  }

  /// 호스트 팀원(Claude 데스크톱)이 자기 차례 발언을 제출한다.
  void submitHostTurn(String memberId, String text) {
    final m = currentMember;
    if (meeting.status != MeetingStatus.waitingHost || m == null || m.id != memberId) {
      throw StateError('지금은 $memberId 차례가 아니에요');
    }
    meeting.status = MeetingStatus.running;
    _record(m, text);
    _changed();
  }

  /// 기다림·멈춤·완료가 될 때까지 계속 진행한다.
  Future<void> runUntilBlocked() async {
    while (await step()) {}
  }
}
