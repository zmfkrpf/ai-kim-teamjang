import 'dart:async';

import 'board.dart';
import 'llm.dart';
import 'models.dart';
import 'store.dart';

const _baseRules = '''
- 한국어로 답한다. 사용자는 "팀장님"이다.
- 확인된 사실, 추정, 미확인을 구분해 표시하고, 가능하면 근거를 붙인다.
- 같아 보이는 날짜·숫자를 섞지 않는다.
- 사람이 판단해야 할 것은 임의로 결론 내지 말고 "확인 필요"로 따로 적는다.
- 공정하고 객관적으로 판단한다.''';

String memberSystem(Member m, {String? persona, String role = '팀원'}) {
  final p = persona == null ? '' : '\n- 당신의 성향: $persona — ${personas[persona] ?? ''}';
  return '너는 "AI김팀장" 앱의 AI $role "${m.label}"이다.$_baseRules$p';
}

String _clip(String s, [int max = 6000]) =>
    s.length <= max ? s : '${s.substring(0, max)}\n…(이하 생략)';


/// 팀원에게 일을 시키는 단일 창구.
/// 무료 팀원은 API로 바로, 구독 팀원은 업무 게시판에 일감을 올리고 결과를 기다린다.
class Worker {
  static Future<LlmReply> ask(Member m,
      {required String system,
      required List<ChatTurn> turns,
      int maxTokens = 1500,
      required String source,
      required String title,
      bool Function()? cancelled}) async {
    if (!m.isExternal) {
      return Llm.ask(m, system: system, turns: turns, maxTokens: maxTokens);
    }
    final body = StringBuffer()
      ..writeln('[역할과 규칙]')
      ..writeln(system)
      ..writeln();
    for (final t in turns) {
      body.writeln(t.role == 'user' ? '[요청]' : '[이전 답변]');
      body.writeln(t.text);
      body.writeln();
    }
    body.writeln('위 요청에 대한 답변(결과물)만 작성해 주세요.');
    final instructions = body.toString();
    await Board.i.refresh();
    // 앱을 다시 켰을 때 같은 일감이 이미 있으면 그걸 이어서 쓴다
    String? existing;
    for (final t in Board.i.tasks) {
      if (t.source == source && t.title == title && t.instructions == instructions && t.status != 'cancelled') {
        existing = t.id;
      }
    }
    final id = existing ?? (await Board.i.post(source: source, title: title, instructions: instructions, member: m)).id;
    final text = await Board.i.wait(id, cancelled: cancelled);
    return LlmReply(text, 0);
  }
}

// ───────────────────────── 회의하기 ─────────────────────────

class MeetingEngine {
  /// 사용자 발언 뒤 AI들이 차례로 답한다. 답이 하나 올 때마다 onUpdate 호출.
  static Future<void> respond(Meeting mt, void Function() onUpdate,
      {bool Function()? cancelled}) async {
    final last = mt.messages.lastWhere((m) => m.role == 'user',
        orElse: () => Msg(role: 'user', text: ''));
    final targets = _targets(mt, last.text);
    for (final id in targets) {
      if (cancelled?.call() ?? false) break;
      final m = Store.i.member(id);
      if (m == null) continue;
      final persona = mt.persona[id] ?? '중립적';
      final transcript = _transcript(mt);
      try {
        final r = await Worker.ask(m,
            source: 'meeting:${mt.id}',
            title: '회의 "${mt.title}" 발언',
            cancelled: cancelled,
            system:
                '${memberSystem(m, persona: persona)}\n- 지금은 여러 AI가 함께하는 회의다. 앞 사람의 말을 읽고 보태거나 반박하라. 같은 말을 되풀이하지 말고 짧고 핵심적으로(10문장 이내) 말한다.',
            turns: [
              ChatTurn('user',
                  '회의 주제: ${mt.title}\n\n지금까지의 회의 기록:\n$transcript\n\n이제 ${m.label}의 차례입니다.')
            ],
            maxTokens: 900);
        mt.messages.add(Msg(role: 'ai', memberId: id, text: r.text, tokens: r.tokens));
      } on TaskSkipped {
        mt.messages.add(Msg(role: 'system', memberId: id, text: '${m.label}은(는) 이번 차례를 건너뛰었어요'));
      } catch (e) {
        mt.messages.add(Msg(role: 'system', memberId: id, text: '${m.label}: ${'$e'.replaceFirst('Exception: ', '')}'));
      }
      await Store.i.save();
      onUpdate();
    }
  }

