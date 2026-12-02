import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'board.dart';
import 'desktop_setup.dart';
import 'llm.dart';
import 'models.dart';
import 'store.dart';
import 'ui_common.dart';
import 'package:url_launcher/url_launcher.dart';

class TeamScreen extends StatelessWidget {
  const TeamScreen({super.key});
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Store.i,
      builder: (context, _) {
        final ms = Store.i.members;
        return Scaffold(
          appBar: AppBar(title: const TwoLineTitle('AI팀 구성하기', '무료 키 · 구독 계정 연결')),
          body: ListView(padding: const EdgeInsets.all(16), children: [
            const NoteBox('AI김팀장은 추가 비용 없이 써요. 무료 팀원은 무료 키로, 구독 팀원은 이미 구독 중인 계정으로 일해요. 키와 업무 내용은 이 기기와 AI 회사 사이에서만 오가요.',
                icon: Icons.lock_outline),
            const SizedBox(height: 14),
            if (ms.isNotEmpty) ...[
              const Padding(
                  padding: EdgeInsets.only(left: 4, bottom: 8),
                  child: Text('우리 팀', style: TextStyle(fontWeight: FontWeight.w700))),
              CardBox(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Column(children: [
                  for (final m in ms)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Avatar(m),
                      title: Text(m.label),
                      subtitle: Text(channelLabel[m.channel]!, style: const TextStyle(fontSize: 12)),
                      trailing: IconButton(
                        tooltip: '팀에서 내보내기',
                        icon: const Icon(Icons.person_remove_outlined),
                        onPressed: () => _remove(context, m),
                      ),
                      onTap: m.channel == Channel.api
                          ? () => Navigator.push(context,
                              MaterialPageRoute(builder: (_) => AddMemberScreen(provider: m.provider, edit: m)))
                          : () => Navigator.push(context,
                              MaterialPageRoute(builder: (_) => AddSubscriptionScreen(provider: m.provider, edit: m))),
                    ),
                ]),
              ),
              const SizedBox(height: 18),
            ],
            const Padding(
                padding: EdgeInsets.only(left: 4, bottom: 4),
                child: Text('무료 팀원 추가', style: TextStyle(fontWeight: FontWeight.w700))),
            const Padding(
              padding: EdgeInsets.only(left: 4, bottom: 8),
              child: Text('무료 API 키로 앱이 바로 일을 시켜요. PM·심판·정리처럼 자주 일하는 역할에 좋아요.',
                  style: TextStyle(fontSize: 12, color: muted, height: 1.5)),
            ),
            CardBox(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Avatar(Member(id: '', provider: Provider.gemini, label: '', model: '')),
                title: const Text('Gemini (무료 키)'),
                subtitle: const Text('결제 정보 없이 받는 Google AI Studio 키', style: TextStyle(fontSize: 12)),
                trailing: OutlinedButton(
                  onPressed: () => Navigator.push(
                      context, MaterialPageRoute(builder: (_) => const AddMemberScreen(provider: Provider.gemini))),
                  child: const Text('추가'),
                ),
              ),
            ),
            const SizedBox(height: 18),
            const Padding(
                padding: EdgeInsets.only(left: 4, bottom: 4),
                child: Text('구독 팀원 추가', style: TextStyle(fontWeight: FontWeight.w700))),
            const Padding(
              padding: EdgeInsets.only(left: 4, bottom: 8),
              child: Text('이미 구독 중인 계정을 공식 앱에서 그대로 써요. API 요금이 나가지 않아요.',
                  style: TextStyle(fontSize: 12, color: muted, height: 1.5)),
            ),
            CardBox(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Column(children: [
                for (final p in [Provider.claude, Provider.openai, Provider.gemini, Provider.grok, Provider.perplexity])
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Avatar(Member(id: '', provider: p, label: '', model: '')),
                    title: Text(providerInfo[p]!.name),
                    subtitle: Text(
                        p == Provider.claude && Board.i.supportsDesktop
                            ? '데스크톱 앱 연결 · 가장 자동에 가까움'
                            : '직접 전달 · 지시서 복사 → 답 붙여넣기',
                        style: const TextStyle(fontSize: 12)),
                    trailing: OutlinedButton(
                      onPressed: () => Navigator.push(
                          context, MaterialPageRoute(builder: (_) => AddSubscriptionScreen(provider: p))),
                      child: const Text('추가'),
                    ),
                  ),
              ]),
            ),
          ]),
        );
      },
    );
  }

  Future<void> _remove(BuildContext context, Member m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('${m.label}을(를) 팀에서 내보낼까요?'),
        content: Text(m.channel == Channel.api
            ? '이 기기에 저장된 키가 지워져요. 키 자체를 없애려면 해당 회사 콘솔에서도 키를 폐기해 주세요.'
            : '구독 계정에는 아무 변화가 없어요. AI김팀장에서만 빠져요.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('내보내기')),
        ],
      ),
    );
    if (ok == true) await Store.i.removeMember(m.id);
  }
}

