import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
          appBar: AppBar(title: const TwoLineTitle('AI팀 구성하기', 'API 키 연결')),
          body: ListView(padding: const EdgeInsets.all(16), children: [
            const NoteBox('키는 이 폰을 떠나지 않아요. 폰에서 각 AI 회사로 바로 연결되고 운영자 서버는 거치지 않아요.',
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
                      subtitle: Text('${m.model} · ${m.intern ? '인턴(무료 키)' : '정규직(유료 키)'}',
                          style: const TextStyle(fontSize: 12)),
                      trailing: IconButton(
                        tooltip: '팀에서 내보내기',
                        icon: const Icon(Icons.person_remove_outlined),
                        onPressed: () => _remove(context, m),
                      ),
                      onTap: () => Navigator.push(
                          context, MaterialPageRoute(builder: (_) => AddMemberScreen(provider: m.provider, edit: m))),
                    ),
                ]),
              ),
              const SizedBox(height: 18),
            ],
            const Padding(
                padding: EdgeInsets.only(left: 4, bottom: 4),
                child: Text('팀원 추가하기', style: TextStyle(fontWeight: FontWeight.w700))),
            const Padding(
              padding: EdgeInsets.only(left: 4, bottom: 8),
              child: Text('유료 AI는 각 회사에 유료 계정(충전)이 있어야 해요. 요금은 AI김팀장이 아니라 그 회사에 직접 내요.',
                  style: TextStyle(fontSize: 12, color: muted, height: 1.5)),
            ),
            CardBox(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Column(children: [
                for (final p in Provider.values)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Avatar(Member(id: '', provider: p, label: '', model: '')),
                    title: Text(providerInfo[p]!.name),
                    subtitle: Text(
                        '${providerInfo[p]!.hasFreeTier ? '무료로 시작 가능 · ' : ''}특기: ${providerInfo[p]!.strength}',
                        style: const TextStyle(fontSize: 12)),
                    trailing: OutlinedButton(
                      onPressed: () => Navigator.push(
                          context, MaterialPageRoute(builder: (_) => AddMemberScreen(provider: p))),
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
        content: const Text('이 폰에 저장된 키가 지워져요. 키 자체를 없애려면 해당 회사 콘솔에서도 키를 폐기해 주세요.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('내보내기')),
        ],
      ),
    );
    if (ok == true) await Store.i.removeMember(m.id);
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
    _intern = e?.intern ?? info.hasFreeTier;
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
      appBar: AppBar(title: TwoLineTitle(editing ? '${widget.edit!.label} 정보' : '${info.name} 팀에 추가', 'API 키 연결')),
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
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _intern,
              onChanged: (v) => setState(() => _intern = v),
              title: const Text('인턴 (무료 키)'),
              subtitle: const Text('무료 키는 입력 내용이 모델 개선에 쓰일 수 있어요', style: TextStyle(fontSize: 12)),
            ),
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