  static List<String> _targets(Meeting mt, String text) {
    final lower = text.toLowerCase();
    final tagged = <String>[];
    for (final id in mt.memberIds) {
      final m = Store.i.member(id);
      if (m == null) continue;
      final names = {
        m.label.toLowerCase(),
        m.info.name.toLowerCase(),
        m.provider.name,
        if (m.provider == Provider.openai) 'gpt',
      };
      if (names.any((n) => lower.contains('@$n'))) tagged.add(id);
    }
    return tagged.isNotEmpty ? tagged : List.of(mt.memberIds);
  }

  static String _transcript(Meeting mt) {
    final b = StringBuffer();
    for (final msg in mt.messages) {
      if (msg.role == 'system') continue;
      if (msg.role == 'user') {
        b.writeln('[팀장님] ${msg.text}');
      } else {
        final m = Store.i.member(msg.memberId ?? '');
        final p = mt.persona[msg.memberId] ?? '중립적';
        b.writeln('[${m?.label ?? 'AI'} · $p] ${msg.text}');
      }
      b.writeln();
    }
    return _clip(b.toString(), 12000);
  }

  /// 심판(또는 지정한 팀원)이 회의 결론을 정리한다.
  static Future<String> conclude(Meeting mt, String judgeId) async {
    final judge = Store.i.member(judgeId);
    if (judge == null) throw LlmError('정리할 팀원이 없어요');
    // 공정성: 발언자 이름을 지우고 A, B, C로만 보여준다
    final alias = <String, String>{};
    var n = 0;
    final b = StringBuffer();
    for (final msg in mt.messages) {
      if (msg.role == 'user') b.writeln('[팀장님] ${msg.text}\n');
      if (msg.role == 'ai') {
        final a = alias.putIfAbsent(
            msg.memberId ?? '', () => String.fromCharCode(65 + n++));
        b.writeln('[참가자 $a] ${msg.text}\n');
      }
    }
    final r = await Worker.ask(judge,
        source: 'meeting:${mt.id}',
        title: '회의 "${mt.title}" 결론 정리',
        system:
            '${memberSystem(judge, role: '심판')}\n- 너는 토론에 끼지 않고 정리만 한다. 참가자가 누구인지 추측하지 않는다.',
        turns: [
          ChatTurn('user',
              '회의 주제: ${mt.title}\n\n${_clip(b.toString(), 12000)}\n\n아래 형식으로 회의 결론을 정리해 주세요.\n결론: (한두 문장)\n합의한 점:\n- …\n의견이 갈린 점:\n- …\n다음에 할 일:\n- …')
        ],
        maxTokens: 1000);
    mt.conclusion = r.text;
    mt.messages.add(Msg(role: 'system', memberId: judgeId, text: '회의 결론 정리됨', tokens: r.tokens));
    await Store.i.save();
    return r.text;
  }
}

// ───────────────────────── 프로젝트 ─────────────────────────

class ProjectEngine {
  static final Map<String, bool> _running = {};
  static bool isRunning(String projectId) => _running[projectId] ?? false;

  static Member _pm(Project p) {
    final m = Store.i.member(p.pmId) ?? Store.i.members.first;
    return m;
  }

