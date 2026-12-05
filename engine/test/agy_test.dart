// Gemini 구독(agy) 어댑터 시험. 실제 agy 대신 가짜 실행 파일(셸 스크립트)을 쓴다. 리눅스 CI에서만 실행.
@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

TurnTask agyTask(Duration budget, {String agenda = '회의실 대관안 비교'}) {
  final meeting = Meeting(id: 'a', agenda: agenda, order: ['agy:1']);
  final member = Member(id: 'agy:1', name: 'Gemini');
  final turn = Turn(id: 7, meetingId: 'a', round: 1, memberId: member.id, kind: TurnKind.speech, attemptId: 'x');
  return TurnTask.snapshot(meeting: meeting, turn: turn, member: member, members: {member.id: member}, deadline: DateTime.now().add(budget));
}

const fake = r'''#!/bin/sh
here="$(cd "$(dirname "$0")" && pwd)"
mode="$(cat "$here/mode")"
printf '%s' "$2" > "$here/last_prompt"
pwd > "$here/last_cwd"
printf '%s\n' "$@" > "$here/last_args"
case "$mode" in
  ok) printf '{"conversation_id":"c1","status":"SUCCESS","response":"Gemini 구독 답변입니다","num_turns":1}' ;;
  limit) printf '{"status":"ERROR","error":"Usage Limit Reached. Your limit will reset in 3 days"}'; echo "quota exhausted" >&2; exit 1 ;;
  auth) echo "Error: authentication required" >&2; exit 1 ;;
  empty) exit 0 ;;
  crash) echo "panic: boom" ; exit 3 ;;
  hang) sleep 30 & echo $! > "$here/child_pid"; wait ;;
esac
'''

void main() {
  late Directory root;
  late Directory bin;
  late Directory home;
  late KimPaths paths;
  late AgySetup setup;
  final logs = <String>[];

  void mode(String m) => File('${bin.path}/mode').writeAsStringSync(m);

  setUp(() {
    logs.clear();
    root = Directory.systemTemp.createTempSync('kim agy ');
    bin = Directory('${root.path}/가 나 bin')..createSync();
    home = Directory('${root.path}/home')..createSync();
    paths = KimPaths(Directory('${root.path}/김팀장 데이터 폴더'))..ensure();
    final script = File('${bin.path}/agy')..writeAsStringSync(fake);
    Process.runSync('chmod', ['+x', script.path]);
    setup = AgySetup(paths, env: {'KIMTEAM_AGY': script.path, 'HOME': home.path, 'PATH': '/usr/bin:/bin'});
    setup.confirm(true);
    mode('ok');
  });
  tearDown(() => root.deleteSync(recursive: true));

  AgyAdapter adapter() => AgyAdapter(setup: setup, log: logs.add);

  test('정상: 인자 배열로 한글·공백 경로를 그대로 넘기고, 격리 폴더에서 실행한 뒤 지운다', () async {
    final r = await adapter().perform(agyTask(const Duration(seconds: 10), agenda: '한글 안건 "따옴표" & 특수문자 \$HOME'));
    expect(r, isA<Spoke>());
    expect((r as Spoke).text, 'Gemini 구독 답변입니다');
    final prompt = File('${bin.path}/last_prompt').readAsStringSync();
    expect(prompt, contains('한글 안건 "따옴표" & 특수문자 \$HOME')); // 셸 해석 없이 그대로
    final args = File('${bin.path}/last_args').readAsStringSync();
    expect(args, contains('--output-format\njson'));
    expect(args, contains('--sandbox'));
    expect(args, isNot(contains('--dangerously-skip-permissions')));
    final cwd = File('${bin.path}/last_cwd').readAsStringSync().trim();
    expect(cwd, startsWith(paths.scratch.path));
    expect(Directory(cwd).existsSync(), isFalse); // 끝나면 지움
    expect(paths.scratch.listSync(), isEmpty);
  });

  test('한도 오류는 LimitHit, 로그인 필요는 재연결 필요, 진단 로그에 종료 코드와 stderr를 남긴다', () async {
    mode('limit');
    final r = await adapter().perform(agyTask(const Duration(seconds: 10)));
    expect(r, isA<LimitHit>());
    expect(logs.single, contains('종료 코드 1'));
    expect(logs.single, contains('quota exhausted'));
    mode('auth');
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>());
  });

  test('빈 출력은 저장하지 않고, 결과 없이 비정상 종료하면 확인 필요로 둔다', () async {
    mode('empty');
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Failed>());
    mode('crash');
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Uncertain>());
    expect(paths.scratch.listSync(), isEmpty);
  });

  test('마감이 지나면 자식 프로세스까지 종료하고 확인 필요로 두며 격리 폴더를 지운다', () async {
    mode('hang');
    final sw = Stopwatch()..start();
    final r = await adapter().perform(agyTask(const Duration(milliseconds: 800)));
    expect(r, isA<Uncertain>());
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    final child = int.parse(File('${bin.path}/child_pid').readAsStringSync().trim());
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(Directory('/proc/$child').existsSync() && File('/proc/$child/stat').readAsStringSync().split(' ')[2] != 'Z', isFalse,
        reason: '자식 프로세스가 남아 구독 한도를 쓰면 안 된다');
    expect(paths.scratch.listSync(), isEmpty);
  });

  test('agy 설정에서 크레딧 사용이 켜져 있거나 사용자 확인이 없으면 실행하지 않는다', () async {
    Directory('${home.path}/.gemini/antigravity-cli').createSync(recursive: true);
    File('${home.path}/.gemini/antigravity-cli/settings.json').writeAsStringSync('{"useG1Credits": true}');
    expect(setup.ready, isFalse);
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);

    File('${home.path}/.gemini/antigravity-cli/settings.json').writeAsStringSync('{"useG1Credits": false}');
    expect(setup.ready, isTrue);
    setup.confirm(false);
    expect(await adapter().perform(agyTask(const Duration(seconds: 10))), isA<Unavailable>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
  });

  test('마감이 이미 지났으면 실행 0건', () async {
    final t = agyTask(const Duration(milliseconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(await adapter().perform(t), isA<Failed>());
    expect(File('${bin.path}/last_args').existsSync(), isFalse);
  });
}
