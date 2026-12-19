import 'dart:async';
import 'dart:convert';

import 'model.dart';
import 'store.dart';

/// 팀원 하나의 AI 연결부. 과업 하나를 받아 결과 하나를 돌려준다.
abstract class Adapter {
  Future<TurnResult> perform(TurnTask task);
}

/// 호스트 팀원용 자리표시 어댑터 (실제 발언은 submitHostTurn으로 들어옴)
class HostSeat implements Adapter {
  const HostSeat();
  @override
  Future<TurnResult> perform(TurnTask task) async => const WaitForHost();
}

/// 연결 상태를 매번 다시 확인하는 어댑터. 키 등록·무료 등급 확인 전에는 [ready]가 false이고,
/// 엔진은 그 팀원의 차례를 보내지 않고 회의를 '확인 필요'로 멈춘다.
class LazyAdapter implements Adapter {
  final Adapter? Function() resolve;
  final String reason;
  LazyAdapter(this.resolve, this.reason);

  bool get ready => resolve() != null;

  @override
  Future<TurnResult> perform(TurnTask task) async {
    final a = resolve();
    if (a == null) return Unavailable(reason);
    return a.perform(task);
  }
}

/// 회의 진행 규칙. 화면과 분리된 상태 머신이며, 모든 변경은 저장소에 한 트랜잭션씩 확정된다.
///
/// 규칙
/// 1. 한 차례는 한 번만 실행된다. 외부 AI를 부르기 전에 저장소에서 차례를 선점한다.
/// 2. 답은 그 차례·그 실행 시도의 것만 받는다 (회의 ID + 차례 ID + 시도 ID).
/// 3. 사용자 개입은 진행 중 발언을 끊지 않고 '다음 발언 전'에 회의록에 들어간다.
///    결론 작성 중 들어온 개입은 초안을 보존하고 결론을 다시 쓰게 한다.
/// 4. 한도에 걸린 팀원만 멈춘다. 초기화 시각은 공급자가 알려줄 때만 쓰고, 모르면 자동 복귀하지 않는다.
/// 5. 유효한 결론이 저장될 때만 회의가 끝난다. 결론 실패는 '확인 필요' 상태로 남는다.
/// 6. 엔진이 비정상 종료되면 실행 중이던 차례는 '확인 필요'로 복원하고 자동 재발송하지 않는다.
class TurnEngine {
  final Meeting meeting;
  final Map<String, Adapter> adapters;
  final DateTime Function() now;
  final Store store;

  /// 외부 AI 한 차례의 상한 시간. 넘으면 실패로 확정해 무한 대기를 끊는다.
  final Duration adapterTimeout;

  /// 마감 뒤 어댑터가 결과를 정리해 돌려줄 여유
  Duration get _grace => Duration(milliseconds: (adapterTimeout.inMilliseconds ~/ 10).clamp(200, 2000));

  /// 확정된 이벤트 알림 (화면·커넥터 갱신용)
  final void Function(EngineEvent event)? onEvent;

  TurnEngine({
    required this.meeting,
    List<Member> members = const [],
    required this.adapters,
    DateTime Function()? now,
    Store? store,
    this.adapterTimeout = const Duration(seconds: 150),
    this.onEvent,
  })  : now = now ?? DateTime.now,
        store = store ?? SqliteStore.memory() {
    for (final m in members) {
      meeting.members.putIfAbsent(m.id, () => m);
    }
  }

  /// 저장된 회의를 다시 연다. 실행 중이던 차례는 결과를 알 수 없으므로 'review'로 바꾼다.
  factory TurnEngine.restore({
    required Store store,
    required String meetingId,
    required Map<String, Adapter> adapters,
    DateTime Function()? now,
    Duration adapterTimeout = const Duration(seconds: 150),
    void Function(EngineEvent event)? onEvent,
  }) {
    final m = store.load(meetingId);
    if (m == null) throw StateError('회의 $meetingId 가 없어요');
    final e = TurnEngine(meeting: m, adapters: adapters, now: now, store: store, adapterTimeout: adapterTimeout, onEvent: onEvent);
    e._recover();
    return e;
  }

