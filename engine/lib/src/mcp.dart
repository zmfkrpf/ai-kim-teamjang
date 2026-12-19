import 'dart:async';
import 'dart:convert';

import 'agy.dart';
import 'board_html.dart';
import 'client.dart';
import 'foreground.dart';
import 'gemini.dart';
import 'gpt.dart';

/// Claude 데스크톱용 김팀장 커넥터 (MCP 도구).
///
/// 무료·Pro Claude가 회의를 진행하는 방식:
/// 1. start_meeting → Claude 차례 과업을 돌려준다.
/// 2. Claude가 발언을 써서 submit_turn_and_wait → 엔진이 Gemini를 부르고 최대 약 50초 기다렸다가
///    다음 Claude 차례 과업(Gemini 발언 포함)을 돌려준다.
/// 3. 50초 안에 안 끝나면 "wait_next를 바로 호출하라"를 돌려준다. wait_next는 같은 작업의 결과만 조회한다.
/// 4. 결론까지 반복. 사용자는 처음 한 번만 지시한다.
class McpConnector {
  final Future<EngineClient> Function() engine;
  final Duration waitStep;
  final int maxPolls;

  /// 호스트(Claude 데스크톱)가 대화창 안 보드(MCP Apps)를 지원하는지
  bool uiSupported = false;

  /// 회의별 연속 wait_next 횟수 (진척이 있으면 0으로)
  final Map<String, int> _polls = {};

  /// 결론 뒤 후속 질문을 기다리는 최대 횟수 (회당 waitStep). 첫 시험값 3회 ≈ 2분 30초
  final int idleMax;

  /// 회의별 결론 뒤 대기 횟수
  final Map<String, int> _idle = {};

  /// 마지막으로 본 상태가 '완료'인 회의 (다음 wait_next는 결론 뒤 대기)
  final Set<String> _doneSeen = {};

  /// 일시 중지 중 재개를 기다린 횟수 (회의별)
  final Map<String, int> _held = {};

  /// 김팀장 앱 화면을 앞으로 가져오는 방법 (시험에서 바꿔 끼움)
  final ReturnResult Function(int pid) toFront;

  /// 앱 화면으로 돌아오기를 이미 시도한 회의 (회의당 한 번)
  final Set<String> _returned = {};

  McpConnector({
    required this.engine,
    this.waitStep = const Duration(seconds: 50),
    this.maxPolls = 6,
    this.idleMax = 3,
    this.toFront = bringAppToFront,
  });

  /// Claude가 앱에서 열린 회의에 처음 참여하면 김팀장 앱 화면으로 돌아간다 (회의당 한 번).
  /// 사용자가 Claude에서 보내기·도구 허용을 마친 뒤에야 도구가 불리므로, 허용 창을 가리지 않는다.
  Future<void> _maybeReturnToApp(EngineClient c, String id) async {
    if (!_returned.add(id)) return;
    try {
      final v = Map<String, dynamic>.from(await c.get('/meetings/$id'));
      final pid = v['appPid'];
      final opened = DateTime.tryParse('${v['claudeOpenedAt']}');
      final now = DateTime.tryParse('${v['now']}') ?? DateTime.now();
      // 앱이 이 회의로 Claude를 연 지 15분 안일 때만 (직접 Claude에서 시작한 회의는 건드리지 않음)
      if (v['returnToApp'] != true || pid is! int || opened == null || now.difference(opened) > const Duration(minutes: 15)) return;
      final r = toFront(pid);
      await c.post('/meetings/$id/app-return', {'result': r.name});
    } catch (_) {
      // 화면 전환은 편의 기능: 실패해도 회의는 그대로 진행
    }
  }

  /// 독립 1라운드 진행 중에는 다른 팀원의 1라운드 발언을 빼고 보여 준다 (Claude도 남의 1라운드 의견을 보지 않게)
  static Map<String, dynamic> _blindView(Map<String, dynamic> v) {
    if (v['blindActive'] != true) return v;
    return {
      ...v,
      'entries': [
        for (final e in (v['entries'] as List))
          if (!(e['kind'] == 'speech' && e['round'] == 1 && !'${e['memberId']}'.startsWith('host'))) e
      ],
    };
  }

