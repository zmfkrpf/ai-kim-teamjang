import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import 'model.dart';

/// 화면이 따라잡기 위해 읽는 이벤트. seq는 전체에서 증가한다.
class EngineEvent {
  final int seq;
  final String meetingId;
  final String kind;
  final int? turnId;
  const EngineEvent(this.seq, this.meetingId, this.kind, this.turnId);

  Map<String, dynamic> toJson() => {'seq': seq, 'meetingId': meetingId, 'kind': kind, 'turnId': turnId};

  @override
  bool operator ==(Object o) => o is EngineEvent && o.seq == seq && o.meetingId == meetingId && o.kind == kind && o.turnId == turnId;
  @override
  int get hashCode => Object.hash(seq, meetingId, kind, turnId);
  @override
  String toString() => '($seq $kind ${turnId ?? '-'})';
}

/// 회의 저장소. 모든 변경은 commit 하나(트랜잭션 하나)로 함께 확정된다.
abstract class Store {
  /// 회의·차례·이벤트를 한 번에 확정한다. 중간에 실패하면 아무것도 남지 않는다.
  /// 확정된 이벤트 번호를 돌려준다.
  int commit({required Meeting meeting, List<Turn> turns = const [], required String event, int? turnId, DateTime? at, String? detail});

  /// 활동 기록 (오래된 것부터): seq, kind, turnId, at, detail
  List<Map<String, dynamic>> activity(String meetingId);

  /// 차례 선점. ready 상태일 때만 running으로 바꾸고 이벤트를 남긴다 (한 번만 성공).
  bool claimTurn(Meeting meeting, Turn turn, String attemptId, String prompt, int version);

  Meeting? load(String meetingId);
  List<String> meetingIds();
  List<EngineEvent> eventsAfter(int seq, {String? meetingId});
  int get lastSeq;
  void close();
}

/// SQLite(WAL) 저장소
class SqliteStore implements Store {
  final Database db;

  SqliteStore(this.db) {
    db.execute('PRAGMA journal_mode=WAL');
    db.execute('PRAGMA busy_timeout=5000');
    db.execute('PRAGMA foreign_keys=ON');
    db.execute('''
      CREATE TABLE IF NOT EXISTS meetings (id TEXT PRIMARY KEY, json TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS turns (
        meeting_id TEXT NOT NULL REFERENCES meetings(id),
        id INTEGER NOT NULL,
        status TEXT NOT NULL,
        attempt_id TEXT,
        json TEXT NOT NULL,
        PRIMARY KEY (meeting_id, id)
      );
      CREATE TABLE IF NOT EXISTS events (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        meeting_id TEXT NOT NULL,
        kind TEXT NOT NULL,
        turn_id INTEGER
      );
    ''');
    // build-37: 활동 기록용 시각·설명 칸 (예전 DB에도 추가)
    final cols = {for (final r in db.select('PRAGMA table_info(events)')) r['name'] as String};
    if (!cols.contains('at')) db.execute('ALTER TABLE events ADD COLUMN at TEXT');
    if (!cols.contains('detail')) db.execute('ALTER TABLE events ADD COLUMN detail TEXT');
  }

  factory SqliteStore.open(String path) => SqliteStore(sqlite3.open(path));
  factory SqliteStore.memory() => SqliteStore(sqlite3.openInMemory());

