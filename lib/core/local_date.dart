import 'package:intl/intl.dart';
import 'package:shamsi_date/shamsi_date.dart';

import 'bidi.dart';

/// Keep stored instants and CSV export Gregorian. Only local display and
/// calendar input use the Persian calendar.
String localDate(DateTime date, String locale, {bool year = true}) {
  if (locale.split(RegExp('[-_]')).first == 'fa') {
    final j = Jalali.fromDateTime(date);
    final day = '${j.day} ${j.formatter.mN}';
    return year ? '$day ${j.year}' : day;
  }
  return latinDigits((year ? DateFormat.yMMMd(locale) : DateFormat.MMMd(locale)).format(date));
}
