/// Phone numbers and names in Arabic and Farsi (right-to-left) text.
///
/// In a right-to-left line "+20 100 123 4567" comes out as
/// "4567 123 100 20+": the "+", the spaces and the dashes take the line's
/// direction. Wrapping a number in a left-to-right isolate (U+2066 … U+2069)
/// keeps it whole and in order, while the text around it, and its
/// alignment, stay the line's. The marks are invisible.
library;

import 'dart:ui' show TextDirection;

const _lri = '\u2066', _pdi = '\u2069';

/// A number: an optional "+" or "(", digits, the separators numbers are
/// written with, and the "*" and "#" of service codes (*43, *72*1002#).
final _number = RegExp(r'[+(*#]?\d[\d\s().\-*#]*[\d*#]|[+*#]\d');

/// Only a "+", "*", "#" or a separator inside a number can be reordered;
/// plain digits already read left to right.
final _reorderable = RegExp(r'[+*#]\d|\d[*#]|\d[\s().\-]+\d');

/// [text] kept left to right as one piece, whatever is around it: a label
/// with its codes ("DND *78 / *79"), which [ltrNumbers] would split.
String ltrIsolate(String text) => '$_lri$text$_pdi';

/// [text] with each phone number in it kept left to right.
String ltrNumbers(String text) {
  if (!_reorderable.hasMatch(text)) return text;
  return text.replaceAllMapped(_number, (m) {
    final run = m[0]!;
    return _reorderable.hasMatch(run) ? '$_lri$run$_pdi' : run;
  });
}

final _rtlLetter = RegExp(r'[֐-ࣿיִ-﷿ﹰ-﻿]');
final _letter = RegExp(r'\p{L}', unicode: true);
final _arabic = RegExp(r'[؀-ۿݐ-ݿࢠ-ࣿﭐ-﷿ﹰ-﻿]');

/// The direction [text] is written in, from its first letter; null when it
/// has no letters (a number), which then follows its line.
TextDirection? directionOf(String text) {
  for (final rune in text.runes) {
    final c = String.fromCharCode(rune);
    if (_rtlLetter.hasMatch(c)) return TextDirection.rtl;
    if (_letter.hasMatch(c)) return TextDirection.ltr;
  }
  return null;
}

/// Letter spacing for a caption: none for Arabic script, whose letters are
/// joined and come apart when spaced.
double? captionSpacing(String text, double spacing) => _arabic.hasMatch(text) ? null : spacing;

/// Arabic-Indic and Persian digits as 0-9, one for one (so a cursor in the
/// text stays where it was): the keypad, links, a pasted number, a date.
String latinDigits(String s) => s.replaceAllMapped(RegExp('[\u0660-\u0669\u06F0-\u06F9]'), (m) {
      final c = m[0]!.codeUnitAt(0);
      return String.fromCharCode(0x30 + c - (c >= 0x06F0 ? 0x06F0 : 0x0660));
    });

/// The search index only. SIP usernames and the original display text stay intact.
String normalizedSearch(String text) =>
    latinDigits(text).toLowerCase().replaceAll('ي', 'ی').replaceAll('ك', 'ک');

String dialDigits(String text) {
  final at = text.indexOf('@');
  final user = at < 0 ? text : text.substring(0, at);
  final digits = latinDigits(user);
  if (!RegExp(r'^[\d\s+*#().-]+$').hasMatch(digits)) return text;
  return at < 0 ? digits : digits + text.substring(at);
}

/// Accept literal Unicode and percent-encoded UTF-8 in the same address.
/// Decoding the entire string with Uri.decodeComponent rejects non-ASCII.
String decodeAddressPart(String value) {
  if (!value.contains('%')) return value;
  if (RegExp(r'%(?![0-9a-fA-F]{2})').hasMatch(value)) throw const FormatException();
  return value.replaceAllMapped(RegExp(r'(?:%[0-9a-fA-F]{2})+'), (m) => Uri.decodeComponent(m[0]!));
}
