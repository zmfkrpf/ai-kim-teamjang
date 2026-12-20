/// AI 종류별 기본 정보 (build-37에서 여기저기 흩어져 있던 판단을 한곳에 모음).
/// 연결·호출 방법은 각 어댑터 파일(gpt.dart · agy.dart · gemini.dart, Claude는 mcp.dart)에 있다.
library;

class ProviderInfo {
  /// 회의 팀원 종류 (host = Claude 데스크톱)
  final String kind;

  /// 화면과 회의록에 쓰는 이름
  final String name;

  /// 새 회의 화면에서 모델을 고를 수 있는지 (구독에 포함이 확인된 목록이 있을 때만)
  final bool canPickModel;

  /// 사람 손(Claude 데스크톱에서 보내기)이 필요한 팀원인지
  final bool host;

  const ProviderInfo(this.kind, this.name, {this.canPickModel = false, this.host = false});
}

const providers = <String, ProviderInfo>{
  'host': ProviderInfo('host', 'Claude', host: true),
  'gpt': ProviderInfo('gpt', 'GPT', canPickModel: true),
  'agy': ProviderInfo('agy', 'Gemini', canPickModel: true),
  'gemini': ProviderInfo('gemini', 'Gemini'),
  // 선택형: 사용자가 설치·로그인한 공식 Claude Code CLI로 자동 참여 (모델은 Claude Code 설정을 따름)
  'claude-cli': ProviderInfo('claude-cli', 'Claude'),
};

/// 엔진이 직접 부르는 AI 종류 (연결 점검 순서)
const autoKinds = ['gpt', 'agy', 'gemini', 'claude-cli'];

bool canPickModel(String kind) => providers[kind]?.canPickModel ?? false;
