/// 차례 지시문 만들기 (build-37에서 model.dart에서 분리).
/// - 어떤 회의록을 보여 줄지: 독립 1라운드, 맥락 예산
/// - 무엇을 하라고 할지: 발언·결론 과업, 회의 방식별 분량
/// - 결론 형식: 6항목
/// 모든 AI(Claude 데스크톱 포함)가 같은 지시문을 받는다.
library;

import 'model.dart';

/// 회의록 부분의 글자 수 상한.
/// agy 지시문 상한(30,000자)에서 머리말·안건·과업·규칙 자리를 뺀 값.
const transcriptBudget = 22000;

/// 예산을 넘을 때 긴 발언은 앞 [_keepHead]자와 뒤 [_keepTail]자만 남긴다
const _keepHead = 1000;
const _keepTail = 400;

/// 결론 6항목 (제목, 쓸 내용)
const conclusionSections = [
  ('최종 결론', '팀이 권하는 결정을 한두 문장으로'),
  ('공통 의견', '모든 팀원이 동의한 점'),
  ('반대 의견·미해결', '끝까지 남은 이견과 누가 그렇게 봤는지'),
  ('확인 필요 정보·가정', '결정 전에 확인할 사실과 회의에서 둔 가정'),
  ('바뀐 점과 사유', '1라운드 의견에서 바뀐 것과 그 이유'),
  ('재검토 조건', '어떤 상황이 되면 이 결론을 다시 봐야 하는지'),
];

/// 회의 방식별 발언 분량 안내
String _lengthRule(String style, bool conclude) => switch ((style, conclude)) {
      ('quick', false) => '- 분량: 핵심만 5줄 이내로 쓰세요.',
      ('quick', true) => '- 분량: 항목마다 1~2줄로 짧게 쓰세요.',
      ('deep', false) => '- 분량: 근거·위험·반론을 빠짐없이 다루되 같은 말을 반복하지 마세요.',
      ('deep', true) => '- 분량: 항목마다 근거를 함께 쓰세요.',
      (_, false) => '- 분량: 15줄 안쪽으로 간결하게 쓰세요.',
      (_, true) => '- 분량: 항목마다 2~4줄로 쓰세요.',
    };

/// 회의록 한 줄
class _Line {
  final Entry entry;
  String text;
  final bool pinned; // 사용자 지시·결론·진행 알림: 줄이지 않는다
  bool dropped = false;
  _Line(this.entry, this.text, this.pinned);
}

/// 이 차례에 보여 줄 회의록을 고른다. 예산을 넘으면 오래된 발언부터 생략·축약하고 그 사실을 알린다.
({String text, int dropped, int shortened}) selectTranscript({
  required Meeting meeting,
  required Turn turn,
  required Member member,
  required Map<String, Member> members,
  int budget = transcriptBudget,
}) {
  final blind = turn.kind == TurnKind.speech && meeting.isBlind(turn.round);
  final lines = <_Line>[];
  for (final e in meeting.entries) {
    if (e.kind == EntryKind.agenda || e.kind == EntryKind.draftConclusion) continue;
    // 사용자용 운영 안내(데이터 활용·구독 사용 안내, 응답 모델 기록)는 AI에게 넘기지 않는다.
    // 팀원별 오류·건너뜀 같은 진행 알림만 넘겨 결론에 반영하게 한다.
    if (e.kind == EntryKind.notice && (e.memberId == null || e.text.contains('응답 모델'))) continue;
    // 독립 1라운드: 다른 팀원의 1라운드 발언은 보여 주지 않는다
    if (blind && e.kind == EntryKind.speech && e.round == 1 && e.memberId != member.id) continue;
    final who = switch (e.kind) {
      EntryKind.interjection => '팀장님(사용자)',
      EntryKind.notice => '알림',
      EntryKind.conclusion => '${members[e.memberId]?.name ?? e.memberId ?? ''} (결론)',
      _ => members[e.memberId]?.name ?? e.memberId ?? '',
    };
    final pinned = e.kind != EntryKind.speech;
    lines.add(_Line(e, '- [${e.round}라운드] $who: ${e.text}', pinned));
  }

  int total() => lines.where((l) => !l.dropped).fold(0, (s, l) => s + l.text.length + 1);
  var dropped = 0, shortened = 0;

  // 1) 직전 라운드보다 오래된 발언을 오래된 것부터 뺀다 (지시·결론·알림은 남긴다)
  for (final l in lines) {
    if (total() <= budget) break;
    if (l.pinned || l.entry.round >= turn.round - 1) continue;
    l.dropped = true;
    dropped++;
  }
  // 2) 그래도 길면 긴 발언을 앞뒤만 남기고 줄인다 (오래된 것부터, 지금 라운드 포함)
  for (final l in lines) {
    if (total() <= budget) break;
    if (l.dropped || l.pinned || l.text.length <= _keepHead + _keepTail + 50) continue;
    l.text = '${l.text.substring(0, _keepHead)} …(중략)… ${l.text.substring(l.text.length - _keepTail)}';
    shortened++;
  }
  // 3) 그래도 길면 지금 라운드 전 발언을 더 뺀다
  for (final l in lines) {
    if (total() <= budget) break;
    if (l.dropped || l.pinned || l.entry.round >= turn.round) continue;
    l.dropped = true;
    dropped++;
  }

  final b = StringBuffer();
  var gap = 0;
  for (final l in lines) {
    if (l.dropped) {
      gap++;
      continue;
    }
    if (gap > 0) {
      b.writeln('- (앞선 발언 $gap개는 길이 때문에 생략했어요)');
      gap = 0;
    }
    b.writeln(l.text);
  }
  if (gap > 0) b.writeln('- (앞선 발언 $gap개는 길이 때문에 생략했어요)');
  return (text: b.toString(), dropped: dropped, shortened: shortened);
}

