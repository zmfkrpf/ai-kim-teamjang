import 'package:flutter/material.dart';

import 'engine.dart';
import 'models.dart';
import 'store.dart';
import 'ui_common.dart';
import 'ui_external.dart';
import 'ui_meeting.dart';

void openProject(BuildContext context, Project p) {
  final planning = p.status == ProjectStatus.planning || p.status == ProjectStatus.planned;
  Navigator.push(
      context, MaterialPageRoute(builder: (_) => planning ? PlanScreen(project: p) : ProjectRoomScreen(project: p)));
}

// ───────────── 3 · 프로젝트 만들기 ─────────────

class NewProjectScreen extends StatefulWidget {
  final Meeting? fromMeeting;
  final String? initialOrder;
  const NewProjectScreen({this.fromMeeting, this.initialOrder, super.key});
  @override
  State<NewProjectScreen> createState() => _NewProjectScreenState();
}

class _NewProjectScreenState extends State<NewProjectScreen> {
  late final TextEditingController _order = TextEditingController(text: widget.initialOrder ?? '');
  String _output = '표 + 한 장 요약';
  late String _pmId = _defaultPm();
  bool _busy = false;
  String? _error;
  String? _pendingId;

  static const outputs = ['표 + 한 장 요약', '보고서', '체크리스트', 'PM이 정하기'];

  String _defaultPm() {
    final ms = Store.i.members;
    // PM은 자주 일하므로 무료 팀원을 우선한다
    final free = ms.where((m) => !m.isExternal);
    return (free.isNotEmpty ? free.first : ms.first).id;
  }

  Future<void> _go() async {
    final order = _order.text.trim();
    if (order.isEmpty) {
      setState(() => _error = '무엇을 맡길지 적어 주세요');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final p = Project(
      id: newId(),
      title: order.length > 20 ? '${order.substring(0, 20)}…' : order,
      order: order,
      outputKind: _output,
      pmId: _pmId,
      fromMeetingId: widget.fromMeeting?.id,
    );
    setState(() => _pendingId = p.id);
    try {
      await ProjectEngine.makePlan(p);
      Store.i.projects.add(p);
      await Store.i.save();
      if (!mounted) return;
      Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => PlanScreen(project: p)));
    } catch (e) {
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final pm = Store.i.member(_pmId);
    return Scaffold(
      appBar: AppBar(title: const TwoLineTitle('프로젝트 만들기', 'AI 사무실')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        if (widget.fromMeeting != null) ...[
          NoteBox('회의 "${widget.fromMeeting!.title}"의 결론을 PM에게 함께 넘겨요.', icon: Icons.forum_outlined),
          const SizedBox(height: 12),
        ],
        const Text('무엇을 맡길까요?', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        TextField(
          controller: _order,
          minLines: 4,
          maxLines: 10,
          decoration: const InputDecoration(hintText: '예: 신제품 출시 일정과 체크리스트를 짜줘'),
        ),
        const SizedBox(height: 18),
        const Text('받고 싶은 결과물', style: TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final o in outputs)
            ChoiceChip(label: Text(o), selected: _output == o, onSelected: (_) => setState(() => _output = o)),
        ]),
        const SizedBox(height: 18),
        CardBox(
          child: Row(children: [
            Avatar(pm),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('PM ${pm?.label ?? ''}', style: const TextStyle(fontWeight: FontWeight.w500)),
                const Text('업무를 나누고 담당을 정해 계획안을 먼저 보여드려요', style: TextStyle(fontSize: 12, color: muted)),
              ]),
            ),
            PopupMenuButton<String>(
              tooltip: 'PM 바꾸기',
              onSelected: (v) => setState(() => _pmId = v),
              itemBuilder: (_) => [for (final m in Store.i.members) PopupMenuItem(value: m.id, child: Text(m.label))],
              child: const Padding(padding: EdgeInsets.all(8), child: Text('PM 바꾸기', style: TextStyle(color: navy))),
            ),
          ]),
        ),
        const SizedBox(height: 12),
        if (_error != null) NoteBox(_error!, icon: Icons.error_outline, warn: true),
        if (_busy && _pendingId != null) ExternalTasksPanel(source: 'project:$_pendingId'),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
            onPressed: _busy ? null : _go,
            child: _busy
                ? const Row(mainAxisSize: MainAxisSize.min, children: [
                    SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
                    SizedBox(width: 10),
                    Text('PM이 계획을 짜는 중…'),
                  ])
                : const Column(mainAxisSize: MainAxisSize.min, children: [
                    Text('PM에게 맡기기'),
                    Text('아직 시작하지 않아요 · 계획안부터 받아봐요', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w400)),
                  ]),
          ),
        ),
      ),
    );
  }
}

