// 회의방 화면 시험 시작 (build-37): 결론 6항목 제목과 목록이 글자 그대로가 아니라 서식으로 보이는지
import 'package:ai_kim_teamjang/kim/kim_markdown.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('결론 6항목 제목(##)과 목록은 기호 없이 서식으로 보인다', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: Md('## 1. 최종 결론 — 팀이 권하는 결정\n김치찌개로 해요.\n\n## 2. 공통 의견\n- 가까워요\n- **따뜻해요**'),
      ),
    ));
    expect(find.textContaining('##'), findsNothing);
    expect(find.textContaining('1. 최종 결론', findRichText: true), findsOneWidget);
    expect(find.textContaining('2. 공통 의견', findRichText: true), findsOneWidget);
    expect(find.textContaining('**', findRichText: true), findsNothing);
    expect(find.textContaining('따뜻해요', findRichText: true), findsOneWidget);
  });
}