/// 차례 하나의 지시문 전체
String buildInstructions({
  required Meeting meeting,
  required Turn turn,
  required Member member,
  required Map<String, Member> members,
}) {
  final conclude = turn.kind == TurnKind.conclusion;
  final blind = !conclude && meeting.isBlind(turn.round);
  final t = selectTranscript(meeting: meeting, turn: turn, member: member, members: members);
  final b = StringBuffer()
    ..writeln('당신은 AI김팀장 회의에 참석한 ${member.name}입니다.')
    ..writeln('안건: ${meeting.agenda}')
    ..writeln()
    ..writeln(blind ? '지금까지의 회의록 (독립 1라운드라 다른 팀원의 1라운드 의견은 빼고 보여 줘요):' : '지금까지의 회의록:');
  if (t.text.trim().isEmpty) {
    b.writeln('- (아직 없음)');
  } else {
    b.write(t.text);
  }
  if (t.dropped > 0 || t.shortened > 0) {
    b.writeln('(회의록이 길어 앞선 발언 ${t.dropped}개를 생략하고 ${t.shortened}개를 줄였어요. 팀장님 지시와 결론은 모두 그대로예요.)');
  }
  b.writeln();
  if (conclude) {
    b
      ..writeln('과업: 회의 전체를 검토해 아래 6개 제목으로 최종 결론을 정리해 보고하세요. '
          '팀장님(사용자)의 지시가 있다면 가장 최근 지시를 우선 반영하세요. 해당 내용이 없으면 "없음"이라고 쓰세요.')
      ..writeln();
    for (var i = 0; i < conclusionSections.length; i++) {
      final (title, what) = conclusionSections[i];
      b.writeln('## ${i + 1}. $title — $what');
    }
  } else if (blind) {
    b.writeln('과업: 1라운드 독립 의견 차례입니다. 다른 팀원의 1라운드 의견은 일부러 보여 주지 않아요. '
        '남의 의견을 추측하거나 맞추려 하지 말고, 안건과 팀장님(사용자) 지시만 보고 당신의 판단과 근거를 쓰세요.');
  } else {
    b.writeln('과업: ${turn.round}라운드 당신 차례입니다. 앞선 발언을 검토해 동의·반대·보완할 점을 근거와 함께 쓰세요. '
        '생각이 바뀌었다면 무엇이 왜 바뀌었는지 밝히세요. 팀장님(사용자)의 지시가 있다면 반드시 반영하세요.');
  }
  b
    ..writeln()
    ..writeln('작성 규칙:')
    ..writeln(_lengthRule(meeting.style, conclude))
    ..writeln('- 수식 기호(LaTeX, \$...\$, \\text 등)는 쓰지 말고 "120,000원 × 8시간 = 960,000원"처럼 일반 글자로 쓰세요.')
    ..writeln('- 수치나 조건을 지적할 때는 근거가 된 안건·발언·지시 문장을 짧게 인용하세요.')
    ..writeln('- 안건에 없는 조건을 쓸 때는 "가정"이라고 표시하세요.');
  return b.toString();
}