  /// 3-1 진행 계획안: PM이 단계·담당·방식·확인 시점을 짠다.
  static Future<void> makePlan(Project p, {String? feedback}) async {
    final pm = _pm(p);
    final team = Store.i.members
        .map((m) => '- id: ${m.id} / ${m.label} (${m.info.name}, 특기: ${m.info.strength}, ${m.isExternal ? '구독 팀원: 사람 손을 거쳐 느림, 핵심 작업에만' : '무료 팀원: 빠름, PM·정리·보조에 적합'})')
        .join('\n');
    final prev = feedback == null
        ? ''
        : '\n\n이전 계획안:\n${p.steps.map((s) => '- ${s.title}').join('\n')}\n팀장님 수정 요청: $feedback';
    final r = await Worker.ask(pm,
        source: 'project:${p.id}',
        title: '프로젝트 "${p.title}" 진행 계획안',
        system: '${memberSystem(pm, role: 'PM')}\n- 너는 팀원들에게 일을 나눠 맡기는 프로젝트 매니저다. 반드시 JSON만 출력한다.',
        turns: [
          ChatTurn('user', '''
팀장님 지시: ${p.order}
원하는 결과물: ${p.outputKind}
쓸 수 있는 팀원:
$team$prev

진행 계획을 2~4단계로 짜 주세요. 규칙:
- mode는 split(일을 나눠 각자 다른 부분), cross(같은 일을 여럿이 따로 해서 비교, 틀리면 안 되는 판단에 사용), relay(첫 사람이 쓰고 둘째가 비판, 첫 사람이 고침) 중 하나.
- split은 담당자마다 서로 다른 task, cross는 2~3명에게 같은 task, relay는 정확히 2명(작성자, 검토자 순).
- 팀원 특기를 살려 배정하고, 팀원이 1명뿐이면 그 1명에게 모두 맡긴다.
- 팀장님 확인이 꼭 필요한 단계에만 checkpoint를 true로 (보통 1~2개).
- member에는 위 id를 그대로 쓴다.
JSON 형식:
{"title":"짧은 프로젝트 이름","note":"팀장님께 한두 문장","deliverable":"최종 결과물 설명",
 "steps":[{"title":"단계 이름","mode":"split","checkpoint":false,"deliverable":"이 단계 결과물",
   "assignments":[{"member":"id","task":"구체적인 할 일"}]}]}''')
        ],
        maxTokens: 2500);
    p.tokens += r.tokens;
    final j = extractJson(r.text);
    if (j == null) throw LlmError('PM이 계획안을 형식에 맞게 쓰지 못했어요. 다시 시도해 주세요.');
    final ids = Store.i.members.map((m) => m.id).toSet();
    final steps = <WorkStep>[];
    for (final s in (j['steps'] ?? []) as List) {
      final asg = <Assignment>[];
      for (final a in (s['assignments'] ?? []) as List) {
        final id = a['member']?.toString() ?? '';
        asg.add(Assignment(memberId: ids.contains(id) ? id : pm.id, task: a['task']?.toString() ?? ''));
      }
      if (asg.isEmpty) asg.add(Assignment(memberId: pm.id, task: s['title']?.toString() ?? ''));
      var mode = Mode.values.asNameMap()[s['mode']] ?? Mode.split;
      if (mode == Mode.relay && asg.length < 2) asg.add(Assignment(memberId: asg.first.memberId, task: '검토'));
      steps.add(WorkStep(
        title: s['title']?.toString() ?? '단계',
        mode: mode,
        assignments: asg,
        checkpoint: s['checkpoint'] == true,
        deliverable: s['deliverable']?.toString() ?? '',
      ));
    }
    if (steps.isEmpty) throw LlmError('계획안에 단계가 없어요. 다시 시도해 주세요.');
    if (j['title'] != null) p.title = j['title'].toString();
    p.planNote = j['note']?.toString();
    p.finalDeliverable = j['deliverable']?.toString() ?? p.outputKind;
    p.steps = steps;
    p.status = ProjectStatus.planned;
    await Store.i.save();
  }

  static String _context(Project p) {
    final b = StringBuffer('프로젝트: ${p.title}\n팀장님 지시: ${p.order}\n원하는 결과물: ${p.outputKind}\n');
    if (p.decisions.isNotEmpty) {
      b.writeln('\n팀장님이 정한 것:');
      for (final d in p.decisions) {
        b.writeln('- ${d.text}${d.reason.isEmpty ? '' : ' (${d.reason})'}');
      }
    }
    for (final s in p.steps) {
      if (s.status == StepStatus.done && s.result != null) {
        b.writeln('\n[완료된 단계: ${s.title}]\n${_clip(s.result!, 3000)}');
      }
    }
    return b.toString();
  }