  Map<String, Member> get members => meeting.members;
  Turn? get currentTurn => meeting.currentTurn;

  /// 지금 차례의 팀원
  Member? get currentMember {
    final t = currentTurn;
    if (t == null || meeting.status == MeetingStatus.done) return null;
    return members[t.memberId];
  }

  // ───────────── 저장 ─────────────

  int _commit(String event, {List<Turn> turns = const [], int? turnId, String? detail}) {
    final seq = store.commit(meeting: meeting, turns: turns, event: event, turnId: turnId, at: now(), detail: detail);
    onEvent?.call(EngineEvent(seq, meeting.id, event, turnId));
    return seq;
  }

  /// 메모리 변경과 저장을 한 묶음으로: 저장이 실패하면 메모리도 원래대로 되돌린다.
  T _atomic<T>(T Function() body) {
    final meetingJson = jsonEncode(meeting.toJson());
    final turnsJson = [for (final t in meeting.turns) t.toJson()];
    try {
      return body();
    } catch (_) {
      final j = jsonDecode(meetingJson) as Map<String, dynamic>;
      meeting.status = MeetingStatus.values.byName(j['status']);
      meeting.entries
        ..clear()
        ..addAll([for (final e in j['entries'] as List) Entry.fromJson(Map<String, dynamic>.from(e))]);
      meeting.pendingInterjections
        ..clear()
        ..addAll(List<String>.from(j['pendingInterjections'] ?? const []));
      for (final x in (j['members'] as List? ?? const [])) {
        final saved = Member.fromJson(Map<String, dynamic>.from(x));
        final live = meeting.members[saved.id];
        if (live != null) {
          live.paused = saved.paused;
          live.resetAt = saved.resetAt;
        }
      }
      final keep = {for (final t in turnsJson) t['id']: t};
      meeting.turns.removeWhere((t) => !keep.containsKey(t.id));
      for (final t in meeting.turns) {
        final saved = Turn.fromJson(keep[t.id]!);
        t
          ..status = saved.status
          ..attemptId = saved.attemptId
          ..prompt = saved.prompt
          ..versionAtDispatch = saved.versionAtDispatch
          ..result = saved.result;
      }
      rethrow;
    }
  }

  void _add(EntryKind kind, String text, {String? memberId}) {
    meeting.entries.add(Entry(kind: kind, text: text, memberId: memberId, round: meeting.round, at: now()));
  }

  Turn _newTurn(int round, String memberId, TurnKind kind) {
    final t = Turn(
      id: meeting.turns.isEmpty ? 1 : meeting.turns.last.id + 1,
      meetingId: meeting.id,
      round: round,
      memberId: memberId,
      kind: kind,
    );
    meeting.turns.add(t);
    return t;
  }

  // ───────────── 진행 ─────────────

  /// 안건 없이 만든 준비 회의를 저장한다 (모델 호출 없음)
  void saveDraft() {
    _atomic(() => _commit('draft_created'));
  }

  /// 준비 회의에 첫 안건을 넣고 시작한다. 이미 시작했으면 아무것도 하지 않는다 (재시도·연타 대비).
  bool begin(String agenda) {
    final a = agenda.trim();
    if (meeting.status != MeetingStatus.draft || a.isEmpty || meeting.cancelled) return false;
    meeting.agenda = a;
    start();
    return true;
  }

  void start() {
    if (meeting.status != MeetingStatus.draft) return;
    _atomic(() {
      meeting.status = MeetingStatus.running;
      _add(EntryKind.agenda, meeting.agenda);
      final t = _newTurn(1, meeting.orderFor(1).first, TurnKind.speech);
      _commit('meeting_started', turns: [t], turnId: t.id);
    });
  }

  bool _allPaused() => meeting.order.every((id) => members[id]!.isPausedAt(now()));

