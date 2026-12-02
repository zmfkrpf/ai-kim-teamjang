import 'package:flutter/material.dart';

/// 지원하는 AI 회사
enum Provider { claude, openai, gemini, grok, perplexity }

class ProviderInfo {
  final String name;
  final String letter;
  final Color color;
  final String defaultModel;
  final String strength;
  final String keyUrl;
  final bool hasFreeTier;
  const ProviderInfo(this.name, this.letter, this.color, this.defaultModel,
      this.strength, this.keyUrl, this.hasFreeTier);
}

/// 구독 계정을 직접 전달할 때 여는 공식 웹 주소
const providerWebUrl = <Provider, String>{
  Provider.claude: 'https://claude.ai/new',
  Provider.openai: 'https://chatgpt.com/',
  Provider.gemini: 'https://gemini.google.com/app',
  Provider.grok: 'https://grok.com/',
  Provider.perplexity: 'https://www.perplexity.ai/',
};

const providerInfo = <Provider, ProviderInfo>{
  Provider.claude: ProviderInfo('Claude', 'C', Color(0xFFC15F3C),
      'claude-sonnet-5-5', '긴 글 · 검토', 'https://console.anthropic.com/settings/keys', false),
  Provider.openai: ProviderInfo('ChatGPT', 'G', Color(0xFF0F7B5F), 'gpt-5.1',
      '아이디어 · 구조화', 'https://platform.openai.com/api-keys', false),
  Provider.gemini: ProviderInfo('Gemini', 'G', Color(0xFF2F6FDB),
      'gemini-4-hydrogen', '긴 문서 · 자료 정리', 'https://aistudio.google.com/apikey', true),
  Provider.grok: ProviderInfo('Grok', 'X', Color(0xFF1B1F27), 'grok-4',
      '실시간 SNS 여론', 'https://console.x.ai', false),
  Provider.perplexity: ProviderInfo('Perplexity', 'P', Color(0xFF1F6F78),
      'sonar', '출처 있는 조사', 'https://www.perplexity.ai/settings/api', false),
};

/// 팀원이 일하는 방식
/// - api: 무료 API 키로 앱이 자동 호출 (무료 팀원)
/// - board: 구독 계정. Claude 데스크톱이 업무 게시판(로컬 커넥터)에서 일감을 가져가 처리
/// - relay: 구독 계정. 사용자가 지시서를 공식 앱에 붙여넣고 답을 되돌려 놓음
enum Channel { api, board, relay }

const channelLabel = {
  Channel.api: '무료 팀원',
  Channel.board: '구독 팀원 · 데스크톱 연결',
  Channel.relay: '구독 팀원 · 직접 전달',
};

/// 팀원 = 연결된 계정 하나
class Member {
  String id;
  Provider provider;
  String label; // 예: Claude-회사
  String model;
  bool intern; // 무료 키
  Channel channel;
  Member(
      {required this.id,
      required this.provider,
      required this.label,
      required this.model,
      this.intern = false,
      this.channel = Channel.api});

  bool get isExternal => channel != Channel.api;

  ProviderInfo get info => providerInfo[provider]!;

  Map<String, dynamic> toJson() => {
        'id': id,
        'provider': provider.name,
        'label': label,
        'model': model,
        'intern': intern,
        'channel': channel.name,
      };
  static Member fromJson(Map<String, dynamic> j) => Member(
        id: j['id'],
        provider: Provider.values.byName(j['provider']),
        label: j['label'],
        model: j['model'],
        intern: j['intern'] ?? false,
        channel: Channel.values.asNameMap()[j['channel']] ?? Channel.api,
      );
}

/// 토론 성향
const personas = <String, String>{
  '중립적': '양쪽 주장을 비교하고 사실 확인에 집중한다.',
  '비판적': '약점, 빠진 근거, 위험을 집요하게 찾는다.',
  '낙관적': '가능성과 기회, 잘됐을 때의 모습을 키운다.',
  '현실주의': '비용, 일정, 실행 가능성을 따진다.',
  '엉뚱한': '아무도 생각 못 한 관점이나 반례를 던진다.',
};

