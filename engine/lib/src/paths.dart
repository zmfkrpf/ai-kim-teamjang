import 'dart:io';

/// 김팀장 데이터 위치.
/// 윈도우: %USERPROFILE%\AIKimTeamjang (AppData가 아닌 곳: 스토어판 Claude가 AppData를 가상화하기 때문)
class KimPaths {
  final Directory root;
  KimPaths(this.root);

  factory KimPaths.standard() {
    final override = Platform.environment['KIMTEAM_HOME'];
    if (override != null && override.isNotEmpty) return KimPaths(Directory(override));
    final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? Directory.systemTemp.path;
    return KimPaths(Directory('$home${Platform.pathSeparator}AIKimTeamjang'));
  }

  String _p(String name) => '${root.path}${Platform.pathSeparator}$name';

  /// 회의록 DB
  String get database => _p('kimteam.sqlite');

  /// 실행 중인 엔진의 접속 정보 (포트·토큰). 엔진이 꺼지면 지운다.
  File get engineInfo => File(_p('engine.json'));

  /// 단일 실행 잠금 파일
  File get lockFile => File(_p('engine.lock'));

  /// 엔진 로그 (인증정보는 절대 쓰지 않음)
  File get log => File(_p('engine.log'));

  /// 암호화된 비밀값 보관 폴더
  Directory get secrets => Directory(_p('secrets'));

  /// Antigravity 등에 넘길 차례별 임시 격리 폴더의 상위
  Directory get scratch => Directory(_p('scratch'));

  void ensure() {
    root.createSync(recursive: true);
    secrets.createSync(recursive: true);
  }
}
