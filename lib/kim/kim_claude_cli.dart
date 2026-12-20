// Claude 자동 참여(선택형) 켜기·연결 점검 화면.
// 공식 Claude Code CLI를 김팀장이 대신 실행해 Claude가 첫 전송 없이 회의에 참여한다. 기본은 꺼짐.
import 'package:flutter/material.dart';

import '../ui_common.dart';
import 'kim_engine.dart';

class KimClaudeCliScreen extends StatefulWidget {
  const KimClaudeCliScreen({super.key});
  @override
  State<KimClaudeCliScreen> createState() => _KimClaudeCliScreenState();
}

class _KimClaudeCliScreenState extends State<KimClaudeCliScreen> {
  Map<String, dynamic>? _s;
  Map<String, dynamic>? _test;
  bool _understood = false;
  bool _creditsOff = false;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      // 로그인 상태 확인(claude auth status)까지 하므로 넉넉히 기다린다
      final s = await KimEngine.i.get('/claude-cli', timeout: const Duration(seconds: 45));
      if (mounted) setState(() => _s = Map<String, dynamic>.from(s as Map));
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _post(String action, [Map<String, dynamic> body = const {}]) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // 연결 점검은 Claude 응답을 두 번 기다리므로 넉넉히 기다린다
      final r = Map<String, dynamic>.from(
          await KimEngine.i.post('/claude-cli/$action', body, action == 'selftest' ? const Duration(minutes: 5) : const Duration(seconds: 30)) as Map);
      if (action == 'selftest') {
        _test = r;
        _s = Map<String, dynamic>.from(r['status'] as Map);
      } else {
        _test = null;
        _s = r;
      }
    } catch (e) {
      _error = '$e';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    return Scaffold(
      appBar: AppBar(title: const Text('Claude 자동 참여')),
      body: s == null
          ? Center(child: _error != null ? Padding(padding: const EdgeInsets.all(20), child: Text(_error!)) : const CircularProgressIndicator())
          : ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 32), children: [
              const Text('김팀장이 내 PC의 공식 Claude Code를 대신 실행해 Claude를 회의에 참여시켜요. '
                  'Claude 데스크톱을 열거나 보내기를 누를 필요가 없어요.',
                  style: TextStyle(height: 1.5)),
              const SizedBox(height: 14),
              _status(s),
              const SizedBox(height: 14),
              if (s['enabled'] != true) ..._enableForm(s) else ..._enabled(s),
              if (_error != null) ...[const SizedBox(height: 12), NoteBox(_error!, warn: true)],
            ]),
    );
  }

  Widget _status(Map<String, dynamic> s) {
    final auth = s['auth'] as Map?;
    Widget row(String name, bool ok, String detail) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(ok ? Icons.check_circle : Icons.remove_circle_outline, color: ok ? green : muted, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(name, style: const TextStyle(fontWeight: FontWeight.w700)),
                if (detail.isNotEmpty) Text(detail, style: const TextStyle(fontSize: 12, color: muted)),
              ]),
            ),
          ]),
        );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        row('설치·버전', s['toolBlocker'] == null, s['toolBlocker'] == null ? 'Claude Code ${s['version'] ?? ''}' : '${s['toolBlocker']}'),
        if (auth != null) row('구독 로그인', auth['ok'] == true, auth['ok'] == true ? 'claude.ai 구독 로그인 (API 키 아님)' : '${auth['why']}'),
        row('켜짐', s['enabled'] == true, s['enabled'] == true ? '' : '기본은 꺼져 있어요'),
        row('연결 점검 통과', s['verified'] == true, s['verified'] == true ? '회의에서 "Claude 자동"을 고를 수 있어요' : '켠 뒤 연결 점검을 한 번 통과해야 해요'),
      ]),
    );
  }

  List<Widget> _enableForm(Map<String, dynamic> s) => [
        const NoteBox(
          '켜기 전에 꼭 읽어 주세요\n'
          '• 내 Claude 구독 사용량을 써요 (Claude 데스크톱 방식과 같은 한도).\n'
          '• Anthropic이 공식 허가한 사용 방식은 아니에요. 정책이 바뀌면 예고 없이 중단될 수 있고, '
          'Anthropic이 문제 삼으면 내 계정에 제한이 생길 수 있어요.\n'
          '• 김팀장은 로그인 정보·토큰을 읽거나 저장하지 않아요. 파일·명령·웹·MCP 도구는 모두 막고 글로만 답하게 해요.\n'
          '• 언제든 이 화면에서 끌 수 있고, 꺼도 Claude 데스크톱 방식은 그대로 쓸 수 있어요.',
          warn: true,
        ),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: _understood,
          onChanged: (v) => setState(() => _understood = v ?? false),
          title: const Text('위 내용을 이해했어요'),
        ),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: _creditsOff,
          onChanged: (v) => setState(() => _creditsOff = v ?? false),
          title: const Text('claude.ai 설정 → Usage에서 Usage credits를 껐어요'),
          subtitle: const Text('켜져 있으면 한도를 넘을 때 추가 요금이 나갈 수 있어요. 김팀장은 이 설정을 확인할 수 없어요.'),
        ),
        const SizedBox(height: 8),
        FilledButton(
          onPressed: _busy || !_understood || !_creditsOff || s['toolBlocker'] != null
              ? null
              : () => _post('enable', {'acceptedNotice': true, 'creditsOff': true}),
          child: const Text('켜기'),
        ),
      ];

  List<Widget> _enabled(Map<String, dynamic> s) => [
        FilledButton.icon(
          onPressed: _busy ? null : () => _post('selftest'),
          icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.fact_check_outlined),
          label: Text(_busy ? '점검 중…' : '연결 점검 실행'),
        ),
        const Padding(
          padding: EdgeInsets.only(top: 6),
          child: Text('로그인 확인 + 짧은 시험 요청 2번(답하기·작업 폴더 밖 파일 읽기 차단)이라 구독 사용량을 조금 써요.',
              style: TextStyle(fontSize: 12, color: muted)),
        ),
        if (_test != null) ...[
          const SizedBox(height: 12),
          for (final st in (_test!['steps'] as List))
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(st['ok'] == true ? Icons.check_circle : Icons.cancel, color: st['ok'] == true ? green : orange),
              title: Text('${st['name']}'),
              subtitle: Text('${st['detail']}'),
            ),
          NoteBox(_test!['ok'] == true ? '통과했어요. 새 회의에서 Claude를 "자동"으로 고를 수 있어요.' : '통과하지 못했어요. 위 이유를 해결한 뒤 다시 점검해 주세요.',
              warn: _test!['ok'] != true),
        ],
        const SizedBox(height: 20),
        OutlinedButton(onPressed: _busy ? null : () => _post('disable'), child: const Text('끄기')),
      ];
}
