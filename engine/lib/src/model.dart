/// 회의 데이터 모델. 화면·저장 방식과 무관한 순수 데이터.
library;

import 'dart:math';

import 'prompt.dart';

enum EntryKind { agenda, speech, interjection, notice, draftConclusion, conclusion }

enum MeetingStatus {
  /// 아직 시작 전
  draft,

  /// 진행 중 (다음 차례를 돌릴 수 있음)
  running,

  /// Claude 데스크톱 같은 '호스트' 팀원의 제출을 기다리는 중
  waitingHost,

  /// 모든 팀원이 한도에 걸려 멈춤
  paused,

  /// 사용자 확인이 필요함 (결론 작성 실패, 비정상 종료 뒤 결과를 알 수 없는 차례 등)
  needsAttention,

  /// 유효한 결론까지 저장됨
  done,

  /// 사용자가 일시 중지함 (진행 중이던 발언은 끝까지 받고 멈춘 상태)
  held,
}

/// 팀원이 어떤 방식으로 차례를 처리하는지
enum MemberMode {
  /// 엔진이 직접 AI를 불러 답을 받음 (Gemini 키, ChatGPT 로그인, Antigravity 등)
  auto,

  /// 사람이 쓰는 앱(Claude 데스크톱)에서 AI가 직접 발언을 제출함
  host,
}

enum TurnKind { speech, conclusion }

enum TurnStatus {
  /// 아직 아무도 실행하지 않음
  ready,

  /// 엔진이 외부 AI에 보냈고 답을 기다리는 중
  running,

  /// 호스트(Claude 데스크톱)의 제출을 기다리는 중
  waitingHost,

  /// 답이 저장됨
  done,

  /// 결론 초안이 저장됐지만 그 사이 사용자 개입이 와서 새 결론으로 대체됨
  superseded,

  /// 한도·멈춤으로 건너뜀
  skipped,

  /// 오류 또는 시간 초과
  failed,

  /// 엔진이 비정상 종료돼 외부 실행 결과를 알 수 없음 (자동 재발송 금지)
  review,
}

class Member {
  final String id;
  final String name;
  final MemberMode mode;

  /// 한도에 걸려 멈춘 상태인지
  bool paused;

  /// 공급자가 알려준 초기화 시각. null이면 '초기화 시각 미확인' (자동 복귀하지 않음)
  DateTime? resetAt;

  /// 사용자가 이 회의에서 고른 모델 (null이면 구독 기본값). 쓸 수 없으면 다른 모델로 바꾸지 않고 멈춘다.
  final String? model;

  Member({required this.id, required this.name, this.mode = MemberMode.auto, this.paused = false, this.resetAt, this.model});

  /// 지금 쓸 수 없는지. 초기화 시각을 아는 경우에만 그 시각 이후 자동 복귀한다.
  bool isPausedAt(DateTime now) {
    if (!paused) return false;
    if (resetAt != null && !now.isBefore(resetAt!)) {
      paused = false;
      resetAt = null;
      return false;
    }
    return true;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'mode': mode.name,
        'paused': paused,
        'resetAt': resetAt?.toIso8601String(),
        if (model != null) 'model': model,
      };

  factory Member.fromJson(Map<String, dynamic> j) => Member(
        id: j['id'],
        name: j['name'],
        mode: MemberMode.values.byName(j['mode'] ?? 'auto'),
        paused: j['paused'] == true,
        resetAt: j['resetAt'] == null ? null : DateTime.parse(j['resetAt']),
        model: j['model'] as String?,
      );
}

class Entry {
  final EntryKind kind;
  final String text;
  final String? memberId;
  final int round;
  final DateTime at;

  const Entry({required this.kind, required this.text, this.memberId, required this.round, required this.at});

  Map<String, dynamic> toJson() =>
      {'kind': kind.name, 'text': text, 'memberId': memberId, 'round': round, 'at': at.toIso8601String()};

