// Gemini 구독 연동: 공식 Antigravity CLI(agy)의 헤드리스 모드(agy -p)에 완결된 과업 단위로 위임한다.
//
// 원칙
// - 김팀장은 agy의 인증 정보를 읽거나 재사용하지 않는다. 사용자가 직접 설치·로그인한 공식 agy만 실행한다.
// - 셸을 거치지 않고 인자 배열로 실행한다 (한글·공백·특수문자 보호).
// - 차례마다 임시 격리 폴더를 만들어 그 차례에 넘길 회의록만 넣고, 그 폴더를 작업 폴더로 준다.
//   김팀장 데이터 폴더(회의 DB·인증 정보)는 넘기지 않으며, 끝나면(성공·실패·취소 모두) 지운다.
// - 크레딧(추가 결제) 사용 설정이 켜져 있으면 실행하지 않는다. 사용자 확인 없이는 실행하지 않는다.
// - 마감·취소 때는 자식 프로세스 트리까지 종료하고, 이미 시작한 차례는 다시 보내지 않고 '확인 필요'로 둔다.
// - 종료 코드가 0이 아니거나 출력이 비면 발언으로 저장하지 않는다. 진단용으로 종료 코드와 stderr 일부를 로그에 남긴다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'model.dart';
import 'paths.dart';
import 'turn_engine.dart';
import 'vault.dart';

class AgySetup {
  final KimPaths paths;
  final Vault vault;
  final Map<String, String> env;

  AgySetup(this.paths, {Map<String, String>? env})
      : vault = Vault(paths),
        env = env ?? Platform.environment;

  String get _home => env['USERPROFILE'] ?? env['HOME'] ?? '';
  String get _sep => Platform.pathSeparator;
  String get _gemini => env['GEMINI_HOME'] ?? '$_home$_sep.gemini';

  /// 실행할 agy 파일. KIMTEAM_AGY로 지정하거나 PATH에서 찾는다 (윈도우는 agy.exe만: .cmd는 셸이 필요해 쓰지 않음).
  String? get executable {
    final forced = env['KIMTEAM_AGY'];
    if (forced != null && forced.isNotEmpty) return File(forced).existsSync() ? forced : null;
    final names = Platform.isWindows ? const ['agy.exe'] : const ['agy'];
    for (final dir in (env['PATH'] ?? '').split(Platform.isWindows ? ';' : ':')) {
      if (dir.trim().isEmpty) continue;
      for (final n in names) {
        final f = File('${dir.trim()}$_sep$n');
        if (f.existsSync()) return f.path;
      }
    }
    // 공식 설치 스크립트의 기본 위치 (PATH가 아직 갱신되지 않은 창 대비)
    final local = env['LOCALAPPDATA'];
    if (Platform.isWindows && local != null) {
      final f = File('$local${_sep}agy${_sep}bin${_sep}agy.exe');
      if (f.existsSync()) return f.path;
    }
    return null;
  }

  /// agy 설정에서 크레딧 사용이 켜져 있는지 (켜져 있으면 실행하지 않는다)
  String? get creditsOnReason {
    final files = ['$_gemini${_sep}antigravity-cli${_sep}settings.json', '$_gemini${_sep}config${_sep}config.json'];
    for (final p in files) {
      final f = File(p);
      if (!f.existsSync()) continue;
      try {
        final j = jsonDecode(f.readAsStringSync());
        bool on(dynamic m) =>
            m is Map && (m['useG1Credits'] == true || m['useAiCredits'] == true || (m['userSettings'] is Map && on(m['userSettings'])));
        if (on(j)) return 'agy 설정에서 AI 크레딧 사용이 켜져 있어요 ($p). agy에서 /config → Use AI Credits를 끄세요';
      } catch (_) {
        // 읽을 수 없는 설정은 건너뛴다 (agy 기본값은 꺼짐)
      }
    }
    return null;
  }

  bool get confirmed => vault.has('agy_confirmed');
  void confirm(bool yes) => yes ? vault.write('agy_confirmed', DateTime.now().toIso8601String()) : vault.delete('agy_confirmed');

  /// 실행할 수 없는 이유. 준비됐으면 null.
  String? get blocker {
    if (executable == null) return 'Antigravity CLI(agy)를 찾지 못했어요. 설치 후 agy를 한 번 실행해 로그인하고, kimteam.exe connect-agy 를 실행하세요';
    final c = creditsOnReason;
    if (c != null) return c;
    if (!confirmed) return 'Antigravity 크레딧 사용 끔(Never) 확인이 필요해요 (kimteam.exe connect-agy)';
    return null;
  }

  bool get ready => blocker == null;
}

/// Gemini(구독) 팀원 어댑터 — 공식 agy 헤드리스 모드
class AgyAdapter implements Adapter {
  static const usageNotice = '이 회의의 Gemini(구독) 팀원은 Antigravity 구독 사용량을 씁니다. 한도에 닿으면 추가 결제 없이 멈춰요.';

  /// 윈도우 명령줄 길이 한도(32767자)보다 여유 있게
  static const maxPromptChars = 24000;

  final AgySetup setup;
  final String? model;
  final void Function(String line)? log;

  AgyAdapter({required this.setup, this.model, this.log});