  /// 결론 담당: PM부터 순서대로, 멈추지 않은 첫 팀원
  String? _concluder() {
    for (final id in meeting.order) {
      if (!members[id]!.isPausedAt(now())) return id;
    }
    return null;
  }

  /// 끝난 차례 다음에 올 차례를 만든다. 만들 수 없으면 null.
  Turn? _makeNext(Turn last) {
    if (last.kind == TurnKind.conclusion) {
      // 결론이 건너뛰어졌을 때만 다른 팀원에게 다시 맡긴다
      if (last.status != TurnStatus.skipped) return null;
      final who = _concluder();
      return who == null ? null : _newTurn(last.round, who, TurnKind.conclusion);
    }
    final order = meeting.orderFor(last.round);
    final i = order.indexOf(last.memberId);
    if (i + 1 < order.length) return _newTurn(last.round, order[i + 1], TurnKind.speech);
    if (last.round < meeting.totalRounds) return _newTurn(last.round + 1, meeting.orderFor(last.round + 1).first, TurnKind.speech);
    final who = _concluder();
    return who == null ? null : _newTurn(last.round, who, TurnKind.conclusion);
  }

  /// 차례 하나를 진행한다. 진행했으면 true, 더 진행할 수 없으면(대기·멈춤·확인 필요·완료) false.
  /// 같은 차례가 이미 실행 중이면 아무것도 보내지 않고 false를 돌려준다.
  Future<bool> step() async {
    if (meeting.status == MeetingStatus.draft) {
      if (meeting.agenda.trim().isEmpty) return false; // 첫 안건 전: 아무것도 보내지 않는다
      start();
    }
    if (const {MeetingStatus.done, MeetingStatus.needsAttention, MeetingStatus.waitingHost, MeetingStatus.held}.contains(meeting.status)) {
      return false;
    }
    // 일시 중지: 진행 중이던 발언이 끝난 뒤 다음 차례를 보내지 않는다
    if (meeting.hold) {
      _atomic(() {
        meeting.status = MeetingStatus.held;
        _add(EntryKind.notice, '회의를 일시 중지했어요. 재개하면 다음 차례부터 이어 가요.');
        _commit('held');
      });
      return false;
    }

    if (_allPaused()) {
      if (meeting.status != MeetingStatus.paused) {
        _atomic(() {
          meeting.status = MeetingStatus.paused;
          _add(EntryKind.notice, '모든 팀원이 사용 한도에 도달해 회의를 잠시 멈췄어요. 추가 결제 없이 기다려요.');
          _commit('meeting_paused');
        });
      }
      return false;
    }
    if (meeting.status == MeetingStatus.paused) meeting.status = MeetingStatus.running;

    var t = currentTurn!;
    if (t.finished) {
      final next = _atomic(() {
        final n = _makeNext(t);
        if (n != null) _commit('turn_created', turns: [n], turnId: n.id);
        return n;
      });
      if (next == null) return false;
      t = next;
    }
    if (t.status != TurnStatus.ready) return false; // 실행 중·호스트 대기·확인 필요

    final member = members[t.memberId]!;
    // 연결이 준비되지 않은 팀원: 차례를 선점하지 않고 회의를 멈춘다 (다른 팀원이 대신 쓰지 못하게)
    final adapter = adapters[member.id];
    if (member.mode != MemberMode.host && (adapter == null || (adapter is LazyAdapter && !adapter.ready))) {
      final why = adapter is LazyAdapter ? adapter.reason : '연결 정보 없음';
      final waiting = t;
      _atomic(() => _needsReconnect(waiting, member, why));
      return false;
    }
    if (member.isPausedAt(now())) {
      final skip = t;
      _atomic(() {
        skip.status = TurnStatus.skipped;
        skip.result = 'paused';
        _add(EntryKind.notice, '${member.name}은(는) 한도에 걸려 이번 차례를 건너뛰어요.', memberId: member.id);
        _commit('turn_skipped', turns: [skip], turnId: skip.id);
      });
      return true;
    }

    // 다음 발언 전에 사용자 개입을 회의록에 넣는다
    if (meeting.pendingInterjections.isNotEmpty) {
      _atomic(() {
        for (final x in meeting.pendingInterjections) {
          _add(EntryKind.interjection, x);
        }
        meeting.pendingInterjections.clear();
        _commit('interjections_applied');
      });
    }

    // 차례 선점 (한 번만 성공) → 그 뒤에만 외부로 보낸다
    final attempt = newAttemptId();
    final draft = Turn.fromJson(t.toJson())..attemptId = attempt;
    final task = TurnTask.snapshot(
        meeting: meeting, turn: draft, member: member, members: members, deadline: DateTime.now().add(adapterTimeout));
    t.startedAt = now();
    if (!store.claimTurn(meeting, t, attempt, task.instructions, meeting.version)) return false;
    t
      ..status = TurnStatus.running
      ..attemptId = attempt
      ..prompt = task.instructions
      ..versionAtDispatch = meeting.version;
    onEvent?.call(EngineEvent(store.lastSeq, meeting.id, 'started', t.id));

    if (member.mode == MemberMode.host) {
      final host = t;
      _atomic(() => _waitHost(host));
      return true;
    }

    TurnResult r;
    _task = task;
    try {
      // 어댑터가 마감 시각에 스스로 정리할 여유를 조금 준다 (보낸 요청은 '확인 필요'로 돌려줄 수 있게)
      r = await adapters[member.id]!.perform(task).timeout(adapterTimeout + _grace);
    } on TimeoutException {
      task.cancel(); // 어댑터가 뒤늦게 재시도하지 못하게 막는다
      r = Failed('응답 시간 초과 (${adapterTimeout.inSeconds}초, 공급자 처리 결과 미확인)');
    } catch (e) {
      r = Failed('$e');
    }
    task.cancel();
    _task = null;
    if (_stopNow) {
      // 즉시 중단: 이미 보낸 요청은 사용량이 쓰였을 수 있다. 답을 끝까지 받은 게 아니면 '확인 필요'로 남기고 다시 보내지 않는다
      _stopNow = false;
      if (r is! Spoke) r = const Uncertain('사용자가 즉시 중단');
    }
    // 그 사이 이 차례가 다른 결과로 정리됐다면 늦게 온 답은 버린다
    if (t.status != TurnStatus.running || t.attemptId != attempt) return true;
    final done = t;
    _atomic(() => _apply(done, member, r));
    return true;
  }

