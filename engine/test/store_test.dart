// GPT kimteam_turn_store_check.py의 저장 불변식 5가지를 Dart 엔진·SQLite(WAL)로 옮긴 검사.
import 'dart:async';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late Directory dir;
  late String path;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('kimteam');
    path = '${dir.path}/turns.sqlite';
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('1. 차례 선점은 한 번만 성공하고, 다른 연결에서도 두 번째 선점은 거부된다', () async {
    final a = SqliteStore.open(path);
    final e = makeEngine({'x': FakeAdapter('X')}, rounds: 1, store: a);
    e.start();
    final t = e.currentTurn!;
    final b = SqliteStore.open(path); // 두 번째 연결
    expect(b.load('m1')!.currentTurn!.status, TurnStatus.ready);
    expect(a.claimTurn(e.meeting, t, 'A', 'p', 1), isTrue);
    expect(b.claimTurn(e.meeting, t, 'B', 'p', 1), isFalse);
    expect(b.load('m1')!.currentTurn!.attemptId, 'A');
    a.close();
    b.close();
  });

  test('2. 커밋 직전에 끊기면 결과·다음 차례·이벤트가 모두 취소된다', () async {
    final a = SqliteStore.open(path);
    final e = makeEngine({'x': FakeAdapter('X'), 'y': FakeAdapter('Y')}, rounds: 1, store: a);
    e.start();
    final before = a.lastSeq;
    a.beforeCommitHook = () => throw StateError('전원 꺼짐');
    await expectLater(e.step(), throwsStateError);
    a.beforeCommitHook = null;

    final b = SqliteStore.open(path);
    final m = b.load('m1')!;
    expect(m.entries.where((x) => x.kind == EntryKind.speech), isEmpty);
    expect(m.turns.length, 1); // 다음 차례가 생기지 않음
    expect(b.eventsAfter(before).map((x) => x.kind), isNot(contains('completed')));
    a.close();
    b.close();
  });

  test('3. 같은 응답의 재전송은 중복, 다른 내용은 충돌로 처리되고 결과는 하나만 남는다', () async {
    final a = SqliteStore.open(path);
    final members = [Member(id: 'c', name: 'Claude', mode: MemberMode.host), Member(id: 'g', name: 'Gemini')];
    final e = makeEngine({'c': const HostSeat(), 'g': FakeAdapter('G')}, rounds: 1, members: members, store: a);
    await e.runUntilBlocked();
    final t = e.currentTurn!;
    expect(e.submitHostTurn(meetingId: 'm1', turnId: t.id, attemptId: t.attemptId!, text: '첫 검토'), SubmitOutcome.accepted);
    expect(e.submitHostTurn(meetingId: 'm1', turnId: t.id, attemptId: t.attemptId!, text: '첫 검토'), SubmitOutcome.duplicate);
    expect(e.submitHostTurn(meetingId: 'm1', turnId: t.id, attemptId: t.attemptId!, text: '다른 내용'), SubmitOutcome.conflict);
    final saved = SqliteStore.open(path).load('m1')!;
    expect(saved.entries.where((x) => x.kind == EntryKind.speech).map((x) => x.text), ['첫 검토']);
    expect(saved.turns.first.result, '첫 검토');
    a.close();
  });

  test('4. 다시 연결한 화면은 마지막으로 본 이벤트 다음부터 정확히 받는다', () async {
    final a = SqliteStore.open(path);
    final e = makeEngine({'x': FakeAdapter('X'), 'y': FakeAdapter('Y')}, rounds: 1, store: a);
    await e.step();
    final lastSeen = a.lastSeq;
    await e.runUntilBlocked();
    final b = SqliteStore.open(path);
    final missed = b.eventsAfter(lastSeen, meetingId: 'm1');
    expect(missed, isNotEmpty);
    expect(missed.first.seq, lastSeen + 1);
    expect(missed.last.kind, 'meeting_done');
    expect(b.eventsAfter(missed.last.seq), isEmpty);
    a.close();
    b.close();
  });

  test('5. 실행 중 비정상 종료 후 재시작하면 확인 필요로 복원되고 자동 재발송하지 않는다', () async {
    final a = SqliteStore.open(path);
    final hang = Completer<TurnResult>();
    var calls = 0;
    final e = makeEngine({
      'x': ReviewAdapter((task) {
        calls++;
        return hang.future;
      }),
      'y': FakeAdapter('Y'),
    }, rounds: 1, store: a);
    unawaited(e.step()); // 외부로 보낸 뒤 엔진이 죽음
    await Future<void>.delayed(Duration.zero);
    expect(calls, 1);
    a.close();

    final b = SqliteStore.open(path);
    final seqBefore = b.lastSeq;
    var resentSpeech = 0;
    final r = TurnEngine.restore(store: b, meetingId: 'm1', adapters: {
      'x': ReviewAdapter((task) async {
        if (!task.conclude) resentSpeech++;
        return const Spoke('결론');
      }),
      'y': FakeAdapter('Y'),
    });
    expect(r.meeting.status, MeetingStatus.needsAttention);
    expect(r.currentTurn!.status, TurnStatus.review);
    expect(b.eventsAfter(seqBefore).map((x) => x.kind), ['needs_review']);
    expect(await r.step(), isFalse);
    expect(resentSpeech, 0); // 다시 보내지 않음
    expect(b.claimTurn(r.meeting, r.currentTurn!, 'again', 'p', 1), isFalse);

    // 두 번째 복원은 아무것도 바꾸지 않는다
    final seqAfter = b.lastSeq;
    TurnEngine.restore(store: b, meetingId: 'm1', adapters: const {});
    expect(b.lastSeq, seqAfter);

    // 사용자가 확인 후 이어 가면 그 차례는 건너뛰고 다음 팀원으로
    r.resume();
    await r.runUntilBlocked();
    expect(resentSpeech, 0); // 결과를 모르는 발언은 끝까지 재발송하지 않음
    expect(r.meeting.status, MeetingStatus.done);
    b.close();
  });
}
