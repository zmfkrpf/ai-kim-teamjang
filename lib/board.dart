import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'board_core.dart';
import 'models.dart';

/// 사용자가 일감을 건너뛰거나 취소했을 때
class TaskSkipped implements Exception {
  @override
  String toString() => '이번 차례를 건너뛰었어요';
}

/// 앱 쪽 업무 게시판. 구독 팀원(데스크톱 연결·직접 전달)의 일감을 올리고 결과를 기다린다.
class Board extends ChangeNotifier {
  Board._();
  static final Board i = Board._();

  BoardCore? _core;
  List<BoardTask> tasks = [];
  Timer? _timer;

  bool get supportsDesktop => Platform.isWindows;

  Future<BoardCore> core() async {
    if (_core != null) return _core!;
    final base = (await getApplicationSupportDirectory()).path;
    _core = BoardCore(BoardCore.defaultDir(fallbackBase: base));
    await _core!.ensure();
    return _core!;
  }

  Future<void> start() async {
    await refresh();
    _timer ??= Timer.periodic(const Duration(seconds: 2), (_) => refresh());
  }

  String _sig = '';
  Future<void> refresh() async {
    try {
      final c = await core();
      final list = await c.all();
      final sig = jsonEncode(list.map((t) => '${t.id}:${t.status}').toList());
      if (sig != _sig) {
        _sig = sig;
        tasks = list;
        notifyListeners();
      }
    } catch (e) {
      debugPrint('board refresh: $e');
    }
  }

  List<BoardTask> openFor(String source) =>
      tasks.where((t) => t.source == source && t.status != 'done' && t.status != 'cancelled').toList();

  int get openBoardCount => tasks.where((t) => t.target == 'board' && t.status != 'done' && t.status != 'cancelled').length;

  Future<BoardTask> post({
    required String source,
    required String title,
    required String instructions,
    required Member member,
  }) async {
    final c = await core();
    final t = BoardTask(
      id: newId(),
      source: source,
      title: title,
      instructions: instructions,
      target: member.channel == Channel.board ? 'board' : 'relay',
      memberLabel: member.label,
    );
    await c.save(t);
    await refresh();
    return t;
  }

  Future<void> submit(String id, String result) async {
    final c = await core();
    await c.submit(id, result);
    await refresh();
  }

  Future<void> cancel(String id) async {
    final c = await core();
    final t = await c.read(id);
    if (t == null) return;
    t.status = 'cancelled';
    await c.save(t);
    await refresh();
  }

  /// 결과가 제출될 때까지 기다린다. 취소되면 예외.
  Future<String> wait(String id, {bool Function()? cancelled}) async {
    final c = await core();
    while (true) {
      final t = await c.read(id);
      if (t == null) throw TaskSkipped();
      if (t.status == 'done') return t.result ?? '';
      if (t.status == 'cancelled') throw TaskSkipped();
      if (cancelled?.call() ?? false) throw TaskSkipped();
      await Future<void>.delayed(const Duration(seconds: 2));
    }
  }
}
