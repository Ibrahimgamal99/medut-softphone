import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../core/bidi.dart';
import '../core/settings.dart';

/// Blocks or unblocks [number], and says so with Undo: from a call's sheet,
/// a call row's menu, or Settings › Blocked numbers.
void setNumberBlocked(ScaffoldMessengerState messenger, AppSettings settings, String number, bool block) {
  final before = settings.blocked;
  settings.blocked = block ? {...before, number} : before.where((n) => n != number).toSet();
  final n = ltrIsolate(number);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(block ? 'numberBlocked'.tr(namedArgs: {'n': n}) : 'numberUnblocked'.tr(namedArgs: {'n': n})),
      action: SnackBarAction(label: 'undo'.tr(), onPressed: () => settings.blocked = before),
    ));
}
