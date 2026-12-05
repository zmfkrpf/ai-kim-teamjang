import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kimteam_engine/kimteam_engine.dart';
import 'package:test/test.dart';

const primary = 'gemini-4-hydrogen';
const backup = 'gemini-3.8-flash';

// All product HTTP requests terminate at the test process.
class LoopbackClient implements HttpClient {
  final int port;
  final inner = HttpClient();
  LoopbackClient(this.port);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      inner.openUrl(method, Uri.http('127.0.0.1:$port', url.path));

  @override
  void close({bool force = false}) => inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> reply(String version) => {
  'modelVersion': version,
  'candidates': [
    {
      'content': {
        'parts': [
          {'text': 'Reply from $version'},
        ],
      },
    },
  ],
};

void main() {
  late SqliteStore db;
  late HttpServer provider;
  late LoopbackClient transport;
  late GeminiAdapter adapter;
  late List<String> available;
  late List<String> generationRequests;
  late Future<void> Function(HttpRequest, String, String) generate;

  TurnEngine meeting(String name) {
    final member = Member(id: 'gemini:2', name: 'Gemini');
    return TurnEngine(
      meeting: Meeting(id: name, agenda: name, order: [member.id], rounds: 1),
      members: [member],
      adapters: {member.id: adapter},
      store: db,
    );
  }

  setUp(() async {
    db = SqliteStore.memory();
    provider = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    transport = LoopbackClient(provider.port);
    adapter = GeminiAdapter(
      key: () => 'local-test-only',
      http: transport,
      transientDelays: const [],
    );
    available = [primary, backup];
    generationRequests = [];
    generate = (request, model, _) async {
      request.response.write(jsonEncode(reply('$model-resolved')));
    };
    provider.listen((request) async {
      if (request.method == 'GET') {
        await request.drain<void>();
        request.response.write(
          jsonEncode({
            'models': [
              for (final model in available)
                {
                  'name': 'models/$model',
                  'supportedGenerationMethods': ['generateContent'],
                },
            ],
          }),
        );
      } else {
        final body = jsonDecode(await utf8.decoder.bind(request).join());
        final input = body['contents'][0]['parts'][0]['text'] as String;
        final target = request.uri.pathSegments.last.split(':').first;
        generationRequests.add(target);
        await generate(request, target, input);
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    transport.close(force: true);
    await provider.close(force: true);
    db.close();
  });

  test(
    'no allowlisted model in returned catalog: zero generation requests',
    () async {
      available = ['unlisted-flash-example'];
      await meeting('unlisted').step();
      expect(generationRequests, isEmpty);
    },
  );

  test('the turn records the version reported by the provider', () async {
    await meeting('aliased').step();
    expect(db.load('aliased')!.turns.first.model, '$primary-resolved');
  });

  test('fallback in meeting B cannot relabel meeting A response', () async {
    final firstArrived = Completer<void>();
    final release = Completer<void>();
    generate = (request, model, instructions) async {
      if (instructions.contains('MEETING_A_MARKER')) {
        firstArrived.complete();
        await release.future;
      } else if (model == primary) {
        request.response.statusCode = 503;
        request.response.write(
          jsonEncode({
            'error': {'message': 'Unavailable'},
          }),
        );
        return;
      }
      request.response.write(jsonEncode(reply(model)));
    };

    final first = meeting('MEETING_A_MARKER').step();
    try {
      await firstArrived.future.timeout(const Duration(seconds: 5));
      await meeting('MEETING_B_MARKER').step();
    } finally {
      release.complete();
    }
    await first;
    expect(generationRequests, [primary, primary, backup]);
    expect(db.load('MEETING_B_MARKER')!.turns.first.model, backup);
    expect(db.load('MEETING_A_MARKER')!.turns.first.model, primary);
  });
}
