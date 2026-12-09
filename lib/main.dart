import 'package:flutter/material.dart';

import 'board.dart';
import 'kim/kim_home.dart';
import 'models.dart';
import 'store.dart';
import 'ui_common.dart';
import 'ui_meeting.dart';
import 'ui_project.dart';
import 'ui_team.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  Store.i.load();
  Board.i.start();
  runApp(const BossKimApp());
}

class BossKimApp extends StatelessWidget {
  const BossKimApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'AI김팀장',
        debugShowCheckedModeBanner: false,
        theme: appTheme(),
        // PC 창이 넓어도 읽기 좋은 폭으로
        builder: (context, child) => ColoredBox(
          color: ground,
          child: Center(
            child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 980), child: child),
          ),
        ),
        home: const KimHomeScreen(),
      );
}

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Store.i,
      builder: (context, _) {
        final s = Store.i;
        if (!s.loaded) return const Scaffold(body: Center(child: CircularProgressIndicator()));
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
            ]),
          ),
          body: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 24), children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(4, 4, 4, 16),
              child: Text('팀장님, 오늘은\n무슨 일을 시킬까요?',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, height: 1.35)),
            ),
            ListenableBuilder(
              listenable: Board.i,
              builder: (context, _) => Board.i.openBoardCount == 0
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: NoteBox('Claude 데스크톱에 일감 ${Board.i.openBoardCount}개가 기다리고 있어요. Claude 데스크톱에서 "김팀장 일감 처리해"라고 입력하세요.',
                          icon: Icons.inbox_outlined, warn: true),
                    ),
            ),
            _attendance(context),
            const SizedBox(height: 14),
            Row(children: [
              Expanded(
                  child: _bigEntry(context, Icons.forum_outlined, '회의하기', '여러 AI와 같이 대화하고 토론시키기', '그룹채팅',
                      false, () => _needTeam(context, () => Navigator.push(context, MaterialPageRoute(builder: (_) => const MeetingListScreen()))))),
              const SizedBox(width: 12),
              Expanded(
                  child: _bigEntry(context, Icons.work_outline, '프로젝트 만들기', '일을 맡기고 진행 보고받기', 'AI 사무실', true,
                      () => _needTeam(context, () => Navigator.push(context, MaterialPageRoute(builder: (_) => const NewProjectScreen()))))),
            ]),
            const SizedBox(height: 18),
            _projects(context),
            const SizedBox(height: 14),
            CardBox(
              child: Row(children: [
                const Expanded(
                    child: Text.rich(TextSpan(children: [
                  TextSpan(text: '오늘 무료 팀원 사용량 ', style: TextStyle(fontWeight: FontWeight.w700)),
                  TextSpan(text: '무료 한도 안에서', style: TextStyle(fontSize: 11, color: muted)),
                ]))),
                Text(won(s.todayTokens), style: const TextStyle(fontWeight: FontWeight.w700)),
              ]),
            ),
            const SizedBox(height: 6),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: Text('AI김팀장은 추가 비용 없이 무료 키와 구독 계정만 써요', style: TextStyle(fontSize: 11, color: muted)),
            ),
          ]),
        );
      },
    );
  }

  void _needTeam(BuildContext context, VoidCallback go) {
    if (Store.i.members.isEmpty) {
      toast(context, '먼저 AI팀을 구성해 주세요');
      Navigator.push(context, MaterialPageRoute(builder: (_) => const TeamScreen()));
    } else {
      go();
    }
  }

  Widget _attendance(BuildContext context) {
    final ms = Store.i.members;
    return CardBox(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Text.rich(TextSpan(children: [
            TextSpan(text: '출근부 ', style: TextStyle(fontWeight: FontWeight.w700)),
            TextSpan(text: '연결된 AI', style: TextStyle(fontSize: 11, color: muted)),
          ])),
          const Spacer(),
          TextButton(
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TeamScreen())),
              child: Text(ms.isEmpty ? '+ 팀 구성하기' : 'AI팀 관리')),
        ]),
        if (ms.isEmpty)
          const Padding(
            padding: EdgeInsets.only(bottom: 4),
            child: Text('아직 팀원이 없어요. Gemini 무료 키로 첫 팀원을 추가하고, 구독 중인 Claude·ChatGPT를 구독 팀원으로 넣어 보세요.', style: TextStyle(color: muted, fontSize: 13)),
          )
        else
          Wrap(spacing: 14, runSpacing: 10, children: [
            for (final m in ms)
              SizedBox(
                width: 64,
                child: Column(children: [
                  Avatar(m, size: 44),
                  const SizedBox(height: 4),
                  Text(m.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                  Text(m.isExternal ? '구독' : '무료', style: const TextStyle(fontSize: 10, color: muted)),
                ]),
              ),
          ]),
      ]),
    );
  }

  Widget _bigEntry(BuildContext context, IconData icon, String title, String desc, String sub, bool dark, VoidCallback onTap) {
    final fg = dark ? Colors.white : ink;
    return Material(
      color: dark ? navy : Colors.white,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 140),
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, color: fg, size: 30),
            const SizedBox(height: 8),
            Text(title, style: TextStyle(color: fg, fontSize: 17, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(desc, style: TextStyle(color: dark ? const Color(0xFFD5DCEA) : muted, fontSize: 12, height: 1.4)),
            const SizedBox(height: 4),
            Text(sub, style: TextStyle(color: dark ? const Color(0xFFA9B4CB) : const Color(0xFF8A8F99), fontSize: 10)),
          ]),
        ),
      ),
    );
  }

  Widget _projects(BuildContext context) {
    final ps = Store.i.projects.reversed.toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Padding(
          padding: EdgeInsets.only(left: 4),
          child: Text('프로젝트', style: TextStyle(fontWeight: FontWeight.w700)),
        ),
        const Spacer(),
        Text('${ps.length}건', style: const TextStyle(fontSize: 12, color: muted)),
      ]),
      const SizedBox(height: 8),
      if (ps.isEmpty)
        const CardBox(child: Text('진행 중인 프로젝트가 없어요', style: TextStyle(color: muted)))
      else
        for (final p in ps.take(8)) ...[
          _projectCard(context, p),
          const SizedBox(height: 8),
        ],
    ]);
  }

  Widget _projectCard(BuildContext context, Project p) {
    String badge = '';
    Color color = muted;
    switch (p.status) {
      case ProjectStatus.done:
        badge = '결과 도착';
        color = green;
        break;
      case ProjectStatus.planning:
      case ProjectStatus.planned:
        badge = '계획 확인';
        color = orange;
        break;
      case ProjectStatus.running:
        badge = '진행 중';
        color = navy;
        break;
      case ProjectStatus.paused:
        final needs = p.steps.any((s) => s.status == StepStatus.needsMe || s.status == StepStatus.failed);
        badge = needs ? '확인 필요' : '멈춤';
        color = needs ? orange : muted;
        break;
    }
    final total = p.steps.isEmpty ? 1 : p.steps.length;
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => openProject(context, p),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(4)),
                child: Text(badge, style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700)),
              ),
              const SizedBox(width: 8),
              Expanded(child: Text(p.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w500))),
              Text('${p.doneSteps} / ${p.steps.length}단계', style: const TextStyle(fontSize: 12, color: muted)),
            ]),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                  value: p.doneSteps / total, minHeight: 6, color: navy, backgroundColor: const Color(0xFFECEAE4)),
            ),
          ]),
        ),
      ),
    );
  }
}
