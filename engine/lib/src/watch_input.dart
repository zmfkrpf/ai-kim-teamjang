// watch 창 입력 해석 (실수 입력이 지시로 들어가 사용량을 쓰지 않게)
sealed class WatchAction {
  const WatchAction();
}

/// 보내지 않음 (안내 문구만)
class WatchIgnore extends WatchAction {
  final String message;
  const WatchIgnore(this.message);
}

class WatchResume extends WatchAction {
  const WatchResume();
}

class WatchRejoin extends WatchAction {
  final String memberId;
  const WatchRejoin(this.memberId);
}

/// 지시를 보낸다
class WatchInterject extends WatchAction {
  final String text;
  const WatchInterject(this.text);
}

/// 끝난 회의: 결론을 다시 쓸지 묻는다
class WatchAskReopen extends WatchAction {
  final String text;
  const WatchAskReopen(this.text);
}

class WatchInput {
  String? _pending;

  bool get awaitingConfirm => _pending != null;

  WatchAction handle(String line, {required bool meetingDone}) {
    final t = line.trim();
    if (_pending != null) {
      final text = _pending!;
      _pending = null;
      if (t.toLowerCase() == 'y' || t == '네') return WatchInterject(text);
      return const WatchIgnore('취소했어요. 결론은 그대로예요.');
    }
    if (t.isEmpty) return const WatchIgnore('');
    if (t == '/재개') return const WatchResume();
    if (t.startsWith('/참여 ')) return WatchRejoin(t.substring(4).trim());
    if (t.startsWith('/')) {
      return WatchIgnore('알 수 없는 명령이라 보내지 않았어요: $t  (쓸 수 있는 명령: /재개, /참여 <팀원ID>)');
    }
    if (meetingDone) {
      _pending = t;
      return WatchAskReopen(t);
    }
    return WatchInterject(t);
  }
}