// ───────────── 3-1 · 진행 계획안 ─────────────

class PlanScreen extends StatefulWidget {
  final Project project;
  const PlanScreen({required this.project, super.key});
  @override
  State<PlanScreen> createState() => _PlanScreenState();
}

class _PlanScreenState extends State<PlanScreen> {
  final _fix = TextEditingController();
  bool _busy = false;
  Project get p => widget.project;

  Future<void> _replan() async {
    final fb = _fix.text.trim();
    if (fb.isEmpty) {
      toast(context, '바꿀 점을 적어 주세요');
      return;
    }
    setState(() => _busy = true);
    try {
      await ProjectEngine.makePlan(p, feedback: fb);
      p.decisions.add(Decision(text: '계획 수정 요청', reason: fb));
      _fix.clear();
    } catch (e) {
      if (mounted) toast(context, '$e');
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _changeOwner(WorkStep s, Assignment a) async {
    final id = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(title: const Text('담당 바꾸기'), children: [
        for (final m in Store.i.members)
          SimpleDialogOption(
              onPressed: () => Navigator.pop(c, m.id),
              child: Row(children: [Avatar(m, size: 24), const SizedBox(width: 10), Text(m.label)])),
      ]),
    );
    if (id == null) return;
    setState(() => a.memberId = id);
    await Store.i.save();
  }

  void _start() {
    p.decisions.add(Decision(text: '계획안 승인', reason: '${p.steps.length}단계로 진행'));
    p.status = ProjectStatus.running;
    Store.i.save();
    Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => ProjectRoomScreen(project: p, autoRun: true)));
  }

  @override
  Widget build(BuildContext context) {
    final pm = Store.i.member(p.pmId);
    return Scaffold(
      appBar: AppBar(title: TwoLineTitle('진행 계획안', '${p.title} · PM ${pm?.label ?? ''} 작성')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Avatar(pm),
          const SizedBox(width: 10),
          Expanded(
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: const BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.only(topRight: Radius.circular(16), bottomLeft: Radius.circular(16), bottomRight: Radius.circular(16), topLeft: Radius.circular(4))),
              child: Text('${p.planNote ?? '계획을 짰어요.'} 이렇게 진행해도 될까요?', style: const TextStyle(height: 1.5)),
            ),
          ),
        ]),
        const SizedBox(height: 14),
        CardBox(
          color: navy,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('받으실 결과물', style: TextStyle(fontSize: 12, color: Color(0xFFC9D3E8))),
            const SizedBox(height: 4),
            Text(p.finalDeliverable, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, height: 1.4)),
          ]),
        ),
        const SizedBox(height: 14),
        const Padding(
            padding: EdgeInsets.only(left: 4, bottom: 8),
            child: Text('누가 무엇을 하나요 · 얼굴을 누르면 담당을 바꿔요', style: TextStyle(fontWeight: FontWeight.w700))),
        CardBox(
          child: Column(children: [
            for (var i = 0; i < p.steps.length; i++) ...[
              _stepTile(i, p.steps[i]),
              if (p.steps[i].checkpoint) _meRow(),
            ],
          ]),
        ),
        const SizedBox(height: 14),
        TextField(
          controller: _fix,
          decoration: const InputDecoration(labelText: '바꿀 점이 있으면 말해 주세요', hintText: '예: 조사는 Gemini도 같이 해줘'),
        ),
        if (_busy) ExternalTasksPanel(source: 'project:${p.id}'),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Row(children: [
            Expanded(
                child: OutlinedButton(
                    onPressed: _busy ? null : _replan,
                    style: OutlinedButton.styleFrom(minimumSize: const Size(64, 52)),
                    child: const Text('다시 짜기'))),
            const SizedBox(width: 8),
            Expanded(
              flex: 2,
              child: FilledButton(
                onPressed: _busy || p.steps.isEmpty ? null : _start,
                child: _busy
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Text('이대로 시작'),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _stepTile(int i, WorkStep s) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          CircleAvatar(
              radius: 12,
              backgroundColor: navy,
              child: Text('${i + 1}', style: const TextStyle(fontSize: 12, color: Colors.white, fontWeight: FontWeight.w700))),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(child: Text(s.title, style: const TextStyle(fontWeight: FontWeight.w500))),
                modePill(s.mode),
              ]),
              const SizedBox(height: 6),
              for (final a in s.assignments)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    GestureDetector(onTap: () => _changeOwner(s, a), child: Avatar(Store.i.member(a.memberId), size: 24)),
                    const SizedBox(width: 8),
                    Expanded(child: Text(a.task, style: const TextStyle(fontSize: 13, color: Color(0xFF2E3440), height: 1.4))),
                  ]),
                ),
              if (s.deliverable.isNotEmpty)
                Text('→ ${s.deliverable}', style: const TextStyle(fontSize: 12, color: Color(0xFF1E4F8F))),
            ]),
          ),
        ]),
      );

  Widget _meRow() => const Padding(
        padding: EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          MeBadge(size: 24),
          SizedBox(width: 10),
          Text('팀장님 확인', style: TextStyle(color: Color(0xFF9A3412), fontWeight: FontWeight.w700)),
        ]),
      );
}

