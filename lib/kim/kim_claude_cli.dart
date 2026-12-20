// Claude 자동 참여(선택형) 켜기·연결 점검 화면.
// 공식 Claude Code CLI를 김팀장이 대신 실행해 Claude가 첫 전송 없이 회의에 참여한다. 기본은 꺼짐.
// build-43: 과금 경로 점검 결과(이름만), 계정 변경 시 다시 확인, 로그인 창 열기, 진단 내용 복사, 기본 모델 안내.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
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
          await KimEngine.i.post('/claude-cli/$action', body, action == 'selftest' ? const Duration(minutes: 5) : const Duration(seconds: 45)) as Map);
      if (action == 'selftest') {
        _test = r;
        _s = Map<String, dynamic>.from(r['status'] as Map);
      } else {
        _test = null;
        _s = r;
        if (r['error'] != null) _error = '${r['error']}';
      }
      if (action == 'login' && r['error'] == null) _watchLogin();
    } catch (e) {
      _error = '$e';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 로그인 창이 닫힐 때까지 2초마다 확인하고, 닫히면 로그인 상태를 다시 읽는다
  void _watchLogin() {
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 2), (_) async {
      try {
        final s = Map<String, dynamic>.from(await KimEngine.i.get('/claude-cli', timeout: const Duration(seconds: 45)) as Map);
        if (!mounted) return;
        setState(() => _s = s);
        if (s['loginRunning'] != true) _poll?.cancel();
      } catch (_) {}
    });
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
              const SizedBox(height: 10),
              _loginRow(s),
              const SizedBox(height: 14),
              if (s['enabled'] != true || _accountChanged(s)) ..._enableForm(s) else ..._enabled(s),
              if (_error != null) ...[const SizedBox(height: 12), NoteBox(_error!, warn: true)],
              const SizedBox(height: 16),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => _copyDiagnostics(s),
                  icon: const Icon(Icons.copy_all_outlined, size: 18),
                  label: const Text('진단 내용 복사 (값·계정 정보 없이 이름만)'),
                ),
              ),
            ]),
    );
  }

  bool _accountChanged(Map<String, dynamic> s) => (s['auth'] as Map?)?['accountChanged'] == true;

  Widget _status(Map<String, dynamic> s) {
    final auth = s['auth'] as Map?;
    final stop = [for (final x in (s['guardStop'] as List? ?? const [])) '$x'];
    final notice = [for (final x in (s['guardNotice'] as List? ?? const [])) '$x'];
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
        row('설치·버전', s['toolBlocker'] == null,
            s['toolBlocker'] == null ? 'Claude Code ${s['version'] ?? ''}${s['path'] == null ? '' : '\n${s['path']}'}' : '${s['toolBlocker']}'),
        row('과금 경로 점검', stop.isEmpty, stop.isNotEmpty ? '멈춘 이유 (이름만): ${stop.join(', ')}' : (notice.isEmpty ? '구독 외 경로 설정 없음' : notice.join(' / '))),
        if (auth != null)
          row(
              '구독 로그인',
              auth['ok'] == true && auth['accountChanged'] != true,
              auth['ok'] != true
                  ? '${auth['why']}'
                  : (auth['accountChanged'] == true ? '계정이 바뀌었거나 계정을 확인하지 못했어요. 아래에서 다시 확인해 주세요' : 'claude.ai 구독 로그인 (API 키 아님)')),
        row('켜짐', s['enabled'] == true, s['enabled'] == true ? '' : '기본은 꺼져 있어요'),
        row('연결 점검 통과', s['verified'] == true,
            s['verified'] == true ? '회의에서 "Claude 자동"을 고를 수 있어요' : (s['enabled'] == true ? '${s['blocker'] ?? '연결 점검을 한 번 통과해야 해요'}' : '켠 뒤 연결 점검을 한 번 통과해야 해요')),
      ]),
    );
  }

  Widget _loginRow(Map<String, dynamic> s) {
    final running = s['loginRunning'] == true;
    final authOk = (s['auth'] as Map?)?['ok'] == true;
    return Row(children: [
      OutlinedButton.icon(
        onPressed: _busy || running || s['found'] != true ? null : () => _post('login'),
        icon: const Icon(Icons.login, size: 18),
        label: Text(running ? '로그인 창이 열려 있어요…' : '로그인 창 열기'),
      ),
      const SizedBox(width: 10),
      Expanded(
        child: Text(
            running
                ? '로그인을 마치고 창을 닫으면 자동으로 다시 확인해요'
                : (authOk ? '계정을 바꾸려면 창에서 /login 을 실행하세요' : 'Anthropic 로그인 화면이 그대로 열려요. 김팀장은 로그인 정보를 보지 않아요'),
            style: const TextStyle(fontSize: 12, color: muted)),
      ),
    ]);
  }

  List<Widget> _enableForm(Map<String, dynamic> s) {
    final auth = s['auth'] as Map?;
    // 켜기가 안 되는 이유를 버튼 바로 아래에 보여 준다
    final why = s['toolBlocker'] != null
        ? '${s['toolBlocker']}'
        : ((s['guardStop'] as List? ?? const []).isNotEmpty
            ? '구독 외 과금 경로 설정이 있어 켤 수 없어요 (위 "과금 경로 점검" 참고)'
            : (auth != null && auth['ok'] != true ? '먼저 "로그인 창 열기"로 구독 계정에 로그인해 주세요' : null));
    final again = s['enabled'] == true && _accountChanged(s);
    return [
      if (again) const NoteBox('Claude Code 계정이 바뀌었거나 확인되지 않았어요. 지금 계정의 Usage credits가 꺼져 있는지 다시 확인한 뒤 켜고 연결 점검을 해 주세요.', warn: true),
      if (again) const SizedBox(height: 8),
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
        title: const Text('claude.ai 설정 → 사용량(Usage)에서 사용 크레딧(Usage credits)을 껐어요'),
        subtitle: const Text('켜져 있으면 한도를 넘을 때 추가 요금이 나갈 수 있어요. 김팀장은 이 설정을 확인할 수 없어요.'),
      ),
      const SizedBox(height: 8),
      FilledButton(
        onPressed: _busy || !_understood || !_creditsOff || why != null ? null : () => _post('enable', {'acceptedNotice': true, 'creditsOff': true}),
        child: Text(again ? '다시 확인하고 켜기' : '켜기'),
      ),
      if (why != null)
        Padding(padding: const EdgeInsets.only(top: 6), child: Text('켤 수 없는 이유: $why', style: const TextStyle(fontSize: 12, color: orange)))
      else if (!_understood || !_creditsOff)
        const Padding(padding: EdgeInsets.only(top: 6), child: Text('두 칸을 모두 체크하면 켤 수 있어요', style: TextStyle(fontSize: 12, color: muted))),
    ];
  }

  List<Widget> _enabled(Map<String, dynamic> s) {
    String? model;
    for (final st in (_test?['steps'] as List? ?? const [])) {
      if (st['name'] == '단건 응답' && st['ok'] == true) {
        final m = RegExp(r'모델: ([^)]+)\)').firstMatch('${st['detail']}');
        model = m?.group(1);
      }
    }
    return [
      FilledButton.icon(
        onPressed: _busy ? null : () => _post('selftest'),
        icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.fact_check_outlined),
        label: Text(_busy ? '점검 중…' : '연결 점검 실행'),
      ),
      const Padding(
        padding: EdgeInsets.only(top: 6),
        child: Text('로그인·계정·과금 경로 확인 + 짧은 시험 요청 2번(답하기·작업 폴더 밖 파일 읽기 차단)이라 구독 사용량을 조금 써요.',
            style: TextStyle(fontSize: 12, color: muted)),
      ),
      if (_test != null) ...[
        const SizedBox(height: 12),
        for (final st in (_test!['steps'] as List))
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(st['info'] == true ? Icons.info_outline : (st['ok'] == true ? Icons.check_circle : Icons.cancel),
                color: st['info'] == true ? muted : (st['ok'] == true ? green : orange)),
            title: Text('${st['name']}'),
            subtitle: Text('${st['detail']}'),
          ),
        NoteBox(_test!['ok'] == true ? '통과했어요. 새 회의에서 Claude를 "자동"으로 고를 수 있어요.' : '통과하지 못했어요. 위 이유를 해결한 뒤 다시 점검해 주세요.',
            warn: _test!['ok'] != true),
        if (model != null) ...[
          const SizedBox(height: 8),
          NoteBox('지금은 Claude Code 기본 모델($model)로 실행돼요. 사용량을 줄이려면 명령창에서 claude 를 실행한 뒤 /model 로 바꿀 수 있어요. 김팀장은 이 설정을 바꾸지 않아요.'),
        ],
      ],
      const SizedBox(height: 20),
      OutlinedButton(onPressed: _busy ? null : () => _post('disable'), child: const Text('끄기')),
    ];
  }

  /// 진단 내용: 버전·경로·옵션·과금 경로 이름·서명·로그인 방식만 (값·토큰·계정 정보 없음)
  Future<void> _copyDiagnostics(Map<String, dynamic> s) async {
    final auth = s['auth'] as Map?;
    final sig = s['signature'] as Map?;
    String list(Object? l) {
      final t = (l as List? ?? const []).join(', ');
      return t.isEmpty ? '없음' : t;
    }

    final text = [
      '[김팀장 Claude Code 진단]',
      '설치: ${s['found'] == true ? '찾음' : '못 찾음'} · ${s['version'] ?? '-'}',
      '경로: ${s['path'] ?? '-'}',
      '빠진 옵션: ${list(s['missing'])}',
      '설치 문제: ${s['toolBlocker'] ?? '없음'}',
      '과금 경로 정지: ${list(s['guardStop'])}',
      '과금 경로 안내: ${list(s['guardNotice'])}',
      '로그인 방식: ${auth?['method'] ?? '-'} · 정상 ${auth?['ok'] == true ? '예' : '아니오'} · 계정 확인 ${auth?['accountKnown'] == true ? '됨' : '안 됨'} · 계정 변경 ${auth?['accountChanged'] == true ? '예' : '아니오'}',
      '만료까지: ${auth?['expiresInMinutes'] == null ? '정보 없음' : '${auth!['expiresInMinutes']}분'}',
      '서명: ${sig == null ? '-' : '${sig['status']}${sig['subject'] == null ? '' : ' · ${sig['subject']}'}'}',
      '켜짐: ${s['enabled'] == true ? '예' : '아니오'} · 점검 통과: ${s['verified'] == true ? '예' : '아니오'} (점검 버전 ${s['verifiedVersion'] ?? '-'})',
      '막힌 이유: ${s['blocker'] ?? '없음'}',
    ].join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('진단 내용을 복사했어요 (값·계정 정보는 들어 있지 않아요)')));
  }
}
