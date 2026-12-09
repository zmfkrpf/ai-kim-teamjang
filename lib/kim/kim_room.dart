// M3 회의방: 발언 실시간 보기 · 지시/후속 질문 · Claude 연결 · 회의 종료
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../ui_common.dart';
import 'kim_engine.dart';
import 'kim_home.dart' show statusLabel;

/// Claude 데스크톱에 미리 넣을 참여 문구 (사용자가 직접 한 번 보낸다)
String claudeJoinText(String id) => '김팀장 회의 ID $id 이어서 진행해';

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
  final _input = TextEditingController();
  final _scroll = ScrollController();

  String get _id => widget.meetingId;
  String get _status => '${_v?['status'] ?? ''}';
  bool get _done => _status == 'done';
  bool get _closed => _v?['closed'] == true;
  bool get _hasClaude => ((_v?['members'] as List?) ?? const []).any((m) => m['kind'] == 'host');

  @override
  void initState() {
    super.initState();
    _loop();
  }

  @override
  void dispose() {
    _alive = false;
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _apply(dynamic v) {
    if (!mounted || v is! Map) return;
    final atEnd = !_scroll.hasClients || _scroll.position.pixels >= _scroll.position.maxScrollExtent - 40;
    final before = (_v?['entries'] as List?)?.length ?? 0;
    setState(() {
      _v = Map<String, dynamic>.from(v);
      _seq = (v['lastSeq'] as num?)?.toInt() ?? _seq;
      _error = null;
    });
    final after = (v['entries'] as List?)?.length ?? 0;
    if (after > before && atEnd) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.animateTo(_scroll.position.maxScrollExtent, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
      });
    }
  }

  /// 엔진에 변화가 생기면 바로 받고, 없으면 25초마다 현재 상태를 다시 받는다
  Future<void> _loop() async {
    try {
      await KimEngine.i.ensure();
      _apply(await KimEngine.i.get('/meetings/$_id'));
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
    if (t.isEmpty) return;
    await _act(_done ? 'followup' : 'interject', {'text': t});
    _input.clear();
  }

  Future<void> _callClaude() async {
    final text = claudeJoinText(_id);
    final uri = Uri.parse('claude://claude.ai/new?q=${Uri.encodeComponent(text)}');
    var opened = false;
    try {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      opened = false;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(opened ? 'Claude 데스크톱을 열었어요' : 'Claude 데스크톱을 직접 열어 주세요'),
        content: Text(opened
            ? '입력창에 들어간 참여 문구를 확인하고 보내기를 한 번 눌러 주세요.\n문구가 비어 있으면 붙여넣기(Ctrl+V)하면 돼요 (이미 복사해 뒀어요).\n\n$text'
            : '참여 문구를 복사해 뒀어요. Claude 데스크톱 새 대화에 붙여넣기(Ctrl+V)하고 보내 주세요.\n\n$text'),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('확인'))],
      ),
    );
  }

  Future<void> _close() => _act('close');

  @override
  Widget build(BuildContext context) {
    final v = _v;
    return Scaffold(
      appBar: AppBar(
        title: Text(v == null ? '회의' : '${v['agenda']}', maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          if (v != null && _done && !_closed)
            TextButton.icon(onPressed: _sending ? null : _close, icon: const Icon(Icons.stop_circle_outlined), label: const Text('회의 종료')),
        ],
      ),
      body: v == null
          ? Center(child: _error == null ? const CircularProgressIndicator() : Padding(padding: const EdgeInsets.all(16), child: NoteBox(_error!, warn: true)))
          : Column(children: [
              _statusBar(v),
              Expanded(
                child: ListView(controller: _scroll, padding: const EdgeInsets.fromLTRB(16, 8, 16, 16), children: [
                  _agendaCard(v),
                  for (final e in (v['entries'] as List)) _entry(Map<String, dynamic>.from(e as Map)),
                  for (final p in ((v['pendingInterjections'] as List?) ?? const []))
                    Container(
                      margin: const EdgeInsets.symmetric(vertical: 6),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                          color: const Color(0xFFFAF3E4), borderRadius: BorderRadius.circular(10), border: Border.all(color: orange)),
                      child: SelectableText('접수된 지시 (다음 발언부터 반영): $p'),
                    ),
                ]),
              ),
              _inputBar(),
            ]),
    );
  }

  Widget _statusBar(Map<String, dynamic> v) {
    final children = <Widget>[];
    final round = v['round'], rounds = v['rounds'];
    var line = '${statusLabel[_status] ?? _status} · ${round ?? '-'}/${rounds ?? '-'} 라운드';
    if (_closed) line += ' · 회의 종료됨';
    if (v['next'] != null && !_done) line += ' · 다음: ${v['next']}';
    children.add(Text(line, style: const TextStyle(color: muted, fontSize: 13)));
    if (_error != null) {
      children.add(const SizedBox(height: 6));
      children.add(NoteBox('엔진 연결이 잠시 끊겼어요. 다시 연결하는 중… ($_error)', warn: true));
    }
    if (_hasClaude && !_closed) {
      final claudeTurn = _status == 'waitingHost';
      children.add(const SizedBox(height: 8));
      children.add(NoteBox(
        claudeTurn
            ? 'Claude 차례예요. Claude 데스크톱이 회의에 연결돼 있지 않으면 "Claude 연결"을 누르고 참여 문구를 한 번 보내 주세요.'
            : (_done
                ? '결론이 나왔어요. 아래에 후속 질문을 올리면 회의가 이어져요. Claude가 응답하지 않으면 "Claude 다시 부르기"를 누르세요.'
                : 'Claude 데스크톱이 회의에 연결돼 있으면 따로 할 일은 없어요.'),
        icon: Icons.link,
        warn: claudeTurn,
        trailing: FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size(64, 40)),
          onPressed: _callClaude,
          child: Text(widget.justCreated && claudeTurn ? 'Claude 연결' : 'Claude 다시 부르기'),
        ),
      ));
    }
    if (_status == 'needsAttention') {
      children.add(const SizedBox(height: 8));
      children.add(NoteBox('확인이 필요한 차례가 있어요. 결과를 알 수 없는 요청은 다시 보내지 않아요. 계속하려면 재개를 누르세요.',
          warn: true,
          trailing: OutlinedButton(onPressed: _sending ? null : () => _act('resume'), child: const Text('재개'))));
    }
    if (_status == 'paused') {
      children.add(const SizedBox(height: 8));
      children.add(const NoteBox('참여 AI가 사용 한도에 도달해 추가 결제 없이 멈췄어요. 한도가 초기화된 뒤 이어 갈 수 있어요.', warn: true));
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
    );
  }

  Widget _agendaCard(Map<String, dynamic> v) => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: const Color(0xFFEEF2F9), borderRadius: BorderRadius.circular(12)),
        child: SelectableText('안건: ${v['agenda']}', style: const TextStyle(fontWeight: FontWeight.w700)),
      );

  Widget _entry(Map<String, dynamic> e) {
    final kind = '${e['kind']}';
    final text = '${e['text'] ?? ''}';
    switch (kind) {
      case 'agenda':
      case 'draftConclusion':
        return const SizedBox.shrink();
      case 'notice':
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text('ⓘ $text', style: const TextStyle(fontSize: 12, color: muted)),
        );
      case 'interjection':
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(color: const Color(0xFFFAF3E4), borderRadius: BorderRadius.circular(10)),
          child: SelectableText('팀장님: $text'),
        );
      case 'conclusion':
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 8),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
              color: Colors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: green, width: 1.5)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('결론 · ${e['memberName'] ?? ''}', style: const TextStyle(fontWeight: FontWeight.w800, color: green)),
            const SizedBox(height: 6),
            SelectableText(text, style: const TextStyle(height: 1.45)),
          ]),
        );
      default:
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${e['memberName'] ?? e['memberId'] ?? ''} · ${e['round'] ?? ''}R',
                style: const TextStyle(fontWeight: FontWeight.w700, color: navy)),
            const SizedBox(height: 6),
            SelectableText(text, style: const TextStyle(height: 1.45)),
          ]),
        );
    }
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
                decoration: InputDecoration(hintText: _done ? '후속 질문 (회의가 이어져요)' : '진행 중인 회의에 지시 추가'),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(onPressed: _sending ? null : _send, icon: const Icon(Icons.send)),
          ]),
        ),
      );
}
