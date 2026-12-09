import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/desktop/desktop_frame.dart';
import 'package:medut_phone/ui/panels.dart';

void main() {
  group('a picker opens against its control', () {
    const window = Size(800, 600);
    const panel = Size(340, 200);

    Offset place(Rect anchor, {TextDirection dir = TextDirection.ltr}) =>
        PanelLayout(anchor: anchor, width: 340, textDirection: dir).getPositionForChild(window, panel);

    test('below the control, lined up with its start', () {
      expect(place(const Rect.fromLTWH(100, 50, 120, 40)), const Offset(100, 94));
    });

    test('above it near the bottom of the window', () {
      expect(place(const Rect.fromLTWH(100, 500, 120, 40)), const Offset(100, 500 - 4 - 200));
    });

    test('lined up with its end in right-to-left', () {
      expect(place(const Rect.fromLTWH(500, 50, 120, 40), dir: TextDirection.rtl).dx, 620 - 340);
    });

    test('never past the window edge', () {
      final p = place(const Rect.fromLTWH(700, 50, 80, 40));
      expect(p.dx + panel.width, lessThanOrEqualTo(window.width - 8));
    });
  });

  testWidgets('menus close when the window loses focus; dialogs stay', (tester) async {
    final menus = OpenMenus();
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: key,
      navigatorObservers: [menus],
      home: const Scaffold(body: SizedBox()),
    ));
    final nav = key.currentState!;
    unawaited(showDialog<void>(context: nav.context, builder: (_) => const AlertDialog(content: Text('a form'))));
    await tester.pumpAndSettle();
    unawaited(showMenu<int>(
      context: nav.context,
      position: const RelativeRect.fromLTRB(10, 10, 10, 10),
      items: const [PopupMenuItem(value: 1, child: Text('a menu item'))],
    ));
    await tester.pumpAndSettle();
    expect(find.text('a menu item'), findsOneWidget);
    menus.close();
    await tester.pumpAndSettle();
    expect(find.text('a menu item'), findsNothing);
    expect(find.text('a form'), findsOneWidget);
    menus.close(); // nothing more to close: the form stays
    await tester.pumpAndSettle();
    expect(find.text('a form'), findsOneWidget);
  });

  testWidgets('under a call card the app keeps its size and its state', (tester) async {
    final keep = ValueNotifier(false);
    final box = GlobalKey();
    Widget app(Size window) => Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox.fromSize(
              size: window,
              child: ValueListenableBuilder<bool>(
                valueListenable: keep,
                builder: (_, k, child) => KeepSize(keep: k, child: child!),
                child: _Counter(key: box),
              ),
            ),
          ),
        );
    await tester.pumpWidget(app(const Size(780, 560)));
    final state = tester.state(find.byKey(box));
    expect(tester.getSize(find.byKey(box)), const Size(780, 560));
    keep.value = true;
    await tester.pumpWidget(app(const Size(360, 76))); // the small call card
    expect(tester.getSize(find.byKey(box)), const Size(780, 560));
    expect(tester.state(find.byKey(box)), same(state));
    keep.value = false;
    await tester.pumpWidget(app(const Size(780, 560)));
    expect(tester.getSize(find.byKey(box)), const Size(780, 560));
    expect(tester.state(find.byKey(box)), same(state));
    await tester.pumpWidget(app(const Size(790, 590))); // and it follows the window again
    expect(tester.getSize(find.byKey(box)), const Size(790, 590));
  });
}

class _Counter extends StatefulWidget {
  const _Counter({super.key});
  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