  static Future<LlmReply> _ask(Member m, String sys, String user, Project p, {int max = 1800, String title = '작업'}) async {
    final r = await Worker.ask(m,
        system: sys,
        turns: [ChatTurn('user', user)],
        maxTokens: max,
        source: 'project:${p.id}',
        title: '${p.title} · $title');
    p.tokens += r.tokens;
    return r;
  }

  /// 승인 후 실행. 확인 단계에서 멈추고, 앱이 켜져 있는 동안 진행한다.
  static Future<void> run(Project p, void Function() onUpdate) async {
    if (isRunning(p.id)) return;
    _running[p.id] = true;
    p.status = ProjectStatus.running;
    await Store.i.save();
    onUpdate();
    try {
      for (final s in p.steps) {
        if (!isRunning(p.id)) break;
        if (s.status == StepStatus.done) continue;
        if (s.status == StepStatus.needsMe) {
          p.status = ProjectStatus.paused;
          break;
        }
        s.status = StepStatus.running;
        await Store.i.save();
        onUpdate();
        try {
          await _runStep(p, s, onUpdate);
          s.status = s.checkpoint ? StepStatus.needsMe : StepStatus.done;
        } catch (e) {
          s.status = StepStatus.failed;
          s.result = '오류: $e';
          p.status = ProjectStatus.paused;
          await Store.i.save();
          onUpdate();
          break;
        }
        await Store.i.save();
        onUpdate();
        if (s.status == StepStatus.needsMe) {
          p.status = ProjectStatus.paused;
          break;
        }
      }
      if (p.steps.every((s) => s.status == StepStatus.done) && p.finalResult == null) {
        await _finalize(p);
        p.status = ProjectStatus.done;
      }
    } finally {
      _running[p.id] = false;
      if (p.status == ProjectStatus.running) p.status = ProjectStatus.paused;
      await Store.i.save();
      onUpdate();
    }
  }

  static void stop(String projectId) => _running[projectId] = false;

