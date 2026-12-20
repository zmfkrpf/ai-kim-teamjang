// 회의방 (build-35): 진행 상태 한 줄 · 라운드별 회의록 · 후속 질문 · Claude 자동 열기 · 회의 종료
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../ui_common.dart';
import 'kim_engine.dart';
import 'kim_markdown.dart';

/// Claude 데스크톱에 미리 넣을 참여 문구 (사용자가 직접 한 번 보낸다). 회의 ID 표기는 커넥터가 회의를 찾는 데 쓴다.
String claudeJoinText(Map<String, dynamic> v) {
  final id = '${v['id']}';
  var title = '${v['agenda'] ?? ''}'.split('\n').first.trim();
  if (title.length > 30) title = '${title.substring(0, 30)}…';
  final list = (v['members'] as List? ?? const []);
  final members = [for (final m in list) '${m['name']}'];
  final pm = list.isEmpty ? '' : '${list.first['name']}';
  return "김팀장 회의 ID $id 에 참여해 주세요 — '$title' (참가자 ${members.join('·')}, PM $pm)";
}

const kindColor = {
  'host': Color(0xFFC2410C), // Claude
  'claude-cli': Color(0xFFC2410C), // Claude (자동)
  'gpt': Color(0xFF0F7B5F),
  'agy': Color(0xFF1A5FD0),
  'gemini': Color(0xFF1A5FD0),
};

typedef Phase = ({IconData icon, Color color, String text, String? todo, bool reopen, bool busy});

class KimRoomScreen extends StatefulWidget {
  final String meetingId;
  final bool justCreated;
  const KimRoomScreen({required this.meetingId, this.justCreated = false, super.key});
  @override
  State<KimRoomScreen> createState() => _KimRoomScreenState();
}

class _KimRoomScreenState extends State<KimRoomScreen> {
  Map<String, dynamic>? _v;
  int _seq = 0;
  bool _alive = true;
  String? _error;
  bool _sending = false;
  bool _autoOpenTried = false;
  DateTime _fetchedAt = DateTime.now();
  Duration _clockSkew = Duration.zero; // 엔진 시각 - 이 PC 시각
  int _unseen = 0;
  Timer? _tick;
  final Set<int> _expanded = {};
  final _latestKey = GlobalKey();
  final _input = TextEditingController();
  final _scroll = ScrollController();

