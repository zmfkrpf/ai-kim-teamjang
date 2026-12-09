import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'model.dart';
import 'turn_engine.dart';
import 'vault.dart';

/// Gemini 무료 키 어댑터. 결제 계정이 없는 무료 키라 구조적으로 과금되지 않는다.
/// 무료 키로 보낸 내용은 구글의 모델 개선에 쓰일 수 있으므로 회의 시작 전에 알린다.
/// 사용자가 직접 고른 Gemini 경로: 'agy'(구독) 또는 'key'(무료 키). 고르지 않았으면 null → Gemini 팀원 없음.
/// 한쪽이 준비되지 않아도 다른 쪽으로 자동 전환하지 않는다.
String? geminiRoute(Vault v) {
  final r = v.read('gemini_route');
  return r == 'agy' || r == 'key' ? r : null;
}

void setGeminiRoute(Vault v, String route) => v.write('gemini_route', route);

/// 회의에 쓸 수 있는 Gemini 키가 있는지: 키가 있고, 사용자가 무료 등급·결제 미연결을 확인했어야 한다.
/// 구버전에서 확인 없이 등록한 키는 확인 전까지 생성 요청에 쓰지 않는다.
bool geminiKeyUsable(Vault vault) => vault.has('gemini_key') && vault.has('gemini_free_confirmed');

/// 무료 등급·결제 미연결 질문의 답을 기록한다.
/// - 예: 키와 확인 시각을 저장
/// - 아니오 + 지금 등록된 키와 같은 키: 기존 확인을 취소해 확인 전까지 생성 요청을 막는다
/// - 아니오 + 다른 새 키: 새 키를 등록하지 않고 기존 키·확인은 그대로 둔다
void recordGeminiFreeAnswer(Vault vault, String key, {required bool free, DateTime? at}) {
  if (free) {
    vault.write('gemini_key', key);
    vault.write('gemini_free_confirmed', (at ?? DateTime.now()).toIso8601String());
  } else if (vault.read('gemini_key') == key) {
    vault.delete('gemini_free_confirmed');
  }
}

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

  /// 503 같은 일시 오류 때 같은 모델로 다시 보내기 전 기다리는 시간 (순서대로)
  final List<Duration> transientDelays;

  /// 이 키로 쓸 수 있는 생성 모델 (모델 선택 때 채움)
  List<String> _available = const [];
  final HttpClient _http;
  final DateTime Function() now;

  GeminiAdapter({
    required this.key,
    this.model,
    HttpClient? http,
    DateTime Function()? now,
    this.transientDelays = const [Duration(seconds: 3), Duration(seconds: 8)],
  })  : _http = http ?? HttpClient(),
        now = now ?? DateTime.now;

  static const _base = 'https://generativelanguage.googleapis.com/v1beta';

  Future<(int, Map<String, dynamic>)> _send(String method, String path, [Map<String, dynamic>? body, TurnTask? task]) async {
    final req = await _http.openUrl(method, Uri.parse('$_base$path'));
    // 연결이 늦게 열려 그 사이 차례가 마감·취소됐다면 회의 내용을 보내지 않고 끊는다
    if (task != null && task.expired) {
      req.abort(const _Late());
      throw const _Late();
    }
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
    _available = names;
    // 무료 허용 목록에 있는 모델만 쓴다. 공통 모델이 없으면 생성 요청을 보내지 않는다.
    for (final p in preferred) {
      if (names.contains(p)) return p;
    }
    throw StateError('이 키로 쓸 수 있는 허용 무료 모델이 없어요 (${preferred.join(', ')})');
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

  /// 지금 모델이 붐빌 때 넘어갈 다음 무료 모델
  Future<String?> _fallbackAfter(String current) async {
    if (_available.isEmpty) {
      try {
        await pickModel();
      } catch (_) {
        return null;
      }
    }
    final order = [...preferred.where(_available.contains)];
    final i = order.indexOf(current);
    for (final m in order.skip(i < 0 ? 0 : i + 1)) {
      if (m != current) return m;
    }
    return null;
  }

  static bool _transient(int code) => code == 500 || code == 502 || code == 503 || code == 504;

  @override
  Future<TurnResult> perform(TurnTask task) async {
    const late = Failed('마감 시각이 지나 Gemini에 새 요청을 보내지 않았어요');
    if (task.expired) return late;
    try {
      model ??= await pickModel();
    } catch (e) {
      return Failed('Gemini 연결 확인 실패: $e');
    }
    // 이 요청이 쓰는 모델. 다른 회의가 공용 기본값(model)을 바꿔도 이 요청의 기록은 바뀌지 않는다.
    var use = model!;
    var rateRetried = false;
    var transientOnModel = 0;
    final tried = <String>{use};
    String lastError = '';
    for (var attempt = 0; attempt < 8; attempt++) {
      // 생성 요청 직전에 마감·취소를 확인한다 (마감 뒤 새 생성 요청 0건)
      if (task.expired) return late;
      int code;
      Map<String, dynamic> j;
      try {
        (code, j) = await _send('POST', '/models/$use:generateContent', {
          'contents': [
            {
              'role': 'user',
              'parts': [
                {'text': task.instructions}
              ]
            }
          ],
        }, task);
      } on _Late {
        return late;
      } on IOException catch (e) {
        (code, j) = (503, {'raw': '네트워크 오류: $e'});
      }
      if (code == 200) {
        final parts = (j['candidates'] as List?)?.firstOrNull?['content']?['parts'] as List? ?? const [];
        final text = parts.map((p) => p['text'] ?? '').join().trim();
        if (text.isEmpty) return const Failed('Gemini가 빈 답을 보냈어요');
        final version = j['modelVersion'];
        return Spoke(text, model: use, modelVersion: version is String && version.isNotEmpty ? version : null);
      }
      if (code == 429) {
        final c = classify429(j);
        if (!c.exhausted && !rateRetried) {
          // 잠깐의 속도 제한: 마감 안에 다시 보낼 수 있을 때만 한 번 기다렸다 재시도
          if (!task.fitsBeforeDeadline(c.retry!)) return Failed('Gemini 속도 제한 (${reason(j)}) · 마감 안에 재시도할 수 없어요');
          rateRetried = true;
          await Future<void>.delayed(c.retry!);
          continue;
        }
        // 공급자가 리셋 시각을 정확히 주지 않으므로 추측하지 않는다
        return LimitHit(detail: reason(j));
      }
      lastError = reason(j);
      if (_transient(code)) {
        // 서버가 잠깐 붐빔: 같은 모델로 잠시 뒤 재시도, 그래도 안 되면 다른 무료 모델로
        if (transientOnModel < transientDelays.length) {
          final wait = transientDelays[transientOnModel++];
          if (!task.fitsBeforeDeadline(wait)) return Failed('Gemini 일시 오류 $code ($lastError) · 마감 안에 재시도할 수 없어요');
          await Future<void>.delayed(wait);
          continue;
        }
        final next = await _fallbackAfter(use);
        if (next != null && tried.add(next)) {
          use = next;
          model = next; // 이후 차례도 덜 붐비는 모델로
          transientOnModel = 0;
          continue;
        }
        return Failed('Gemini 일시 오류 $code가 계속돼요 ($lastError)');
      }
      if (lastError.toLowerCase().contains('api key not valid')) return const Failed('Gemini 키가 올바르지 않아요');
      return Failed('Gemini 오류 $code: $lastError');
    }
    return Failed('Gemini 요청 실패 ($lastError)');
  }
}

class _Late implements Exception {
  const _Late();
}
