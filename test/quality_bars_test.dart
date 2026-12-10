import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/theme.dart';
import 'package:medut_phone/desktop/call_view.dart' show LevelBars;
import 'package:medut_phone/ui/widgets.dart' show QualityBars;

/// The bars' heights from left to right on screen.
List<double> _heightsLeftToRight(WidgetTester tester, Finder bars) {
  final boxes = find.descendant(of: bars, matching: find.byType(DecoratedBox)).evaluate().toList();
  final rects = [for (final e in boxes) tester.getRect(find.byElementPredicate((x) => x == e))]
    ..sort((a, b) => a.left.compareTo(b.left));
  return [for (final r in rects) r.height];
}

void main() {
  for (final dir in TextDirection.values) {
    testWidgets('quality bars rise from the left, ${dir.name}', (tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(extensions: const [Tokens.darkTokens]),
        home: Directionality(
          textDirection: dir,
          child: const Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              QualityBars(mos: 4.4),
              LevelBars(level: 3, lit: Colors.green, off: Colors.grey),
            ]),
          ),
        ),
      ));
      for (final bars in [find.byType(QualityBars), find.byType(LevelBars)]) {
        final h = _heightsLeftToRight(tester, bars);
        expect(h, hasLength(3));
        expect(h[0] < h[1] && h[1] < h[2], isTrue, reason: '$h');
      }
      // The call view's bars keep a gap between each pair.
      final boxes = find.descendant(of: find.byType(LevelBars), matching: find.byType(DecoratedBox)).evaluate().toList();
      final rects = [for (final e in boxes) tester.getRect(find.byElementPredicate((x) => x == e))]
        ..sort((a, b) => a.left.compareTo(b.left));
      expect(rects[1].left - rects[0].right, greaterThan(2));
      expect(rects[2].left - rects[1].right, greaterThan(2));
    });
  }
}