  /// 연결이 필요한 팀원 때문에 멈춤. 차례는 다시 보낼 수 있는 상태로 되돌린다(아무것도 보내지 않았으므로).
  void _needsReconnect(Turn t, Member m, String why) {
    t
      ..status = TurnStatus.ready
      ..attemptId = null
      ..prompt = null;
    meeting.status = MeetingStatus.needsAttention;
    _add(EntryKind.notice, '${m.name} 재연결 필요: $why. 다른 팀원이 대신 발언하지 않아요. 연결한 뒤 회의를 이어 가세요.', memberId: m.id);
    _commit('needs_reconnect', turns: [t], turnId: t.id, detail: why);
  }

  void _waitHost(Turn t) {
    t.status = TurnStatus.waitingHost;
    meeting.status = MeetingStatus.waitingHost;
    _commit('waiting_host', turns: [t], turnId: t.id);
  }

  void _apply(Turn t, Member m, TurnResult r) {
    switch (r) {
      case Spoke(:final text, :final model, :final modelVersion):
        if (model != null || modelVersion != null) {
          // 이 요청에서 실제로 쓴 값만 기록한다 (다른 회의의 모델 전환과 섞이지 않게)
          final prev = meeting.turns.lastWhere((x) => x.memberId == m.id && x.requestedModel != null && x.id != t.id,
              orElse: () => Turn(id: 0, meetingId: '', round: 0, memberId: '', kind: TurnKind.speech));
          t
            ..requestedModel = model
            ..model = modelVersion ?? '미확인';
          String label(Turn x) => '${x.model == '미확인' ? '응답 버전 미확인' : x.model} (요청 ${x.requestedModel})';
          if (prev.requestedModel == null) {
            _add(EntryKind.notice, '${m.name} 응답 모델: ${label(t)}', memberId: m.id);
          } else if (prev.requestedModel != t.requestedModel || prev.model != t.model) {
            _add(EntryKind.notice, '${m.name} 응답 모델이 바뀌었어요: ${label(prev)} → ${label(t)}', memberId: m.id);
          }
        }
        _accept(t, m, text);
      case WaitForHost():
        // 호스트가 아닌 팀원의 차례를 호스트에게 넘기지 않는다 (발언자 오기록 방지)
        if (m.mode != MemberMode.host) {
          _needsReconnect(t, m, '연결 정보 없음');
        } else {
          _waitHost(t);
        }
      case Unavailable(:final reason):
        _needsReconnect(t, m, reason);
      case Uncertain():
        _markReview([t]);
      case LimitHit(:final resetAt, :final detail):
        m.paused = true;
        m.resetAt = resetAt;
        t.status = TurnStatus.skipped;
        t.result = 'limit${detail == null ? '' : ': $detail'}';
        final when = resetAt == null ? '초기화 시각 미확인 · 확인 후 다시 참여시켜 주세요' : '초기화 예정 ${resetAt.toLocal()}';
        _add(EntryKind.notice, '${m.name}이(가) 사용 한도에 도달했어요. 추가 결제 없이 멈춰요 ($when).', memberId: m.id);
        _commit('limit_hit', turns: [t], turnId: t.id, detail: t.result);
      case Failed(:final message):
        t.status = TurnStatus.failed;
        t.result = message;
        if (t.kind == TurnKind.conclusion) {
          meeting.status = MeetingStatus.needsAttention;
          _add(EntryKind.notice, '${m.name}의 결론 작성이 실패했어요 ($message). 다시 시도할 수 있어요.', memberId: m.id);
        } else {
          _add(EntryKind.notice, '${m.name} 오류: $message (이번 차례는 건너뛰어요)', memberId: m.id);
        }
        _commit('turn_failed', turns: [t], turnId: t.id, detail: message);
    }
  }