  static const instructions = '김팀장 커넥터는 Claude가 Gemini 등 다른 AI와 자동으로 회의하게 해 줍니다. '
      '사용자가 회의를 요청하면 start_meeting을 호출하세요. 도구 결과의 [다음 행동]을 사용자에게 묻지 말고 그대로 이어서 수행하세요. '
      '당신 차례면 발언을 작성해 submit_turn_and_wait를, 진행 중이면 wait_next를 바로 호출합니다. '
      '회의 도중 사용자가 새 지시를 주면 add_instruction으로 전달하세요. '
      '사용자 메시지에 "김팀장 회의 ID <id>"가 들어 있으면(예: "김팀장 회의 ID <id> 에 참여해 주세요 — …") 김팀장 앱에서 만든 회의에 참여하라는 뜻이니, '
      '지시로 넣지 말고 wait_next(meeting_id=<id>)를 바로 호출하세요.';

  static final _join = RegExp(r'김팀장\s*회의\s*ID\s*[A-Za-z0-9]+');
  static final _cont = RegExp(r'^(회의\s*)?(계속|이어서)\s*(진행|참여)?\s*(해|하자|해줘|해 줘|해주세요|해 주세요)?\s*[.!~]*$');

  /// 회의 내용이 아니라 '참여·계속' 요청인지 (지시로 넣으면 안 되는 말)
  static bool isJoinPhrase(String t) => _join.hasMatch(t) || _cont.hasMatch(t.trim());

  List<Map<String, dynamic>> get tools => [
        {
          'name': 'start_meeting',
          'description': 'Claude(당신)와 연결된 AI 팀원(GPT·Gemini 중 준비된 쪽)이 참여하는 김팀장 회의를 시작합니다. '
              '당신이 PM이며 첫 발언과 최종 결론을 맡습니다. 다른 AI의 발언을 대신 쓰지 마세요.',
          'inputSchema': {
            'type': 'object',
            'properties': {
              'agenda': {'type': 'string', 'description': '회의 안건 (사용자가 말한 그대로)'},
              'rounds': {'type': 'integer', 'description': '토론 라운드 수 1~5, 기본 2', 'minimum': 1, 'maximum': 5},
            },
            'required': ['agenda'],
          },
        },
        {
          'name': 'submit_turn_and_wait',
          'description': '당신 차례의 발언을 제출하고, 다른 AI의 발언이 끝날 때까지 최대 약 50초 기다려 다음 당신 차례를 받습니다. '
              '같은 요청을 다시 보내도 중복 처리되지 않습니다.',
          'inputSchema': {
            'type': 'object',
            'properties': {
              'meeting_id': {'type': 'string'},
              'turn_id': {'type': 'integer'},
              'attempt_id': {'type': 'string'},
              'text': {'type': 'string', 'description': '당신의 발언 또는 결론'},
            },
            'required': ['meeting_id', 'turn_id', 'attempt_id', 'text'],
          },
        },
        {
          'name': 'wait_next',
          'description': '다른 AI가 아직 발언 중일 때 결과를 다시 기다립니다 (새 요청을 보내지 않고 같은 작업의 결과만 조회). 김팀장 앱에서 만든 회의에 참여할 때("김팀장 회의 ID …" 참여 문구)도 이 도구로 시작합니다.',
          'inputSchema': {
            'type': 'object',
            'properties': {
              'meeting_id': {'type': 'string'},
            },
            'required': ['meeting_id'],
          },
        },
        {
          'name': 'add_instruction',
          'description': '회의 도중 사용자의 새 지시를 전달합니다. 다음 발언 전에 모든 팀원에게 반영됩니다.',
          if (uiSupported)
            '_meta': {
              'ui': {
                'visibility': ['model', 'app'],
              },
            },
          'inputSchema': {
            'type': 'object',
            'properties': {
              'meeting_id': {'type': 'string'},
              'text': {'type': 'string'},
            },
            'required': ['meeting_id', 'text'],
          },
        },
        if (uiSupported) ...[
          {
            'name': 'show_board',
            'description': '사용자가 회의 진행(현재 발언자, 회의록)을 대화창 안 보드로 볼 수 있게 띄웁니다. 회의를 시작한 직후 한 번 호출하세요.',
            'inputSchema': {
              'type': 'object',
              'properties': {
                'meeting_id': {'type': 'string'},
              },
              'required': ['meeting_id'],
            },
            '_meta': {
              'ui': {
                'resourceUri': boardUri,
                'visibility': ['model', 'app'],
              },
            },
          },
          {
            'name': 'board_data',
            'description': '보드 화면 갱신용 (보드 전용)',
            'inputSchema': {
              'type': 'object',
              'properties': {
                'meeting_id': {'type': 'string'},
              },
              'required': ['meeting_id'],
            },
            '_meta': {
              'ui': {
                'visibility': ['app'],
              },
            },
          },
        ],
        {
          'name': 'resume_meeting',
          'description': '확인 필요 상태의 회의를 사용자가 원할 때만 재개합니다. 결과를 알 수 없는 요청은 다시 보내지 않고 건너뜁니다.',
          'inputSchema': {
            'type': 'object',
            'properties': {
              'meeting_id': {'type': 'string'},
            },
            'required': ['meeting_id'],
          },
        },
        {
          'name': 'get_meeting',
          'description': '회의 상태와 회의록 전체를 봅니다.',
          'inputSchema': {
            'type': 'object',
            'properties': {
              'meeting_id': {'type': 'string'},
            },
            'required': ['meeting_id'],
          },
        },
      ];

