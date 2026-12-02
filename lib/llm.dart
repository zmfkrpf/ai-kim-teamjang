import 'dart:convert';

import 'package:http/http.dart' as http;

import 'models.dart';
import 'store.dart';

class ChatTurn {
  final String role; // user | assistant
  final String text;
  const ChatTurn(this.role, this.text);
}

class LlmReply {
  final String text;
  final int tokens;
  const LlmReply(this.text, this.tokens);
}

class LlmError implements Exception {
  final String message;
  LlmError(this.message);
  @override
  String toString() => message;
}

/// 폰에서 각 AI 회사로 직접 호출한다. 운영자 서버를 거치지 않는다.
class Llm {
  static const _timeout = Duration(seconds: 120);

  static Future<LlmReply> ask(Member m,
      {required String system,
      required List<ChatTurn> turns,
      int maxTokens = 1500}) async {
    final key = await Store.i.keyOf(m.id);
    if (key == null || key.isEmpty) throw LlmError('${m.label}의 키가 없어요');
    try {
      switch (m.provider) {
        case Provider.claude:
          return await _claude(m, key, system, turns, maxTokens);
        case Provider.gemini:
          return await _gemini(m, key, system, turns, maxTokens);
        case Provider.openai:
          return await _openaiLike('https://api.openai.com/v1/chat/completions',
              m, key, system, turns, maxTokens, useMaxCompletion: true);
        case Provider.grok:
          return await _openaiLike('https://api.x.ai/v1/chat/completions', m,
              key, system, turns, maxTokens);
        case Provider.perplexity:
          return await _openaiLike('https://api.perplexity.ai/chat/completions',
              m, key, system, turns, maxTokens);
      }
    } on LlmError {
      rethrow;
    } catch (e) {
      throw LlmError('네트워크 오류: $e');
    }
    // ignore: dead_code
    throw LlmError('지원하지 않는 AI예요');
  }

  /// AI 회사가 보낸 오류 사유 (있으면)
  static String _reason(String body) {
    try {
      final j = jsonDecode(body);
      final m = j['error']?['message'] ?? j['message'];
      if (m != null) {
        final s = '$m'.replaceAll('\n', ' ');
        return s.length > 200 ? '${s.substring(0, 200)}…' : s;
      }
    } catch (_) {}
    return body.length > 160 ? body.substring(0, 160) : body;
  }

  static String _friendly(int code, String body) {
    final why = _reason(body);
    final lower = why.toLowerCase();
    if (lower.contains('api key not valid') || lower.contains('api_key_invalid') || lower.contains('invalid api key')) {
      return '키가 올바르지 않아요. 키를 처음부터 끝까지 다시 복사해 주세요.';
    }
    switch (code) {
      case 400:
        return '요청을 받아주지 않았어요 ($why)';
      case 401:
      case 403:
        return '키가 맞지 않거나 권한이 없어요 ($why)';
      case 404:
        return '모델을 찾을 수 없어요 ($why)';
      case 429:
        return '무료 한도를 다 썼어요. 잠시 후(또는 내일) 다시 시도해 주세요.';
      default:
        return '오류 $code: $why';
    }
  }

  /// Gemini 키로 쓸 수 있는 모델 중 가장 좋은 무료 모델을 고른다.
  /// 성공하면 모델 이름, 실패하면 LlmError.
  static const geminiPreferred = [
    'gemini-4-hydrogen',
    'gemini-3.8-flash',
    'gemini-3.6-flash',
    'gemini-3.5-flash-lite',
    'gemini-3.1-flash-lite',
    'gemini-2.5-flash',
  ];

  static Future<String> geminiPickModel(String key) async {
    final http.Response res;
    try {
      res = await http.get(
          Uri.parse('https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000'),
          headers: {'x-goog-api-key': key}).timeout(const Duration(seconds: 30));
    } catch (e) {
      throw LlmError('인터넷 연결을 확인해 주세요 ($e)');
    }
    final body = utf8.decode(res.bodyBytes);
    if (res.statusCode != 200) throw LlmError(_friendly(res.statusCode, body));
    final names = <String>[];
    for (final m in ((jsonDecode(body)['models'] ?? []) as List)) {
      final methods = ((m['supportedGenerationMethods'] ?? []) as List).map((e) => '$e');
      if (!methods.contains('generateContent')) continue;
      names.add('${m['name']}'.replaceFirst('models/', ''));
    }
    for (final p in geminiPreferred) {
      if (names.contains(p)) return p;
    }
    final flash = names.where((n) => n.contains('flash') && !n.contains('image') && !n.contains('tts') && !n.contains('live'));
    if (flash.isNotEmpty) return flash.first;
    if (names.isNotEmpty) return names.first;
    throw LlmError('이 키로 쓸 수 있는 모델이 없어요');
  }