  SubmitOutcome _accept(Turn t, Member m, String text) {
    t.result = text;
    // 결론 작성 중 들어온 개입: 초안은 보존하고 최신 지시로 결론을 다시 쓴다
    if (t.kind == TurnKind.conclusion && meeting.pendingInterjections.isNotEmpty) {
      t.status = TurnStatus.superseded;
      _add(EntryKind.draftConclusion, text, memberId: m.id);
      final again = _newTurn(t.round, m.id, TurnKind.conclusion);
      meeting.status = MeetingStatus.running;
      _commit('conclusion_superseded', turns: [t, again], turnId: t.id);
      return SubmitOutcome.needsRewrite;
    }
    t.status = TurnStatus.done;
    if (t.kind == TurnKind.conclusion) {
      _add(EntryKind.conclusion, text, memberId: m.id);
      meeting.status = MeetingStatus.done;
      _commit('meeting_done', turns: [t], turnId: t.id);
    } else {
      _add(EntryKind.speech, text, memberId: m.id);
      meeting.status = MeetingStatus.running;
      _commit('completed', turns: [t], turnId: t.id);
    }
    return SubmitOutcome.accepted;
  }

  /// 호스트 팀원(Claude 데스크톱)이 자기 차례 발언을 제출한다.
  /// 같은 요청을 다시 보내면 기존 결과를 돌려주고 현재 차례는 바뀌지 않는다.
  SubmitOutcome submitHostTurn({required String meetingId, required int turnId, required String attemptId, required String text}) {
    if (meetingId != meeting.id) return SubmitOutcome.outOfTurn;
    if (meeting.cancelled) return SubmitOutcome.stopped;
    final t = meeting.turns.where((x) => x.id == turnId).firstOrNull;
    if (t != null && t.attemptId == attemptId && t.status == TurnStatus.review && t.result == 'stopped') return SubmitOutcome.stopped;
    if (t == null || t.attemptId != attemptId) return SubmitOutcome.outOfTurn;
    // 호스트는 자기 차례만 제출할 수 있다
    if (members[t.memberId]?.mode != MemberMode.host) return SubmitOutcome.outOfTurn;
    // 발언을 쓰는 동안 사용자 지시가 들어와 차례를 새로 냈다면, 새 지시로 다시 쓰게 한다
    if (t.status == TurnStatus.superseded && t.result == null) return SubmitOutcome.needsRewrite;
    if (t.status == TurnStatus.done || t.status == TurnStatus.superseded) {
      return t.result == text.trim() ? SubmitOutcome.duplicate : SubmitOutcome.conflict;
    }
    if (t.status != TurnStatus.waitingHost || meeting.status != MeetingStatus.waitingHost) return SubmitOutcome.outOfTurn;
    final body = text.trim();
    if (body.isEmpty) return SubmitOutcome.invalid; // 빈 발언·결론은 받지 않고 같은 차례를 유지
    return _atomic(() => _accept(t, members[t.memberId]!, body));
  }

