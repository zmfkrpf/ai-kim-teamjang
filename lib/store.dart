import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'models.dart';

/// 앱 데이터 저장소.
/// - API 키: 안드로이드 Keystore 기반 암호화 저장소(flutter_secure_storage)에만 둔다.
/// - 팀원·회의·프로젝트: 기기 안의 앱 전용 폴더(JSON). 서버로 보내지 않는다.
class Store extends ChangeNotifier {
  Store._();
  static final Store i = Store._();

  final _secure = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  List<Member> members = [];
  List<Meeting> meetings = [];
  List<Project> projects = [];
  int dailyBudgetTokens = 300000;
  bool loaded = false;

  Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/bosskim_data.json');
  }

  Future<void> load() async {
    try {
      final f = await _file();
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        members = ((j['members'] ?? []) as List)
            .map((e) => Member.fromJson(Map<String, dynamic>.from(e)))
            .toList();
        meetings = ((j['meetings'] ?? []) as List)
            .map((e) => Meeting.fromJson(Map<String, dynamic>.from(e)))
            .toList();
        projects = ((j['projects'] ?? []) as List)
            .map((e) => Project.fromJson(Map<String, dynamic>.from(e)))
            .toList();
      }
    } catch (e) {
      debugPrint('load failed: $e');
    }
    // 이름이 겹치는 팀원(예전 버전의 "Claude-구독" 두 명 등)에게 별명을 붙여 구분한다
    final seen = <String>{};
    var renamed = false;
    for (final m in members) {
      if (seen.contains(m.label) || m.label.endsWith('-구독')) {
        m.label = suggestMemberName(m.provider, {...seen, ...members.map((x) => x.label)});
        renamed = true;
      }
      seen.add(m.label);
    }
    if (renamed) unawaited(save());
    // 앱이 꺼졌을 때 돌고 있던 작업은 '멈춤'으로 표시
    for (final p in projects) {
      if (p.status == ProjectStatus.running) p.status = ProjectStatus.paused;
      for (final s in p.steps) {
        if (s.status == StepStatus.running) s.status = StepStatus.waiting;
      }
    }
    loaded = true;
    notifyListeners();
  }

  Future<void> save() async {
    final f = await _file();
    await f.writeAsString(jsonEncode({
      'members': members.map((m) => m.toJson()).toList(),
      'meetings': meetings.map((m) => m.toJson()).toList(),
      'projects': projects.map((p) => p.toJson()).toList(),
    }));
    notifyListeners();
  }

  Future<String?> keyOf(String memberId) => _secure.read(key: 'key_$memberId');
  Future<void> setKey(String memberId, String key) =>
      _secure.write(key: 'key_$memberId', value: key);
  Future<void> deleteKey(String memberId) =>
      _secure.delete(key: 'key_$memberId');

  Member? member(String id) {
    for (final m in members) {
      if (m.id == id) return m;
    }
    return null;
  }

  Future<void> addMember(Member m, String key) async {
    await setKey(m.id, key);
    members.add(m);
    await save();
  }

  Future<void> removeMember(String id) async {
    await deleteKey(id);
    members.removeWhere((m) => m.id == id);
    await save();
  }

  /// 오늘 쓴 토큰 (회의 + 프로젝트)
  int get todayTokens {
    final now = DateTime.now();
    bool today(DateTime d) =>
        d.year == now.year && d.month == now.month && d.day == now.day;
    var t = 0;
    for (final m in meetings) {
      for (final msg in m.messages) {
        if (today(msg.at)) t += msg.tokens;
      }
    }
    for (final p in projects) {
      if (today(p.createdAt)) t += p.tokens;
    }
    return t;
  }
}
