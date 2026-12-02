// 업무 게시판: 앱과 Claude 데스크톱 커넥터(board_server.exe)가 같이 쓰는 파일 저장소.
// Flutter에 의존하지 않는다 (커넥터 실행 파일에서도 쓰기 때문).
import 'dart:convert';
import 'dart:io';

class BoardTask {
  String id;
  String source; // 'meeting:<id>' 또는 'project:<id>'
  String title;
  String instructions;
  String target; // 'board' | 'relay'
  String memberLabel;
  String status; // open | taken | done | cancelled
  String? result;
  DateTime createdAt;
  DateTime? doneAt;

  BoardTask({
    required this.id,
    required this.source,
    required this.title,
    required this.instructions,
    required this.target,
    required this.memberLabel,
    this.status = 'open',
    this.result,
    DateTime? createdAt,
    this.doneAt,
  }) : createdAt = createdAt ?? DateTime.now();

  Map<String, dynamic> toJson() => {
        'id': id,
        'source': source,
        'title': title,
        'instructions': instructions,
        'target': target,
        'memberLabel': memberLabel,
        'status': status,
        'result': result,
        'createdAt': createdAt.toIso8601String(),
        'doneAt': doneAt?.toIso8601String(),
      };

  static BoardTask fromJson(Map<String, dynamic> j) => BoardTask(
        id: j['id'],
        source: j['source'] ?? '',
        title: j['title'] ?? '',
        instructions: j['instructions'] ?? '',
        target: j['target'] ?? 'board',
        memberLabel: j['memberLabel'] ?? '',
        status: j['status'] ?? 'open',
        result: j['result'],
        createdAt: DateTime.tryParse(j['createdAt'] ?? '') ?? DateTime.now(),
        doneAt: DateTime.tryParse(j['doneAt'] ?? ''),
      );
}

class BoardCore {
  final Directory dir;
  BoardCore(this.dir);

  /// 윈도우: %USERPROFILE%\AIKimTeamjang\board
  /// (AppData가 아닌 곳에 둔다. 스토어판 Claude 데스크톱은 AppData를 가상화해서
  ///  커넥터가 쓴 파일이 앱에 안 보일 수 있다.)
  static Directory defaultDir({String? fallbackBase}) {
    final home = Platform.environment['USERPROFILE'];
    if (Platform.isWindows && home != null && home.isNotEmpty) {
      return Directory('$home${Platform.pathSeparator}AIKimTeamjang${Platform.pathSeparator}board');
    }
    final base = fallbackBase ?? Directory.systemTemp.path;
    return Directory('$base${Platform.pathSeparator}board');
  }

  File get _heartbeat => File('${dir.path}${Platform.pathSeparator}_connector_seen.txt');

  /// 커넥터가 Claude 데스크톱에 의해 실행될 때마다 남기는 흔적
  Future<void> touchHeartbeat(String what) async {
    try {
      await ensure();
      await _heartbeat.writeAsString('${DateTime.now().toIso8601String()} $what', flush: true);
    } catch (_) {}
  }

  /// 커넥터가 마지막으로 Claude 데스크톱과 대화한 시각 (없으면 null)
  Future<DateTime?> lastSeen() async {
    try {
      if (!await _heartbeat.exists()) return null;
      final t = (await _heartbeat.readAsString()).split(' ').first;
      return DateTime.tryParse(t);
    } catch (_) {
      return null;
    }
  }

  File _file(String id) => File('${dir.path}${Platform.pathSeparator}$id.json');

  Future<void> ensure() async {
    if (!await dir.exists()) await dir.create(recursive: true);
  }

  Future<void> save(BoardTask t) async {
    await ensure();
    final f = _file(t.id);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(t.toJson()), flush: true);
    if (await f.exists()) await f.delete();
    await tmp.rename(f.path);
  }

  Future<BoardTask?> read(String id) async {
    final f = _file(id);
    if (!await f.exists()) return null;
    try {
      return BoardTask.fromJson(Map<String, dynamic>.from(jsonDecode(await f.readAsString())));
    } catch (_) {
      return null;
    }
  }

  Future<List<BoardTask>> all() async {
    await ensure();
    final out = <BoardTask>[];
    await for (final e in dir.list()) {
      if (e is File && e.path.endsWith('.json')) {
        try {
          out.add(BoardTask.fromJson(Map<String, dynamic>.from(jsonDecode(await e.readAsString()))));
        } catch (_) {}
      }
    }
    out.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return out;
  }

  Future<BoardTask?> submit(String id, String result) async {
    final t = await read(id);
    if (t == null) return null;
    t.result = result;
    t.status = 'done';
    t.doneAt = DateTime.now();
    await save(t);
    return t;
  }
}