  /// 회의록에 알림을 남긴다 (예: 무료 키 데이터 활용 고지)
  void addNotice(String text) {
    _atomic(() {
      _add(EntryKind.notice, text);
      _commit('notice');
    });
  }

  /// 사용자 중간 개입. 다음 발언 전에 회의록에 들어간다.
  /// 끝난 회의에 개입하면 결론을 다시 정리하게 한다.
  void interject(String text) {
    final x = text.trim();
    if (x.isEmpty || meeting.cancelled) return;
    _atomic(() {
      meeting.pendingInterjections.add(x);
      // 호스트(Claude)가 발언 차례를 기다리는 중이면, 지시를 반영한 새 차례로 바꿔
      // 바로 다음 발언(호스트 자신의 발언)부터 지시가 반영되게 한다. 결론은 제출 때 처리한다.
      final cur = currentTurn;
      if (meeting.status == MeetingStatus.waitingHost &&
          cur != null &&
          cur.status == TurnStatus.waitingHost &&
          cur.kind == TurnKind.speech) {
        cur.status = TurnStatus.superseded;
        final again = _newTurn(cur.round, cur.memberId, TurnKind.speech);
        meeting.status = MeetingStatus.running;
        _commit('host_turn_reissued', turns: [cur, again], turnId: cur.id);
        return;
      }
      if (meeting.status == MeetingStatus.done) {
        final who = _concluder();
        if (who != null) {
          final t = _newTurn(meeting.round, who, TurnKind.conclusion);
          meeting.status = MeetingStatus.running;
          _commit('interjected', turns: [t], turnId: t.id);
          return;
        }
      }
      _commit('interjected');
    });
  }

  /// 끝난 회의에 후속 질문: 라운드를 하나 늘려 모든 팀원이 다시 한 번씩 발언하고 PM이 결론을 다시 낸다.
  /// 진행 중인 회의라면 일반 지시처럼 다음 발언 전에 반영한다.
  void followUp(String text) {
    final x = text.trim();
    if (x.isEmpty || meeting.cancelled) return;
    if (meeting.status == MeetingStatus.held || meeting.hold) {
      // 일시 중지 중의 입력은 지시로 접수만 하고, 재개하면 반영된다
      interject(x);
      return;
    }
    if (meeting.status != MeetingStatus.done) {
      interject(x);
      return;
    }
    _atomic(() {
      meeting.followUps++;
      meeting.closed = false;
      final t = _newTurn(meeting.totalRounds, meeting.order.first, TurnKind.speech);
      _add(EntryKind.interjection, '후속 질문: $x'); // 새 라운드의 첫 기록
      meeting.status = MeetingStatus.running;
      _commit('follow_up', turns: [t], turnId: t.id);
    });
  }

