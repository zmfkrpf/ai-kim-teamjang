// CI 전용 가짜 agy: 자식 프로세스를 띄운 뒤 오래 기다린다 (마감 시 프로세스 트리 종료 점검용)
import 'dart:io';

Future<void> main(List<String> args) async {
  if (args.isNotEmpty && args.first == '--help') {
    stdout.writeln('Usage: agy [options]\n  --settings <json>  per-invocation settings');
    return;
  }
  final dir = File(Platform.resolvedExecutable).parent.path;
  File('$dir${Platform.pathSeparator}fake_parent.pid').writeAsStringSync('$pid');
  final child = Platform.isWindows
      ? await Process.start('ping', ['-n', '120', '127.0.0.1'])
      : await Process.start('sleep', ['120']);
  File('$dir${Platform.pathSeparator}fake_child.pid').writeAsStringSync('${child.pid}');
  File('$dir${Platform.pathSeparator}fake_cwd.txt').writeAsStringSync(Directory.current.path);
  await child.exitCode;
}
