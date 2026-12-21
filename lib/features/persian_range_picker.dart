import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:shamsi_date/shamsi_date.dart';

import '../core/local_date.dart';

/// Both pickers return local, inclusive Gregorian days for HistoryFilter.
Future<DateTimeRange?> pickHistoryRange({
  required BuildContext context,
  required DateTime firstDate,
  required DateTime lastDate,
  DateTimeRange? initialDateRange,
}) {
  if (context.locale.languageCode != 'fa') {
    return showDateRangePicker(context: context, firstDate: firstDate, lastDate: lastDate, initialDateRange: initialDateRange);
  }
  return showDialog<DateTimeRange>(
    context: context,
    builder: (_) =>
        _PersianRangePicker(first: DateUtils.dateOnly(firstDate), last: DateUtils.dateOnly(lastDate), initial: initialDateRange),
  );
}

class _PersianRangePicker extends StatefulWidget {
  const _PersianRangePicker({required this.first, required this.last, required this.initial});
  final DateTime first, last;
  final DateTimeRange? initial;

  @override
  State<_PersianRangePicker> createState() => _PersianRangePickerState();
}

class _PersianRangePickerState extends State<_PersianRangePicker> {
  late DateTime? _start = widget.initial?.start;
  late DateTime? _end = widget.initial?.end;
  late final _first = Jalali.fromDateTime(widget.first);
  late final _last = Jalali.fromDateTime(widget.last);
  late Jalali _month = Jalali.fromDateTime(_start ?? widget.last);

  void _select(DateTime date) => setState(() {
    if (_start == null || _end != null || date.isBefore(_start!)) {
      _start = date;
      _end = null;
    } else {
      _end = date;
    }
  });

  void _setMonth(int year, int month) {
    final first = year == _first.year ? _first.month : 1;
    final last = year == _last.year ? _last.month : 12;
    setState(() => _month = Jalali(year, month.clamp(first, last), 1));
  }

  @override
  Widget build(BuildContext context) {
    final year = _month.year;
    final month = _month.month;
    final colors = Theme.of(context).colorScheme;
    final weekdays = MaterialLocalizations.of(context).narrowWeekdays;
    final date = Jalali(year, month, 1).toDateTime();
    // Saturday begins a week in the Persian calendar.
    final offset = (date.weekday + 1) % 7;
    final firstMonth = year == _first.year ? _first.month : 1;
    final lastMonth = year == _last.year ? _last.month : 12;
    Widget cell(int day) {
      if (day < 1 || day > _month.monthLength) return const SizedBox.shrink();
      final d = Jalali(year, month, day).toDateTime();
      final enabled = !d.isBefore(widget.first) && !d.isAfter(widget.last);
      final selected = d == _start || d == _end;
      final inside = _start != null && _end != null && d.isAfter(_start!) && d.isBefore(_end!);
      return Semantics(
        selected: selected,
        label: localDate(d, 'fa'),
        child: TextButton(
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: const Size(0, 40),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            backgroundColor: selected ? colors.primary : (inside ? colors.primaryContainer : null),
            foregroundColor: selected ? colors.onPrimary : (inside ? colors.onPrimaryContainer : colors.onSurface),
          ),
          onPressed: enabled ? () => _select(d) : null,
          child: FittedBox(child: Text('$day')),
        ),
      );
    }

    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      contentPadding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 0),
      title: Text(
        _start == null ? 'days'.tr() : [localDate(_start!, 'fa'), if (_end != null) localDate(_end!, 'fa')].join(' – '),
        style: Theme.of(context).textTheme.titleMedium,
      ),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: DropdownButton<int>(
                    isExpanded: true,
                    value: month,
                    items: [
                      for (var i = firstMonth; i <= lastMonth; i++)
                        DropdownMenuItem(
                          value: i,
                          child: Text(Jalali(year, i, 1).formatter.mN, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: (i) {
                      if (i != null) _setMonth(year, i);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: DropdownButton<int>(
                    isExpanded: true,
                    value: year,
                    items: [
                      for (var y = _first.year; y <= _last.year; y++)
                        DropdownMenuItem(
                          value: y,
                          child: FittedBox(child: Text('$y')),
                        ),
                    ],
                    onChanged: (y) {
                      if (y != null) _setMonth(y, month);
                    },
                  ),
                ),
              ],
            ),
            Table(
              children: [
                TableRow(children: [for (var i = 0; i < 7; i++) Center(child: Text(weekdays[(i + 6) % 7]))]),
                for (var i = 1 - offset; i <= _month.monthLength; i += 7) TableRow(children: [for (var j = i; j < i + 7; j++) cell(j)]),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text('cancel'.tr())),
        FilledButton(
          onPressed: _start == null ? null : () => Navigator.pop(context, DateTimeRange(start: _start!, end: _end ?? _start!)),
          child: Text('done'.tr()),
        ),
      ],
    );
  }
}