/// 구독 팀원 추가 (키 없음)
class AddSubscriptionScreen extends StatefulWidget {
  final Provider provider;
  final Member? edit;
  final bool checkOnly; // 연결 점검만 할 때
  const AddSubscriptionScreen({required this.provider, this.edit, this.checkOnly = false, super.key});
  @override
  State<AddSubscriptionScreen> createState() => _AddSubscriptionScreenState();
}

class _AddSubscriptionScreenState extends State<AddSubscriptionScreen> {
  late final TextEditingController _label;
  late Channel _channel;
  bool _connected = false;
  DateTime? _seen;
  String? _msg;

  ProviderInfo get info => providerInfo[widget.provider]!;
  bool get canDesktop => widget.provider == Provider.claude && Board.i.supportsDesktop;

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    _label = TextEditingController(text: e?.label ?? suggestMemberName(widget.provider, Store.i.members.map((m) => m.label)));
    _channel = e?.channel ?? (canDesktop ? Channel.board : Channel.relay);
    _check();
    _poll = Timer.periodic(const Duration(seconds: 3), (_) => _check());
  }

  Timer? _poll;
  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    if (!canDesktop) return;
    final c = await DesktopSetup.isConnected();
    final seen = await DesktopSetup.lastSeen();
    if (mounted) {
      setState(() {
        _connected = c;
        _seen = seen;
      });
    }
  }

  Future<void> _connect() async {
    final err = await DesktopSetup.connect();
    await _check();
    if (!mounted) return;
    setState(() => _msg = err ?? '연결 설정을 넣었어요. Claude 데스크톱을 완전히 종료(트레이 아이콘에서 종료)한 뒤 다시 켜 주세요.');
  }

  Future<void> _save() async {
    final m = widget.edit ?? Member(id: newId(), provider: widget.provider, label: '', model: '');
    final others = Store.i.members.where((x) => x.id != m.id).map((x) => x.label).toSet();
    var label = _label.text.trim();
    if (label.isEmpty || others.contains(label)) label = suggestMemberName(widget.provider, others);
    m.label = label;
    m.model = '구독 계정';
    m.channel = _channel;
    m.intern = false;
    if (widget.edit == null) Store.i.members.add(m);
    await Store.i.save();
    if (!mounted) return;
    toast(context, '${m.label}이(가) 팀에 합류했어요');
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: TwoLineTitle(widget.checkOnly ? 'Claude 데스크톱 연결 점검' : '${info.name} 구독 팀원', '내 구독 계정 연결 · 추가 비용 없음')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        if (!widget.checkOnly) CardBox(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Avatar(Member(id: '', provider: widget.provider, label: '', model: ''), size: 40),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(info.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                  Text('특기: ${info.strength}', style: const TextStyle(fontSize: 12, color: muted)),
                ]),
              ),
            ]),
            const SizedBox(height: 12),
            TextField(
              controller: _label,
              decoration: InputDecoration(
                labelText: '팀원 별명',
                suffixIcon: IconButton(
                  tooltip: '다른 별명 뽑기',
                  icon: const Icon(Icons.casino_outlined),
                  onPressed: () => setState(() => _label.text = suggestMemberName(
                      widget.provider, Store.i.members.map((m) => m.label),
                      notThis: _label.text)),
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Text('일하는 방식', style: TextStyle(fontWeight: FontWeight.w500)),
            if (canDesktop)
              RadioListTile<Channel>(
                contentPadding: EdgeInsets.zero,
                value: Channel.board,
                groupValue: _channel,
                onChanged: (v) => setState(() => _channel = v!),
                title: const Text('데스크톱 앱 연결 (추천)'),
                subtitle: const Text('Claude 데스크톱에 "김팀장 일감 처리해"라고 하면 일감을 가져가 처리하고 결과를 제출해요.',
                    style: TextStyle(fontSize: 12)),
              ),
            RadioListTile<Channel>(
              contentPadding: EdgeInsets.zero,
              value: Channel.relay,
              groupValue: _channel,
              onChanged: (v) => setState(() => _channel = v!),
              title: const Text('직접 전달'),
              subtitle: Text('지시서를 복사해 ${info.name}에 붙여넣고, 답을 복사해 돌려놓아요.', style: const TextStyle(fontSize: 12)),
            ),
          ]),
        ),
        if (_channel == Channel.board) ...[
          const SizedBox(height: 12),
          CardBox(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(_connected ? Icons.check_circle : Icons.radio_button_unchecked, color: _connected ? green : muted),
                const SizedBox(width: 8),
                Text(_connected ? 'Claude 데스크톱에 연결 설정됨' : 'Claude 데스크톱 연결 필요',
                    style: const TextStyle(fontWeight: FontWeight.w700)),
              ]),
              const SizedBox(height: 6),
              _SeenLine(seen: _seen, connected: _connected, onRefresh: _check),
              const SizedBox(height: 8),
              const Text('1. Claude 데스크톱 앱이 이 PC에 설치되어 있어야 해요 (claude.ai에서 다운로드).\n2. 아래 버튼을 누르면 AI김팀장 업무 게시판을 Claude 데스크톱에 등록해요.\n3. Claude 데스크톱을 완전히 종료했다가 다시 켜세요. 창만 닫으면 안 되고, 작업 표시줄 오른쪽 트레이의 Claude 아이콘 → 종료(Quit)까지 해야 해요.\n4. 다시 켠 Claude에 \"김팀장 일감 처리해\"라고 입력해 보세요. 위 상태가 \"접속 확인됨\"으로 바뀌면 성공이에요.',
                  style: TextStyle(fontSize: 13, height: 1.6)),
              const SizedBox(height: 10),
              SizedBox(width: double.infinity, child: OutlinedButton(onPressed: _connect, child: Text(_connected ? '다시 연결하기' : 'Claude 데스크톱에 연결하기'))),
              if (_msg != null) ...[const SizedBox(height: 8), NoteBox(_msg!)],
              const SizedBox(height: 8),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('자동 연결이 안 되면: 직접 붙여넣기', style: TextStyle(fontSize: 13)),
                children: [
                  const Text('Claude 데스크톱 → 설정 → 개발자 → 설정 편집에서 아래 내용을 넣으세요. 이미 mcpServers가 있으면 그 안에 ai-kim-teamjang 항목만 추가하세요. 스토어판 Claude는 설정 편집 버튼이 엉뚱한 파일을 열 수 있어서 자동 연결을 먼저 권해요.',
                      style: TextStyle(fontSize: 12, color: muted)),
                  const SizedBox(height: 6),
                  SelectableText(DesktopSetup.snippet, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: DesktopSetup.snippet));
                        if (context.mounted) toast(context, '복사했어요');
                      },
                      child: const Text('복사'),
                    ),
                  ),
                ],
              ),
            ]),
          ),
        ],
        const SizedBox(height: 12),
        const NoteBox('구독 팀원은 사람 손을 한 번 거쳐서 무료 팀원보다 느려요. 핵심 작업과 교차검증에 쓰고, PM과 정리는 무료 팀원에게 맡기면 좋아요.'),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
              onPressed: widget.checkOnly ? () => Navigator.pop(context) : _save,
              child: Text(widget.checkOnly ? '닫기' : (widget.edit == null ? '팀에 추가하기' : '저장'))),
        ),
      ),
    );
  }
}

