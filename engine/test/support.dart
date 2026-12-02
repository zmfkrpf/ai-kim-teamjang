import 'package:kimteam_engine/kimteam_engine.dart';

/// 정해진 답을 돌려주는 가짜 AI. 받은 과업을 기록해 둔다.
class FakeAdapter implements Adapter {
  final String name;
  final List<TurnTask> tasks = [];
  final List<TurnResult> Function(int call)? script;
  FakeAdapter(this.name, {this.script});

  @override
  Future<TurnResult> perform(TurnTask task) async {
    tasks.add(task);
    if (script != null) {
      final s = script!(tasks.length);
      if (s.isNotEmpty) return s.first;
    }
    return Spoke(task.conclude ? '$name 결론' : '$name ${task.round}라운드 의견');
  }
}

/// 처리 함수를 그대로 쓰는 어댑터 (GPT 회귀 검사용)
class ReviewAdapter implements Adapter {
  final Future<TurnResult> Function(TurnTask task) handler;
  ReviewAdapter(this.handler);
  @override
  Future<TurnResult> perform(TurnTask task) => handler(task);
}

TurnEngine makeEngine(
  Map<String, Adapter> adapters, {
  int rounds = 2,
  List<Member>? members,
  DateTime Function()? now,
  Store? store,
  Duration adapterTimeout = const Duration(seconds: 150),
}) {
  final ms = members ?? [for (final id in adapters.keys) Member(id: id, name: id)];
  final meeting = Meeting(id: 'm1', agenda: '공개 자료 검토', order: [for (final m in ms) m.id], rounds: rounds);
  return TurnEngine(meeting: meeting, members: ms, adapters: adapters, now: now, store: store, adapterTimeout: adapterTimeout);
}

List<String> speeches(TurnEngine e) => [for (final x in e.meeting.entries.where((x) => x.kind == EntryKind.speech)) x.text];