  factory Entry.fromJson(Map<String, dynamic> j) => Entry(
        kind: EntryKind.values.byName(j['kind']),
        text: j['text'],
        memberId: j['memberId'],
        round: j['round'],
        at: DateTime.parse(j['at']),
      );

  @override
  String toString() => '[$round ${kind.name}${memberId == null ? '' : ' $memberId'}] $text';
}

/// 차례 하나. 한 차례는 한 번만 실행되고, 그 차례의 답만 받는다.
class Turn {
  final int id;
  final String meetingId;
  final int round;
  final String memberId;
  final TurnKind kind;
  TurnStatus status;

  /// 실행 시도 ID. 재발송·재제출을 구분한다.
  String? attemptId;

  /// 발송 순간 AI에 실제로 전달한 지시문 (불변 스냅샷)
  String? prompt;

  /// 발송 순간의 회의록 버전 (entries 개수)
  int? versionAtDispatch;

  /// 저장된 답 또는 오류 사유
  String? result;

  /// 공급자가 보고한 응답 모델 버전 ('미확인' = 공급자가 알려주지 않음)
  String? model;

  /// 이 차례에서 요청한 모델 이름
  String? requestedModel;

  /// 이 차례를 실제로 시작(선점)한 시각 — 화면의 경과 시간 기준
  DateTime? startedAt;

  Turn({
    required this.id,
    required this.meetingId,
    required this.round,
    required this.memberId,
    required this.kind,
    this.status = TurnStatus.ready,
    this.attemptId,
    this.prompt,
    this.versionAtDispatch,
    this.result,
    this.model,
    this.requestedModel,
    this.startedAt,
  });

  bool get finished => const {TurnStatus.done, TurnStatus.superseded, TurnStatus.skipped, TurnStatus.failed}.contains(status);

  Map<String, dynamic> toJson() => {
        'id': id,
        'meetingId': meetingId,
        'round': round,
        'memberId': memberId,
        'kind': kind.name,
        'status': status.name,
        'attemptId': attemptId,
        'prompt': prompt,
        'versionAtDispatch': versionAtDispatch,
        'result': result,
        if (model != null) 'model': model,
        if (requestedModel != null) 'requestedModel': requestedModel,
        if (startedAt != null) 'startedAt': startedAt!.toIso8601String(),
      };

  factory Turn.fromJson(Map<String, dynamic> j) => Turn(
        id: j['id'],
        meetingId: j['meetingId'],
        round: j['round'],
        memberId: j['memberId'],
        kind: TurnKind.values.byName(j['kind']),
        status: TurnStatus.values.byName(j['status']),
        attemptId: j['attemptId'],
        prompt: j['prompt'],
        versionAtDispatch: j['versionAtDispatch'],
        result: j['result'],
        model: j['model'],
        requestedModel: j['requestedModel'],
        startedAt: j['startedAt'] == null ? null : DateTime.tryParse(j['startedAt']),
      );
}

class Meeting {
  final String id;
  String agenda;

  /// 발언 순서. 첫 번째 팀원이 PM(결론 정리 담당).
  final List<String> order;
  final int rounds;

  MeetingStatus status = MeetingStatus.draft;

  final List<Entry> entries = [];

  /// 아직 회의록에 넣지 않은 사용자 개입 (다음 발언 전에 들어감)
  final List<String> pendingInterjections = [];

  /// 이 회의의 모든 차례 (순서대로)
  final List<Turn> turns = [];

  /// 참석 팀원 (한도 멈춤 상태 포함)
  final Map<String, Member> members = {};

  /// 회의가 끝난 뒤 사용자가 올린 후속 질문 수 (질문마다 한 라운드가 늘어난다)
  int followUps = 0;

  /// 사용자가 '회의 종료'를 눌렀는지 (Claude의 결론 후 대기를 끝낸다)
  bool closed = false;

  /// 사용자가 일시 중지를 요청함 (현재 발언이 끝나면 멈춤)
  bool hold = false;

  /// 사용자가 회의를 취소함 (이후 도착하는 응답은 저장하지 않음)
  bool cancelled = false;

