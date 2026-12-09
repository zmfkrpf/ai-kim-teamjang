// M3 새 회의: 안건 · 라운드 · 참여 AI · PM(결론 담당, 맨 먼저 발언)
import 'dart:math';

import 'package:flutter/material.dart';

import '../ui_common.dart';
import 'kim_engine.dart';
import 'kim_room.dart';

class KimNewMeetingScreen extends StatefulWidget {
  final Map<String, dynamic> readiness;
  const KimNewMeetingScreen({required this.readiness, super.key});
  @override
  State<KimNewMeetingScreen> createState() => _KimNewMeetingScreenState();
}

class _KimNewMeetingScreenState extends State<KimNewMeetingScreen> {
  final _agenda = TextEditingController();
  int _rounds = 2;
  bool _claude = true;
  late bool _gpt;
  late bool _gem;
  String _pm = 'host';
  bool _busy = false;
  // 이 화면에서 만드는 회의 하나에 붙는 요청 ID (연타·재시도해도 회의는 한 번만 생김)
  final String _requestId = '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-${Random.secure().nextInt(1 << 32).toRadixString(36)}';
  String? _error;

  bool get _gptOk => widget.readiness['gpt'] == true;

  /// 사용자가 고른 Gemini 경로 하나만 준비된다 (자동 전환 없음)
  String? get _gemKind => widget.readiness['agy'] == true ? 'agy' : (widget.readiness['gemini'] == true ? 'gemini' : null);

  @override
  void initState() {
    super.initState();
    _gpt = _gptOk;
    _gem = _gemKind != null;
  }

  @override
  void dispose() {
    _agenda.dispose();
    super.dispose();
  }

  List<(String, String)> get _picked => [
        if (_claude) ('host', 'Claude'),
        if (_gpt && _gptOk) ('gpt', 'GPT'),
        if (_gem && _gemKind != null) (_gemKind!, 'Gemini'),
      ];

  Future<void> _create() async {
    final agenda = _agenda.text.trim();
    final picked = _picked;
    final problem = agenda.isEmpty ? '안건을 적어 주세요' : (picked.length < 2 ? '회의에는 AI가 둘 이상 필요해요' : null);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    final pm = picked.any((p) => p.$1 == _pm) ? _pm : picked.first.$1;
    final ordered = [...picked.where((p) => p.$1 == pm), ...picked.where((p) => p.$1 != pm)];
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final v = await KimEngine.i.post('/meetings', {
        'agenda': agenda,
        'requestId': _requestId,
        'rounds': _rounds,
        'members': [for (final p in ordered) {'kind': p.$1, 'name': p.$2}],
        if (_gemKind == 'gemini' && _gem) 'notices': ['이 회의의 Gemini는 무료 키를 써요. 개인·민감 정보는 넣지 마세요.'],
      });
      if (!mounted) return;
      Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => KimRoomScreen(meetingId: '${v['id']}', justCreated: true)));
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final picked = _picked;
    return Scaffold(
      appBar: AppBar(title: const Text('새 회의')),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
        TextField(
          controller: _agenda,
          minLines: 3,
          maxLines: 8,
          decoration: const InputDecoration(labelText: '안건', hintText: '예) 사무실 이전 후보 A·B 중 어디가 나을까?'),
        ),
        const SizedBox(height: 16),
        const Text('라운드', style: TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        SegmentedButton<int>(
          segments: const [
            ButtonSegment(value: 1, label: Text('1')),
            ButtonSegment(value: 2, label: Text('2')),
            ButtonSegment(value: 3, label: Text('3')),
          ],
          selected: {_rounds},
          onSelectionChanged: (s) => setState(() => _rounds = s.first),
        ),
        const SizedBox(height: 16),
        const Text('참여 AI', style: TextStyle(fontWeight: FontWeight.w700)),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Claude'),
          subtitle: const Text('Claude 데스크톱에서 참여 문구를 한 번 보내면 참여해요'),
          value: _claude,
          onChanged: (v) => setState(() => _claude = v),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('GPT'),
          subtitle: Text(_gptOk ? 'ChatGPT 플랜 사용량' : '연결 안 됨 (첫 화면의 연결 점검 참고)'),
          value: _gpt && _gptOk,
          onChanged: _gptOk ? (v) => setState(() => _gpt = v) : null,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Gemini'),
          subtitle: Text(switch (_gemKind) {
            'agy' => 'Antigravity 구독 사용량',
            'gemini' => '무료 키 — 개인·민감 정보는 넣지 마세요',
            _ => '연결 안 됨 (첫 화면의 연결 점검 참고)',
          }),
          value: _gem && _gemKind != null,
          onChanged: _gemKind != null ? (v) => setState(() => _gem = v) : null,
        ),
        const SizedBox(height: 8),
        const Text('PM (맨 먼저 발언하고 결론을 정리)', style: TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        if (picked.isNotEmpty)
          SegmentedButton<String>(
            segments: [for (final p in picked) ButtonSegment(value: p.$1, label: Text(p.$2))],
            selected: {picked.any((p) => p.$1 == _pm) ? _pm : picked.first.$1},
            onSelectionChanged: (s) => setState(() => _pm = s.first),
          ),
        const SizedBox(height: 16),
        if (_error != null) ...[NoteBox(_error!, warn: true, icon: Icons.error_outline), const SizedBox(height: 12)],
        FilledButton(onPressed: _busy ? null : _create, child: Text(_busy ? '만드는 중…' : '회의 시작')),
        if (_claude)
          const Padding(
            padding: EdgeInsets.fromLTRB(4, 8, 4, 0),
            child: Text('회의를 시작하면 Claude 데스크톱이 열려요. 미리 입력된 참여 문구를 한 번 보내면, 이후는 김팀장에서 이어 가요.',
                style: TextStyle(fontSize: 13, color: muted, height: 1.45)),
          ),
      ]),
    );
  }
}
