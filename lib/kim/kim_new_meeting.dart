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
  int _rounds = 2;
  bool _claude = true;
  late bool _gpt;
  late bool _gem;
  String _pm = 'host';
  // 회의 방식: quick(빠르게·1라운드) · normal(보통·2라운드) · deep(깊게·3라운드)
  String _style = 'normal';
  bool _returnToApp = true;
  // Claude 참여 방식: 자동(Claude Code, 켜고 점검을 통과했을 때만) 또는 데스크톱
  late bool _claudeAuto = _cliOk;
  bool get _cliOk => widget.readiness['claude-cli'] == true;
  String get _claudeKind => _claudeAuto && _cliOk ? 'claude-cli' : 'host';
  bool _busy = false;
  // 이 화면에서 만드는 회의 하나에 붙는 요청 ID (연타·재시도해도 회의는 한 번만 생김)
  final String _requestId = '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-${Random.secure().nextInt(1 << 32).toRadixString(36)}';
  String? _error;

  bool get _gptOk => widget.readiness['gpt'] == true;

  /// 사용자가 고른 Gemini 경로 하나만 준비된다 (자동 전환 없음)
  String? get _gemKind => widget.readiness['agy'] == true ? 'agy' : (widget.readiness['gemini'] == true ? 'gemini' : null);

  Map<String, dynamic>? _models;
  bool _modelsFailed = false;
  String? _gptModel; // null = 구독 기본값
  String? _gemModel; // agy 경로일 때만

  @override
  void initState() {
    super.initState();
    _gpt = _gptOk;
    _gem = _gemKind != null;
    // 고를 수 있는 모델 (구독 포함이 확인된 것만, 모델 호출 없음). 실패하면 기본값만 보인다
    // agy models·GPT 목록 확인이 느릴 수 있어 넉넉히 기다린다
    KimEngine.i.get('/models', timeout: const Duration(seconds: 45)).then((m) {
      if (mounted && m is Map) setState(() => _models = Map<String, dynamic>.from(m));
    }).catchError((_) {
      if (mounted) setState(() => _modelsFailed = true);
    });
  }

  List<String> get _agyModels => [for (final x in ((_models?['agy'] as Map?)?['models'] as List?) ?? const []) '$x'];
  String? get _agyWhy => (_models?['agy'] as Map?)?['why'] as String?;
  String _agyLabel(String id) => '${((_models?['agy'] as Map?)?['labels'] as Map?)?[id] ?? id}';

  List<String> get _gptModels => [for (final x in ((_models?['gpt'] as Map?)?['models'] as List?) ?? const []) '$x'];

  List<(String, String)> get _picked => [
        if (_claude) (_claudeKind, 'Claude'),
        if (_gpt && _gptOk) ('gpt', 'GPT'),
        if (_gem && _gemKind != null) (_gemKind!, 'Gemini'),
      ];

  Future<void> _create() async {
    final picked = _picked;
    final problem = picked.length < 2 ? '회의에는 AI가 둘 이상 필요해요' : null;
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    // PM 선택의 'host'는 'Claude'라는 뜻: 고른 참여 방식(데스크톱·자동)으로 바꿔 쓴다
    final want = _pm == 'host' ? _claudeKind : _pm;
    final pm = picked.any((p) => p.$1 == want) ? want : picked.first.$1;
    final ordered = [...picked.where((p) => p.$1 == pm), ...picked.where((p) => p.$1 != pm)];
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final v = await KimEngine.i.post('/meetings', {
        'draft': true,
        'requestId': _requestId,
        'rounds': _rounds,
        'style': _style,
        'independentFirstRound': true,
        if (_claude && _claudeKind == 'host') 'returnToApp': _returnToApp,
        'members': [
          for (final p in ordered)
            {
              'kind': p.$1,
              'name': p.$2,
              if (p.$1 == 'gpt' && _gptModel != null) 'model': _gptModel,
              if (p.$1 == 'agy' && _gemModel != null) 'model': _gemModel,
            }
        ],
        'notices': [
          if (_gemKind == 'gemini' && _gem) '이 회의의 Gemini는 무료 키를 써요. 개인·민감 정보는 넣지 마세요.',
          if (_claude && _claudeKind == 'claude-cli') '이 회의의 Claude(자동)는 본인 Claude 구독 사용량을 씁니다. 한도에 닿으면 추가 결제 없이 멈춰요 (Usage credits가 꺼져 있을 때).',
        ],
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
        const Text('참여 AI와 PM을 고르고 회의방을 열어요. 안건은 회의방에서 입력해요.', style: TextStyle(color: muted, height: 1.45)),
        const SizedBox(height: 16),
        const Text('회의 방식', style: TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'quick', label: Text('빠르게 · 1라운드')),
            ButtonSegment(value: 'normal', label: Text('보통 · 2라운드')),
            ButtonSegment(value: 'deep', label: Text('깊게 · 3라운드')),
          ],
          selected: {_style},
          onSelectionChanged: (s) => setState(() {
            _style = s.first;
            _rounds = switch (_style) { 'quick' => 1, 'deep' => 3, _ => 2 };
          }),
        ),
        const SizedBox(height: 6),
        Text(
            switch (_style) {
                  'quick' => '각자 짧게 한 번씩 말하고 바로 결론을 내요. ',
                  'deep' => '근거와 반론까지 세 번 주고받아요. 시간과 사용량이 더 들어요. ',
                  _ => '두 번 주고받고 결론을 내요. ',
                } +
                '1라운드는 서로의 답을 보지 않고 각자 의견을 내요. 마지막에 PM이 6개 항목으로 결론을 정리해요.',
            style: const TextStyle(fontSize: 12, color: muted, height: 1.4)),
        const SizedBox(height: 16),
        const Text('참여 AI', style: TextStyle(fontWeight: FontWeight.w700)),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Claude'),
          subtitle: Text(_claudeKind == 'claude-cli'
              ? '김팀장이 공식 Claude Code를 실행해 자동으로 참여해요 · 모델은 Claude Code 설정을 따라요'
              : '첫 안건을 보내면 Claude 데스크톱이 열려요. 거기서 한 번 보내면 참여해요 · 모델은 Claude 데스크톱에서 골라요'),
          value: _claude,
          onChanged: (v) => setState(() => _claude = v),
        ),
        if (_claude && _cliOk)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: true, label: Text('자동 (Claude Code)')),
                ButtonSegment(value: false, label: Text('Claude 데스크톱')),
              ],
              selected: {_claudeAuto},
              onSelectionChanged: (s) => setState(() => _claudeAuto = s.first),
            ),
          ),
        if (_claude && _claudeKind == 'host')
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            title: const Text('Claude가 참여하면 김팀장 화면으로 돌아오기'),
            value: _returnToApp,
            onChanged: (v) => setState(() => _returnToApp = v ?? true),
          ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('GPT'),
          subtitle: Text(_gptOk ? 'ChatGPT 플랜 사용량' : '연결 안 됨 (첫 화면의 연결 점검 참고)'),
          value: _gpt && _gptOk,
          onChanged: _gptOk ? (v) => setState(() => _gpt = v) : null,
        ),
        if (_gpt && _gptOk)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: DropdownButtonFormField<String?>(
              initialValue: _gptModel,
              decoration: const InputDecoration(labelText: 'GPT 모델', isDense: true),
              items: [
                const DropdownMenuItem<String?>(value: null, child: Text('구독 기본값')),
                for (final m in _gptModels) DropdownMenuItem<String?>(value: m, child: Text(m)),
              ],
              onChanged: (v) => setState(() => _gptModel = v),
            ),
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
        if (_gem && _gemKind == 'agy' && _agyModels.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: DropdownButtonFormField<String?>(
              initialValue: _gemModel,
              decoration: const InputDecoration(labelText: 'Gemini 모델', isDense: true),
              items: [
                const DropdownMenuItem<String?>(value: null, child: Text('구독 기본값')),
                for (final m in _agyModels) DropdownMenuItem<String?>(value: m, child: Text(_agyLabel(m))),
              ],
              onChanged: (v) => setState(() => _gemModel = v),
            ),
          ),
        if (_gem && _gemKind == 'agy' && _agyModels.isEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
                _models == null && !_modelsFailed
                    ? 'Gemini 모델: 목록을 불러오는 중…'
                    : 'Gemini 모델: ${_modelsFailed ? '목록을 불러오지 못했어요 — 구독 기본값을 써요' : (_agyWhy ?? '목록을 읽지 못했어요 — 구독 기본값을 써요')}',
                style: const TextStyle(fontSize: 12, color: muted)),
          ),
        const SizedBox(height: 8),
        const Text('PM (결론을 정리)', style: TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        if (picked.isNotEmpty)
          SegmentedButton<String>(
            segments: [for (final p in picked) ButtonSegment(value: p.$1, label: Text(p.$2))],
            selected: {picked.any((p) => p.$1 == _pm) ? _pm : picked.first.$1},
            onSelectionChanged: (s) => setState(() => _pm = s.first),
          ),
        const Padding(
          padding: EdgeInsets.only(top: 10),
          child: Text('목록에는 구독에 포함된 모델만 보여요. 고른 모델을 쓸 수 없게 되면 다른 모델로 바꾸지 않고 멈춰요. 모델에 따라 사용 한도가 더 빨리 줄 수 있어요.',
              style: TextStyle(fontSize: 12.5, color: muted, height: 1.45)),
        ),
        const SizedBox(height: 16),
        if (_error != null) ...[NoteBox(_error!, warn: true, icon: Icons.error_outline), const SizedBox(height: 12)],
        FilledButton(onPressed: _busy ? null : _create, child: Text(_busy ? '여는 중…' : '회의방 열기')),
        const Padding(
          padding: EdgeInsets.fromLTRB(4, 8, 4, 0),
          child: Text('회의방을 열 때는 AI를 부르지 않아요. 첫 안건을 보내면 회의가 시작돼요.', style: TextStyle(fontSize: 13, color: muted, height: 1.45)),
        ),
      ]),
    );
  }
}