  /// 앱이 회의를 만들 때 붙인 요청 ID (연타·재시도로 회의가 두 번 생기지 않게)
  String? requestId;

  /// 앱이 이 회의로 Claude 데스크톱을 연 시각 (재진입 때 다시 열지 않음)
  DateTime? claudeOpenedAt;

  /// Claude 커넥터가 이 회의에 처음 참여한 시각
  DateTime? hostJoinedAt;

  /// 독립 1라운드: 1라운드에서는 다른 팀원의 1라운드 발언을 보여 주지 않는다 (앞 발언에 끌려가지 않게)
  bool blindFirstRound = false;

  /// 1라운드 발언 순서 (없으면 [order]). 독립 1라운드에서는 자동 AI가 먼저, Claude가 마지막.
  List<String>? round1Order;

  /// 회의 방식: quick(빠르게) · normal(보통) · deep(깊게). 발언 분량 안내에 쓴다.
  String style = 'normal';

  /// Claude가 참여하면 김팀장 앱 화면으로 돌아오기 (회의당 한 번)
  bool returnToApp = false;

  Meeting({required this.id, required this.agenda, required this.order, this.rounds = 3});

  /// 후속 질문 라운드를 포함한 전체 라운드 수
  int get totalRounds => rounds + followUps;

  String get pmId => order.first;

  /// 그 라운드의 발언 순서
  List<String> orderFor(int round) => round == 1 && round1Order != null ? round1Order! : order;

  /// 그 라운드가 독립 라운드인지 (서로의 같은 라운드 발언을 보지 않음)
  bool isBlind(int round) => blindFirstRound && round == 1;

  /// 회의록 버전
  int get version => entries.length;

  Turn? get currentTurn => turns.isEmpty ? null : turns.last;

  int get round => currentTurn?.round ?? 1;

  Map<String, dynamic> toJson() => {
        'id': id,
        'agenda': agenda,
        'order': order,
        'rounds': rounds,
        'followUps': followUps,
        'closed': closed,
        if (requestId != null) 'requestId': requestId,
        if (hold) 'hold': true,
        if (cancelled) 'cancelled': true,
        if (claudeOpenedAt != null) 'claudeOpenedAt': claudeOpenedAt!.toIso8601String(),
        if (hostJoinedAt != null) 'hostJoinedAt': hostJoinedAt!.toIso8601String(),
        if (blindFirstRound) 'blindFirstRound': true,
        if (round1Order != null) 'round1Order': round1Order,
        if (style != 'normal') 'style': style,
        if (returnToApp) 'returnToApp': true,
        'status': status.name,
        'entries': [for (final e in entries) e.toJson()],
        'pendingInterjections': pendingInterjections,
        'members': [for (final m in members.values) m.toJson()],
      };

  factory Meeting.fromJson(Map<String, dynamic> j, List<Turn> turns) {
    final m = Meeting(
      id: j['id'],
      agenda: j['agenda'],
      order: List<String>.from(j['order']),
      rounds: j['rounds'],
    )
      ..status = MeetingStatus.values.byName(j['status'])
      ..followUps = (j['followUps'] as num?)?.toInt() ?? 0
      ..closed = j['closed'] == true
      ..requestId = j['requestId']
      ..hold = j['hold'] == true
      ..cancelled = j['cancelled'] == true
      ..claudeOpenedAt = j['claudeOpenedAt'] == null ? null : DateTime.tryParse(j['claudeOpenedAt'])
      ..hostJoinedAt = j['hostJoinedAt'] == null ? null : DateTime.tryParse(j['hostJoinedAt'])
      ..blindFirstRound = j['blindFirstRound'] == true
      ..round1Order = j['round1Order'] == null ? null : List<String>.from(j['round1Order'])
      ..style = (j['style'] as String?) ?? 'normal'
      ..returnToApp = j['returnToApp'] == true;
    m.entries.addAll([for (final e in (j['entries'] as List)) Entry.fromJson(Map<String, dynamic>.from(e))]);
    m.pendingInterjections.addAll(List<String>.from(j['pendingInterjections'] ?? const []));
    m.turns.addAll(turns);
    for (final x in (j['members'] as List? ?? const [])) {
      final mem = Member.fromJson(Map<String, dynamic>.from(x));
      m.members[mem.id] = mem;
    }
    return m;
  }
}