  static List<ChatTurn> _merged(List<ChatTurn> turns) {
    // 같은 역할이 연속되면 합친다 (일부 API가 요구)
    final out = <ChatTurn>[];
    for (final t in turns) {
      if (out.isNotEmpty && out.last.role == t.role) {
        out[out.length - 1] = ChatTurn(t.role, '${out.last.text}\n\n${t.text}');
      } else {
        out.add(t);
      }
    }
    if (out.isEmpty || out.first.role != 'user') {
      out.insert(0, const ChatTurn('user', '시작해 주세요.'));
    }
    return out;
  }

  static Future<LlmReply> _claude(Member m, String key, String system,
      List<ChatTurn> turns, int maxTokens) async {
    final res = await http
        .post(Uri.parse('https://api.anthropic.com/v1/messages'),
            headers: {
              'x-api-key': key,
              'anthropic-version': '2023-06-01',
              'content-type': 'application/json',
            },
            body: jsonEncode({
              'model': m.model,
              'max_tokens': maxTokens,
              'system': system,
              'messages': _merged(turns)
                  .map((t) => {'role': t.role, 'content': t.text})
                  .toList(),
            }))
        .timeout(_timeout);
    final body = utf8.decode(res.bodyBytes);
    if (res.statusCode != 200) throw LlmError(_friendly(res.statusCode, body));
    final j = jsonDecode(body);
    final text = ((j['content'] ?? []) as List)
        .where((c) => c['type'] == 'text')
        .map((c) => c['text'])
        .join('\n');
    final u = j['usage'] ?? {};
    return LlmReply(text,
        ((u['input_tokens'] ?? 0) as int) + ((u['output_tokens'] ?? 0) as int));
  }

  static Future<LlmReply> _gemini(Member m, String key, String system,
      List<ChatTurn> turns, int maxTokens) async {
    final res = await http
        .post(
            Uri.parse(
                'https://generativelanguage.googleapis.com/v1beta/models/${m.model}:generateContent'),
            headers: {
              'x-goog-api-key': key,
              'content-type': 'application/json',
            },
            body: jsonEncode({
              'systemInstruction': {
                'parts': [
                  {'text': system}
                ]
              },
              'contents': _merged(turns)
                  .map((t) => {
                        'role': t.role == 'assistant' ? 'model' : 'user',
                        'parts': [
                          {'text': t.text}
                        ]
                      })
                  .toList(),
              // 최신 Gemini는 답하기 전에 생각하는 데도 토큰을 써서, 그만큼 여유를 더 준다
              'generationConfig': {'maxOutputTokens': maxTokens + 4000},
            }))
        .timeout(_timeout);
    final body = utf8.decode(res.bodyBytes);
    if (res.statusCode != 200) throw LlmError(_friendly(res.statusCode, body));
    final j = jsonDecode(body);
    final cands = (j['candidates'] ?? []) as List;
    if (cands.isEmpty) throw LlmError('답변이 비어 있어요');
    final parts = (cands.first['content']?['parts'] ?? []) as List;
    final text = parts.map((p) => p['text'] ?? '').join('\n');
    final u = j['usageMetadata'] ?? {};
    return LlmReply(text, (u['totalTokenCount'] ?? 0) as int);
  }

  static Future<LlmReply> _openaiLike(String url, Member m, String key,
      String system, List<ChatTurn> turns, int maxTokens,
      {bool useMaxCompletion = false}) async {
    final res = await http
        .post(Uri.parse(url),
            headers: {
              'authorization': 'Bearer $key',
              'content-type': 'application/json',
            },
            body: jsonEncode({
              'model': m.model,
              if (useMaxCompletion) 'max_completion_tokens': maxTokens,
              if (!useMaxCompletion) 'max_tokens': maxTokens,
              'messages': [
                {'role': 'system', 'content': system},
                ..._merged(turns)
                    .map((t) => {'role': t.role, 'content': t.text}),
              ],
            }))
        .timeout(_timeout);
    final body = utf8.decode(res.bodyBytes);
    if (res.statusCode != 200) throw LlmError(_friendly(res.statusCode, body));
    final j = jsonDecode(body);
    final text = j['choices']?[0]?['message']?['content'] ?? '';
    final u = j['usage'] ?? {};
    return LlmReply(text.toString(), (u['total_tokens'] ?? 0) as int);
  }

  /// 연결 테스트 ("면접")
  static Future<String?> interview(Member m) async {
    try {
      final r = await ask(m,
          system: '한 문장으로만 답한다.',
          turns: const [ChatTurn('user', '자기소개를 한국어 한 문장으로 해 주세요.')],
          maxTokens: 300);
      return r.text.isEmpty ? '빈 답변이 왔어요' : null;
    } catch (e) {
      return e.toString();
    }
  }
}

/// AI 답변 안의 JSON 덩어리를 찾아 읽는다.
Map<String, dynamic>? extractJson(String text) {
  final start = text.indexOf('{');
  final end = text.lastIndexOf('}');
  if (start < 0 || end <= start) return null;
  try {
    return Map<String, dynamic>.from(jsonDecode(text.substring(start, end + 1)));
  } catch (_) {
    return null;
  }
}
