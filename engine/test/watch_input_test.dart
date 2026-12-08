// 끝난 회의의 중복 결론 방지 (GPT build-27 기준: /credits 입력·재작성 거절·y 승인 → 추가 호출·저장 0·0·1건)
import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('끝난 회의: /credits 0건, 거절 0건, y 승인 때만 결론 1건 추가', () async {
    final gpt = FakeAdapter('GPT');
    final engine = makeEngine({'gpt': gpt, 'gemini': FakeAdapter('Gemini')}, rounds: 1);
    await engine.runUntilBlocked();
    expect(engine.meeting.status, MeetingStatus.done);
    final calls0 = gpt.tasks.length;
    int conclusions() => engine.meeting.entries.where((e) => e.kind == EntryKind.conclusion).length;
    final saved0 = conclusions();
    final input = WatchInput();

    Future<void> type(String line) async {
      final a = input.handle(line, meetingDone: !input.awaitingConfirm && engine.meeting.status == MeetingStatus.done);
      if (a is WatchInterject) {
        engine.interject(a.text);
        await engine.runUntilBlocked();
      }
    }

    await type('/credits');
    expect(gpt.tasks.length - calls0, 0);
    expect(conclusions() - saved0, 0);

    await type('B안 청소비도 넣어 줘');
    expect(input.awaitingConfirm, isTrue);
    await type('n');
    expect(gpt.tasks.length - calls0, 0);
    expect(conclusions() - saved0, 0);

    await type('B안 청소비도 넣어 줘');
    await type('y');
    expect(gpt.tasks.length - calls0, 1);
    expect(conclusions() - saved0, 1);
    expect(engine.meeting.status, MeetingStatus.done);
  });

  test('진행 중인 회의의 지시는 바로 보내고, /재개·/참여는 명령으로 처리한다', () {
    final input = WatchInput();
    expect(input.handle('단가 기준으로 다시 봐', meetingDone: false), isA<WatchInterject>());
    expect(input.handle('/재개', meetingDone: false), isA<WatchResume>());
    expect((input.handle('/참여 gemini:2', meetingDone: false) as WatchRejoin).memberId, 'gemini:2');
    expect(input.handle('/model', meetingDone: false), isA<WatchIgnore>());
  });
}
