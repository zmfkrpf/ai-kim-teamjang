import 'package:flutter/material.dart';

import 'engine.dart';
import 'models.dart';
import 'store.dart';
import 'ui_common.dart';
import 'ui_external.dart';
import 'ui_project.dart';
import 'board.dart';

class MeetingListScreen extends StatelessWidget {
  const MeetingListScreen({super.key});
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Store.i,
      builder: (context, _) {
        final list = Store.i.meetings.reversed.toList();
        return Scaffold(
          appBar: AppBar(title: const TwoLineTitle('회의하기', '그룹채팅')),
          floatingActionButton: FloatingActionButton.extended(
            backgroundColor: navy,
            foregroundColor: Colors.white,
            onPressed: () => newMeeting(context),
            icon: const Icon(Icons.add),
            label: const Text('새 회의'),
          ),
          body: list.isEmpty
              ? const Center(child: Text('아직 회의가 없어요', style: TextStyle(color: muted)))
              : ListView(padding: const EdgeInsets.all(16), children: [
                  for (final m in list)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Material(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(14),
                        child: ListTile(
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                          title: Text(m.title),
                          subtitle: Text(
                              '${m.memberIds.length}명 · 발언 ${m.messages.where((x) => x.role == 'ai').length}개${m.conclusion != null ? ' · 결론 있음' : ''}${m.projectId != null ? ' · 프로젝트 회의' : ''}',
                              style: const TextStyle(fontSize: 12)),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => Navigator.push(
                              context, MaterialPageRoute(builder: (_) => MeetingRoomScreen(meeting: m))),
                        ),
                      ),
                    ),
                ]),
        );
      },
    );
  }
}

/// 새 회의 만들기. projectId가 있으면 프로젝트 회의.
Future<void> newMeeting(BuildContext context,
    {String? title, String? projectId, String? firstMessage, List<String>? memberIds}) async {
  final mt = await showModalBottomSheet<Meeting>(
    context: context,
    isScrollControlled: true,
    backgroundColor: ground,
    builder: (_) => _NewMeetingSheet(title: title, projectId: projectId, memberIds: memberIds),
  );
  if (mt == null || !context.mounted) return;
  if (firstMessage != null) mt.messages.add(Msg(role: 'user', text: firstMessage));
  Store.i.meetings.add(mt);
  await Store.i.save();
  if (!context.mounted) return;
  Navigator.push(context, MaterialPageRoute(builder: (_) => MeetingRoomScreen(meeting: mt, autoStart: firstMessage != null)));
}

class _NewMeetingSheet extends StatefulWidget {
  final String? title;
  final String? projectId;
  final List<String>? memberIds;
  const _NewMeetingSheet({this.title, this.projectId, this.memberIds});
  @override
  State<_NewMeetingSheet> createState() => _NewMeetingSheetState();
}

