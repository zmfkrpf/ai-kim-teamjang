import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'model.dart';
import 'providers.dart';
import 'store.dart';
import 'turn_engine.dart';

/// 팀원 종류 → 어댑터. 실제 실행에서는 Gemini 어댑터, 시험에서는 가짜.
typedef AdapterFactory = Adapter? Function(String kind, String memberId);

/// 김팀장 엔진의 로컬 HTTP 창구.
/// - 127.0.0.1에서만 열고, 실행마다 새 토큰을 만든다 (Authorization: Bearer).
/// - Origin 헤더가 붙은 요청(브라우저)은 거부한다.
/// - 토큰은 URL·로그·회의록에 쓰지 않는다.
class EngineServer {
  final Store store;
  final AdapterFactory adapterFor;

  /// 팀원 종류별로 지금 쓸 수 없는 이유 (화면 안내용, 없으면 null)
  final String? Function(String kind)? whyNotReady;

  /// 선택 화면용 모델 목록 (구독 포함이 확인된 것만). 예: {"gpt": {"models": [...]}, "agy": {"models": null, "why": "..."}}
  final Future<Map<String, dynamic>> Function()? models;

  /// 엔진 빌드 번호 (화면이 예전 엔진에 붙었는지 알려 주는 용도)
  final String? build;

  /// Claude Code 자동 참여 관리 (status · enable · disable · selftest). 없으면 기능 없음.
  final Future<Object?> Function(String action, Map<String, dynamic> body)? claudeCli;
  final DateTime Function() now;
  final void Function(String line)? log;

  /// 클라이언트가 모두 떠난 뒤 이 시간이 지나고 실행 중인 요청이 없으면 꺼진다
  final Duration idleGrace;
  final Duration adapterTimeout;
  final Future<void> Function()? onIdleExit;

  late final String token;
  HttpServer? _server;
  final Map<String, TurnEngine> _engines = {};
  final Map<String, Map<String, String>> _kinds = {}; // meetingId → memberId → kind
  final Map<String, bool> _running = {};
  final Map<String, bool> _again = {};
  final _events = StreamController<EngineEvent>.broadcast();
  final Map<String, DateTime> _clients = {};
  late DateTime _started;

  /// 마지막으로 화면·커넥터와 주고받은 시각 (접속 종료 포함)
  DateTime? _lastContact;
  Timer? _idleTimer;

