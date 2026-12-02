// AI김팀장 업무 게시판 커넥터 (MCP stdio 서버)
// Claude 데스크톱이 이 프로그램을 실행해, 게시판의 일감을 가져가고 결과를 제출한다.
// 외부 네트워크를 쓰지 않고, 이 PC의 게시판 폴더만 읽고 쓴다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_kim_board/board_core.dart'; // 빌드 때 lib/board_core.dart를 복사해 씀

late final BoardCore board;

void send(Map<String, dynamic> msg) {
  stdout.add(utf8.encode('${jsonEncode(msg)}\n'));
}

void log(String s) => stderr.writeln('[ai-kim-teamjang] $s');

const instructions = '''
AI김팀장 업무 게시판이에요. 사용자가 "김팀장 일감 처리해"처럼 말하면:
1) list_tasks로 열린 일감을 확인하고,
2) get_task로 지시서를 읽은 뒤 지시대로 작업하고,
3) submit_result로 완성된 결과 전체를 제출하세요.
일감이 여러 개면 하나씩 모두 처리하세요. 결과는 요약하지 말고 지시서가 요구한 형식 그대로 제출하세요.''';

final tools = [
  {
    'name': 'list_tasks',
    'description': 'AI김팀장 업무 게시판에서 아직 처리하지 않은 일감 목록을 보여준다. (List open tasks on the AI Kim Teamjang board.)',
    'inputSchema': {'type': 'object', 'properties': {}},
  },
  {
    'name': 'get_task',
    'description': '일감 하나의 전체 지시서를 읽는다. 지시서를 읽은 뒤 그대로 작업한다. (Read the full instructions of one task.)',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'task_id': {'type': 'string', 'description': 'list_tasks에 나온 일감 id'}
      },
      'required': ['task_id'],
    },
  },
  {
    'name': 'submit_result',
    'description': '작업을 마친 일감의 결과 전체를 제출한다. 제출하면 AI김팀장이 다음 단계로 넘어간다. (Submit the full result of a task.)',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'task_id': {'type': 'string'},
        'result': {'type': 'string', 'description': '지시서가 요구한 결과물 전체 (요약 금지)'}
      },
      'required': ['task_id', 'result'],
    },
  },
];

Future<Map<String, dynamic>> callTool(String name, Map<String, dynamic> args) async {
  String text;
  var isError = false;
  switch (name) {
    case 'list_tasks':
      final open = (await board.all()).where((t) => t.target == 'board' && t.status != 'done' && t.status != 'cancelled').toList();
      if (open.isEmpty) {
        text = '지금 처리할 일감이 없어요.';
      } else {
        text = open
            .map((t) => '- task_id: ${t.id}\n  제목: ${t.title}\n  담당: ${t.memberLabel}\n  등록: ${t.createdAt.toLocal()}')
            .join('\n');
        text = '열린 일감 ${open.length}개:\n$text';
      }
      break;
    case 'get_task':
      final t = await board.read('${args['task_id']}');
      if (t == null) {
        text = '일감을 찾을 수 없어요: ${args['task_id']}';
        isError = true;
      } else {
        if (t.status == 'open') {
          t.status = 'taken';
          await board.save(t);
        }
        text = '제목: ${t.title}\n담당: ${t.memberLabel}\n\n=== 지시서 ===\n${t.instructions}\n\n=== 끝 ===\n작업을 마치면 submit_result(task_id: "${t.id}")로 결과 전체를 제출하세요.';
      }
      break;
    case 'submit_result':
      final r = '${args['result'] ?? ''}'.trim();
      if (r.isEmpty) {
        text = '결과가 비어 있어요. 결과 전체를 넣어 다시 제출하세요.';
        isError = true;
      } else {
        final t = await board.submit('${args['task_id']}', r);
        if (t == null) {
          text = '일감을 찾을 수 없어요: ${args['task_id']}';
          isError = true;
        } else {
          final left = (await board.all()).where((x) => x.target == 'board' && x.status != 'done' && x.status != 'cancelled').length;
          text = '제출했어요: ${t.title}. 남은 일감 $left개.';
        }
      }
      break;
    default:
      text = '알 수 없는 도구: $name';
      isError = true;
  }
  return {
    'content': [
      {'type': 'text', 'text': text}
    ],
    'isError': isError,
  };
}

Future<void> handle(Map<String, dynamic> msg) async {
  final id = msg['id'];
  final method = msg['method'];
  final params = Map<String, dynamic>.from(msg['params'] ?? {});
  if (method == null) return; // 응답 메시지는 무시
  try {
    switch (method) {
      case 'initialize':
        await board.touchHeartbeat('initialize');
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'protocolVersion': params['protocolVersion'] ?? '2025-06-18',
            'capabilities': {'tools': {}},
            'serverInfo': {'name': 'ai-kim-teamjang', 'version': '0.2.1'},
            'instructions': instructions,
          }
        });
        break;
      case 'tools/list':
        send({'jsonrpc': '2.0', 'id': id, 'result': {'tools': tools}});
        break;
      case 'tools/call':
        await board.touchHeartbeat('${params['name']}');
        final r = await callTool('${params['name']}', Map<String, dynamic>.from(params['arguments'] ?? {}));
        send({'jsonrpc': '2.0', 'id': id, 'result': r});
        break;
      case 'ping':
        send({'jsonrpc': '2.0', 'id': id, 'result': {}});
        break;
      default:
        if (id != null) {
          send({
            'jsonrpc': '2.0',
            'id': id,
            'error': {'code': -32601, 'message': 'Method not found: $method'}
          });
        }
    }
  } catch (e) {
    log('error: $e');
    if (id != null) {
      send({
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': -32603, 'message': '$e'}
      });
    }
  }
}

Future<void> main(List<String> argv) async {
  // --board <폴더> 로 게시판 위치를 받는다 (없으면 기본 위치)
  final i = argv.indexOf('--board');
  board = BoardCore(i >= 0 && i + 1 < argv.length ? Directory(argv[i + 1]) : BoardCore.defaultDir());
  await board.touchHeartbeat('start');
  log('board: ${board.dir.path}');
  await stdin.transform(utf8.decoder).transform(const LineSplitter()).asyncMap((line) async {
    if (line.trim().isEmpty) return;
    try {
      await handle(Map<String, dynamic>.from(jsonDecode(line)));
    } catch (e) {
      log('bad message: $e');
    }
  }).drain<void>();
}