class Msg {
  String role; // user | ai | system
  String? memberId;
  String text;
  int tokens;
  DateTime at;
  Msg(
      {required this.role,
      this.memberId,
      required this.text,
      this.tokens = 0,
      DateTime? at})
      : at = at ?? DateTime.now();

  Map<String, dynamic> toJson() => {
        'role': role,
        'memberId': memberId,
        'text': text,
        'tokens': tokens,
        'at': at.toIso8601String(),
      };
  static Msg fromJson(Map<String, dynamic> j) => Msg(
        role: j['role'],
        memberId: j['memberId'],
        text: j['text'],
        tokens: j['tokens'] ?? 0,
        at: DateTime.tryParse(j['at'] ?? '') ?? DateTime.now(),
      );
}

class Meeting {
  String id;
  String title;
  List<String> memberIds;
  Map<String, String> persona; // memberId -> 성향
  List<Msg> messages;
  String? conclusion;
  String? projectId; // 프로젝트 회의일 때
  Meeting(
      {required this.id,
      required this.title,
      required this.memberIds,
      Map<String, String>? persona,
      List<Msg>? messages,
      this.conclusion,
      this.projectId})
      : persona = persona ?? {},
        messages = messages ?? [];

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'memberIds': memberIds,
        'persona': persona,
        'messages': messages.map((m) => m.toJson()).toList(),
        'conclusion': conclusion,
        'projectId': projectId,
      };
  static Meeting fromJson(Map<String, dynamic> j) => Meeting(
        id: j['id'],
        title: j['title'],
        memberIds: List<String>.from(j['memberIds'] ?? []),
        persona: Map<String, String>.from(j['persona'] ?? {}),
        messages: ((j['messages'] ?? []) as List)
            .map((e) => Msg.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        conclusion: j['conclusion'],
        projectId: j['projectId'],
      );
}

/// 일하는 방식
enum Mode { split, cross, relay }

const modeLabel = {
  Mode.split: '나눠서',
  Mode.cross: '각자 따로 → 비교',
  Mode.relay: '쓰고 → 검토',
};

class Assignment {
  String memberId;
  String task;
  String? output;
  Assignment({required this.memberId, required this.task, this.output});
  Map<String, dynamic> toJson() =>
      {'memberId': memberId, 'task': task, 'output': output};
  static Assignment fromJson(Map<String, dynamic> j) => Assignment(
      memberId: j['memberId'], task: j['task'] ?? '', output: j['output']);
}

enum StepStatus { waiting, running, needsMe, done, failed }

class WorkStep {
  String title;
  Mode mode;
  List<Assignment> assignments;
  bool checkpoint; // 끝나면 사용자 확인
  String deliverable; // 이 단계 결과물 이름
  String? result; // PM이 정리한 단계 결과
  StepStatus status;
  WorkStep(
      {required this.title,
      required this.mode,
      required this.assignments,
      this.checkpoint = false,
      this.deliverable = '',
      this.result,
      this.status = StepStatus.waiting});

