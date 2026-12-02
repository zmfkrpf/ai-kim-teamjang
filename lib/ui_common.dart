import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'models.dart';

const navy = Color(0xFF24324F);
const ground = Color(0xFFF6F5F2);
const ink = Color(0xFF1B1F27);
const muted = Color(0xFF5B616E);
const orange = Color(0xFFC2410C);
const green = Color(0xFF1F7A4D);

ThemeData appTheme() {
  final base = ThemeData(
    useMaterial3: true,
    colorScheme: ColorScheme.fromSeed(seedColor: navy, primary: navy, surface: Colors.white),
    scaffoldBackgroundColor: ground,
  );
  return base.copyWith(
    appBarTheme: const AppBarTheme(
        backgroundColor: ground, foregroundColor: ink, elevation: 0, scrolledUnderElevation: 0, centerTitle: false),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
          backgroundColor: navy,
          minimumSize: const Size(64, 52),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
          foregroundColor: navy,
          minimumSize: const Size(64, 48),
          side: const BorderSide(color: navy),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFFC9CDD6))),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFFC9CDD6))),
    ),
  );
}

/// 제목 + 작은 실제 용어
class TwoLineTitle extends StatelessWidget {
  final String title;
  final String sub;
  const TwoLineTitle(this.title, this.sub, {super.key});
  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          Text(sub, style: const TextStyle(fontSize: 11, color: muted)),
        ],
      );
}

class Avatar extends StatelessWidget {
  final Member? m;
  final double size;
  const Avatar(this.m, {this.size = 32, super.key});
  @override
  Widget build(BuildContext context) {
    final info = m?.info;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: info?.color ?? muted, borderRadius: BorderRadius.circular(size * .3)),
      child: Text(info?.letter ?? '?',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: size * .42)),
    );
  }
}

/// 사용자 자신("나") 표시
class MeBadge extends StatelessWidget {
  final double size;
  const MeBadge({this.size = 28, super.key});
  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
            color: const Color(0xFFFDECE2), shape: BoxShape.circle, border: Border.all(color: orange, width: 2)),
        child: Text('나', style: TextStyle(color: orange, fontWeight: FontWeight.w700, fontSize: size * .38)),
      );
}

class CardBox extends StatelessWidget {
  final Widget child;
  final EdgeInsets padding;
  final Color? color;
  final Color? border;
  const CardBox({required this.child, this.padding = const EdgeInsets.all(14), this.color, this.border, super.key});
  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        padding: padding,
        decoration: BoxDecoration(
          color: color ?? Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: border == null ? null : Border.all(color: border!, width: 2),
        ),
        child: child,
      );
}

/// 안내 상자 (버튼처럼 보이지 않게)
class NoteBox extends StatelessWidget {
  final String text;
  final IconData icon;
  final bool warn;
  final Widget? trailing;
  const NoteBox(this.text, {this.icon = Icons.info_outline, this.warn = false, this.trailing, super.key});
  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
            color: warn ? const Color(0xFFFAF3E4) : const Color(0xFFEEF2F9), borderRadius: BorderRadius.circular(10)),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 18, color: warn ? const Color(0xFF7A4A00) : navy),
          const SizedBox(width: 8),
          Expanded(
              child: Text(text,
                  style: TextStyle(fontSize: 12, height: 1.5, color: warn ? const Color(0xFF5C3A00) : navy))),
          if (trailing != null) trailing!,
        ]),
      );
}

class Pill extends StatelessWidget {
  final String text;
  final Color bg;
  final Color fg;
  const Pill(this.text, {this.bg = const Color(0xFFF2EFE8), this.fg = muted, super.key});
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(999)),
        child: Text(text, style: TextStyle(fontSize: 11, color: fg, fontWeight: FontWeight.w500)),
      );
}

Pill modePill(Mode m) {
  switch (m) {
    case Mode.split:
      return Pill(modeLabel[m]!, bg: const Color(0xFFE7F1FB), fg: const Color(0xFF1E4F8F));
    case Mode.cross:
      return Pill(modeLabel[m]!, bg: const Color(0xFFF9EEDA), fg: const Color(0xFF7A4A00));
    case Mode.relay:
      return Pill(modeLabel[m]!, bg: const Color(0xFFEFEDFF), fg: const Color(0xFF4B3FA0));
  }
}

String won(int tokens) {
  // 대략적인 표시용. 실제 요금은 모델마다 다르다.
  if (tokens == 0) return '0 토큰';
  if (tokens < 1000) return '$tokens 토큰';
  return '${(tokens / 1000).toStringAsFixed(1)}천 토큰';
}

void toast(BuildContext context, String msg) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

/// 긴 글을 전체 화면으로 보기 + 복사
class TextViewer extends StatelessWidget {
  final String title;
  final String text;
  const TextViewer(this.title, this.text, {super.key});
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(title), actions: [
          IconButton(
              tooltip: '복사',
              icon: const Icon(Icons.copy),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: text));
                if (context.mounted) toast(context, '복사했어요');
              }),
        ]),
        body: SingleChildScrollView(
            padding: const EdgeInsets.all(16), child: SelectableText(text, style: const TextStyle(fontSize: 15, height: 1.6))),
      );
}


String agoText(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inMinutes < 1) return '방금';
  if (d.inHours < 1) return '${d.inMinutes}분 전';
  if (d.inDays < 1) return '${d.inHours}시간 전';
  return '${d.inDays}일 전';
}
