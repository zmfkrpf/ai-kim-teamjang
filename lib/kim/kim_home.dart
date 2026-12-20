// M3 새 첫 화면: 연결 점검 · 새 회의 · 회의 목록
import 'package:flutter/material.dart';

import '../main.dart' show HomeScreen;
import '../ui_common.dart';
import 'kim_claude_cli.dart';
import 'kim_engine.dart';
import 'kim_new_meeting.dart';
import 'kim_room.dart';

// 앱 빌드 번호 (CI가 --dart-define=KIM_BUILD=N 으로 넣음)
const appBuild = String.fromEnvironment('KIM_BUILD', defaultValue: 'dev');

const statusLabel = {
  'draft': '준비',
  'running': '진행 중',
  'waitingHost': 'Claude 차례',
  'paused': '한도로 멈춤',
  'needsAttention': '확인 필요',
  'done': '완료',
  'held': '일시 중지',
};

class KimHomeScreen extends StatefulWidget {
  const KimHomeScreen({super.key});
  @override
  State<KimHomeScreen> createState() => _KimHomeScreenState();
}

class _KimHomeScreenState extends State<KimHomeScreen> {
  Map<String, dynamic>? _ready;
  List<dynamic> _meetings = const [];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    if (KimEngine.supported) _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await KimEngine.i.ensure();
      final r = await KimEngine.i.get('/readiness');
      final ms = await KimEngine.i.get('/meetings');
      if (!mounted) return;
      setState(() {
        _ready = Map<String, dynamic>.from(r as Map);
        _meetings = ms as List;
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _oldScreens() => Navigator.push(context, MaterialPageRoute(builder: (_) => const HomeScreen()));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(children: [
          Container(
            width: 34,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: navy, borderRadius: BorderRadius.circular(10)),
            child: const Text('김', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900)),
          ),
          const SizedBox(width: 10),
          const Text('AI김팀장', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 20)),
          const SizedBox(width: 8),
          const Text('build-$appBuild', style: TextStyle(fontSize: 12, color: muted)),
        ]),
        actions: [
          if (KimEngine.supported) IconButton(tooltip: '새로고침', onPressed: _loading ? null : _load, icon: const Icon(Icons.refresh)),
        ],
      ),
      body: !KimEngine.supported
          ? ListView(padding: const EdgeInsets.all(16), children: [
              const NoteBox('여러 AI 회의(엔진)는 윈도우 PC 전용이에요. 휴대폰에서는 예전 화면을 쓸 수 있어요.', warn: true),
              const SizedBox(height: 12),
              FilledButton(onPressed: _oldScreens, child: const Text('예전 화면 열기')),
            ])
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
                if (_loading && _ready == null) const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())),
                if (_error != null) ...[
                  NoteBox(_error!, warn: true, icon: Icons.error_outline),
                  const SizedBox(height: 8),
                  OutlinedButton(onPressed: _load, child: const Text('다시 연결')),
                  const SizedBox(height: 12),
                ],
                if (_ready != null && appBuild != 'dev' && '${_ready!['engineBuild']}' != appBuild) ...[
                  NoteBox(
                      '예전 엔진(${_ready!['engineBuild'] == null ? '이전 빌드' : 'build-${_ready!['engineBuild']}'})이 아직 켜져 있어요. '
                      '이 화면은 build-$appBuild예요. 앱을 닫고 작업 관리자에서 kimteam-engine을 끝낸 뒤 다시 실행해 주세요.',
                      warn: true),
                  const SizedBox(height: 8),
                ],
                if (_ready != null) _checkCard(_ready!),
                const SizedBox(height: 14),
                FilledButton.icon(
                  onPressed: _ready == null
                      ? null
                      : () async {
                          await Navigator.push(context, MaterialPageRoute(builder: (_) => KimNewMeetingScreen(readiness: _ready!)));
                          _load();
                        },
                  icon: const Icon(Icons.forum_outlined),
                  label: const Text('새 회의'),
                ),
                const SizedBox(height: 20),
                if (_meetings.isNotEmpty)
                  const Padding(
                    padding: EdgeInsets.fromLTRB(4, 0, 4, 8),
                    child: Text('회의 목록', style: TextStyle(fontWeight: FontWeight.w700, color: muted)),
                  ),
                for (final m in _meetings.take(30))
                  Card(
                    elevation: 0,
                    color: Colors.white,
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      title: Text('${m['agenda']}'.trim().isEmpty ? '(안건 입력 전)' : '${m['agenda']}', maxLines: 2, overflow: TextOverflow.ellipsis),
                      subtitle: Text(m['cancelled'] == true ? '취소됨' : (statusLabel['${m['status']}'] ?? '${m['status']}')),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () async {
                        await Navigator.push(context, MaterialPageRoute(builder: (_) => KimRoomScreen(meetingId: '${m['id']}')));
                        _load();
                      },
                    ),
                  ),
                const SizedBox(height: 16),
                TextButton(onPressed: _oldScreens, child: const Text('예전 화면 (MVP) 열기')),
              ]),
            ),
    );
  }

  Widget _checkCard(Map<String, dynamic> r) {
    final why = Map<String, dynamic>.from((r['why'] as Map?) ?? const {});
    Widget row(String name, bool ok, String? reason) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(ok ? Icons.check_circle : Icons.remove_circle_outline, color: ok ? green : muted, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(name, style: const TextStyle(fontWeight: FontWeight.w700)),
                if (reason != null && reason.isNotEmpty) Text(reason, style: const TextStyle(fontSize: 12, color: muted)),
              ]),
            ),
          ]),
        );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('연결 점검', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
        const Text('모델을 부르지 않고 연결 설정만 확인해요', style: TextStyle(fontSize: 11, color: muted)),
        const SizedBox(height: 6),
        row('Claude (Claude 데스크톱)', true, '첫 안건을 보내면 Claude 데스크톱이 열려요. 거기서 한 번 보내면 참여해요'),
        InkWell(
          onTap: () async {
            await Navigator.push(context, MaterialPageRoute(builder: (_) => const KimClaudeCliScreen()));
            _load();
          },
          child: Row(children: [
            Expanded(
              child: row('Claude 자동 (Claude Code · 선택)', r['claude-cli'] == true,
                  r['claude-cli'] == true ? '켜짐 · 첫 전송 없이 자동으로 참여해요' : '${why['claude-cli'] ?? '꺼져 있어요'}'),
            ),
            const Icon(Icons.chevron_right, color: muted),
          ]),
        ),
        row('GPT (ChatGPT 로그인)', r['gpt'] == true, r['gpt'] == true ? null : '${why['gpt'] ?? ''}'),
        if (r['gemini'] != true)
          row('Gemini (구독 · Antigravity)', r['agy'] == true, r['agy'] == true ? null : '${why['agy'] ?? ''}'),
        if (r['agy'] != true)
          row('Gemini (무료 키)', r['gemini'] == true,
              r['gemini'] == true ? '무료 키 회의에는 개인·민감 정보를 넣지 마세요' : '${why['gemini'] ?? ''}'),
      ]),
    );
  }
}
