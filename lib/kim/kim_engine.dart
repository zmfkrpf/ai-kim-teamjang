// 김팀장 엔진(kimteam-engine.exe)에 붙는 앱 쪽 클라이언트.
// - 접속 정보(포트·토큰)는 %USERPROFILE%\AIKimTeamjang\engine.json에서만 읽는다. 토큰은 화면·로그에 쓰지 않는다.
// - 엔진이 꺼져 있으면 앱 실행 파일 옆의 kimteam-engine.exe를 띄운다.
// - 화면이 열려 있는 동안 15초마다 hello를 보내 엔진이 혼자 꺼지지 않게 한다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

class KimEngineError implements Exception {
  final String message;
  KimEngineError(this.message);
  @override
  String toString() => message;
}

class KimEngine {
  KimEngine._();
  static final i = KimEngine._();

  static const clientId = 'kim-app';
  final _http = http.Client();
  int? _port;
  String? _token;
  Timer? _beat;

  /// 엔진은 윈도우 PC용이다 (개발용으로 다른 데스크톱도 허용)
  static bool get supported => Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  static Directory get home {
    final o = Platform.environment['KIMTEAM_HOME'];
    if (o != null && o.isNotEmpty) return Directory(o);
    final h = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
    return Directory('$h${Platform.pathSeparator}AIKimTeamjang');
  }

  File get _info => File('${home.path}${Platform.pathSeparator}engine.json');

  bool _readInfo() {
    try {
      if (!_info.existsSync()) return false;
      final j = jsonDecode(_info.readAsStringSync());
      _port = j['port'] as int;
      _token = j['token'] as String;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _ping() async {
    if (_port == null && !_readInfo()) return false;
    try {
      await _send('GET', '/health', null, const Duration(seconds: 3));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 엔진에 연결한다. 꺼져 있으면 띄우고 최대 10초 기다린다.
  Future<void> ensure() async {
    if (await _ping()) {
      _startBeat();
      return;
    }
    _port = null;
    if (await _ping()) {
      _startBeat();
      return;
    }
    final dir = File(Platform.resolvedExecutable).parent.path;
    final exe = '$dir${Platform.pathSeparator}kimteam-engine${Platform.isWindows ? '.exe' : ''}';
    if (!File(exe).existsSync()) {
      throw KimEngineError('김팀장 엔진(kimteam-engine.exe)을 찾지 못했어요. 압축을 푼 폴더에서 앱을 실행해 주세요.');
    }
    await Process.start(exe, const [], mode: ProcessStartMode.detached);
    for (var n = 0; n < 40; n++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      _port = null;
      if (await _ping()) {
        _startBeat();
        return;
      }
    }
    throw KimEngineError('김팀장 엔진이 시작되지 않았어요. 잠시 뒤 다시 시도해 주세요.');
  }

  void _startBeat() {
    _beat ??= Timer.periodic(const Duration(seconds: 15), (_) => post('/hello', {'pid': pid}).catchError((_) => null));
    post('/hello', {'pid': pid}).catchError((_) => null);
  }

  Future<dynamic> get(String path, {Duration timeout = const Duration(seconds: 15)}) => _call('GET', path, null, timeout);
  Future<dynamic> post(String path, [Map<String, dynamic>? body, Duration timeout = const Duration(seconds: 30)]) =>
      _call('POST', path, body ?? const {}, timeout);

  Future<dynamic> _call(String method, String path, Map<String, dynamic>? body, Duration timeout) async {
    try {
      return await _send(method, path, body, timeout);
    } on Exception catch (e) {
      if (e is! SocketException && e is! http.ClientException) rethrow;
      // 엔진이 다시 켜졌을 수 있다 (포트·토큰이 바뀜)
      await ensure();
      return _send(method, path, body, timeout);
    }
  }

  Future<dynamic> _send(String method, String path, Map<String, dynamic>? body, Duration timeout) async {
    if (_port == null && !_readInfo()) throw const SocketException('엔진 접속 정보 없음');
    final req = http.Request(method, Uri.parse('http://127.0.0.1:$_port$path'));
    req.headers['authorization'] = 'Bearer $_token';
    req.headers['x-kimteam-client'] = clientId;
    if (body != null) {
      req.headers['content-type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    final res = await http.Response.fromStream(await _http.send(req).timeout(timeout)).timeout(timeout);
    final text = utf8.decode(res.bodyBytes);
    final j = text.isEmpty ? null : jsonDecode(text);
    if (res.statusCode == 401) {
      _port = null;
      throw const SocketException('엔진 토큰이 바뀜');
    }
    if (res.statusCode != 200) throw KimEngineError(j is Map ? '${j['error']}' : text);
    return j;
  }
}