  String get _id => widget.meetingId;
  String get _status => '${_v?['status'] ?? ''}';
  bool get _done => _status == 'done';
  bool get _draft => _status == 'draft';
  bool get _cancelled => _v?['cancelled'] == true;
  bool get _hold => _v?['hold'] == true;
  bool get _closed => _v?['closed'] == true;
  List get _members => (_v?['members'] as List?) ?? const [];
  bool get _hasClaude => _members.any((m) => m['kind'] == 'host');
  Map<String, String> get _kinds => {for (final m in _members) '${m['id']}': '${m['kind']}'};

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (_unseen > 0 && _atBottom) setState(() => _unseen = 0);
    });
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && (_status == 'running' || _status == 'waitingHost' || (_done && !_closed))) setState(() {});
    });
    _loop();
  }

  @override
  void dispose() {
    _alive = false;
    _tick?.cancel();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  bool get _atBottom => !_scroll.hasClients || _scroll.position.pixels >= _scroll.position.maxScrollExtent - 60;

  DateTime get _engineNow => DateTime.now().add(_clockSkew);

  void _apply(dynamic v) {
    if (!mounted || v is! Map) return;
    final wasAtBottom = _atBottom;
    final before = (_v?['entries'] as List?)?.length ?? 0;
    final serverNow = DateTime.tryParse('${v['now']}');
    setState(() {
      _v = Map<String, dynamic>.from(v);
      _seq = (v['lastSeq'] as num?)?.toInt() ?? _seq;
      _error = null;
      _fetchedAt = DateTime.now();
      if (serverNow != null) _clockSkew = serverNow.difference(_fetchedAt);
    });
    final after = (v['entries'] as List?)?.length ?? 0;
    if (after > before && before > 0) {
      if (wasAtBottom) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
      } else {
        setState(() => _unseen += after - before); // 위를 읽는 중이면 위치를 그대로 두고 알림만
      }
    } else if (before == 0 && after > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom(jump: true));
    }
  }

  void _toBottom({bool jump = false}) {
    if (!_scroll.hasClients) return;
    if (jump) {
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    } else {
      _scroll.animateTo(_scroll.position.maxScrollExtent, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
    }
    if (_unseen > 0) setState(() => _unseen = 0);
  }

  /// 엔진에 변화가 생기면 바로 받고, 없으면 25초마다 현재 상태를 다시 받는다
  Future<void> _loop() async {
    try {
      await KimEngine.i.ensure();
      _apply(await KimEngine.i.get('/meetings/$_id'));
      if (widget.justCreated) await _autoOpenClaude();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
    while (_alive) {
      try {
        _apply(await KimEngine.i.get('/meetings/$_id/changes?since=$_seq&timeout=25', timeout: const Duration(seconds: 40)));
      } catch (e) {
        if (!_alive) return;
        if (mounted) setState(() => _error = '$e');
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
  }

  /// 새로 만든 회의라면 Claude 데스크톱을 한 번만 연다 (엔진이 '처음'이라고 답할 때만 — 연타·재진입 중복 방지)
  Future<void> _autoOpenClaude() async {
    if (_autoOpenTried || _draft || !_hasClaude || _v?['claudeOpenedAt'] != null) return;
    _autoOpenTried = true;
    final r = await KimEngine.i.post('/meetings/$_id/claude-opened');
    if (r is Map && r['meeting'] is Map) _apply(r['meeting']);
    if (r is Map && r['first'] == true) await _openClaude();
  }

  Future<void> _act(String path, [Map<String, dynamic>? body]) async {
    setState(() => _sending = true);
    try {
      _apply(await KimEngine.i.post('/meetings/$_id/$path', body));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _send() async {
    final t = _input.text.trim();
    if (t.isEmpty || _sending) return;
    if (_draft) {
      // 첫 안건: 엔진이 한 번만 시작한다 (연타·응답 유실 후 재시도해도 같음). 시작되면 Claude를 한 번만 연다
      setState(() => _sending = true);
      try {
        final r = await KimEngine.i.post('/meetings/$_id/begin', {'agenda': t});
        if (r is Map && r['meeting'] is Map) _apply(r['meeting']);
        _input.clear();
        await _autoOpenClaude();
      } catch (e) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      } finally {
        if (mounted) setState(() => _sending = false);
      }
      return;
    }
    await _act(_done ? 'followup' : 'interject', {'text': t});
    _input.clear();
  }

  Future<void> _confirm(String title, String body, String ok, String path) async {
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('닫기')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(ok)),
        ],
      ),
    );
    if (go == true) await _act(path);
  }

  Future<void> _openClaude() async {
    final v = _v;
    if (v == null) return;
    final text = claudeJoinText(v);
    final uri = Uri.parse('claude://claude.ai/new?q=${Uri.encodeComponent(text)}');
    var opened = false;
    try {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      opened = false;
    }
    if (!mounted) return;
    if (opened) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          duration: Duration(seconds: 6),
          content: Text('Claude 데스크톱이 열렸어요. 미리 들어간 참여 문구를 확인하고 보내기를 한 번 눌러 주세요.')));
      return;
    }
    // 열지 못했을 때만 복사해 두고 안내한다
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Claude 데스크톱을 직접 열어 주세요'),
        content: Text('Claude 데스크톱을 열지 못했어요. 참여 문구를 복사해 뒀으니 새 대화에 붙여넣기(Ctrl+V)하고 보내 주세요.\n\n$text'),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('확인'))],
      ),
    );
  }

  // ───────────── 진행 상태 한 줄 ─────────────

  String _mmss(Duration d) {
    final s = max(0, d.inSeconds);
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  Duration? _since(String? iso) {
    final t = iso == null ? null : DateTime.tryParse(iso);
    return t == null ? null : _engineNow.difference(t);
  }

  /// Claude 커넥터와 마지막으로 연락한 지 몇 초 지났는지 (요청이 열려 있으면 0)
  int? get _hostQuiet {
    final v = _v;
    if (v == null) return null;
    if (v['hostActive'] == true) return 0;
    final ago = (v['hostSeenSecondsAgo'] as num?)?.toInt();
    if (ago == null) return null;
    return ago + DateTime.now().difference(_fetchedAt).inSeconds;
  }

  Phase _phase() {
    final v = _v!;
    final cur = v['current'] as Map?;
    var who = '';
    if (cur != null) {
      for (final m in _members) {
        if (m['id'] == cur['memberId']) who = '${m['name']}';
      }
    }
    final what = cur != null && cur['kind'] == 'conclusion' ? '결론 작성 중' : '답변 작성 중';
    final elapsed = _since(cur?['startedAt'] as String?);
    final joined = v['hostJoinedAt'] != null;
    final quiet = _hostQuiet;
    const ok = Color(0xFF1F7A4D), wait = Color(0xFF24324F), warn = Color(0xFFB45309), bad = Color(0xFFB91C1C);

    if (_error != null) {
      return (icon: Icons.sync_problem, color: warn, text: '엔진 재연결 중…', todo: '잠시 기다려 주세요. 계속되면 앱을 다시 켜 주세요.', reopen: false, busy: true);
    }
    if (_cancelled) return (icon: Icons.cancel_outlined, color: muted, text: '회의 취소됨', todo: '회의록은 남아 있어요. 이후 도착한 응답은 저장하지 않아요.', reopen: false, busy: false);
    if (_closed) return (icon: Icons.stop_circle_outlined, color: muted, text: '회의 종료됨', todo: null, reopen: false, busy: false);
    if (_hold && _status != 'held' && _status != 'needsAttention') {
      return (icon: Icons.pause_circle_outline, color: warn, text: '일시 중지 예약 · ${_mmss(elapsed ?? Duration.zero)}', todo: '현재 발언이 끝나면 멈춰요.', reopen: false, busy: true);
    }
    switch (_status) {
      case 'draft':
        return (
          icon: Icons.edit_outlined,
          color: wait,
          text: '첫 안건을 기다리는 중',
          todo: _hasClaude ? '아래에 안건을 쓰고 보내면 회의가 시작되고 Claude 데스크톱이 열려요.' : '아래에 안건을 쓰고 보내면 회의가 시작돼요.',
          reopen: false,
          busy: false
        );
      case 'held':
        return (icon: Icons.pause_circle_filled, color: warn, text: '일시 중지됨', todo: '"재개"를 누르면 다음 차례부터 이어 가요. 입력한 지시는 재개 뒤 반영돼요.', reopen: false, busy: false);
      case 'paused':
        return (icon: Icons.hourglass_disabled, color: bad, text: '사용 한도로 멈춤 (추가 결제 없음)', todo: '한도가 초기화된 뒤 이어 갈 수 있어요.', reopen: false, busy: false);
      case 'needsAttention':
        return (
          icon: Icons.report_outlined,
          color: bad,
          text: '확인 필요 — 결과를 알 수 없는 차례가 있어요',
          todo: '"재개"를 누르면 이어 가요 (같은 요청은 다시 보내지 않아요).',
          reopen: false,
          busy: false
        );
      case 'waitingHost':
        if (!joined) {
          return (
            icon: Icons.touch_app_outlined,
            color: warn,
            text: 'Claude 첫 전송 필요',
            todo: 'Claude 데스크톱에서 미리 입력된 참여 문구를 보내기 1번 눌러 주세요.',
            reopen: true,
            busy: false
          );
        }
        if (quiet != null && quiet > 150) {
          return (
            icon: Icons.portable_wifi_off,
            color: warn,
            text: 'Claude 응답 없음 (${_mmss(Duration(seconds: quiet))})',
            todo: '"Claude 다시 열기"를 누르고 참여 문구를 한 번 보내 주세요.',
            reopen: true,
            busy: false
          );
        }
        return (icon: Icons.edit_note, color: wait, text: 'Claude $what · ${_mmss(elapsed ?? Duration.zero)}', todo: null, reopen: false, busy: true);
      case 'running':
        final deadline = DateTime.tryParse('${cur?['deadlineAt']}');
        final late = elapsed != null && elapsed > const Duration(seconds: 90);
        final limit = deadline == null ? '' : ' (최대 ${_mmss(deadline.difference(_engineNow))} 남음)';
        return (
          icon: late ? Icons.timelapse : Icons.edit_note,
          color: late ? warn : wait,
          text: '$who $what · ${_mmss(elapsed ?? Duration.zero)}${late ? ' — 응답이 늦어요$limit' : ''}',
          // 독립 1라운드는 다른 AI가 먼저 쓰니, 그 사이에 Claude 참여를 미리 마치게 안내한다
          todo: _hasClaude && !joined ? 'Claude 데스크톱에서 참여 문구를 보내기 1번 눌러 주세요. 그동안 다른 AI가 먼저 의견을 써요.' : null,
          reopen: _hasClaude && !joined,
          busy: true
        );
      case 'done':
        if (_hasClaude && (quiet == null || quiet > 20)) {
          return (
            icon: Icons.check_circle_outline,
            color: ok,
            text: '결론 완료',
            todo: '후속 질문을 보내면 이어져요. Claude 대기가 끝났으니 보낸 뒤 "Claude 다시 열기"도 눌러 주세요.',
            reopen: true,
            busy: false
          );
        }
        return (
          icon: Icons.check_circle_outline,
          color: ok,
          text: _hasClaude ? '결론 완료 · Claude가 후속 질문을 기다리는 중' : '결론 완료',
          todo: '후속 질문을 보내면 회의가 이어져요. 끝내려면 "회의 종료"를 누르세요.',
          reopen: false,
          busy: false
        );
    }
    return (icon: Icons.more_horiz, color: muted, text: '준비 중', todo: null, reopen: false, busy: true);
  }

  // ───────────── 화면 ─────────────

  @override
  Widget build(BuildContext context) {
    final v = _v;
    return Scaffold(
      appBar: AppBar(
        title: Text(v == null || '${v['agenda']}'.trim().isEmpty ? '새 회의' : '${v['agenda']}'.split('\n').first, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          if (v != null && _latestConclusion(v) != null)
            TextButton.icon(
              onPressed: () {
                final c = _latestKey.currentContext;
                if (c != null) Scrollable.ensureVisible(c, duration: const Duration(milliseconds: 300), alignment: 0.05);
              },
              icon: const Icon(Icons.flag_outlined),
              label: const Text('최신 결론'),
            ),
          if (v != null && !_cancelled && !_hold && (_status == 'running' || _status == 'waitingHost'))
            TextButton.icon(
                onPressed: _sending ? null : () => _act('pause'), icon: const Icon(Icons.pause_circle_outline), label: const Text('일시 중지')),
          if (v != null && !_cancelled && !_done && !_draft)
            PopupMenuButton<String>(
              tooltip: '중단·취소',
              onSelected: (k) {
                if (k == 'stop') {
                  _confirm('즉시 중단할까요?', '진행 중인 요청을 끊어요. 이미 보낸 요청은 사용량이 쓰였을 수 있고, 결과를 알 수 없으면 "확인 필요"로 남기고 다시 보내지 않아요.', '즉시 중단', 'stop');
                } else {
                  _confirm('회의를 취소할까요?', '회의를 끝내요. 회의록은 남고, 이후 도착하는 응답은 저장하지 않아요.', '회의 취소', 'cancel');
                }
              },
              itemBuilder: (_) => [
                if (_status == 'running' || _status == 'waitingHost') const PopupMenuItem(value: 'stop', child: Text('즉시 중단')),
                const PopupMenuItem(value: 'cancel', child: Text('회의 취소')),
              ],
            ),
          if (v != null && _done && !_closed)
            TextButton.icon(
                onPressed: _sending ? null : () => _act('close'), icon: const Icon(Icons.stop_circle_outlined), label: const Text('회의 종료')),
          const SizedBox(width: 8),
        ],
      ),
      body: v == null
          ? Center(
              child: _error == null
                  ? const CircularProgressIndicator()
                  : Padding(padding: const EdgeInsets.all(16), child: NoteBox(_error!, warn: true)))
          : Column(children: [
              _statusCard(v),
              Expanded(
                child: Stack(children: [
                  SelectionArea(
                    child: ListView(controller: _scroll, padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: _log(v)),
                  ),
                  if (_unseen > 0)
                    Positioned(
                      bottom: 12,
                      left: 0,
                      right: 0,
                      child: Center(
                        child: ActionChip(
                          avatar: const Icon(Icons.arrow_downward, size: 18),
                          label: Text('새 발언 $_unseen개'),
                          onPressed: _toBottom,
                        ),
                      ),
                    ),
                ]),
              ),
              _inputBar(),
            ]),
    );
  }

  Widget _statusCard(Map<String, dynamic> v) {
    final p = _phase();
    final rounds = '${v['round'] ?? '-'}/${v['rounds'] ?? '-'} 라운드';
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.color.withValues(alpha: 0.35)),
      ),
      child: Row(children: [
        p.busy
            ? SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5, color: p.color))
            : Icon(p.icon, color: p.color, size: 24),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(p.text, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: p.color)),
            if (p.todo != null)
              Padding(padding: const EdgeInsets.only(top: 2), child: Text(p.todo!, style: const TextStyle(fontSize: 13.5, color: ink))),
            Padding(padding: const EdgeInsets.only(top: 2), child: Text(rounds, style: const TextStyle(fontSize: 12, color: muted))),
          ]),
        ),
        if (p.reopen && _hasClaude)
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(64, 40)),
            onPressed: _openClaude,
            child: const Text('Claude 다시 열기'),
          ),
        if (_status == 'needsAttention' || _status == 'held')
          FilledButton.icon(onPressed: _sending ? null : () => _act('resume'), icon: const Icon(Icons.play_arrow), label: const Text('재개')),
      ]),
    );
  }

  int? _latestConclusion(Map<String, dynamic> v) {
    final es = v['entries'] as List;
    for (var i = es.length - 1; i >= 0; i--) {
      if (es[i]['kind'] == 'conclusion') return i;
    }
    return null;
  }

  /// 라운드별로 묶는다: 머리(라운드 번호·후속 질문) → 지시 → 발언 → 결론
  List<Widget> _log(Map<String, dynamic> v) {
    final es = [for (final e in (v['entries'] as List)) Map<String, dynamic>.from(e as Map)];
    final latest = _latestConclusion(v);
    final out = <Widget>[
      Container(
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: const Color(0xFFEEF2F9), borderRadius: BorderRadius.circular(12)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('안건', style: TextStyle(fontSize: 12, color: muted, fontWeight: FontWeight.w700)),
          const SizedBox(height: 2),
          Text('${v['agenda']}'.trim().isEmpty ? '아직 안건이 없어요' : '${v['agenda']}',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.5, color: '${v['agenda']}'.trim().isEmpty ? muted : ink)),
        ]),
      ),
    ];
    int? round;
    for (var i = 0; i < es.length; i++) {
      final e = es[i];
      final kind = '${e['kind']}';
      if (kind == 'agenda' || kind == 'draftConclusion') continue;
      final r = (e['round'] as num?)?.toInt() ?? 1;
      if (r != round) {
        round = r;
        out.add(_roundHeader(r, es, i, blind: r == 1 && v['blindFirstRound'] == true));
      }
      if (kind == 'interjection' && '${e['text']}'.startsWith('후속 질문: ')) continue; // 머리에 이미 표시
      out.add(_entry(e, i, i == latest));
    }
    for (final p in ((v['pendingInterjections'] as List?) ?? const [])) {
      out.add(_note('접수된 지시 (다음 발언부터 반영)', '$p', const Color(0xFFFAF3E4), orange));
    }
    return out;
  }

  Widget _roundHeader(int r, List<Map<String, dynamic>> es, int from, {bool blind = false}) {
    String? follow;
    for (var j = from; j < es.length && ((es[j]['round'] as num?)?.toInt() ?? 1) == r; j++) {
      final t = '${es[j]['text']}';
      if (es[j]['kind'] == 'interjection' && t.startsWith('후속 질문: ')) follow = t.substring(7);
    }
    return Padding(
      padding: const EdgeInsets.only(top: 18, bottom: 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Text(blind ? '$r라운드 · 독립 의견' : '$r라운드', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: muted)),
          const SizedBox(width: 8),
          const Expanded(child: Divider()),
        ]),
        if (blind)
          const Padding(
            padding: EdgeInsets.only(top: 2),
            child: Text('서로의 1라운드 답을 보지 않고 각자 쓴 의견이에요', style: TextStyle(fontSize: 11, color: muted)),
          ),
        if (follow != null) _note('후속 질문', follow, const Color(0xFFFAF3E4), orange),
      ]),
    );
  }

  // 왼쪽 색 띠 + 둥근 모서리: 테두리 색이 섞이면 borderRadius를 쓸 수 없어 ClipRRect로 자른다
  Widget _band({required Color bg, required Color fg, required EdgeInsets margin, required EdgeInsets padding, required Widget child, Key? key}) =>
      Padding(
        key: key,
        padding: margin,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Container(
            width: double.infinity,
            padding: padding,
            decoration: BoxDecoration(color: bg, border: Border(left: BorderSide(color: fg, width: 4))),
            child: child,
          ),
        ),
      );

  Widget _note(String label, String text, Color bg, Color fg) => _band(
        bg: bg,
        fg: fg,
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: fg)),
          const SizedBox(height: 2),
          Text(text, style: const TextStyle(fontSize: 15, height: 1.5)),
        ]),
      );

  Widget _entry(Map<String, dynamic> e, int i, bool latest) {
    final kind = '${e['kind']}';
    final text = '${e['text'] ?? ''}';
    final mk = _kinds['${e['memberId']}'] ?? '';
    final color = kindColor[mk] ?? navy;
    switch (kind) {
      case 'notice':
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
          child: Text('ⓘ $text', style: const TextStyle(fontSize: 12.5, color: muted, height: 1.45)),
        );
      case 'interjection':
        return _note('팀장님 지시', text, const Color(0xFFFAF3E4), orange);
      case 'conclusion':
        return Container(
          key: latest ? _latestKey : null,
          margin: const EdgeInsets.symmetric(vertical: 10),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
              color: const Color(0xFFF1F8F4), borderRadius: BorderRadius.circular(14), border: Border.all(color: green, width: 1.5)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.flag, color: green, size: 18),
              const SizedBox(width: 6),
              Text('${latest ? '최신 결론' : '결론'} · ${e['memberName'] ?? ''} (PM)',
                  style: const TextStyle(fontWeight: FontWeight.w800, color: green, fontSize: 15)),
            ]),
            const SizedBox(height: 8),
            Md(text),
          ]),
        );
      default:
        final long = text.length > 700 || '\n'.allMatches(text).length > 14;
        final open = !long || _expanded.contains(i);
        final name = '${e['memberName'] ?? e['memberId'] ?? ''}';
        return _band(
          bg: Colors.white,
          fg: color,
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              CircleAvatar(
                radius: 11,
                backgroundColor: color,
                child: Text(name.isEmpty ? '?' : name.substring(0, 1),
                    style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w800)),
              ),
              const SizedBox(width: 8),
              Text(name, style: TextStyle(fontWeight: FontWeight.w800, color: color, fontSize: 15)),
            ]),
            const SizedBox(height: 8),
            Md(open ? text : _cut(text)),
            if (long)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => setState(() => open ? _expanded.remove(i) : _expanded.add(i)),
                  icon: Icon(open ? Icons.expand_less : Icons.expand_more),
                  label: Text(open ? '접기' : '펼치기'),
                ),
              ),
          ]),
        );
    }
  }

  String _cut(String t) {
    var s = t.split('\n').take(8).join('\n');
    if (s.length > 450) s = s.substring(0, 450);
    return '$s …';
  }

  Widget _inputBar() => SafeArea(
        top: false,
        child: Container(
          color: ground,
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
          child: Row(children: [
            Expanded(
              child: TextField(
                controller: _input,
                minLines: 1,
                maxLines: 4,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _send(),
                enabled: !_cancelled,
                decoration: InputDecoration(
                    hintText: _cancelled
                        ? '취소된 회의예요'
                        : _draft
                            ? (_hasClaude ? '첫 안건 (보내면 회의 시작 · Claude 데스크톱이 열려요)' : '첫 안건 (보내면 회의 시작)')
                            : _done
                                ? '후속 질문 (회의가 이어져요)'
                                : '진행 중인 회의에 지시 추가'),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(onPressed: _sending ? null : _send, icon: const Icon(Icons.send)),
          ]),
        ),
      );
}
