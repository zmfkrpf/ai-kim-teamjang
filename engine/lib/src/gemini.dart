import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'model.dart';
import 'turn_engine.dart';

/// Gemini 무료 키 어댑터. 결제 계정이 없는 무료 키라 구조적으로 과금되지 않는다.
/// 무료 키로 보낸 내용은 구글의 모델 개선에 쓰일 수 있으므로 회의 시작 전에 알린다.
class GeminiAdapter implements Adapter {
  static const dataUseNotice = '이 회의에는 무료 Gemini 키 팀원이 있어요. 무료 키로 보낸 회의 내용은 구글의 모델 개선에 쓰일 수 있으니 '
      '기밀·개인정보는 넣지 마세요.';

  /// 무료 등급에서 먼저 시도할 모델 (2026-12 기준)
  static const preferred = [
    'gemini-4-hydrogen',
    'gemini-3.8-flash',
    'gemini-3.5-flash-lite',
    'gemini-2.5-flash',
  ];

  final String Function() key;
  String? model;
  final HttpClient _http;
  final DateTime Function() now;

  GeminiAdapter({required this.key, this.model, HttpClient? http, DateTime Function()? now})
      : _http = http ?? HttpClient(),
        now = now ?? DateTime.now;

  static const _base = 'https://generativelanguage.googleapis.com/v1beta';

  Future<(int, Map<String, dynamic>)> _send(String method, String path, [Map<String, dynamic>? body]) async {
    final req = await _http.openUrl(method, Uri.parse('$_base$path'));
    req.headers.set('x-goog-api-key', key());
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    Map<String, dynamic> j;
    try {
      j = Map<String, dynamic>.from(jsonDecode(text));
    } catch (_) {
      j = {'raw': text};
    }
    return (res.statusCode, j);
  }

  /// 이 키로 쓸 수 있는 모델 중 가장 좋은 무료 모델
  Future<String> pickModel() async {
    final (code, j) = await _send('GET', '/models?pageSize=1000');
    if (code != 200) throw StateError(reason(j));
    final names = <String>[
      for (final m in (j['models'] as List? ?? const []))
        if (((m['supportedGenerationMethods'] as List?) ?? const []).contains('generateContent')) '${m['name']}'.replaceFirst('models/', '')
    ];
    for (final p in preferred) {
      if (names.contains(p)) return p;
    }
    return names.firstWhere((n) => n.contains('flash'), orElse: () => names.isEmpty ? throw StateError('쓸 수 있는 모델이 없어요') : names.first);
  }

  static String reason(Map<String, dynamic> j) {
    final m = j['error']?['message'] ?? j['raw'] ?? j.toString();
    final s = '$m'.replaceAll('\n', ' ');
    return s.length > 200 ? '${s.substring(0, 200)}…' : s;
  }

  /// 429를 '잠깐 쉬면 되는 속도 제한'과 '하루·기간 한도 소진'으로 나눈다.
  static ({bool exhausted, Duration? retry}) classify429(Map<String, dynamic> j) {
    final msg = reason(j).toLowerCase();
    Duration? retry;
    for (final d in (j['error']?['details'] as List? ?? const [])) {
      final r = d is Map ? d['retryDelay'] : null;
      if (r is String && r.endsWith('s')) {
        final sec = double.tryParse(r.substring(0, r.length - 1));
        if (sec != null) retry = Duration(milliseconds: (sec * 1000).round());
      }
    }
    final exhausted = msg.contains('per day') || msg.contains('perday') || msg.contains('daily') || retry == null || retry > const Duration(minutes: 2);
    return (exhausted: exhausted, retry: retry);
  }

  @override
  Future<TurnResult> perform(TurnTask task) async {
    const late = Failed('마감 시각이 지나 Gemini에 새 요청을 보내지 않았어요');
    if (task.expired) return late;
    try {
      model ??= await pickModel();
    } catch (e) {
      return Failed('Gemini 연결 확인 실패: $e');
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      // 생성 요청 직전에 마감·취소를 확인한다 (마감 뒤 새 생성 요청 0건)
      if (task.expired) return late;
      final (code, j) = await _send('POST', '/models/$model:generateContent', {
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': task.instructions}
            ]
          }
        ],
      });
      if (code == 200) {
        final parts = (j['candidates'] as List?)?.firstOrNull?['content']?['parts'] as List? ?? const [];
        final text = parts.map((p) => p['text'] ?? '').join().trim();
        if (text.isEmpty) return const Failed('Gemini가 빈 답을 보냈어요');
        return Spoke(text);
      }
      if (code == 429) {
        final c = classify429(j);
        if (!c.exhausted && attempt == 0) {
          // 잠깐의 속도 제한: 마감 안에 다시 보낼 수 있을 때만 한 번 기다렸다 재시도
          if (!task.fitsBeforeDeadline(c.retry!)) return Failed('Gemini 속도 제한 (${reason(j)}) · 마감 안에 재시도할 수 없어요');
          await Future<void>.delayed(c.retry!);
          continue;
        }
        // 공급자가 리셋 시각을 정확히 주지 않으므로 추측하지 않는다
        return LimitHit(detail: reason(j));
      }
      final why = reason(j);
      if (why.toLowerCase().contains('api key not valid')) return const Failed('Gemini 키가 올바르지 않아요');
      return Failed('Gemini 오류 $code: $why');
    }
    return const Failed('Gemini 요청 실패');
  }
}