  /// 도구 하나 실행 → MCP tools/call 결과
  Future<Map<String, dynamic>> call(String name, Map<String, dynamic> args) async {
    try {
      final c = await engine();
      final mid = args['meeting_id'];
      if (mid is String && mid.isNotEmpty) await _maybeReturnToApp(c, mid);
      switch (name) {
        case 'start_meeting':
          final ready = Map<String, dynamic>.from(await c.get('/readiness'));
          final gpt = ready['gpt'] == true;
          // Gemini는 사용자가 고른 경로(구독 agy 또는 무료 키)만 쓴다. 준비 안 된 쪽 대신 다른 쪽으로 자동 전환하지 않는다.
          final agy = ready['agy'] == true;
          final gemini = !agy && ready['gemini'] == true;
          final why = ready['why'] is Map ? ready['why'] as Map : const {};
          String? geminiWhy() => agy || gemini ? null : (why['agy'] ?? why['gemini']) as String?;
          if (!gpt && !gemini && !agy) {
            return _text('[멈춤] 회의에 참여할 AI 팀원이 연결되어 있지 않아요. 사용자에게 아래를 알리고 멈추세요. 다른 AI의 발언을 대신 쓰지 마세요.\n'
                '- GPT: ${why['gpt'] ?? '명령창에서 kimteam.exe connect-gpt'}\n- Gemini: ${geminiWhy() ?? '명령창에서 kimteam.exe connect-agy 또는 set-gemini-key'}',
                error: true);
          }
          final v = await c.post('/meetings', {
            'agenda': args['agenda'],
            'rounds': args['rounds'] ?? 2,
            'members': [
              {'kind': 'host', 'name': 'Claude'},
              if (gpt) {'kind': 'gpt', 'name': 'GPT'},
              if (agy) {'kind': 'agy', 'name': 'Gemini'},
              if (gemini) {'kind': 'gemini', 'name': 'Gemini'},
            ],
            'notices': [if (gemini) GeminiAdapter.dataUseNotice, if (gpt) GptAdapter.usageNotice, if (agy) AgyAdapter.usageNotice],
          });
          final id = v['id'] as String;
          final w = await c.get('/meetings/$id/wait?timeout=${waitStep.inSeconds}');
          final board = uiSupported ? '[보드] 사용자가 진행을 볼 수 있게 show_board(meeting_id="$id")를 먼저 한 번 호출한 뒤 아래 행동을 이어가세요.\n' : '';
          final gw = geminiWhy();
          final notice = (gemini ? '[알림] ${GeminiAdapter.dataUseNotice} (사용자에게 한 줄로 전해 주세요)\n' : '') +
              (gw != null ? '[알림] Gemini는 이번 회의에서 빠졌어요: $gw (사용자에게 한 줄로 전해 주세요)\n' : '');
          return _render(w, prefix: '$notice회의 ID: $id\n$board\n');
        case 'submit_turn_and_wait':
          final id = '${args['meeting_id']}';
          final r = await c.post('/meetings/$id/submit', {
            'turnId': args['turn_id'],
            'attemptId': args['attempt_id'],
            'text': args['text'],
          });
          final outcome = r['outcome'];
          if (outcome == 'invalid') {
            return _render(r['meeting'], prefix: '[확인] 빈 발언은 제출할 수 없어요. 같은 차례이니 내용을 작성해 다시 제출하세요.\n\n');
          }
          if (outcome == 'stopped') {
            return _text('[중단] 사용자가 김팀장 앱에서 이 회의를 즉시 중단하거나 취소해서, 제출한 발언은 저장하지 않았어요. 사용자에게 알리고 더 진행하지 말고 멈추세요.');
          }
          if (outcome == 'outOfTurn' || outcome == 'conflict') {
            return _render(r['meeting'], prefix: '[확인] 제출한 차례가 현재 차례와 맞지 않아 반영하지 않았어요 ($outcome). 아래 현재 상태를 따르세요.\n\n');
          }
          _polls[id] = 0;
          final w = await c.get('/meetings/$id/wait?timeout=${waitStep.inSeconds}');
          final pre = outcome == 'needsRewrite' ? '[확인] 이번 차례를 쓰는 동안 사용자의 새 지시가 들어와 반영되지 않았어요. 아래 새 차례의 지시를 반영해 다시 써서 제출하세요.\n\n' : '';
          return _render(w, prefix: pre);
        case 'wait_next':
          final id = '${args['meeting_id']}';
          if (_held.containsKey(id)) {
            // 일시 중지 중: 재개·취소가 오면 바로, 아니면 waitStep 뒤에 돌아온다 (추가 전송 없이 이어 가기)
            _held[id] = _held[id]! + 1;
            final w = await c.get('/meetings/$id/wait?timeout=${waitStep.inSeconds}&idle=1');
            return _render(w);
          }
          if (_doneSeen.contains(id)) {
            // 결론 뒤 대기: 후속 질문이나 '회의 종료'가 오면 바로, 아니면 waitStep 뒤에 돌아온다
            _idle[id] = (_idle[id] ?? 0) + 1;
            final w = await c.get('/meetings/$id/wait?timeout=${waitStep.inSeconds}&idle=1');
            return _render(w);
          }
          final n = (_polls[id] ?? 0) + 1;
          _polls[id] = n;
          final w = await c.get('/meetings/$id/wait?timeout=${waitStep.inSeconds}');
          if (w['status'] == 'running' && n >= maxPolls) {
            return _text('[멈춤] 다른 AI의 응답이 너무 오래 걸리고 있어요. 더 기다리지 말고 사용자에게 상황을 알린 뒤 멈추세요. '
                '엔진이 상한 시간이 지나면 그 차례를 실패로 정리하므로, 사용자가 원하면 나중에 wait_next로 이어갈 수 있어요.');
          }
          return _render(w);
        case 'add_instruction':
          final id = '${args['meeting_id']}';
          final said = '${args['text'] ?? ''}'.trim();
          if (isJoinPhrase(said)) {
            // 앱의 참여 문구나 '계속 진행해'는 회의 내용 지시가 아니라 참여 요청이다: 지시로 넣지 않고 차례를 받는다
            _polls[id] = 0;
            final w = await c.get('/meetings/$id/wait?timeout=${waitStep.inSeconds}');
            return _render(w, prefix: '[확인] 회의 참여 요청이라 지시로 넣지 않았어요. 아래 상태대로 이어서 진행하세요.\n\n');
          }
          // 끝난 회의면 후속 질문으로 새 라운드를 열고, 진행 중이면 지시로 접수한다
          await c.post('/meetings/$id/followup', {'text': said});
          _doneSeen.remove(id);
          _idle.remove(id);
          _polls[id] = 0;
          final v = await c.get('/meetings/$id/wait?timeout=${waitStep.inSeconds}');
          final r = _render(v, prefix: '[확인] 지시를 접수했어요. 다음 발언부터 모두에게 반영돼요.\n\n');
          (r['structuredContent'] as Map<String, dynamic>?)?['board'] = _blindView(Map<String, dynamic>.from(v));
          return r;
        case 'show_board':
        case 'board_data':
          final v = _blindView(Map<String, dynamic>.from(await c.get('/meetings/${args['meeting_id']}')));
          return _text(name == 'show_board' ? '보드를 띄웠어요. 이어서 회의를 진행하세요.\n\n${_transcript(v)}' : _transcript(v),
              structured: {'board': v});
        case 'get_meeting':
          final v = _blindView(Map<String, dynamic>.from(await c.get('/meetings/${args['meeting_id']}')));
          return _text(_transcript(v));
        case 'resume_meeting':
          final id = '${args['meeting_id']}';
          await c.post('/meetings/$id/resume');
          _polls[id] = 0;
          final w = await c.get('/meetings/$id/wait?timeout=${waitStep.inSeconds}');
          return _render(w, prefix: '[확인] 사용자 요청으로 회의를 재개했어요. 결과를 알 수 없던 요청은 다시 보내지 않고 건너뛰었어요.\n\n');
        default:
          return _text('알 수 없는 도구: $name', error: true);
      }
    } on EngineError catch (e) {
      return _text('김팀장 엔진 오류: ${e.message}', error: true);
    } on TimeoutException {
      return _text('[다음 행동] 엔진 응답이 늦어요. wait_next를 호출해 이어서 기다리세요.');
    } catch (e) {
      return _text('김팀장 엔진에 연결하지 못했어요: $e', error: true);
    }
  }

