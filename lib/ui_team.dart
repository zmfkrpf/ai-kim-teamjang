import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'board.dart';
import 'desktop_setup.dart';
import 'llm.dart';
import 'models.dart';
import 'store.dart';
import 'ui_common.dart';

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
  const AddSubscriptionScreen({required this.provider, this.edit, super.key});
  @override
  State<AddSubscriptionScreen> createState() => _AddSubscriptionScreenState();
}

class _AddSubscriptionScreenState extends State<AddSubscriptionScreen> {
  late final TextEditingController _label;
  late Channel _channel;
  bool _connected = false;
  String? _msg;

  ProviderInfo get info => providerInfo[widget.provider]!;
  bool get canDesktop => widget.provider == Provider.claude && Board.i.supportsDesktop;

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    _label = TextEditingController(text: e?.label ?? '${info.name}-구독');
    _channel = e?.channel ?? (canDesktop ? Channel.board : Channel.relay);
    _check();
  }

  Future<void> _check() async {
    if (!canDesktop) return;
    final c = await DesktopSetup.isConnected();
    if (mounted) setState(() => _connected = c);
  }

  Future<void> _connect() async {
    final err = await DesktopSetup.connect();
    await _check();
    if (!mounted) return;
    setState(() => _msg = err ?? '연결 설정을 넣었어요. Claude 데스크톱을 완전히 종료(트레이 아이콘에서 종료)한 뒤 다시 켜 주세요.');
  }

  Future<void> _save() async {
    final m = widget.edit ?? Member(id: newId(), provider: widget.provider, label: '', model: '');
    m.label = _label.text.trim().isEmpty ? '${info.name}-구독' : _label.text.trim();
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
      appBar: AppBar(title: TwoLineTitle('${info.name} 구독 팀원', '내 구독 계정 연결 · 추가 비용 없음')),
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
            const SizedBox(height: 12),
            TextField(controller: _label, decoration: const InputDecoration(labelText: '팀원 이름')),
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
              const SizedBox(height: 8),
              const Text('1. Claude 데스크톱 앱이 이 PC에 설치되어 있어야 해요 (claude.ai에서 다운로드).\n2. 아래 버튼을 누르면 AI김팀장 업무 게시판을 Claude 데스크톱에 등록해요.\n3. Claude 데스크톱을 완전히 종료했다가 다시 켜세요.\n4. Claude 입력창의 도구(커넥터) 목록에 ai-kim-teamjang이 보이면 성공이에요.',
                  style: TextStyle(fontSize: 13, height: 1.6)),
              const SizedBox(height: 10),
              SizedBox(width: double.infinity, child: OutlinedButton(onPressed: _connect, child: Text(_connected ? '다시 연결하기' : 'Claude 데스크톱에 연결하기'))),
              if (_msg != null) ...[const SizedBox(height: 8), NoteBox(_msg!)],
              const SizedBox(height: 8),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('자동 연결이 안 되면: 직접 붙여넣기', style: TextStyle(fontSize: 13)),
                children: [
                  const Text('Claude 데스크톱 → 설정 → 개발자 → 설정 편집에서 아래 내용을 넣으세요. 이미 mcpServers가 있으면 그 안에 ai-kim-teamjang 항목만 추가하세요.',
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
          child: FilledButton(onPressed: _save, child: Text(widget.edit == null ? '팀에 추가하기' : '저장')),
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

class _AddMemberScreenState extends State<AddMemberScreen> {
  late final TextEditingController _key = TextEditingController();
  late final TextEditingController _label;
  late final TextEditingController _model;
  late bool _intern;
  bool _busy = false;
  String? _error;

  ProviderInfo get info => providerInfo[widget.provider]!;

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    final sameCount = Store.i.members.where((m) => m.provider == widget.provider).length;
    _label = TextEditingController(text: e?.label ?? (sameCount == 0 ? info.name : '${info.name}-${sameCount + 1}'));
    _model = TextEditingController(text: e?.model ?? info.defaultModel);
    _intern = true;
  }

  Future<void> _paste() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final t = d?.text?.trim() ?? '';
    if (t.isEmpty) return;
    _key.text = t;
    await Clipboard.setData(const ClipboardData(text: '')); // 붙여넣은 뒤 클립보드 비우기
    if (mounted) toast(context, '붙여넣고 클립보드를 비웠어요');
  }

  Future<void> _save() async {
    final key = _key.text.trim();
    if (widget.edit == null && key.isEmpty) {
      setState(() => _error = '키를 붙여넣어 주세요');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final m = widget.edit ??
        Member(id: newId(), provider: widget.provider, label: '', model: '');
    m.label = _label.text.trim().isEmpty ? info.name : _label.text.trim();
    m.model = _model.text.trim().isEmpty ? info.defaultModel : _model.text.trim();
    m.intern = _intern;
    m.channel = Channel.api;
    final isNew = widget.edit == null;
    if (isNew) {
      Store.i.members.add(m);
    }
    if (key.isNotEmpty) await Store.i.setKey(m.id, key);
    final err = await Llm.interview(m);
    if (!mounted) return;
    if (err != null) {
      if (isNew) {
        Store.i.members.remove(m);
        await Store.i.deleteKey(m.id);
      }
      setState(() {
        _busy = false;
        _error = '면접 실패: $err';
      });
      return;
    }
    await Store.i.save();
    if (!mounted) return;
    toast(context, '${m.label}이(가) 팀에 합류했어요');
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.edit != null;
    return Scaffold(
      appBar: AppBar(title: TwoLineTitle(editing ? '${widget.edit!.label} 정보' : '${info.name} 무료 팀원 추가', '무료 API 키 연결')),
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
            const SizedBox(height: 14),
            const Text('① 이력서 받으러 가기', style: TextStyle(fontWeight: FontWeight.w500)),
            const SizedBox(height: 4),
            SelectableText('아래 주소에서 키를 발급받아 복사해 오세요.\n${info.keyUrl}',
                style: const TextStyle(fontSize: 12, color: muted, height: 1.5)),
            const SizedBox(height: 14),
            Text(editing ? '② 키 바꾸기 (비워두면 그대로)' : '② 받은 이력서 붙여넣기 (API 키)',
                style: const TextStyle(fontWeight: FontWeight.w500)),
            const SizedBox(height: 6),
            TextField(
              controller: _key,
              obscureText: true,
              decoration: InputDecoration(
                hintText: '키 붙여넣기',
                suffixIcon: IconButton(tooltip: '붙여넣기', icon: const Icon(Icons.content_paste), onPressed: _paste),
              ),
            ),
            const SizedBox(height: 14),
            const Text('③ 이름과 모델', style: TextStyle(fontWeight: FontWeight.w500)),
            const SizedBox(height: 6),
            TextField(controller: _label, decoration: const InputDecoration(labelText: '팀원 이름 (예: Claude-회사)')),
            const SizedBox(height: 8),
            TextField(controller: _model, decoration: const InputDecoration(labelText: '모델 이름')),
            const SizedBox(height: 4),
            const Text('모델 이름은 각 회사 문서에서 최신 이름으로 바꿀 수 있어요', style: TextStyle(fontSize: 11, color: muted)),
            const SizedBox(height: 10),
            const NoteBox('무료 키는 입력 내용이 모델 개선에 쓰일 수 있어요. 민감한 업무는 구독 팀원에게 맡기세요.', warn: true),
          ]),
        ),
        const SizedBox(height: 12),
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