  Map<String, dynamic> toJson() => {
        'title': title,
        'mode': mode.name,
        'assignments': assignments.map((a) => a.toJson()).toList(),
        'checkpoint': checkpoint,
        'deliverable': deliverable,
        'result': result,
        'status': status.name,
      };
  static WorkStep fromJson(Map<String, dynamic> j) => WorkStep(
        title: j['title'] ?? '',
        mode: Mode.values.asNameMap()[j['mode']] ?? Mode.split,
        assignments: ((j['assignments'] ?? []) as List)
            .map((e) => Assignment.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        checkpoint: j['checkpoint'] ?? false,
        deliverable: j['deliverable'] ?? '',
        result: j['result'],
        status: StepStatus.values.asNameMap()[j['status']] ?? StepStatus.waiting,
      );
}

class Decision {
  String text;
  String reason;
  bool fromMeeting;
  DateTime at;
  Decision(
      {required this.text,
      this.reason = '',
      this.fromMeeting = false,
      DateTime? at})
      : at = at ?? DateTime.now();
  Map<String, dynamic> toJson() => {
        'text': text,
        'reason': reason,
        'fromMeeting': fromMeeting,
        'at': at.toIso8601String(),
      };
  static Decision fromJson(Map<String, dynamic> j) => Decision(
        text: j['text'] ?? '',
        reason: j['reason'] ?? '',
        fromMeeting: j['fromMeeting'] ?? false,
        at: DateTime.tryParse(j['at'] ?? '') ?? DateTime.now(),
      );
}

enum ProjectStatus { planning, planned, running, paused, done }

class Project {
  String id;
  String title;
  String order; // 사용자 지시
  String outputKind;
  String pmId;
  String? planNote; // PM의 한마디
  String finalDeliverable;
  List<WorkStep> steps;
  List<Decision> decisions;
  String? finalResult;
  ProjectStatus status;
  int tokens;
  String? fromMeetingId;
  DateTime createdAt;
  Project(
      {required this.id,
      required this.title,
      required this.order,
      required this.outputKind,
      required this.pmId,
      this.planNote,
      this.finalDeliverable = '',
      List<WorkStep>? steps,
      List<Decision>? decisions,
      this.finalResult,
      this.status = ProjectStatus.planning,
      this.tokens = 0,
      this.fromMeetingId,
      DateTime? createdAt})
      : steps = steps ?? [],
        decisions = decisions ?? [],
        createdAt = createdAt ?? DateTime.now();

  int get doneSteps => steps.where((s) => s.status == StepStatus.done).length;
  WorkStep? get current {
    for (final s in steps) {
      if (s.status != StepStatus.done) return s;
    }
    return null;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'order': order,
        'outputKind': outputKind,
        'pmId': pmId,
        'planNote': planNote,
        'finalDeliverable': finalDeliverable,
        'steps': steps.map((s) => s.toJson()).toList(),
        'decisions': decisions.map((d) => d.toJson()).toList(),
        'finalResult': finalResult,
        'status': status.name,
        'tokens': tokens,
        'fromMeetingId': fromMeetingId,
        'createdAt': createdAt.toIso8601String(),
      };
  static Project fromJson(Map<String, dynamic> j) => Project(
        id: j['id'],
        title: j['title'] ?? '',
        order: j['order'] ?? '',
        outputKind: j['outputKind'] ?? '',
        pmId: j['pmId'] ?? '',
        planNote: j['planNote'],
        finalDeliverable: j['finalDeliverable'] ?? '',
        steps: ((j['steps'] ?? []) as List)
            .map((e) => WorkStep.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        decisions: ((j['decisions'] ?? []) as List)
            .map((e) => Decision.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        finalResult: j['finalResult'],
        status:
            ProjectStatus.values.asNameMap()[j['status']] ?? ProjectStatus.planned,
        tokens: j['tokens'] ?? 0,
        fromMeetingId: j['fromMeetingId'],
        createdAt: DateTime.tryParse(j['createdAt'] ?? '') ?? DateTime.now(),
      );
}

String newId() => DateTime.now().microsecondsSinceEpoch.toRadixString(36);


// ───────────── 팀원 별명 ─────────────
const nicknamePool = [
  '꼼꼼이', '번개', '박사', '열정이', '냉철이', '수다쟁이', '분석왕', '아이디어뱅크',
  '팩트체커', '돌다리', '신중파', '추진력', '막내', '만능이', '요약왕', '깐깐이',
  '해결사', '모범생', '팔방미인', '야근왕', '칼퇴', '정리왕', '참모', '전략가',
];

/// 아직 안 쓴 별명을 골라 "회사 별명" 형태 이름을 만든다. 예: "Claude 꼼꼼이"
String suggestMemberName(Provider p, Iterable<String> usedNames, {String? notThis}) {
  final name = providerInfo[p]!.name;
  final used = usedNames.toSet();
  final pool = [...nicknamePool]..shuffle();
  for (final n in pool) {
    final c = '$name $n';
    if (!used.contains(c) && c != notThis) return c;
  }
  var i = 2;
  while (used.contains('$name $i')) {
    i++;
  }
  return '$name $i';
}
