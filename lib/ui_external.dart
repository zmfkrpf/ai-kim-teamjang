import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'board.dart';
import 'board_core.dart';
import 'models.dart';
import 'store.dart';
import 'ui_common.dart';

const claudePhrase = '김팀장 일감 처리해';

/// 구독 팀원에게 간 일감들. 회의방·프로젝트 방에서 보여준다.
class ExternalTasksPanel extends StatelessWidget {
  final String source;
  const ExternalTasksPanel({required this.source, super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Board.i,
      builder: (context, _) {
        final open = Board.i.openFor(source);
        if (open.isEmpty) return const SizedBox.shrink();
        return Column(children: [
          for (final t in open)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: t.target == 'board' ? _BoardCard(t) : _RelayCard(t),
            ),
        ]);
      },
    );
  }
}

Member? _memberByLabel(String label) {
  for (final m in Store.i.members) {
    if (m.label == label) return m;
  }
  return null;
}

class _BoardCard extends StatelessWidget {
  final BoardTask t;
  const _BoardCard(this.t);
  @override
  Widget build(BuildContext context) {
    final taken = t.status == 'taken';
    return CardBox(
      border: orange,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Avatar(_memberByLabel(t.memberLabel), size: 26),
          const SizedBox(width: 8),
          Expanded(
              child: Text(taken ? '${t.memberLabel}가 작업 중이에요' : '내 차례 · ${t.memberLabel}에게 일감이 올라갔어요',
                  style: const TextStyle(fontWeight: FontWeight.w700, color: Color(0xFF9A3412)))),
        ]),
        const SizedBox(height: 6),
        Text(t.title, style: const TextStyle(fontSize: 13)),
        const SizedBox(height: 8),
        if (!taken) ...[
          const Text('Claude 데스크톱 앱에서 아래처럼 입력해 주세요.', style: TextStyle(fontSize: 12, color: muted)),
          const SizedBox(height: 6),
          Row(children: [
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(color: ground, borderRadius: BorderRadius.circular(8)),
                child: const Text(claudePhrase, style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              onPressed: () async {
                await Clipboard.setData(const ClipboardData(text: claudePhrase));
                if (context.mounted) toast(context, '복사했어요');
              },
              child: const Text('복사'),
            ),
          ]),
        ] else
          const Row(children: [
            SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            SizedBox(width: 8),
            Text('결과를 제출하면 자동으로 다음으로 넘어가요', style: TextStyle(fontSize: 12, color: muted)),
          ]),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: () => showModalBottomSheet(
                context: context, isScrollControlled: true, backgroundColor: ground, builder: (_) => _RelaySheet(t)),
            child: const Text('직접 붙여넣기로 처리'),
          ),
        ),
      ]),
    );
  }
}

class _RelayCard extends StatelessWidget {
  final BoardTask t;
  const _RelayCard(this.t);
  @override
  Widget build(BuildContext context) {
    final m = _memberByLabel(t.memberLabel);
    return CardBox(
      border: orange,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Avatar(m, size: 26),
          const SizedBox(width: 8),
          Expanded(
              child: Text('내 차례 · ${t.memberLabel}에게 전달해 주세요',
                  style: const TextStyle(fontWeight: FontWeight.w700, color: Color(0xFF9A3412)))),
        ]),
        const SizedBox(height: 6),
        Text(t.title, style: const TextStyle(fontSize: 13)),
        const SizedBox(height: 10),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: () => showModalBottomSheet(
                context: context, isScrollControlled: true, backgroundColor: ground, builder: (_) => _RelaySheet(t)),
            child: const Text('지시서 보내고 답 받아오기'),
          ),
        ),
      ]),
    );
  }
}

/// 전달형: 지시서 복사 → 공식 앱/웹 열기 → 답 붙여넣기 → 제출
class _RelaySheet extends StatefulWidget {
  final BoardTask t;
  const _RelaySheet(this.t);
  @override
  State<_RelaySheet> createState() => _RelaySheetState();
}

class _RelaySheetState extends State<_RelaySheet> {
  final _answer = TextEditingController();
  bool _copied = false;

  @override
  Widget build(BuildContext context) {
    final m = _memberByLabel(widget.t.memberLabel);
    final url = m == null ? null : providerWebUrl[m.provider];
    final name = m?.info.name ?? widget.t.memberLabel;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text('$name에게 전달하기', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            const Text('구독 중인 계정을 공식 앱에서 직접 쓰는 방식이라 추가 비용이 없어요.', style: TextStyle(fontSize: 12, color: muted)),
            const SizedBox(height: 14),
            const Text('① 지시서 복사', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Container(
              constraints: const BoxConstraints(maxHeight: 160),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10)),
              child: SingleChildScrollView(child: Text(widget.t.instructions, style: const TextStyle(fontSize: 12, height: 1.4))),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  icon: Icon(_copied ? Icons.check : Icons.copy, size: 18),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: widget.t.instructions));
                    setState(() => _copied = true);
                  },
                  label: Text(_copied ? '복사했어요' : '지시서 복사'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.open_in_new, size: 18),
                  onPressed: url == null ? null : () => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
                  label: Text('② $name 열기'),
                ),
              ),
            ]),
            const SizedBox(height: 14),
            const Text('③ 받은 답 붙여넣기', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            TextField(
              controller: _answer,
              minLines: 4,
              maxLines: 10,
              decoration: InputDecoration(
                hintText: '$name의 답을 복사해 붙여넣으세요',
                suffixIcon: IconButton(
                  tooltip: '붙여넣기',
                  icon: const Icon(Icons.content_paste),
                  onPressed: () async {
                    final d = await Clipboard.getData(Clipboard.kTextPlain);
                    if (d?.text != null) _answer.text = d!.text!;
                  },
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(children: [
              TextButton(
                onPressed: () async {
                  await Board.i.cancel(widget.t.id);
                  if (context.mounted) Navigator.pop(context);
                },
                child: const Text('이 일감 취소', style: TextStyle(color: muted)),
              ),
              const Spacer(),
              FilledButton(
                onPressed: () async {
                  final a = _answer.text.trim();
                  if (a.isEmpty) {
                    toast(context, '답을 붙여넣어 주세요');
                    return;
                  }
                  await Board.i.submit(widget.t.id, a);
                  if (context.mounted) Navigator.pop(context);
                },
                child: const Text('제출'),
              ),
            ]),
          ]),
        ),
      ),
    );
  }
}
