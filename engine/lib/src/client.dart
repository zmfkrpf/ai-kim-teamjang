import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'paths.dart';

/// 엔진에 붙는 쪽(독립 앱, Claude 커넥터)이 쓰는 클라이언트.
class EngineClient {
  final int port;
  final String _token;
  final String clientId;
  final HttpClient _http = HttpClient()..connectionTimeout = const Duration(seconds: 5);

  EngineClient({required this.port, required String token, required this.clientId}) : _token = token;

  /// engine.json을 읽어 실행 중인 엔진에 연결한다. 없거나 응답이 없으면 null.
  static Future<EngineClient?> connect(KimPaths paths, {required String clientId}) async {
    try {
      final f = paths.engineInfo;
      if (!f.existsSync()) return null;
      final j = jsonDecode(f.readAsStringSync());
      final c = EngineClient(port: j['port'], token: j['token'], clientId: clientId);
      await c.get('/health').timeout(const Duration(seconds: 3));
      return c;
    } catch (_) {
      return null;
    }
  }

  Future<dynamic> get(String path, {Duration timeout = const Duration(seconds: 70)}) => _send('GET', path, null, timeout);
  Future<dynamic> post(String path, [Map<String, dynamic>? body, Duration timeout = const Duration(seconds: 30)]) =>
      _send('POST', path, body ?? const {}, timeout);

  Future<dynamic> _send(String method, String path, Map<String, dynamic>? body, Duration timeout) async {
    final req = await _http.openUrl(method, Uri.parse('http://127.0.0.1:$port$path'));
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    req.headers.set('x-kimteam-client', clientId);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final res = await req.close().timeout(timeout);
    final text = await res.transform(utf8.decoder).join().timeout(timeout);
    final j = text.isEmpty ? null : jsonDecode(text);
    if (res.statusCode != 200) throw EngineError(res.statusCode, j is Map ? '${j['error']}' : text);
    return j;
  }

  void close() => _http.close(force: true);
}

class EngineError implements Exception {
  final int code;
  final String message;
  EngineError(this.code, this.message);
  @override
  String toString() => message;
}