  @override
  Future<TurnResult> perform(TurnTask task) async {
    if (task.expired) return const Failed('마감 시각이 지나 agy를 실행하지 않았어요 (저장하지 않음)');
    final why = setup.blocker;
    if (why != null) return Unavailable(why);
    final exe = setup.executable!;
    final prompt = 'AI김팀장 회의에 참석한 Gemini 팀원으로서 아래 과업을 한국어로 수행하세요. '
        '파일을 만들거나 명령을 실행하지 말고 답변만 작성하세요.\n\n${task.instructions}';
    if (prompt.length > maxPromptChars) {
      return Failed('회의록이 너무 길어 agy에 넘길 수 없어요 (${prompt.length}자 > $maxPromptChars자)');
    }

    // 차례별 임시 격리 폴더: 이 차례의 지시문만 넣는다. 김팀장 데이터·DB·인증 경로는 넘기지 않는다.
    setup.paths.scratch.createSync(recursive: true);
    final work = setup.paths.scratch.createTempSync('turn-${task.turnId}-');
    Process? p;
    try {
      File('${work.path}${Platform.pathSeparator}meeting.md').writeAsStringSync(task.instructions);
      final left = task.deadline == null ? const Duration(minutes: 5) : task.deadline!.difference(DateTime.now());
      if (left <= Duration.zero) return const Failed('마감 시각이 지나 agy를 실행하지 않았어요 (저장하지 않음)');
      final args = [
        '-p',
        prompt,
        '--output-format',
        'json',
        '--print-timeout',
        '${left.inSeconds.clamp(1, 3600)}s',
        '--sandbox',
        if (model != null) ...['--model', model!],
      ];
      // 셸 없이 인자 배열로 실행 (runInShell: false)
      p = await Process.start(exe, args, workingDirectory: work.path, runInShell: false);
      await p.stdin.close();
      final out = p.stdout.transform(utf8.decoder).join();
      final err = p.stderr.transform(utf8.decoder).join();

      // 실행을 시작했다: 이제부터 마감·취소로 끊으면 처리 여부를 알 수 없다.
      int? code;
      unawaited(p.exitCode.then<void>((c) {
        code = c;
      }));
      while (code == null) {
        if (task.expired) {
          await _killTree(p);
          log?.call('agy 차례 ${task.turnId}: 마감으로 프로세스 트리 종료');
          return const Uncertain('agy 실행 중 마감 시각이 지나 종료했어요. 처리 여부를 알 수 없어 다시 보내지 않아요');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final stdoutText = (await out).trim();
      final stderrText = (await err).trim();
      _logExit(task, code!, stderrText);
      return _interpret(code!, stdoutText, stderrText);
    } on ProcessException catch (e) {
      return Unavailable('agy를 실행하지 못했어요: ${e.message}');
    } finally {
      if (p != null) {
        // 혹시 남은 자식 프로세스가 구독 한도를 계속 쓰지 않게
        await _killTree(p);
      }
      try {
        work.deleteSync(recursive: true);
      } catch (_) {
        // 윈도우에서 파일 잠금이 늦게 풀리는 경우 한 번 더
        await Future<void>.delayed(const Duration(milliseconds: 300));
        try {
          work.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  }

  TurnResult _interpret(int code, String stdoutText, String stderrText) {
    Map<String, dynamic>? env;
    try {
      env = Map<String, dynamic>.from(jsonDecode(stdoutText));
    } catch (_) {}
    final status = '${env?['status'] ?? ''}';
    final errorText = '${env?['error'] ?? ''} $stderrText'.toLowerCase();
    if (_isLimit(errorText)) return LimitHit(detail: 'Antigravity 사용 한도 (${_short(env?['error'] ?? stderrText)})');
    if (errorText.contains('authentication required') || errorText.contains('not authenticated') || errorText.contains('login')) {
      if (code != 0 || status == 'ERROR') return const Unavailable('agy 로그인이 필요해요. 명령창에서 agy 를 실행해 로그인해 주세요');
    }
    if (env == null) {
      if (code == 0 && stdoutText.isEmpty) return const Failed('agy가 빈 출력을 냈어요 (저장하지 않음)');
      // 결과 형식이 없이 끝남(비정상 종료): 처리 여부를 알 수 없다
      return Uncertain('agy가 결과 없이 종료됐어요 (종료 코드 $code). 처리 여부를 알 수 없어 다시 보내지 않아요');
    }
    if (code != 0 || status != 'SUCCESS') return Failed('agy 오류 (종료 코드 $code, 상태 $status): ${_short(env['error'] ?? stderrText)}');
    final text = '${env['response'] ?? ''}'.trim();
    if (text.isEmpty) return const Failed('agy가 빈 답을 냈어요 (저장하지 않음)');
    return Spoke(text, model: model ?? 'agy 기본 모델');
  }

  static bool _isLimit(String t) =>
      t.contains('usage limit') || t.contains('resource_exhausted') || t.contains('quota') || t.contains('rate limit') || t.contains('limit will reset');

  static String _short(Object? o) {
    final s = '$o'.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s.length > 200 ? '${s.substring(0, 200)}…' : s;
  }

  void _logExit(TurnTask task, int code, String stderrText) {
    if (code == 0 && stderrText.isEmpty) return;
    log?.call('agy 차례 ${task.turnId}: 종료 코드 $code · stderr: ${_short(stderrText)}');
  }

  /// 프로세스 트리 종료. 윈도우는 taskkill /T, 그 밖은 자식부터 종료한다.
  static Future<void> _killTree(Process p) async {
    try {
      if (Platform.isWindows) {
        await Process.run('taskkill', ['/PID', '${p.pid}', '/T', '/F']);
      } else {
        await Process.run('pkill', ['-KILL', '-P', '${p.pid}']);
        p.kill(ProcessSignal.sigkill);
      }
    } catch (_) {
      p.kill();
    }
  }
}
