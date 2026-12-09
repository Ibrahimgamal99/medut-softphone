import 'dart:convert';
import 'dart:io';
import 'dart:ui' show TextDirection;

import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/bidi.dart';
import 'package:medut_phone/ui/widgets.dart' show initials;

void main() {
  const lri = '\u2066', pdi = '\u2069';

  test('a number with a "+" or separators is kept left to right', () {
    expect(ltrNumbers('+201001234567'), '$lri+201001234567$pdi');
    expect(ltrNumbers('+20 100 123 4567'), '$lri+20 100 123 4567$pdi');
    expect(ltrNumbers('(02) 2555-1234'), '$lri(02) 2555-1234$pdi');
  });

  test('service codes keep their "*" and "#" where they were', () {
    expect(ltrNumbers('*43'), '$lri*43$pdi');
    expect(ltrNumbers('*72*1002#'), '$lri*72*1002#$pdi');
    expect(ltrNumbers('#31#0100'), '$lri#31#0100$pdi');
    expect(ltrNumbers('DND *78 / *79'), 'DND $lri*78$pdi / $lri*79$pdi');
    expect(ltrNumbers('*'), '*');
  });

  test('Farsi dates read with digits 0-9', () {
    expect(latinDigits('۴ دسامبر ۲۰۲۶'), '4 دسامبر 2026');
  });

  test('a number inside a line is isolated, the words are not', () {
    expect(ltrNumbers('Sara Ahmed · +201001234567'), 'Sara Ahmed · $lri+201001234567$pdi');
    expect(ltrNumbers('+20 100 +2'), '$lri+20 100$pdi $lri+2$pdi');
  });

  test('plain digits and plain names are left as they are', () {
    expect(ltrNumbers('1004'), '1004');
    expect(ltrNumbers('Omar (Sales) · 1004'), 'Omar (Sales) · 1004');
    expect(ltrNumbers('سارة'), 'سارة');
    expect(ltrNumbers(''), '');
  });

  test('a name is written in the direction of its first letter', () {
    expect(directionOf('Mohamed Abdelrahman'), TextDirection.ltr);
    expect(directionOf('سارة أحمد'), TextDirection.rtl);
    expect(directionOf('(Sales) Omar'), TextDirection.ltr);
    expect(directionOf('+201001234567'), isNull);
    expect(directionOf(''), isNull);
  });

  test('Arabic captions are not letter-spaced', () {
    expect(captionSpacing('الإعدادات', 0.8), isNull);
    expect(captionSpacing('Settings', 0.8), 0.8);
  });

  // Numbers on screen are 0-9 in every language (the keypad, the PBX and
  // the numbers people type all use them), so the strings use them too.
  test('Arabic and Farsi strings write numbers with 0-9', () {
    final easternDigits = RegExp(r'[٠-٩۰-۹]');
    for (final lang in ['ar', 'fa']) {
      final strings = (jsonDecode(File('assets/translations/$lang.json').readAsStringSync()) as Map).cast<String, Object?>();
      final bad = [for (final e in strings.entries) if (easternDigits.hasMatch('${e.value}')) e.key];
      expect(bad, isEmpty, reason: '$lang.json');
      final xml = File('android/app/src/main/res/values-$lang/strings.xml');
      if (xml.existsSync()) expect(easternDigits.hasMatch(xml.readAsStringSync()), isFalse, reason: xml.path);
    }
  });

  test('initials skip brackets and marks around a word', () {
    expect(initials('(Sales) Omar'), 'SO');
    expect(initials('Omar (Sales)'), 'OS');
    expect(initials('Sara Ahmed'), 'SA');
    expect(initials('+201001234567'), '67');
    expect(initials('سارة أحمد'), 'سأ');
    expect(initials('()'), '?');
  });
}