  /// 사용자가 '회의 종료'를 누름: 결론 뒤 Claude의 대기를 끝낸다 (끝난 회의에서만 의미가 있음)
  /// 앱이 Claude 데스크톱을 열었다 (한 번만 기록)
  bool markClaudeOpened() {
    if (meeting.claudeOpenedAt != null) return false;
    _atomic(() {
      meeting.claudeOpenedAt = now();
      _commit('claude_opened');
    });
    return true;
  }

  /// Claude 참여 뒤 김팀장 앱 화면으로 돌아오기를 시도한 결과 (front · flashed · noWindow · unsupported)
  void markAppReturn(String result) {
    _atomic(() => _commit('app_return', detail: result));
  }

  /// Claude 커넥터가 이 회의에 처음 참여했다
  void markHostJoined() {
    if (meeting.hostJoinedAt != null) return;
    _atomic(() {
      meeting.hostJoinedAt = now();
      _commit('host_joined');
    });
  }

  void close() {
    if (meeting.closed) return;
    _atomic(() {
      meeting.closed = true;
      _commit('closed');
    });
  }

  /// 한도로 멈춘 팀원을 사용자가 다시 참여시킨다 (초기화 시각 미확인일 때)
  void resumeMember(String memberId) {
    final m = members[memberId];
    if (m == null) return;
    _atomic(() {
      m.paused = false;
      m.resetAt = null;
      if (meeting.status == MeetingStatus.paused) meeting.status = MeetingStatus.running;
      _commit('member_resumed');
    });
  }

  /// '확인 필요' 상태에서 이어 가기. 결과를 알 수 없는 차례는 건너뛰고, 실패한 결론은 다시 맡긴다.
  void resume() {
    if (meeting.cancelled) return;
    if (meeting.status == MeetingStatus.held || (meeting.hold && meeting.status != MeetingStatus.needsAttention)) {
      _atomic(() {
        meeting.hold = false;
        if (meeting.status == MeetingStatus.held) meeting.status = MeetingStatus.running;
        _add(EntryKind.notice, '회의를 재개했어요.');
        _commit('resumed');
      });
      return;
    }
    if (meeting.status != MeetingStatus.needsAttention) return;
    _atomic(() {
      meeting.hold = false;
      _resume();
    });
  }

  TurnTask? _task;
  bool _stopNow = false;

  /// 일시 중지: 지금 진행 중인 발언은 끝까지 받고, 다음 차례를 보내지 않는다
  void pause() {
    if (meeting.cancelled || meeting.hold || const {MeetingStatus.done, MeetingStatus.draft, MeetingStatus.held}.contains(meeting.status)) return;
    _atomic(() {
      meeting.hold = true;
      final cur = currentTurn;
      final busy = cur != null && (cur.status == TurnStatus.running || cur.status == TurnStatus.waitingHost);
      if (!busy && meeting.status == MeetingStatus.running) {
        meeting.status = MeetingStatus.held;
        _add(EntryKind.notice, '회의를 일시 중지했어요. 재개하면 다음 차례부터 이어 가요.');
        _commit('held');
      } else {
        _add(EntryKind.notice, '일시 중지를 요청했어요. 현재 발언이 끝나면 멈춰요.');
        _commit('hold_requested');
      }
    });
  }

