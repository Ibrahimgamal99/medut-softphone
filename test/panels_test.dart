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

  test('a full page over the home screen is seen, a dialog is not', () async {
    final pages = PagesOverHome();
    final home = MaterialPageRoute<void>(builder: (_) => const SizedBox());
    final settings = MaterialPageRoute<void>(builder: (_) => const SizedBox());
    final dialog = RawDialogRoute<void>(pageBuilder: (_, _, _) => const SizedBox());
    pages.didPush(home, null);
    await Future<void>.delayed(Duration.zero);
    expect(pages.covered.value, isFalse);
    pages.didPush(dialog, home);
    await Future<void>.delayed(Duration.zero);
    expect(pages.covered.value, isFalse);
    pages.didPush(settings, dialog);
    await Future<void>.delayed(Duration.zero);
    expect(pages.covered.value, isTrue);
    pages.didPop(settings, dialog);
    await Future<void>.delayed(Duration.zero);
    expect(pages.covered.value, isFalse);
  });
}