// ───────────── 4 · 프로젝트 방 ─────────────

class ProjectRoomScreen extends StatefulWidget {
  final Project project;
  final bool autoRun;
  const ProjectRoomScreen({required this.project, this.autoRun = false, super.key});
  @override
  State<ProjectRoomScreen> createState() => _ProjectRoomScreenState();
}

class _ProjectRoomScreenState extends State<ProjectRoomScreen> {
  Project get p => widget.project;

  @override
  void initState() {
    super.initState();
    if (widget.autoRun) WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  void _run() {
    ProjectEngine.run(p, () {
      if (mounted) setState(() {});
    });
    setState(() {});
  }

  Future<void> _approve(WorkStep s) async {
    await ProjectEngine.approve(p, s);
    _run();
  }

  Future<void> _redo(WorkStep s) async {
    final c = TextEditingController();
    final fb = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('다시 시키기'),
        content: TextField(controller: c, decoration: const InputDecoration(hintText: '무엇을 고쳐야 하나요?'), maxLines: 3),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.pop(d, c.text.trim()), child: const Text('다시 시키기')),
        ],
      ),
    );
    if (fb == null) return;
    await ProjectEngine.redo(p, s, fb);
    _run();
  }

  void _meeting(WorkStep s) {
    newMeeting(context,
        title: '${p.title} · ${s.title}',
        projectId: p.id,
        memberIds: {for (final a in s.assignments) a.memberId}.toList(),
        firstMessage: '프로젝트 "${p.title}"의 "${s.title}" 단계 결과를 두고 회의합시다. 의견이 다른 부분을 정리하고 어떻게 할지 제안해 주세요.\n\n단계 결과:\n${s.result ?? ''}');
  }

  @override
  Widget build(BuildContext context) {
    final running = ProjectEngine.isRunning(p.id);
    final cur = p.current;
    String sub;
    if (p.status == ProjectStatus.done) {
      sub = '프로젝트 · 완료';
    } else {
      sub = '프로젝트 · ${p.doneSteps + (cur == null ? 0 : 1)} / ${p.steps.length}단계${running ? ' · 진행 중' : ''}';
    }
    return DefaultTabController(
      length: 3,
      initialIndex: p.status == ProjectStatus.done ? 1 : 0,
      child: Scaffold(
        appBar: AppBar(
          title: TwoLineTitle(p.title, sub),
          bottom: TabBar(
            labelColor: navy,
            indicatorColor: navy,
            unselectedLabelColor: muted,
            tabs: [
              const Tab(text: '진행'),
              Tab(text: '결과물 ${p.steps.where((s) => s.result != null).length + (p.finalResult != null ? 1 : 0)}'),
              Tab(text: '결정 기록 ${p.decisions.length}'),
            ],
          ),
        ),
        body: TabBarView(children: [_progress(running), _outputs(), _decisions()]),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: p.status == ProjectStatus.done
                ? FilledButton(
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TextViewer('최종 결과물', p.finalResult ?? ''))),
                    child: const Text('최종 결과물 보기'))
                : running
                    ? OutlinedButton.icon(
                        onPressed: () {
                          ProjectEngine.stop(p.id);
                          setState(() {});
                        },
                        icon: const Icon(Icons.pause),
                        label: const Text('지금 단계 끝나면 멈추기'))
                    : (cur != null && (cur.status == StepStatus.waiting))
                        ? FilledButton(onPressed: _run, child: const Text('이어서 진행'))
                        : const SizedBox.shrink(),
          ),
        ),
      ),
    );
  }

  Widget _progress(bool running) {
    final cur = p.current;
    return ListView(padding: const EdgeInsets.all(16), children: [
      CardBox(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(
              p.status == ProjectStatus.done
                  ? '모든 단계 완료'
                  : cur == null
                      ? '마무리 중'
                      : '${p.steps.indexOf(cur) + 1}단계 · ${cur.title}',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 10),
          Row(children: [
            for (final s in p.steps)
              Expanded(
                child: Container(
                  height: 8,
                  margin: const EdgeInsets.only(right: 4),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(4),
                    color: s.status == StepStatus.done
                        ? green
                        : s.status == StepStatus.running
                            ? navy
                            : s.status == StepStatus.needsMe || s.status == StepStatus.failed
                                ? orange
                                : const Color(0xFFE4E2DC),
                  ),
                ),
              ),
          ]),
          const SizedBox(height: 8),
          Text('사용량 ${won(p.tokens)}', style: const TextStyle(fontSize: 12, color: muted)),
        ]),
      ),
      const SizedBox(height: 12),
      ExternalTasksPanel(source: 'project:${p.id}'),
      if (cur != null && cur.status == StepStatus.running) _working(cur),
      if (cur != null && (cur.status == StepStatus.needsMe || cur.status == StepStatus.failed)) _myTurn(cur),
      if (running) ...[
        const SizedBox(height: 12),
        const NoteBox('이 버전은 앱을 켜 둔 동안 진행돼요. 화면을 꺼도 되지만 앱을 완전히 닫으면 멈추고, 다시 열면 "이어서 진행"할 수 있어요.'),
      ],
      const SizedBox(height: 12),
      const Padding(
          padding: EdgeInsets.only(left: 4, bottom: 8), child: Text('전체 단계', style: TextStyle(fontWeight: FontWeight.w700))),
      CardBox(
        child: Column(children: [
          for (var i = 0; i < p.steps.length; i++)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: _statusIcon(p.steps[i].status),
              title: Text('${i + 1}. ${p.steps[i].title}'),
              subtitle: Row(children: [
                for (final a in p.steps[i].assignments)
                  Padding(padding: const EdgeInsets.only(right: 4, top: 4), child: Avatar(Store.i.member(a.memberId), size: 20)),
                const SizedBox(width: 4),
                modePill(p.steps[i].mode),
              ]),
            ),
        ]),
      ),
    ]);
  }

  Widget _statusIcon(StepStatus s) {
    switch (s) {
      case StepStatus.done:
        return const Icon(Icons.check_circle, color: green);
      case StepStatus.running:
        return const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2));
      case StepStatus.needsMe:
        return const MeBadge(size: 24);
      case StepStatus.failed:
        return const Icon(Icons.error, color: orange);
      case StepStatus.waiting:
        return const Icon(Icons.radio_button_unchecked, color: Color(0xFFB5BAC4));
    }
  }

  Widget _working(WorkStep s) => CardBox(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('지금 일하는 중', style: TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          for (final a in s.assignments)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(children: [
                Avatar(Store.i.member(a.memberId), size: 28),
                const SizedBox(width: 10),
                Expanded(child: Text(a.task, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13))),
                const SizedBox(width: 8),
                a.output == null
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.check, color: green, size: 18),
              ]),
            ),
        ]),
      );

  Widget _myTurn(WorkStep s) {
    final failed = s.status == StepStatus.failed;
    return CardBox(
      border: orange,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const MeBadge(size: 24),
          const SizedBox(width: 8),
          Text(failed ? '내 차례 · 문제가 생겼어요' : '내 차례 · "${s.title}" 결과 확인',
              style: const TextStyle(color: Color(0xFF9A3412), fontWeight: FontWeight.w700)),
        ]),
        const SizedBox(height: 10),
        Text(s.result ?? '', maxLines: 8, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, height: 1.5)),
        TextButton(
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TextViewer(s.title, s.result ?? ''))),
            child: const Text('전체 보기')),
        if (failed)
          FilledButton(onPressed: () => _redo(s), child: const Text('다시 시도'))
        else ...[
          Row(children: [
            Expanded(child: OutlinedButton(onPressed: () => _redo(s), child: const Text('다시 시키기'))),
            const SizedBox(width: 8),
            Expanded(child: OutlinedButton(onPressed: () => _meeting(s), child: const Text('회의로 논의'))),
          ]),
          const SizedBox(height: 8),
          SizedBox(width: double.infinity, child: FilledButton(onPressed: () => _approve(s), child: const Text('확인 완료, 다음 단계로'))),
        ],
      ]),
    );
  }

  Widget _outputs() {
    final items = <Widget>[];
    if (p.finalResult != null) {
      items.add(_outputTile('최종 결과물', p.finalDeliverable, p.finalResult!, highlight: true));
    }
    for (final s in p.steps) {
      if (s.result == null) continue;
      items.add(_outputTile(s.deliverable.isEmpty ? s.title : s.deliverable,
          '${s.title} · ${s.assignments.map((a) => Store.i.member(a.memberId)?.label ?? '').toSet().join(', ')}', s.result!));
      if (s.mode != Mode.split || s.assignments.length > 1) {
        for (final a in s.assignments) {
          if (a.output == null) continue;
          items.add(Padding(
            padding: const EdgeInsets.only(left: 16),
            child: _outputTile('${Store.i.member(a.memberId)?.label ?? ''}의 ${s.mode == Mode.relay && s.assignments.indexOf(a) == 1 ? '검토 의견' : '작업'}', '각자 안 보기', a.output!),
          ));
        }
      }
    }
    if (items.isEmpty) {
      return const Center(child: Text('아직 나온 결과물이 없어요', style: TextStyle(color: muted)));
    }
    return ListView(padding: const EdgeInsets.all(16), children: [
      for (final w in items) Padding(padding: const EdgeInsets.only(bottom: 8), child: w),
      const SizedBox(height: 4),
      const Text('결과물은 이 폰에만 저장돼요. 열어서 복사해 문서나 메신저로 옮길 수 있어요.', style: TextStyle(fontSize: 12, color: muted)),
    ]);
  }

  Widget _outputTile(String title, String sub, String text, {bool highlight = false}) => Material(
        color: highlight ? navy : Colors.white,
        borderRadius: BorderRadius.circular(14),
        child: ListTile(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: Text(title, style: TextStyle(fontWeight: FontWeight.w500, color: highlight ? Colors.white : ink)),
          subtitle: Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: highlight ? const Color(0xFFC9D3E8) : muted)),
          trailing: Text('열기', style: TextStyle(color: highlight ? Colors.white : navy)),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TextViewer(title, text))),
        ),
      );

  Widget _decisions() {
    if (p.decisions.isEmpty) {
      return const Center(child: Text('아직 결정한 것이 없어요', style: TextStyle(color: muted)));
    }
    final list = p.decisions.reversed.toList();
    return ListView(padding: const EdgeInsets.all(16), children: [
      for (final d in list)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: CardBox(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Text('${d.at.month}월 ${d.at.day}일 ${d.at.hour.toString().padLeft(2, '0')}:${d.at.minute.toString().padLeft(2, '0')}',
                    style: const TextStyle(fontSize: 11, color: muted)),
                const SizedBox(width: 6),
                if (d.fromMeeting) const Pill('회의 결과 반영', bg: Color(0xFFEEF2F9), fg: navy),
              ]),
              const SizedBox(height: 4),
              Text(d.text, style: const TextStyle(fontWeight: FontWeight.w500)),
              if (d.reason.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(d.reason, style: const TextStyle(fontSize: 12, color: muted)),
              ],
            ]),
          ),
        ),
    ]);
  }
}
