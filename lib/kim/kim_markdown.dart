// AI 발언용 간단한 마크다운 표시: 제목(#), 목록(-, *, •, 1.), ■ 소제목, **굵게**, `코드`, 구분선(---)
// 외부 패키지 없이 필요한 만큼만 지원한다. 링크·이미지·HTML은 글자 그대로 보인다.
import 'package:flutter/material.dart';

class Md extends StatelessWidget {
  final String text;
  final double fontSize;
  const Md(this.text, {this.fontSize = 15.5, super.key});

  static final _bullet = RegExp(r'^(\s*)([-*•])\s+(.*)$');
  static final _number = RegExp(r'^(\s*)(\d{1,2}[.)])\s+(.*)$');
  static final _heading = RegExp(r'^(#{1,4})\s+(.*)$');
  static final _inline = RegExp(r'(\*\*[^*]+\*\*|`[^`]+`)');

  List<InlineSpan> _spans(String s, TextStyle base) {
    final out = <InlineSpan>[];
    var i = 0;
    for (final m in _inline.allMatches(s)) {
      if (m.start > i) out.add(TextSpan(text: s.substring(i, m.start)));
      final t = m.group(0)!;
      if (t.startsWith('**')) {
        out.add(TextSpan(text: t.substring(2, t.length - 2), style: const TextStyle(fontWeight: FontWeight.w700)));
      } else {
        out.add(TextSpan(
            text: t.substring(1, t.length - 1),
            style: TextStyle(fontFamily: 'monospace', backgroundColor: const Color(0xFFEFF1F5), fontSize: base.fontSize! - 1)));
      }
      i = m.end;
    }
    if (i < s.length) out.add(TextSpan(text: s.substring(i)));
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final base = TextStyle(fontSize: fontSize, height: 1.6, color: const Color(0xFF1B1F27));
    final children = <Widget>[];
    var blank = false;
    for (final raw in text.replaceAll('\r', '').split('\n')) {
      final line = raw.trimRight();
      if (line.trim().isEmpty) {
        if (!blank && children.isNotEmpty) children.add(SizedBox(height: fontSize * 0.5));
        blank = true;
        continue;
      }
      blank = false;
      if (RegExp(r'^\s*(-{3,}|_{3,}|\*{3,})\s*$').hasMatch(line)) {
        children.add(const Divider(height: 18));
        continue;
      }
      final h = _heading.firstMatch(line);
      if (h != null) {
        final level = h.group(1)!.length;
        children.add(Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 2),
          child: Text.rich(TextSpan(children: _spans(h.group(2)!, base)),
              style: base.copyWith(fontSize: fontSize + (level <= 2 ? 2.5 : 1), fontWeight: FontWeight.w800)),
        ));
        continue;
      }
      if (line.startsWith('■') || (line.startsWith('[') && line.endsWith(']'))) {
        children.add(Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 2),
          child: Text.rich(TextSpan(children: _spans(line, base)), style: base.copyWith(fontWeight: FontWeight.w800)),
        ));
        continue;
      }
      final b = _bullet.firstMatch(line);
      final n = b == null ? _number.firstMatch(line) : null;
      final m = b ?? n;
      if (m != null) {
        final indent = (m.group(1)!.length ~/ 2).clamp(0, 3) * 16.0;
        final mark = b != null ? '•' : m.group(2)!;
        children.add(Padding(
          padding: EdgeInsets.only(left: indent, top: 1, bottom: 1),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: b != null ? 16 : 24, child: Text(mark, style: base.copyWith(color: const Color(0xFF5B616E)))),
            Expanded(child: Text.rich(TextSpan(children: _spans(m.group(3)!, base)), style: base)),
          ]),
        ));
        continue;
      }
      children.add(Text.rich(TextSpan(children: _spans(line, base)), style: base));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: children);
  }
}