  Map<String, dynamic> _text(String t, {bool error = false, Map<String, dynamic>? structured}) => {
        'content': [
          {'type': 'text', 'text': t}
        ],
        if (structured != null) 'structuredContent': structured,
        if (error) 'isError': true,
      };

  String _transcript(Map<String, dynamic> v) {
    v = _blindView(v);
    final b = StringBuffer('안건: ${v['agenda']}\n상태: ${v['status']} (${v['round']}/${v['rounds']}라운드)\n\n');
    for (final e in (v['entries'] as List)) {
      final who = switch (e['kind']) {
        'interjection' => '팀장님',
        'notice' => '알림',
        'agenda' => '안건',
        'draftConclusion' => '${e['memberName']} (결론 초안)',
        _ => e['memberName'] ?? '',
      };
      b.writeln('- $who: ${e['text']}');
    }
    return b.toString();
  }

  /// 회의 상태 → Claude가 바로 따를 수 있는 다음 행동
  Map<String, dynamic> _render(Map<String, dynamic> v, {String prefix = ''}) {
    final id = v['id'];
    final cur = v['current'] as Map<String, dynamic>?;
    final structured = {
      'meeting_id': id,
      'status': v['status'],
      if (cur != null) 'turn_id': cur['turnId'],
      if (cur?['attemptId'] != null) 'attempt_id': cur!['attemptId'],
    };
    if (v['status'] != 'held') _held.remove(id);
    if (v['status'] != 'done') {
      // 후속 질문으로 회의가 다시 진행되면 결론 뒤 대기 기록을 지운다
      _doneSeen.remove(id);
      _idle.remove(id);
    }
    switch (v['status']) {
      case 'waitingHost':
        _polls[id] = 0;
        final concl = cur!['kind'] == 'conclusion';
        return _text(
          '$prefix[다음 행동] 사용자에게 묻지 말고 지금 바로 ${concl ? '최종 결론' : '당신의 발언'}을 작성해 '
          'submit_turn_and_wait(meeting_id="$id", turn_id=${cur['turnId']}, attempt_id="${cur['attemptId']}")를 호출하세요.\n\n'
          '── 당신의 과업 ──\n${cur['instructions']}',
          structured: structured,
        );
      case 'running':
        return _text('$prefix[다음 행동] 다른 AI가 발언 중이에요. 사용자에게 묻지 말고 즉시 wait_next(meeting_id="$id")를 호출하세요.',
            structured: structured);
      case 'done':
        _polls.remove(id);
        final concl = (v['entries'] as List).lastWhere((e) => e['kind'] == 'conclusion', orElse: () => {'text': ''});
        final used = _idle[id] ?? 0;
        if (v['closed'] == true || used >= idleMax) {
          _doneSeen.remove(id);
          _idle.remove(id);
          final why = v['cancelled'] == true
              ? '사용자가 김팀장 앱에서 회의를 취소했어요.'
              : v['closed'] == true ? '사용자가 김팀장 앱에서 회의를 종료했어요.' : '후속 질문 대기 시간이 끝났어요. 후속 질문은 김팀장 앱에서 올리고 "Claude 다시 부르기"를 누르면 돼요.';
          return _text('$prefix[완료] $why 더 기다리지 말고 멈추세요.${used == 0 ? '\n\n결론:\n${concl['text']}' : ''}', structured: structured);
        }
        final first = !_doneSeen.contains(id);
        _doneSeen.add(id);
        return _text(
            '$prefix[완료·후속 질문 대기] ${first ? '회의가 끝났어요. 사용자에게 결론을 짧게 보고한 뒤, ' : '아직 후속 질문이 없어요. '}'
            '사용자에게 묻지 말고 바로 wait_next(meeting_id="$id")를 호출해 후속 질문을 기다리세요 '
            '(남은 대기 ${idleMax - used}회, 회당 약 ${waitStep.inSeconds}초). 사용자가 앱에서 "회의 종료"를 누르면 대기가 끝나요.'
            '${first ? '\n\n결론:\n${concl['text']}' : ''}',
            structured: structured);
      case 'held':
        _polls.remove(id);
        final used = _held[id] ?? 0;
        if (used >= idleMax) {
          _held.remove(id);
          return _text('$prefix[일시 중지] 사용자가 김팀장 앱에서 회의를 일시 중지한 채 대기 시간이 끝났어요. 사용자에게 알리고 멈추세요. 재개하면 김팀장 앱에서 다시 불러요.',
              structured: structured);
        }
        _held[id] = used;
        return _text(
            '$prefix[일시 중지·재개 대기] 사용자가 김팀장 앱에서 회의를 일시 중지했어요. 사용자에게 한 줄로 알린 뒤, 묻지 말고 바로 wait_next(meeting_id="$id")를 호출해 재개를 기다리세요 '
            '(남은 대기 ${idleMax - used}회, 회당 약 ${waitStep.inSeconds}초). 재개되면 바로 이어서 진행해요.',
            structured: structured);
      case 'draft':
        return _text('$prefix[준비 중] 아직 첫 안건이 없어요. 사용자가 김팀장 앱 회의방에서 안건을 보내면 시작돼요. wait_next(meeting_id="$id")로 기다리세요.',
            structured: structured);
      case 'paused':
        return _text('$prefix[멈춤] 참여 AI가 모두 사용 한도에 도달해 추가 결제 없이 멈췄어요. 사용자에게 알리고 멈추세요.\n\n${_lastNotice(v)}',
            structured: structured);
      case 'needsAttention':
        return _text(
            '$prefix[확인 필요] 사용자 확인이 필요한 상태예요. 아래 내용을 사용자에게 알리고 멈추세요. 다른 AI의 발언을 대신 작성하지 마세요. '
            '사용자가 이어 가자고 하면 resume_meeting(meeting_id="$id")을 호출하세요.\n\n${_lastNotice(v)}',
            structured: structured);
      default:
        return _text('$prefix상태: ${v['status']}', structured: structured);
    }
  }