  static Future<void> _runStep(Project p, WorkStep s, void Function() onUpdate) async {
    final ctx = _context(p);
    final pm = _pm(p);
    switch (s.mode) {
      case Mode.split:
        await Future.wait(s.assignments.map((a) async {
          final m = Store.i.member(a.memberId)!;
          final r = await _ask(m, memberSystem(m),
              '$ctx\n\n지금 단계: ${s.title}\n당신이 맡은 일: ${a.task}\n결과물만 정리해서 내 주세요.', p, title: s.title);
          a.output = r.text;
          onUpdate();
        }));
        if (s.assignments.length == 1) {
          s.result = s.assignments.first.output;
        } else {
          final parts = s.assignments
              .map((a) => '## ${Store.i.member(a.memberId)?.label} — ${a.task}\n${_clip(a.output ?? '', 4000)}')
              .join('\n\n');
          final r = await _ask(pm, memberSystem(pm, role: 'PM'),
              '$ctx\n\n단계 "${s.title}"에서 팀원들이 나눠 한 결과입니다. 겹치는 것은 합치고 빠진 것은 표시해 하나의 결과물("${s.deliverable}")로 정리해 주세요.\n\n$parts', p, max: 2500, title: s.title);
          s.result = r.text;
        }
        break;
      case Mode.cross:
        await Future.wait(s.assignments.map((a) async {
          final m = Store.i.member(a.memberId)!;
          final r = await _ask(m, memberSystem(m),
              '$ctx\n\n지금 단계: ${s.title}\n할 일: ${a.task}\n다른 팀원도 같은 일을 따로 하고 있어요. 스스로 판단해 결과를 내 주세요.', p, title: s.title);
          a.output = r.text;
          onUpdate();
        }));
        var n = 0;
        final anon = s.assignments
            .map((a) => '## 안 ${String.fromCharCode(65 + n++)}\n${_clip(a.output ?? '', 4000)}')
            .join('\n\n');
        final r = await _ask(pm, '${memberSystem(pm, role: '심판')}\n- 안을 낸 사람이 누구인지 추측하지 않는다.',
            '$ctx\n\n단계 "${s.title}"에서 같은 일을 따로 한 결과입니다. 비교 보고서를 써 주세요.\n형식:\n한 줄 결론: …\n모두 일치 (신뢰도 높음):\n- …\n의견 갈림 (팀장님 확인 필요):\n- 항목: 안 A는 …, 안 B는 … / 근거\n한 곳만 언급 (누락 또는 환각 가능성):\n- …\n\n$anon', p, max: 2500, title: s.title);
        s.result = r.text;
        break;
      case Mode.relay:
        final w = Store.i.member(s.assignments[0].memberId)!;
        final v = Store.i.member(s.assignments[1].memberId)!;
        final d1 = await _ask(w, memberSystem(w),
            '$ctx\n\n지금 단계: ${s.title}\n할 일: ${s.assignments[0].task}\n초안을 써 주세요.', p, max: 2500, title: s.title);
        s.assignments[0].output = d1.text;
        onUpdate();
        final c = await _ask(v, memberSystem(v, persona: '비판적'),
            '$ctx\n\n아래 초안을 검토해 고칠 점을 번호 목록으로 구체적으로 짚어 주세요.\n\n${_clip(d1.text)}', p, title: s.title);
        s.assignments[1].output = c.text;
        onUpdate();
        final d2 = await _ask(w, memberSystem(w),
            '$ctx\n\n당신의 초안:\n${_clip(d1.text)}\n\n검토 의견:\n${_clip(c.text, 3000)}\n\n의견 중 타당한 것을 반영해 최종본을 써 주세요. 맨 끝에 "수정 이력:"으로 무엇을 왜 고쳤는지 3줄 이내로 적어 주세요.', p, max: 2500, title: s.title);
        s.result = d2.text;
        break;
    }
  }

  static Future<void> _finalize(Project p) async {
    final pm = _pm(p);
    final r = await _ask(pm, memberSystem(pm, role: 'PM'),
        '${_context(p)}\n\n모든 단계가 끝났습니다. 최종 결과물("${p.finalDeliverable}")을 완성해 주세요. 맨 앞에 "결론:"으로 한두 문장 요약을 쓰고, 팀장님이 할 일이 있으면 마지막에 "할 일:" 목록으로 적어 주세요.',
        p, max: 3000, title: '최종 결과물');
    p.finalResult = r.text;
  }

  /// 확인 단계 승인 → 결정 기록에 남기고 다음 단계로
  static Future<void> approve(Project p, WorkStep s, {String note = ''}) async {
    s.status = StepStatus.done;
    p.decisions.add(Decision(text: '"${s.title}" 결과 확인', reason: note));
    await Store.i.save();
  }

  /// 단계 다시 시키기
  static Future<void> redo(Project p, WorkStep s, String feedback) async {
    s.status = StepStatus.waiting;
    for (final a in s.assignments) {
      a.output = null;
      if (feedback.isNotEmpty) a.task = '${a.task}\n(팀장님 요청: $feedback)';
    }
    s.result = null;
    if (feedback.isNotEmpty) p.decisions.add(Decision(text: '"${s.title}" 다시 시킴', reason: feedback));
    await Store.i.save();
  }

  /// 프로젝트 회의 결론 반영
  static Future<void> applyMeeting(Project p, Meeting mt) async {
    final c = mt.conclusion ?? '';
    final first = c.split('\n').firstWhere((l) => l.trim().isNotEmpty, orElse: () => '회의 결론');
    p.decisions.add(Decision(text: first.replaceFirst('결론:', '').trim(), reason: '회의 "${mt.title}" 결과', fromMeeting: true));
    await Store.i.save();
  }
}
