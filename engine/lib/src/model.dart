/// 회의 데이터 모델. 화면·저장 방식과 무관한 순수 데이터.

enum EntryKind { agenda, speech, interjection, notice, conclusion }

enum MeetingStatus {
  /// 아직 시작 전
  draft,

  /// 진행 중 (다음 차례를 돌릴 수 있음)
  running,

  /// Claude 데스크톱 같은 '호스트' 팀원의 제출을 기다리는 중
  waitingHost,

  /// 모든 팀원이 한도에 걸려 멈춤
  paused,

  /// 결론까지 끝남
  done,
}

/// 팀원이 어떤 방식으로 차례를 처리하는지
enum MemberMode {
  /// 엔진이 직접 AI를 불러 답을 받음 (Gemini 키, ChatGPT 로그인, Antigravity 등)
  auto,

  /// 사람이 쓰는 앱(Claude 데스크톱)에서 AI가 직접 발언을 제출함
  host,
}

class Member {
  final String id;
  final String name;
  final MemberMode mode;

  /// 한도에 걸렸을 때 다시 쓸 수 있는 시각. null이면 사용 가능.
  DateTime? pausedUntil;

  Member({required this.id, required this.name, this.mode = MemberMode.auto, this.pausedUntil});

  bool isPausedAt(DateTime now) => pausedUntil != null && now.isBefore(pausedUntil!);
}

class Entry {
  final EntryKind kind;
  final String text;
  final String? memberId;
  final int round;
  final DateTime at;

  const Entry({required this.kind, required this.text, this.memberId, required this.round, required this.at});

  @override
  String toString() => '[$round ${kind.name}${memberId == null ? '' : ' $memberId'}] $text';
}

class Meeting {
  final String id;
  final String agenda;

  /// 발언 순서. 첫 번째 팀원이 PM(결론 정리 담당).
  final List<String> order;
  final int rounds;

  MeetingStatus status = MeetingStatus.draft;

  /// 현재 라운드(1부터)와 이번 라운드에서 다음에 말할 사람의 위치
  int round = 1;
  int cursor = 0;

  final List<Entry> entries = [];

  /// 아직 회의록에 넣지 않은 사용자 개입 (다음 차례 직전에 들어감)
  final List<String> pendingInterjections = [];

  Meeting({required this.id, required this.agenda, required this.order, this.rounds = 3});

  String get pmId => order.first;
}

/// 어댑터에 넘기는 과업 하나. 모든 AI가 같은 꼴로 받는다.
class TurnTask {
  final Meeting meeting;
  final Member member;
  final bool conclude;

  const TurnTask({required this.meeting, required this.member, this.conclude = false});

  /// 과업 지시문 (단순 모델 중계가 아니라 완결된 과업 단위)
  String get instructions {
    final b = StringBuffer()
      ..writeln('당신은 AI김팀장 회의에 참석한 ${member.name}입니다.')
      ..writeln('안건: ${meeting.agenda}')
      ..writeln()
      ..writeln('지금까지의 회의록:');
    for (final e in meeting.entries.where((e) => e.kind != EntryKind.agenda)) {
      final who = switch (e.kind) {
        EntryKind.interjection => '팀장님(사용자)',
        EntryKind.notice => '알림',
        _ => e.memberId ?? '',
      };
      b.writeln('- [${e.round}라운드] $who: ${e.text}');
    }
    b.writeln();
    if (conclude) {
      b.writeln('과업: 회의 전체를 검토해 합의된 결론, 남은 쟁점, 다음 할 일을 정리해 보고하세요.');
    } else {
      b.writeln('과업: ${meeting.round}라운드 당신 차례입니다. 앞선 발언을 검토하고 당신의 의견을 작성해 보고하세요. '
          '팀장님의 개입이 있다면 반드시 반영하세요.');
    }
    return b.toString();
  }
}

/// 어댑터 결과
sealed class TurnResult {
  const TurnResult();
}

class Spoke extends TurnResult {
  final String text;
  const Spoke(this.text);
}

/// 한도 도달. 결제 수단으로 넘어가지 않고 멈춘다.
class LimitHit extends TurnResult {
  final DateTime? resetAt;
  final String? detail;
  const LimitHit({this.resetAt, this.detail});
}

class Failed extends TurnResult {
  final String message;
  const Failed(this.message);
}

/// 호스트 팀원(Claude 데스크톱): 엔진이 기다리고, 발언은 submitHostTurn으로 들어온다.
class WaitForHost extends TurnResult {
  const WaitForHost();
}