class _NewMeetingSheetState extends State<_NewMeetingSheet> {
  late final TextEditingController _title = TextEditingController(text: widget.title ?? '');
  late final Set<String> _picked = {...(widget.memberIds ?? Store.i.members.map((m) => m.id))};
  final Map<String, String> _persona = {};

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(widget.projectId != null ? '프로젝트 회의 열기' : '새 회의',
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 12),
            TextField(controller: _title, decoration: const InputDecoration(labelText: '회의 주제')),
            const SizedBox(height: 12),
            const Text('참석자와 성향', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            const Text('같은 AI끼리면 맹점이 비슷해요. 가능하면 다른 회사 AI에 다른 성향을 주세요.',
                style: TextStyle(fontSize: 12, color: muted)),
            const SizedBox(height: 8),
            for (final m in Store.i.members)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _picked.contains(m.id),
                onChanged: (v) => setState(() => v == true ? _picked.add(m.id) : _picked.remove(m.id)),
                secondary: Avatar(m),
                title: Text(m.label),
                subtitle: DropdownButton<String>(
                  value: _persona[m.id] ?? '중립적',
                  isDense: true,
                  underline: const SizedBox(),
                  items: [for (final p in personas.keys) DropdownMenuItem(value: p, child: Text(p))],
                  onChanged: (v) => setState(() => _persona[m.id] = v ?? '중립적'),
                ),
              ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _picked.isEmpty
                    ? null
                    : () {
                        final ids = Store.i.members.where((m) => _picked.contains(m.id)).map((m) => m.id).toList();
                        Navigator.pop(
                            context,
                            Meeting(
                              id: newId(),
                              title: _title.text.trim().isEmpty ? '새 회의' : _title.text.trim(),
                              memberIds: ids,
                              persona: {for (final id in ids) id: _persona[id] ?? '중립적'},
                              projectId: widget.projectId,
                            ));
                      },
                child: const Text('회의 시작'),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class MeetingRoomScreen extends StatefulWidget {
  final Meeting meeting;
  final bool autoStart;
  const MeetingRoomScreen({required this.meeting, this.autoStart = false, super.key});
  @override
  State<MeetingRoomScreen> createState() => _MeetingRoomScreenState();
}

class _MeetingRoomScreenState extends State<MeetingRoomScreen> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _busy = false;
  bool _stop = false;
  Meeting get mt => widget.meeting;

  @override
  void initState() {
    super.initState();
    if (widget.autoStart) WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  void _toBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(_scroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
      }
    });
  }

  Future<void> _send() async {
    final t = _input.text.trim();
    if (t.isEmpty || _busy) return;
    _input.clear();
    mt.messages.add(Msg(role: 'user', text: t));
    await Store.i.save();
    await _run();
  }

  Future<void> _run() async {
    setState(() {
      _busy = true;
      _stop = false;
    });
    _toBottom();
    await MeetingEngine.respond(mt, () {
      if (mounted) setState(() {});
      _toBottom();
    }, cancelled: () => _stop);
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _conclude() async {
    final judgeId = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('누가 결론을 정리할까요?'),
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 24),
            child: Text('발언자 이름을 가리고 정리해요. 참석하지 않은 다른 회사 AI면 더 객관적이에요.',
                style: TextStyle(fontSize: 12, color: muted)),
          ),
          for (final m in Store.i.members)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, m.id),
              child: Row(children: [
                Avatar(m, size: 26),
                const SizedBox(width: 10),
                Text(m.label),
                if (!mt.memberIds.contains(m.id)) ...[const SizedBox(width: 6), const Pill('불참 · 추천')],
              ]),
            ),
        ],
      ),
    );
    if (judgeId == null) return;
    setState(() => _busy = true);
    try {
      await MeetingEngine.conclude(mt, judgeId);
    } catch (e) {
      if (mounted) toast(context, '정리 실패: $e');
    }
    if (mounted) setState(() => _busy = false);
    _toBottom();
  }

  Future<void> _applyToProject() async {
    Project? target;
    if (mt.projectId != null) {
      for (final p in Store.i.projects) {
        if (p.id == mt.projectId) target = p;
      }
    } else {
      final open = Store.i.projects.where((p) => p.status != ProjectStatus.done).toList();
      if (open.isEmpty) {
        toast(context, '진행 중인 프로젝트가 없어요');
        return;
      }
      target = await showDialog<Project>(
        context: context,
        builder: (c) => SimpleDialog(title: const Text('어느 프로젝트에 반영할까요?'), children: [
          for (final p in open) SimpleDialogOption(onPressed: () => Navigator.pop(c, p), child: Text(p.title)),
        ]),
      );
    }
    if (target == null) return;
    await ProjectEngine.applyMeeting(target, mt);
    if (!mounted) return;
    toast(context, '결정 기록에 남기고 다음 단계부터 반영해요');
    openProject(context, target);
  }

  void _makeProject() {
    Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => NewProjectScreen(
                  fromMeeting: mt,
                  initialOrder: '회의 "${mt.title}"의 결론을 바탕으로 진행해 줘.\n\n${mt.conclusion ?? ''}',
                )));
  }

  @override
  Widget build(BuildContext context) {
    final names = mt.memberIds.map((id) => Store.i.member(id)).whereType<Member>().toList();
    return Scaffold(
      appBar: AppBar(
        title: TwoLineTitle('회의하기', '${mt.title} · 참석 ${names.length}명'),
        actions: [
          TextButton(onPressed: _busy || mt.messages.isEmpty ? null : _conclude, child: const Text('결론 정리')),
        ],
      ),
      body: Column(children: [
        SizedBox(
          height: 66,
          child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 12), children: [
            for (final m in names)
              Container(
                width: 96,
                margin: const EdgeInsets.only(right: 8, bottom: 8),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
                child: Row(children: [
                  Avatar(m, size: 26),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
                      Text(m.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                      Text(mt.persona[m.id] ?? '중립적', style: const TextStyle(fontSize: 10, color: muted)),
                    ]),
                  ),
                ]),
              ),
          ]),
        ),
        if (mt.projectId != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: NoteBox('프로젝트 회의예요. 결론을 정리한 뒤 "프로젝트에 반영"을 누르면 결정 기록에 남고 다음 단계에 반영돼요.',
                icon: Icons.work_outline),
          ),
        Expanded(
          child: ListView(controller: _scroll, padding: const EdgeInsets.fromLTRB(12, 4, 12, 12), children: [
            for (final msg in mt.messages) _bubble(msg),
            ExternalTasksPanel(source: 'meeting:${mt.id}'),
            if (_busy) const Padding(padding: EdgeInsets.all(12), child: Center(child: CircularProgressIndicator())),
            if (mt.conclusion != null) _conclusionCard(),
          ]),
        ),
        _composer(names),
      ]),
    );
  }

  Widget _bubble(Msg msg) {
    if (msg.role == 'system') {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Center(child: Text(msg.text, style: const TextStyle(fontSize: 11, color: muted))),
      );
    }
    if (msg.role == 'user') {
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.all(12),
          constraints: const BoxConstraints(maxWidth: 300),
          decoration: const BoxDecoration(
              color: navy, borderRadius: BorderRadius.only(topLeft: Radius.circular(16), topRight: Radius.circular(16), bottomLeft: Radius.circular(16), bottomRight: Radius.circular(4))),
          child: Text(msg.text, style: const TextStyle(color: Colors.white, height: 1.5)),
        ),
      );
    }
    final m = Store.i.member(msg.memberId ?? '');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Avatar(m, size: 28),
        const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${m?.label ?? 'AI'} · ${mt.persona[msg.memberId] ?? '중립적'}', style: const TextStyle(fontSize: 12, color: muted)),
            const SizedBox(height: 4),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: const BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.only(topLeft: Radius.circular(4), topRight: Radius.circular(16), bottomLeft: Radius.circular(16), bottomRight: Radius.circular(16))),
              child: SelectableText(msg.text, style: const TextStyle(height: 1.5)),
            ),
            const SizedBox(height: 2),
            Text(won(msg.tokens), style: const TextStyle(fontSize: 10, color: muted)),
          ]),
        ),
      ]),
    );
  }

  Widget _conclusionCard() => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: CardBox(
          border: navy,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('회의 결론', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            SelectableText(mt.conclusion!, style: const TextStyle(fontSize: 13, height: 1.55)),
            const SizedBox(height: 12),
            if (mt.projectId != null)
              SizedBox(width: double.infinity, child: FilledButton(onPressed: _applyToProject, child: const Text('프로젝트에 반영')))
            else
              Row(children: [
                Expanded(child: OutlinedButton(onPressed: _applyToProject, child: const Text('진행 중 프로젝트에 반영', textAlign: TextAlign.center))),
                const SizedBox(width: 8),
                Expanded(child: FilledButton(onPressed: _makeProject, child: const Text('프로젝트로 만들기', style: TextStyle(fontSize: 14)))),
              ]),
          ]),
        ),
      );

  Widget _composer(List<Member> names) => Container(
        color: Colors.white,
        padding: EdgeInsets.fromLTRB(12, 8, 12, 8 + MediaQuery.of(context).padding.bottom),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(
            height: 32,
            child: ListView(scrollDirection: Axis.horizontal, children: [
              for (final m in names)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ActionChip(
                    label: Text('@${m.label}', style: const TextStyle(fontSize: 12)),
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      _input.text = '@${m.label} ${_input.text}';
                      _input.selection = TextSelection.collapsed(offset: _input.text.length);
                    },
                  ),
                ),
            ]),
          ),
          const SizedBox(height: 6),
          Row(children: [
            Expanded(
              child: TextField(
                controller: _input,
                minLines: 1,
                maxLines: 4,
                decoration: const InputDecoration(hintText: '메시지 또는 @이름', isDense: true),
                onSubmitted: (_) => _send(),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              style: IconButton.styleFrom(backgroundColor: _busy ? ink : navy, minimumSize: const Size(48, 48)),
              tooltip: _busy ? '답변 중단' : '보내기',
              onPressed: _busy
                  ? () async {
                      setState(() => _stop = true);
                      for (final t in Board.i.openFor('meeting:${mt.id}')) {
                        await Board.i.cancel(t.id);
                      }
                    }
                  : _send,
              icon: Icon(_busy ? Icons.stop : Icons.send, color: Colors.white),
            ),
          ]),
        ]),
      );
}