  T _tx<T>(T Function() body) {
    db.execute('BEGIN IMMEDIATE');
    try {
      final r = body();
      db.execute('COMMIT');
      return r;
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _putMeeting(Meeting m) =>
      db.execute('INSERT INTO meetings(id, json) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET json = excluded.json', [m.id, jsonEncode(m.toJson())]);

  void _putTurn(Turn t) => db.execute(
        'INSERT INTO turns(meeting_id, id, status, attempt_id, json) VALUES (?, ?, ?, ?, ?) '
        'ON CONFLICT(meeting_id, id) DO UPDATE SET status = excluded.status, attempt_id = excluded.attempt_id, json = excluded.json',
        [t.meetingId, t.id, t.status.name, t.attemptId, jsonEncode(t.toJson())],
      );

  int _event(String meetingId, String kind, int? turnId, [DateTime? at, String? detail]) {
    db.execute('INSERT INTO events(meeting_id, kind, turn_id, at, detail) VALUES (?, ?, ?, ?, ?)',
        [meetingId, kind, turnId, (at ?? DateTime.now()).toUtc().toIso8601String(), detail]);
    return db.lastInsertRowId;
  }

  @override
  List<Map<String, dynamic>> activity(String meetingId) => [
        for (final r in db.select('SELECT seq, kind, turn_id, at, detail FROM events WHERE meeting_id = ? ORDER BY seq', [meetingId]))
          {'seq': r['seq'], 'kind': r['kind'], 'turnId': r['turn_id'], 'at': r['at'], if (r['detail'] != null) 'detail': r['detail']}
      ];

  /// 시험용: 커밋 직전에 끼어드는 실패
  void Function()? beforeCommitHook;

  @override
  int commit({required Meeting meeting, List<Turn> turns = const [], required String event, int? turnId, DateTime? at, String? detail}) => _tx(() {
        _putMeeting(meeting);
        for (final t in turns) {
          _putTurn(t);
        }
        final seq = _event(meeting.id, event, turnId, at, detail);
        beforeCommitHook?.call();
        return seq;
      });

  @override
  bool claimTurn(Meeting meeting, Turn turn, String attemptId, String prompt, int version) => _tx(() {
        // 차례 행이 아직 없으면 ready로 만든다
        final exists = db.select('SELECT status FROM turns WHERE meeting_id = ? AND id = ?', [meeting.id, turn.id]);
        if (exists.isEmpty) {
          _putMeeting(meeting);
          _putTurn(turn);
        }
        final claimed = Turn.fromJson(turn.toJson())
          ..status = TurnStatus.running
          ..attemptId = attemptId
          ..prompt = prompt
          ..versionAtDispatch = version;
        db.execute(
          "UPDATE turns SET status = 'running', attempt_id = ?, json = ? WHERE meeting_id = ? AND id = ? AND status = 'ready'",
          [attemptId, jsonEncode(claimed.toJson()), meeting.id, turn.id],
        );
        if (db.updatedRows == 0) return false;
        _event(meeting.id, 'started', turn.id);
        return true;
      });

  @override
  Meeting? load(String meetingId) {
    final r = db.select('SELECT json FROM meetings WHERE id = ?', [meetingId]);
    if (r.isEmpty) return null;
    final turns = [
      for (final row in db.select('SELECT json FROM turns WHERE meeting_id = ? ORDER BY id', [meetingId]))
        Turn.fromJson(jsonDecode(row['json'] as String))
    ];
    return Meeting.fromJson(jsonDecode(r.first['json'] as String), turns);
  }

  @override
  List<String> meetingIds() => [for (final r in db.select('SELECT id FROM meetings ORDER BY rowid')) r['id'] as String];

  @override
  List<EngineEvent> eventsAfter(int seq, {String? meetingId}) => [
        for (final r in db.select(
          meetingId == null
              ? 'SELECT seq, meeting_id, kind, turn_id FROM events WHERE seq > ? ORDER BY seq'
              : 'SELECT seq, meeting_id, kind, turn_id FROM events WHERE seq > ? AND meeting_id = ? ORDER BY seq',
          meetingId == null ? [seq] : [seq, meetingId],
        ))
          EngineEvent(r['seq'] as int, r['meeting_id'] as String, r['kind'] as String, r['turn_id'] as int?)
      ];

  @override
  int get lastSeq => (db.select('SELECT COALESCE(MAX(seq), 0) AS s FROM events').first['s'] as int);

  @override
  void close() => db.dispose();
}