/// 어댑터에 넘기는 과업 하나. 모든 AI가 같은 꼴로 받는다.
/// 지시문은 만드는 순간의 회의록으로 고정된다 (나중에 회의록이 늘어나도 바뀌지 않음).
class TurnTask {
  final String meetingId;
  final int turnId;
  final int round;
  final String attemptId;
  final Member member;
  final bool conclude;
  final String instructions;

  /// 이 시각이 지나면 어댑터는 새 요청을 보내면 안 된다
  final DateTime? deadline;
  bool _cancelled = false;

  TurnTask._(this.meetingId, this.turnId, this.round, this.attemptId, this.member, this.conclude, this.instructions, this.deadline);

  /// 엔진이 이 차례를 포기함 (시간 초과 등)
  void cancel() => _cancelled = true;

  /// 새 요청을 보내면 안 되는 상태인지 (취소됐거나 마감이 지남)
  bool get expired => _cancelled || (deadline != null && !DateTime.now().isBefore(deadline!));

  /// [wait]만큼 기다린 뒤에도 마감 전인지
  bool fitsBeforeDeadline(Duration wait) => !_cancelled && (deadline == null || DateTime.now().add(wait).isBefore(deadline!));

  factory TurnTask.snapshot({
    required Meeting meeting,
    required Turn turn,
    required Member member,
    required Map<String, Member> members,
    DateTime? deadline,
  }) {
    final conclude = turn.kind == TurnKind.conclusion;
    final text = buildInstructions(meeting: meeting, turn: turn, member: member, members: members);
    return TurnTask._(meeting.id, turn.id, turn.round, turn.attemptId!, member, conclude, text, deadline);
  }
}

/// 어댑터 결과
sealed class TurnResult {
  const TurnResult();
}

class Spoke extends TurnResult {
  final String text;

  /// 이 요청에서 보낸 모델 이름 (공급자 별칭일 수 있음)
  final String? model;

  /// 공급자가 응답에 적어 보낸 실제 모델 버전. 없으면 null(미확인).
  final String? modelVersion;
  const Spoke(this.text, {this.model, this.modelVersion});
}

/// 요청을 보냈지만 응답 전에 연결이 끊겨 공급자가 처리했는지 알 수 없음. 자동으로 다시 보내지 않고 '확인 필요'로 멈춘다.
class Uncertain extends TurnResult {
  final String reason;
  const Uncertain(this.reason);
}

/// 공급자 연결이 준비되지 않음 (키 없음, 무료 등급 미확인 등). 다른 팀원이 대신 발언하지 않고 회의를 멈춘다.
class Unavailable extends TurnResult {
  final String reason;
  const Unavailable(this.reason);
}

/// 한도 도달. 결제 수단으로 넘어가지 않고 멈춘다.
/// [resetAt]은 공급자가 알려준 경우에만 넣는다 (추측 금지).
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

/// 호스트 제출 결과
enum SubmitOutcome {
  /// 접수됨
  accepted,

  /// 같은 요청의 재전송. 기존 결과를 그대로 유지
  duplicate,

  /// 이미 다른 내용으로 처리된 차례
  conflict,

  /// 지금 그 차례·시도가 아님 (현재 차례는 바뀌지 않음)
  outOfTurn,

  /// 결론 작성 중 사용자 개입이 와서 초안을 보존하고 결론을 다시 써야 함
  needsRewrite,

  /// 빈 발언 등 받을 수 없는 내용 (같은 차례 유지)
  invalid,

  /// 회의가 즉시 중단·취소돼 저장하지 않음
  stopped,
}

final _rand = Random.secure();
String newAttemptId() => List.generate(12, (_) => _rand.nextInt(36).toRadixString(36)).join();