class AddMemberScreen extends StatefulWidget {
  final Provider provider;
  final Member? edit;
  const AddMemberScreen({required this.provider, this.edit, super.key});
  @override
  State<AddMemberScreen> createState() => _AddMemberScreenState();
}

/// 무료 팀원(Gemini 무료 키) 추가.
/// 1) 버튼으로 구글 공식 키 발급 페이지를 열고
/// 2) 사용자가 키를 "복사"만 하면 앱이 클립보드에서 알아서 가져와
/// 3) 쓸 수 있는 모델을 스스로 고르고 면접(연결 테스트)까지 진행한다.
class _AddMemberScreenState extends State<AddMemberScreen> {
  static final _keyPattern = RegExp(r'^AIza[0-9A-Za-z_\-]{30,}$');
  final _key = TextEditingController();
  late final TextEditingController _label;
  final _model = TextEditingController();
  bool _busy = false;
  String? _step; // 진행 상황
  String? _error;
  bool _opened = false;
  Timer? _clip;
  String _lastTried = '';

  ProviderInfo get info => providerInfo[widget.provider]!;
  bool get editing => widget.edit != null;

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    _label = TextEditingController(
        text: e?.label ?? suggestMemberName(widget.provider, Store.i.members.map((m) => m.label)));
    _model.text = e?.model ?? '';
    // 복사한 키를 자동으로 알아챈다
    _clip = Timer.periodic(const Duration(milliseconds: 1200), (_) => _watchClipboard());
  }

  @override
  void dispose() {
    _clip?.cancel();
    super.dispose();
  }

  Future<void> _watchClipboard() async {
    if (_busy || !mounted) return;
    try {
      final d = await Clipboard.getData(Clipboard.kTextPlain);
      final t = d?.text?.trim() ?? '';
      if (t.isEmpty || t == _lastTried || !_keyPattern.hasMatch(t)) return;
      _lastTried = t;
      _key.text = t;
      await Clipboard.setData(const ClipboardData(text: '')); // 키를 클립보드에 남기지 않는다
      if (!mounted) return;
      toast(context, '복사한 키를 찾았어요. 바로 면접을 볼게요');
      await _save();
    } catch (_) {}
  }

  Future<void> _openKeyPage() async {
    final ok = await launchUrl(Uri.parse(info.keyUrl), mode: LaunchMode.externalApplication);
    if (!mounted) return;
    setState(() => _opened = true);
    if (!ok) toast(context, '브라우저를 열지 못했어요. 주소를 복사해서 열어 주세요');
  }

  Future<void> _pasteManually() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final t = d?.text?.trim() ?? '';
    if (t.isEmpty) {
      if (mounted) toast(context, '클립보드가 비어 있어요');
      return;
    }
    _key.text = t;
    await Clipboard.setData(const ClipboardData(text: ''));
    if (mounted) setState(() {});
  }

  Future<void> _save() async {
    final key = _key.text.trim();
    if (!editing && key.isEmpty) {
      setState(() => _error = '아직 키가 없어요. 위 버튼으로 키를 받아 "복사"를 눌러 주세요.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _step = '키 확인하고 일할 모델 고르는 중…';
    });
    final m = widget.edit ?? Member(id: newId(), provider: widget.provider, label: '', model: '');
    final isNew = !editing;
    final others = Store.i.members.where((x) => x.id != m.id).map((x) => x.label).toSet();
    var label = _label.text.trim();
    if (label.isEmpty) label = suggestMemberName(widget.provider, others);
    if (others.contains(label)) label = suggestMemberName(widget.provider, others);
    m.label = label;
    m.intern = true;
    m.channel = Channel.api;
    try {
      final useKey = key.isNotEmpty ? key : (await Store.i.keyOf(m.id) ?? '');
      final chosen = _model.text.trim();
      m.model = chosen.isNotEmpty
          ? chosen
          : (widget.provider == Provider.gemini ? await Llm.geminiPickModel(useKey) : info.defaultModel);
    } on LlmError catch (e) {
      setState(() {
        _busy = false;
        _step = null;
        _error = '면접 실패: ${e.message}';
      });
      return;
    }
    if (isNew) Store.i.members.add(m);
    if (key.isNotEmpty) await Store.i.setKey(m.id, key);
    if (mounted) setState(() => _step = '${m.label} 면접 중… (${m.model})');
    final err = await Llm.interview(m);
    if (!mounted) return;
    if (err != null) {
      if (isNew) {
        Store.i.members.remove(m);
        await Store.i.deleteKey(m.id);
      }
      setState(() {
        _busy = false;
        _step = null;
        _error = '면접 실패: $err';
      });
      return;
    }
    await Store.i.save();
    if (!mounted) return;
    toast(context, '${m.label}이(가) 팀에 합류했어요');
    Navigator.pop(context);
  }

  Widget _stepTitle(String n, String t) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text('$n $t', style: const TextStyle(fontWeight: FontWeight.w700)),
      );

  @override
  Widget build(BuildContext context) {
    final hasKey = _key.text.trim().isNotEmpty;
    return Scaffold(
      appBar: AppBar(title: TwoLineTitle(editing ? '${widget.edit!.label} 정보' : '${info.name} 무료 팀원 초대', '구글 무료 키 · 결제 정보 없음')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        CardBox(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Avatar(Member(id: '', provider: widget.provider, label: '', model: ''), size: 40),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(info.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                  Text('특기: ${info.strength}', style: const TextStyle(fontSize: 12, color: muted)),
                ]),
              ),
            ]),
            const SizedBox(height: 16),
            _stepTitle('①', editing ? '새 키가 필요하면 구글에서 받기' : '구글에서 무료 키 받기'),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _openKeyPage,
                icon: const Icon(Icons.open_in_new, size: 18),
                label: const Text('구글 공식 페이지 열기'),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '구글이 운영하는 공식 주소(aistudio.google.com)가 브라우저에서 열려요.\n'
              '  1) 구글 계정으로 로그인\n'
              '  2) "API 키 만들기(Create API key)" 누르기\n'
              '  3) 만들어진 키 옆의 복사 버튼 누르기',
              style: TextStyle(fontSize: 12.5, color: muted, height: 1.6),
            ),
            const SizedBox(height: 6),
            const NoteBox('결제 정보(카드)는 넣지 마세요. 넣으면 무료가 아니라 유료로 바뀌어요.', warn: true),
            const SizedBox(height: 16),
            _stepTitle('②', '복사하고 이 창으로 돌아오기'),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: const Color(0xFFF1F4F9), borderRadius: BorderRadius.circular(10)),
              child: Row(children: [
                if (!hasKey && !_busy)
                  const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                else
                  Icon(hasKey ? Icons.check_circle : Icons.key, size: 18, color: hasKey ? green : muted),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    hasKey
                        ? '키를 받았어요 (${_key.text.trim().substring(0, 6)}…)'
                        : (_opened ? '키를 복사하면 자동으로 가져올게요…' : '키를 복사하면 자동으로 가져와요. 따로 붙여넣지 않아도 돼요.'),
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ]),
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('자동으로 안 되면: 직접 붙여넣기', style: TextStyle(fontSize: 13)),
              children: [
                TextField(
                  controller: _key,
                  obscureText: true,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    hintText: 'AIza로 시작하는 키',
                    suffixIcon: IconButton(tooltip: '붙여넣기', icon: const Icon(Icons.content_paste), onPressed: _pasteManually),
                  ),
                ),
                const SizedBox(height: 8),
              ],
            ),
            const SizedBox(height: 8),
            _stepTitle('③', '별명 정하기'),
            TextField(
              controller: _label,
              decoration: InputDecoration(
                labelText: '팀원 별명',
                suffixIcon: IconButton(
                  tooltip: '다른 별명 뽑기',
                  icon: const Icon(Icons.casino_outlined),
                  onPressed: () => setState(() => _label.text = suggestMemberName(
                      widget.provider, Store.i.members.map((m) => m.label),
                      notThis: _label.text)),
                ),
              ),
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('고급: 모델 직접 고르기', style: TextStyle(fontSize: 13, color: muted)),
              children: [
                TextField(
                  controller: _model,
                  decoration: const InputDecoration(labelText: '모델 이름', hintText: '비워 두면 쓸 수 있는 가장 좋은 무료 모델을 자동으로 골라요'),
                ),
                const SizedBox(height: 8),
              ],
            ),
            const SizedBox(height: 6),
            const NoteBox('무료 키는 입력 내용이 구글의 모델 개선에 쓰일 수 있어요. 민감한 업무는 구독 팀원에게 맡기세요.'),
          ]),
        ),
        const SizedBox(height: 12),
        if (_step != null) NoteBox(_step!, icon: Icons.hourglass_top),
        if (_error != null) NoteBox(_error!, icon: Icons.error_outline, warn: true),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
            onPressed: _busy ? null : _save,
            child: _busy
                ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(editing ? '면접 다시 보고 저장' : '면접 보고 팀에 추가하기'),
                    const Text('연결 테스트', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w400)),
                  ]),
          ),
        ),
      ),
    );
  }
}


/// Claude 데스크톱이 게시판에 실제로 접속했는지 보여준다.
class _SeenLine extends StatelessWidget {
  final DateTime? seen;
  final bool connected;
  final VoidCallback onRefresh;
  const _SeenLine({required this.seen, required this.connected, required this.onRefresh});
  @override
  Widget build(BuildContext context) {
    String text;
    Color c;
    if (seen != null) {
      text = '접속 확인됨 · Claude 데스크톱이 ${agoText(seen!)} 게시판에 들렀어요';
      c = green;
    } else if (connected) {
      text = '아직 접속 기록이 없어요 · Claude 데스크톱을 완전히 종료했다가 다시 켜 주세요';
      c = const Color(0xFFB4541A);
    } else {
      text = '아직 연결 전이에요';
      c = muted;
    }
    return Row(children: [
      Expanded(child: Text(text, style: TextStyle(fontSize: 12.5, color: c, fontWeight: FontWeight.w600))),
      TextButton(onPressed: onRefresh, child: const Text('다시 확인')),
    ]);
  }
}
