import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/theme.dart';

/// WCAG contrast of two colours: 4.5 and up reads as text.
double _contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  return (la > lb ? la + 0.05 : lb + 0.05) / (la > lb ? lb + 0.05 : la + 0.05);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test("a message's action (Undo) stands out on its bar, light and dark", () {
    for (final tk in [Tokens.light, Tokens.darkTokens]) {
      final bar = buildTheme(tk, language: 'en').snackBarTheme;
      expect(_contrast(bar.actionTextColor!, bar.backgroundColor!), greaterThanOrEqualTo(4.5));
      expect(_contrast(bar.contentTextStyle!.color!, bar.backgroundColor!), greaterThanOrEqualTo(4.5));
    }
  });
}