  String _lastNotice(Map<String, dynamic> v) =>
      ((v['entries'] as List).lastWhere((e) => e['kind'] == 'notice', orElse: () => {'text': ''}))['text'] as String;

  /// MCP JSON-RPC 메시지 하나 처리. 응답이 없으면 null.
  Future<Map<String, dynamic>?> handle(Map<String, dynamic> msg, {String version = '0.3.0'}) async {
    final id = msg['id'];
    final method = msg['method'];
    final params = Map<String, dynamic>.from(msg['params'] ?? const {});
    Map<String, dynamic> ok(Object result) => {'jsonrpc': '2.0', 'id': id, 'result': result};
    switch (method) {
      case 'initialize':
        final ext = (params['capabilities'] as Map?)?['extensions'] as Map?;
        final ui = ext?['io.modelcontextprotocol/ui'] as Map?;
        uiSupported = ((ui?['mimeTypes'] as List?) ?? const []).contains(boardMime);
        return ok({
          'protocolVersion': params['protocolVersion'] ?? '2025-06-18',
          'capabilities': {'tools': {}, if (uiSupported) 'resources': {}},
          'serverInfo': {'name': 'ai-kim-teamjang', 'version': version},
          'instructions': instructions,
        });
      case 'ping':
        return ok({});
      case 'tools/list':
        return ok({'tools': tools});
      case 'resources/list':
        return ok({
          'resources': [
            if (uiSupported) {'uri': boardUri, 'name': '김팀장 회의 보드', 'mimeType': boardMime}
          ]
        });
      case 'resources/read':
        if (params['uri'] != boardUri) {
          return {
            'jsonrpc': '2.0',
            'id': id,
            'error': {'code': -32002, 'message': 'Resource not found'}
          };
        }
        return ok({
          'contents': [
            {'uri': boardUri, 'mimeType': boardMime, 'text': boardHtml}
          ]
        });
      case 'tools/call':
        return ok(await call('${params['name']}', Map<String, dynamic>.from(params['arguments'] ?? const {})));
      default:
        if (id == null) return null; // 알림
        return {
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': -32601, 'message': 'Method not found: $method'}
        };
    }
  }

  static String encode(Map<String, dynamic> m) => jsonEncode(m);
}