  /// 즉시 중단: 진행 중인 요청을 끊는다. 결과가 불명확하면 '확인 필요'로 남기고 다시 보내지 않는다.
  void stopNow() {
    if (meeting.cancelled || const {MeetingStatus.done, MeetingStatus.draft}.contains(meeting.status)) return;
    final cur = currentTurn;
    if (cur != null && cur.status == TurnStatus.running) {
      _atomic(() {
        meeting.hold = true;
        _add(EntryKind.notice, '즉시 중단을 요청했어요. 이미 보낸 요청은 사용량이 쓰였을 수 있고, 결과를 알 수 없으면 다시 보내지 않아요.');
        _commit('stop_requested');
      });
      _stopNow = true;
      _task?.cancel();
      return;
    }
    if (cur != null && cur.status == TurnStatus.waitingHost) {
      // Claude 데스크톱은 엔진이 멈출 수 없다: 이 차례를 닫고, 늦게 온 제출은 저장하지 않는다
      _atomic(() {
        meeting.hold = true;
        cur
          ..status = TurnStatus.review
          ..result = 'stopped';
        meeting.status = MeetingStatus.needsAttention;
        _add(EntryKind.notice, '즉시 중단했어요. Claude가 이 차례 발언을 늦게 보내도 저장하지 않아요.', memberId: cur.memberId);
        _commit('stopped', turns: [cur], turnId: cur.id);
      });
      return;
    }
    pause();
  }

  /// 회의 취소: 회의록은 남기고 진행을 끝낸다. 이후 도착하는 응답·제출은 저장하지 않는다.
  void cancel() {
    if (meeting.cancelled) return;
    _task?.cancel();
    _atomic(() {
      final changed = <Turn>[];
      for (final t in meeting.turns) {
        if (const {TurnStatus.ready, TurnStatus.running, TurnStatus.waitingHost, TurnStatus.review}.contains(t.status)) {
          t
            ..status = TurnStatus.failed
            ..result = 'cancelled';
          changed.add(t);
        }
      }
      meeting
        ..cancelled = true
        ..closed = true
        ..hold = false
        ..status = MeetingStatus.done;
      meeting.pendingInterjections.clear();
      _add(EntryKind.notice, '회의를 취소했어요. 회의록은 남기고, 이후 도착하는 응답은 저장하지 않아요.');
      _commit('cancelled', turns: changed, turnId: changed.isEmpty ? null : changed.first.id);
    });
  }

  void _resume() {
    final changed = <Turn>[];
    for (final t in meeting.turns.where((t) => t.status == TurnStatus.review)) {
      t.status = TurnStatus.failed;
      t.result = '결과 확인 불가 (사용자가 건너뜀)';
      changed.add(t);
    }
    final last = currentTurn!;
    if (last.kind == TurnKind.conclusion && last.status == TurnStatus.failed) {
      final who = _concluder();
      if (who != null) changed.add(_newTurn(last.round, who, TurnKind.conclusion));
    }
    meeting.status = MeetingStatus.running;
    _commit('resumed', turns: changed);
  }

  void _recover() {
    // 이전 버전이 연결 없는 팀원의 차례를 호스트 대기로 저장한 경우: 보낸 적 없는 차례로 되돌리고 재연결을 요청한다
    final misrouted = meeting.turns
        .where((t) => t.status == TurnStatus.waitingHost && members[t.memberId]?.mode != MemberMode.host)
        .toList();
    for (final t in misrouted) {
      final m = members[t.memberId];
      if (m != null) _atomic(() => _needsReconnect(t, m, '이전 버전에서 다른 팀원 대기로 잘못 저장된 차례를 되돌렸어요'));
    }
    final running = meeting.turns.where((t) => t.status == TurnStatus.running).toList();
    if (running.isEmpty) return;
    _atomic(() => _markReview(running));
  }

  void _markReview(List<Turn> running) {
    for (final t in running) {
      t.status = TurnStatus.review;
      _add(EntryKind.notice, '${members[t.memberId]?.name ?? t.memberId}에게 보낸 요청의 결과를 알 수 없어요. 자동으로 다시 보내지 않아요.',
          memberId: t.memberId);
    }
    meeting.status = MeetingStatus.needsAttention;
    _commit('needs_review', turns: running, turnId: running.first.id);
  }

  /// 기다림·멈춤·확인 필요·완료가 될 때까지 계속 진행한다.
  Future<void> runUntilBlocked() async {
    while (await step()) {}
  }
}