  EngineServer({
    required this.store,
    required this.adapterFor,
    DateTime Function()? now,
    this.log,
    this.idleGrace = const Duration(seconds: 45),
    this.adapterTimeout = const Duration(seconds: 150),
    this.onIdleExit,
    this.whyNotReady,
    this.models,
    this.build,
    this.claudeCli,
  }) : now = now ?? DateTime.now {
    final r = Random.secure();
    token = List.generate(32, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  int get port => _server!.port;

  Future<void> start({int port = 0}) async {
    _started = now();
    _lastContact = null;
    _events.stream.listen(_logEvent);
    _restoreAll();
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _server!.listen(_handle);
    if (onIdleExit != null) _idleTimer = Timer.periodic(const Duration(seconds: 5), (_) => _checkIdle());
  }

  Future<void> close() async {
    _idleTimer?.cancel();
    await _server?.close(force: true);
    await _events.close();
  }

  // ───────────── 회의 관리 ─────────────

  /// 진단용: 차례 실패·한도·재연결·확인 필요·완료를 engine.log에 남긴다 (회의 내용·토큰은 쓰지 않음)
  void _logEvent(EngineEvent ev) {
    const watched = {'turn_failed', 'limit_hit', 'needs_reconnect', 'needs_review', 'meeting_done', 'conclusion_superseded', 'meeting_paused'};
    if (!watched.contains(ev.kind)) return;
    final m = _engines[ev.meetingId]?.meeting;
    final t = m?.turns.where((x) => x.id == ev.turnId).firstOrNull;
    final note = m?.entries.lastWhere((e) => e.kind == EntryKind.notice, orElse: () => Entry(kind: EntryKind.notice, text: '', round: 0, at: DateTime.now()));
    final who = t == null ? '' : ' ${t.memberId} ${t.round}라운드';
    final detail = ev.kind == 'meeting_done' ? '' : ' · ${note?.text ?? ''}';
    log?.call('회의 ${ev.meetingId}$who: ${ev.kind}$detail');
  }

  void _restoreAll() {
    for (final id in store.meetingIds()) {
      final m = store.load(id);
      if (m == null || m.status == MeetingStatus.done) continue;
      final kinds = {for (final mem in m.members.values) mem.id: mem.mode == MemberMode.host ? 'host' : (mem.id.split(':').first)};
      _kinds[id] = kinds;
      _engines[id] = TurnEngine.restore(
        store: store,
        meetingId: id,
        adapters: _adapters(kinds),
        now: now,
        adapterTimeout: adapterTimeout,
        onEvent: _events.add,
      );
      _kick(id);
    }
  }

  /// 호스트만 HostSeat를 받는다. 다른 팀원은 연결이 없을 때 HostSeat로 바꾸지 않고(발언자 오기록 방지)
  /// 매번 연결을 다시 확인하는 LazyAdapter로 감싼다.
  Map<String, Adapter> _adapters(Map<String, String> kinds) => {
        for (final e in kinds.entries)
          e.key: e.value == 'host' ? const HostSeat() : LazyAdapter(() => adapterFor(e.value, e.key), _notReady(e.value)),
      };

  static String _notReady(String kind) => switch (kind) {
        'gemini' => 'Gemini 무료 키가 없거나 무료 등급 확인이 안 됐어요 (명령창에서 kimteam.exe set-gemini-key)',
        'gpt' => 'ChatGPT 연결·구독 사용 동의·앱 한도 확인 중 빠진 것이 있어요 (명령창에서 kimteam.exe connect-gpt)',
        'agy' => 'Antigravity(agy) 설치·로그인·크레딧 끔 확인 중 빠진 것이 있어요 (명령창에서 kimteam.exe connect-agy)',
        _ => '$kind 연결이 준비되지 않았어요',
      };

  /// 회의를 멈출 때까지 진행시킨다. 이미 진행 중이면 끝난 뒤 한 번 더 돈다.
  void _kick(String id) {
    if (_running[id] == true) {
      _again[id] = true;
      return;
    }
    _running[id] = true;
    () async {
      try {
        do {
          _again[id] = false;
          await _engines[id]!.runUntilBlocked();
        } while (_again[id] == true);
      } catch (e) {
        log?.call('meeting $id 진행 오류: $e');
      } finally {
        _running[id] = false;
      }
    }();
  }

  bool get _busy => _engines.values.any((e) => e.currentTurn?.status == TurnStatus.running);

  /// 유휴 종료 판정 (시험용으로 공개). 마지막 접촉(접속 종료 포함)부터 유예 시간을 센다.
  bool shouldExitIdle() {
    final t = now();
    final since = _lastContact ?? _started;
    if (t.difference(since) < idleGrace) return false;
    final alive = _clients.values.any((seen) => t.difference(seen) < idleGrace);
    return !alive && !_busy;
  }

  void _checkIdle() {
    final t = now();
    _clients.removeWhere((id, seen) {
      final stale = t.difference(seen) >= idleGrace;
      if (stale) log?.call('화면 응답 없음 (연결 끊김으로 봐요): $id');
      return stale;
    });
    if (shouldExitIdle()) {
      log?.call('연결된 화면이 없어 엔진을 종료해요');
      _idleTimer?.cancel();
      onIdleExit?.call();
    }
  }

  Map<String, dynamic> view(String id) {
    final e = _engines[id];
    final m = e?.meeting ?? store.load(id);
    if (m == null) throw _NotFound();
    final t = m.currentTurn;
    String? next;
    if (t != null && m.status != MeetingStatus.done && t.kind == TurnKind.speech) {
      final order = m.orderFor(t.round);
      final i = order.indexOf(t.memberId);
      if (i + 1 < order.length) {
        next = m.members[order[i + 1]]?.name;
      } else if (t.round < m.totalRounds) {
        next = m.members[m.orderFor(t.round + 1).first]?.name;
      } else {
        next = '${m.members[m.order.first]?.name} (결론)';
      }
    }
    return {
      'id': m.id,
      'agenda': m.agenda,
      'status': m.status.name,
      'round': m.round,
      'rounds': m.totalRounds,
      'followUps': m.followUps,
      'closed': m.closed,
      'hold': m.hold,
      'cancelled': m.cancelled,
      'lastSeq': store.lastSeq,
      'now': now().toIso8601String(),
      'claudeOpenedAt': m.claudeOpenedAt?.toIso8601String(),
      'hostJoinedAt': m.hostJoinedAt?.toIso8601String(),
      'style': m.style,
      'blindFirstRound': m.blindFirstRound,
      // 독립 1라운드 진행 중: Claude 커넥터는 다른 팀원의 1라운드 발언을 회의록에서 빼고 보여 준다
      'blindActive': m.isBlind(1) && t != null && t.round == 1 && t.kind == TurnKind.speech && m.status != MeetingStatus.done,
      'returnToApp': m.returnToApp,
      'appPid': _appPid,
      'hostActive': (_hostActive[id] ?? 0) > 0,
      'hostSeenSecondsAgo': _hostSeen[id] == null ? null : now().difference(_hostSeen[id]!).inSeconds,
      'members': [for (final x in m.members.values) {...x.toJson(), 'kind': _kinds[id]?[x.id]}],
      'entries': [
        for (final x in m.entries) {...x.toJson(), 'memberName': m.members[x.memberId]?.name}
      ],
      'pendingInterjections': m.pendingInterjections,
      'next': next,
      'current': t == null
          ? null
          : {
              'turnId': t.id,
              'memberId': t.memberId,
              'kind': t.kind.name,
              'status': t.status.name,
              if (t.startedAt != null) 'startedAt': t.startedAt!.toIso8601String(),
              if (t.startedAt != null && t.status == TurnStatus.running) 'deadlineAt': t.startedAt!.add(adapterTimeout).toIso8601String(),
              if (t.status == TurnStatus.waitingHost) 'attemptId': t.attemptId,
              if (t.status == TurnStatus.waitingHost) 'instructions': t.prompt,
            },
    };
  }

  final Map<String, String> _byRequest = {};
  int? _appPid;
  final Map<String, DateTime> _hostSeen = {};
  final Map<String, int> _hostActive = {};

  Map<String, dynamic> createMeeting(Map<String, dynamic> body) {
    final requestId = body['requestId'] is String && (body['requestId'] as String).isNotEmpty ? body['requestId'] as String : null;
    if (requestId != null) {
      final known = _byRequest[requestId];
      if (known != null && store.load(known) != null) return view(known);
    }
    final agenda = '${body['agenda'] ?? ''}'.trim();
    // 준비 회의: 참여 AI·PM·라운드만 정하고, 첫 안건은 회의방에서 입력한다 (그 전엔 모델 호출 0건)
    final draft = body['draft'] == true;
    if (agenda.isEmpty && !draft) throw _BadRequest('안건(agenda)이 비어 있어요');
    final rounds = (body['rounds'] as num?)?.toInt().clamp(1, 5) ?? 2;
    final list = (body['members'] as List?) ?? const [];
    if (list.isEmpty) throw _BadRequest('팀원(members)이 없어요');
    final members = <Member>[];
    final kinds = <String, String>{};
    for (final x in list) {
      final kind = '${x['kind']}';
      final id = '$kind:${members.length + 1}';
      final model = x['model'] is String && (x['model'] as String).isNotEmpty ? x['model'] as String : null;
      if (model != null && !canPickModel(kind)) throw _BadRequest('$kind 팀원은 모델을 고를 수 없어요');
      members.add(Member(id: id, name: '${x['name'] ?? kind}', mode: kind == 'host' ? MemberMode.host : MemberMode.auto, model: model));
      kinds[id] = kind;
      if (kind != 'host' && adapterFor(kind, id) == null) throw _BadRequest('$kind 팀원을 쓸 준비가 안 됐어요. ${_notReady(kind)}');
    }
    final id = 'm${now().millisecondsSinceEpoch.toRadixString(36)}${Random().nextInt(1296).toRadixString(36)}';
    final style = switch (body['style']) { 'quick' => 'quick', 'deep' => 'deep', _ => 'normal' };
    final meeting = Meeting(id: id, agenda: agenda, order: [for (final m in members) m.id], rounds: rounds)
      ..requestId = requestId
      ..style = style
      // 독립 1라운드: 김팀장 앱은 새 회의마다 켜서 보낸다 (API 기본값은 예전 동작 유지)
      ..blindFirstRound = body['independentFirstRound'] == true
      ..returnToApp = body['returnToApp'] == true && members.any((m) => m.mode == MemberMode.host);
    if (meeting.blindFirstRound) {
      // 1라운드는 서로 보지 않으니 자동 AI를 먼저 돌리고, 사람 손이 필요한 Claude는 마지막에 둔다
      final r1 = [for (final m in members) if (m.mode != MemberMode.host) m.id, for (final m in members) if (m.mode == MemberMode.host) m.id];
      if (r1.join(',') != meeting.order.join(',')) meeting.round1Order = r1;
    }
    if (requestId != null) _byRequest[requestId] = id;
    final e = TurnEngine(
      meeting: meeting,
      members: members,
      adapters: _adapters(kinds),
      now: now,
      store: store,
      adapterTimeout: adapterTimeout,
      onEvent: _events.add,
    );
    _engines[id] = e;
    _kinds[id] = kinds;
    if (draft && agenda.isEmpty) {
      e.saveDraft();
    } else {
      e.start();
    }
    for (final n in (body['notices'] as List? ?? const [])) {
      e.addNotice('$n');
    }
    if (!draft || agenda.isNotEmpty) _kick(id);
    return view(id);
  }

  /// 메모리에 없는 회의(예: 재시작 뒤의 완료 회의)도 저장소에서 다시 연다
  TurnEngine _engine(String id) {
    final e = _engines[id];
    if (e != null) return e;
    final m = store.load(id);
    if (m == null) throw _NotFound();
    final kinds = {for (final mem in m.members.values) mem.id: mem.mode == MemberMode.host ? 'host' : mem.id.split(':').first};
    _kinds[id] = kinds;
    return _engines[id] = TurnEngine.restore(
      store: store,
      meetingId: id,
      adapters: _adapters(kinds),
      now: now,
      adapterTimeout: adapterTimeout,
      onEvent: _events.add,
    );
  }

  /// 회의가 사람(호스트)·사용자 쪽으로 넘어오거나 끝날 때까지 기다린다 (최대 [timeout]).
  /// since 뒤에 이 회의의 이벤트가 있으면 바로, 없으면 다음 이벤트나 timeout까지 기다린다
  Future<Map<String, dynamic>> waitChange(String id, int since, Duration timeout) async {
    _engine(id);
    if (store.eventsAfter(since, meetingId: id).isEmpty) {
      final got = Completer<void>();
      final sub = _events.stream.where((x) => x.meetingId == id).listen((_) {
        if (!got.isCompleted) got.complete();
      });
      try {
        await got.future.timeout(timeout);
      } on TimeoutException {
        // 변화 없음
      } finally {
        await sub.cancel();
      }
    }
    return view(id);
  }

  /// 결론 뒤 Claude 대기용: 끝난 회의면 후속 질문·종료 같은 변화가 올 때까지 기다린 뒤, 진행 중이면 다시 멈출 때까지 기다린다
  Future<Map<String, dynamic>> waitIdle(String id, Duration timeout) async {
    final e = _engine(id);
    final until = DateTime.now().add(timeout);
    // 결론 뒤 대기(후속 질문·회의 종료) 또는 일시 중지 중 재개·취소 대기
    final wasHeld = e.meeting.status == MeetingStatus.held;
    if ((e.meeting.status == MeetingStatus.done && !e.meeting.closed) || wasHeld) {
      final got = Completer<void>();
      final sub = _events.stream.where((x) => x.meetingId == id).listen((_) {
        final moved = wasHeld ? e.meeting.status != MeetingStatus.held : (e.meeting.status != MeetingStatus.done || e.meeting.closed);
        if (moved && !got.isCompleted) got.complete();
      });
      try {
        await got.future.timeout(timeout);
      } on TimeoutException {
        return view(id);
      } finally {
        await sub.cancel();
      }
    }
    final left = until.difference(DateTime.now());
    return waitBlocked(id, left.isNegative ? Duration.zero : left);
  }

  Future<Map<String, dynamic>> waitBlocked(String id, Duration timeout) async {
    final e = _engine(id);
    bool blocked() => e.meeting.status != MeetingStatus.running && e.meeting.status != MeetingStatus.draft;
    if (!blocked()) {
      final done = Completer<void>();
      final sub = _events.stream.where((x) => x.meetingId == id).listen((_) {
        if (blocked() && !done.isCompleted) done.complete();
      });
      try {
        await done.future.timeout(timeout);
      } on TimeoutException {
        // 아직 진행 중
      } finally {
        await sub.cancel();
      }
    }
    return view(id);
  }

  // ───────────── HTTP ─────────────

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    String? hostMeeting;
    try {
      if (req.headers.value('origin') != null) throw _Forbidden('브라우저 접속은 허용하지 않아요');
      if (req.headers.value(HttpHeaders.authorizationHeader) != 'Bearer $token') throw _Forbidden('인증 실패');
      final client = req.headers.value('x-kimteam-client');
      if (client != null) {
        if (!_clients.containsKey(client)) log?.call('화면 연결: $client');
        _clients[client] = now();
        _lastContact = now();
      }

      final seg = req.uri.pathSegments;
      // Claude 커넥터(mcp-*)가 이 회의를 다루는 중인지 기록한다 (화면의 'Claude 참여 완료'·'다시 열기' 판단용)
      if (client != null && client.startsWith('mcp-') && seg.length >= 2 && seg.first == 'meetings') {
        hostMeeting = seg[1];
        _hostSeen[hostMeeting] = now();
        _hostActive[hostMeeting] = (_hostActive[hostMeeting] ?? 0) + 1;
        try {
          _engine(hostMeeting).markHostJoined();
        } catch (_) {}
      }
      final body = req.method == 'POST' ? await _body(req) : const <String, dynamic>{};
      Object? out;
      switch ((req.method, seg)) {
        case ('GET', ['health']):
          out = {'ok': true, 'pid': pid};
        case ('GET', ['readiness']):
          // 어떤 AI 팀원을 지금 회의에 넣을 수 있는지 (모델 호출 없이 연결 정보만 확인)
          out = {
            for (final k in autoKinds) k: adapterFor(k, '$k:probe') != null,
            'why': {for (final k in autoKinds) k: whyNotReady?.call(k)},
            'engineBuild': build,
          };
        case ('POST', ['hello']):
          // 김팀장 앱 화면의 프로세스 번호 (Claude 참여 뒤 앱 화면으로 돌아올 때 Claude 커넥터가 씀)
          if (client == 'kim-app' && body['pid'] is int) _appPid = body['pid'] as int;
          out = {'ok': true};
        case ('POST', ['bye']):
          if (client != null && _clients.remove(client) != null) log?.call('화면 연결 종료: $client');
          _lastContact = now();
          out = {'ok': true};
        case ('GET', ['meetings']):
          out = [
            for (final id in store.meetingIds().reversed)
              if (store.load(id) case final m?) {'id': m.id, 'agenda': m.agenda, 'status': m.status.name}
          ];
        case ('POST', ['meetings']):
          out = createMeeting(body);
        case ('GET', ['meetings', final id, 'activity']):
          // 활동 기록: 언제 누가 무엇을 했는지 (회의록과 별도, 화면은 build-39)
          final m = _engine(id).meeting;
          final byTurn = {for (final t in m.turns) t.id: t};
          out = [
            for (final a in store.activity(id))
              {
                ...a,
                if (byTurn[a['turnId']] case final t?) 'memberName': m.members[t.memberId]?.name,
                if (byTurn[a['turnId']] case final t?) 'round': t.round,
              }
          ];
        case ('GET', ['meetings', final id]):
          out = view(id);
        case ('GET', ['meetings', final id, 'wait']):
          final sec = int.tryParse(req.uri.queryParameters['timeout'] ?? '') ?? 50;
          final idle = req.uri.queryParameters['idle'] == '1';
          out = idle ? await waitIdle(id, Duration(seconds: sec.clamp(0, 55))) : await waitBlocked(id, Duration(seconds: sec.clamp(0, 55)));
        case ('POST', ['meetings', final id, 'submit']):
          final e = _engine(id);
          final outcome = e.submitHostTurn(
            meetingId: id,
            turnId: (body['turnId'] as num).toInt(),
            attemptId: '${body['attemptId']}',
            text: '${body['text'] ?? ''}',
          );
          _kick(id);
          out = {'outcome': outcome.name, 'meeting': view(id)};
        case ('POST', ['meetings', final id, 'interject']):
          _engine(id).interject('${body['text'] ?? ''}');
          _kick(id);
          out = view(id);
        case ('POST', ['meetings', final id, 'followup']):
          _engine(id).followUp('${body['text'] ?? ''}');
          _kick(id);
          out = view(id);
        case ('GET', ['claude-cli']):
          out = claudeCli == null ? {'available': false} : await claudeCli!('status', body);
        case ('POST', ['claude-cli', final action]) when const {'enable', 'disable', 'selftest', 'login'}.contains(action):
          if (claudeCli == null) throw _BadRequest('이 엔진에는 Claude Code 자동 참여가 없어요');
          out = await claudeCli!(action, body);
        case ('GET', ['models']):
          // 선택 화면용 모델 목록 (모델 호출 없음). 확인할 수 없으면 null → 구독 기본값만
          out = models == null ? <String, dynamic>{} : await models!();
        case ('POST', ['meetings', final id, 'begin']):
          // 준비 회의의 첫 안건. 이미 시작했으면 그대로 돌려준다 (연타·응답 유실 후 재시도)
          final e = _engine(id);
          final started = e.begin('${body['agenda'] ?? ''}');
          if (!started && e.meeting.status == MeetingStatus.draft) throw _BadRequest('안건이 비어 있어요');
          if (started) _kick(id);
          out = {'started': started, 'meeting': view(id)};
        case ('POST', ['meetings', final id, 'pause']):
          _engine(id).pause();
          _kick(id);
          out = view(id);
        case ('POST', ['meetings', final id, 'stop']):
          _engine(id).stopNow();
          _kick(id);
          out = view(id);
        case ('POST', ['meetings', final id, 'cancel']):
          _engine(id).cancel();
          out = view(id);
        case ('POST', ['meetings', final id, 'claude-opened']):
          // 앱이 Claude 데스크톱을 열기 직전에 묻는다: 처음이면 true (열어도 됨), 이미 열었으면 false
          out = {'first': _engine(id).markClaudeOpened(), 'meeting': view(id)};
        case ('POST', ['meetings', final id, 'app-return']):
          // Claude 커넥터가 앱 화면으로 돌아오기를 시도한 결과 (활동 기록용)
          _engine(id).markAppReturn('${body['result'] ?? ''}');
          out = {'ok': true};
        case ('POST', ['meetings', final id, 'close']):
          _engine(id).close();
          out = view(id);
        case ('GET', ['meetings', final id, 'changes']):
          // 앱 화면용: since(전역 이벤트 번호) 뒤에 이 회의에 변화가 생기면 바로, 아니면 timeout까지 기다렸다 현재 상태를 준다
          final since = int.tryParse(req.uri.queryParameters['since'] ?? '') ?? 0;
          final sec = int.tryParse(req.uri.queryParameters['timeout'] ?? '') ?? 25;
          out = await waitChange(id, since, Duration(seconds: sec.clamp(0, 55)));
        case ('POST', ['meetings', final id, 'resume']):
          _engine(id).resume();
          _kick(id);
          out = view(id);
        case ('POST', ['meetings', final id, 'members', final mid, 'resume']):
          _engine(id).resumeMember(mid);
          _kick(id);
          out = view(id);
        case ('GET', ['events']):
          final after = int.tryParse(req.uri.queryParameters['after'] ?? '0') ?? 0;
          out = [for (final x in store.eventsAfter(after, meetingId: req.uri.queryParameters['meeting'])) x.toJson()];
        default:
          throw _NotFound();
      }
      _json(res, 200, out);
    } on _Forbidden catch (e) {
      _json(res, 403, {'error': e.message});
    } on _NotFound {
      _json(res, 404, {'error': '없는 주소나 회의예요'});
    } on _BadRequest catch (e) {
      _json(res, 400, {'error': e.message});
    } catch (e) {
      log?.call('요청 처리 오류 ${req.method} ${req.uri.path}: $e');
      _json(res, 500, {'error': '$e'});
    } finally {
      if (hostMeeting != null) {
        _hostSeen[hostMeeting] = now();
        final n = (_hostActive[hostMeeting] ?? 1) - 1;
        if (n <= 0) {
          _hostActive.remove(hostMeeting);
        } else {
          _hostActive[hostMeeting] = n;
        }
      }
    }
  }

  Future<Map<String, dynamic>> _body(HttpRequest req) async {
    final text = await utf8.decoder.bind(req).join();
    if (text.trim().isEmpty) return {};
    try {
      return Map<String, dynamic>.from(jsonDecode(text));
    } catch (_) {
      throw _BadRequest('JSON 형식이 아니에요');
    }
  }

  void _json(HttpResponse res, int code, Object? body) {
    res.statusCode = code;
    res.headers.contentType = ContentType.json;
    res.add(utf8.encode(jsonEncode(body)));
    res.close();
  }
}

class _Forbidden implements Exception {
  final String message;
  _Forbidden(this.message);
}

class _NotFound implements Exception {}

class _BadRequest implements Exception {
  final String message;
  _BadRequest(this.message);
}
