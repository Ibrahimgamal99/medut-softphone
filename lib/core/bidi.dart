/// Phone numbers and names in Arabic and Farsi (right-to-left) text.
///
/// In a right-to-left line "+20 100 123 4567" comes out as
/// "4567 123 100 20+": the "+", the spaces and the dashes take the line's
/// direction. Wrapping a number in a left-to-right isolate (U+2066 … U+2069)
/// keeps it whole and in order, while the text around it, and its
/// alignment, stay the line's. The marks are invisible.
library;

import 'dart:ui' show TextDirection;

const _lri = '\u2066', _fsi = '\u2068', _pdi = '\u2069';

/// A number: an optional "+" or "(", digits, and the separators numbers are
/// written with, ending on a digit.
final _number = RegExp(r'[+(]?\d[\d\s().\-]*\d|\+\d');

/// Only a "+" or a separator inside a number can be reordered; plain digits
/// already read left to right.
final _reorderable = RegExp(r'\+\d|\d[\s().\-]+\d');

/// [text] with each phone number in it kept left to right.
String ltrNumbers(String text) {
  if (!_reorderable.hasMatch(text)) return text;
  return text.replaceAllMapped(_number, (m) {
    final run = m[0]!;
    return _reorderable.hasMatch(run) ? '$_lri$run$_pdi' : run;
  });
}

/// The whole of [text] left to right, as one piece ("1001 → +20 100 …").
String ltrIsolate(String text) => text.isEmpty ? text : '$_lri$text$_pdi';

/// [text] as one piece in the direction of its own first letter: a Latin
/// name stays whole in an Arabic line, the line's separators between pieces.
String isolate(String text) => text.isEmpty ? text : '$_fsi$text$_pdi';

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
