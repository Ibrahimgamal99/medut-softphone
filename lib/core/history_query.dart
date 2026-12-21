part of 'db.dart';

enum HistoryScope { all, missed, recorded, messages }

/// Rows in the two tables can have identical timestamps and even identical
/// ids. The source (0 = calls, 1 = messages) breaks that last tie.
typedef HistoryCursor = ({int stamp, int source, int id});

class HistoryPage {
  const HistoryPage(this.calls, this.messages, {this.next});
  final List<CallRecord> calls;
  final List<ChatMessage> messages;
  final HistoryCursor? next;
}

class HistoryQuery {
  const HistoryQuery({
    this.scope = HistoryScope.all,
    this.direction,
    this.from,
    this.to,
    this.oldestFirst = false,
    this.text = '',
    this.contacts = const [],
  });

  final HistoryScope scope;
  final CallDirection? direction;
  final DateTime? from, to;
  final bool oldestFirst;
  final String text;

  /// Numbers of address-book entries whose names matched [text].
  final List<String> contacts;

  Future<HistoryPage> _page(Database db, HistoryCursor? after, int limit) async {
    if (limit < 1) throw ArgumentError.value(limit, 'limit');
    final order = oldestFirst ? 'ASC' : 'DESC';
    final keys = contacts.map(_contactKey).where((s) => s.isNotEmpty).toSet();
    final args = <Object>[];
    final sources = [
      if (scope != HistoryScope.messages) _source(false, keys, args),
      if (scope == HistoryScope.all || scope == HistoryScope.messages) _source(true, keys, args),
    ];
    // The SQLite shipped on older Android devices lacks row-value comparisons.
    final op = oldestFirst ? '>' : '<';
    final cursor = after == null ? '' : 'WHERE stamp $op ? OR (stamp = ? AND (source $op ? OR (source = ? AND id $op ?)))';
    if (after != null) args.addAll([after.stamp, after.stamp, after.source, after.source, after.id]);
    args.add(limit + 1);

    // The page and its payload must come from the same SQLite snapshot.
    // Only ids go through the compound sort, even on long message threads.
    return db.transaction((txn) async {
      // A name can match more than SQLite's host parameter limit. Never
      // truncate the contacts list, or persist a copy of the address book.
      if (keys.length > _inlineKeys) {
        await txn.execute('CREATE TEMP TABLE history_contacts (value TEXT PRIMARY KEY)');
        final batch = txn.batch();
        for (final value in keys) {
          batch.insert('history_contacts', {'value': value});
        }
        await batch.commit(noResult: true);
      }
      final rows = await txn.rawQuery('''
        SELECT * FROM (${sources.join(' UNION ALL ')}) $cursor
        ORDER BY stamp $order, source $order, id $order LIMIT ?
      ''', args);
      if (keys.length > _inlineKeys) await txn.execute('DROP TABLE temp.history_contacts');
      final ids = [<int>[], <int>[]];
      for (final row in rows.take(limit)) {
        ids[row['source'] as int].add(row['id'] as int);
      }
      Future<List<Map<String, Object?>>> fetch(int source, String table, String time) async {
        final list = ids[source];
        final result = <Map<String, Object?>>[];
        for (var i = 0; i < list.length; i += 500) {
          final chunk = list.skip(i).take(500).toList();
          result.addAll(
            await txn.query(
              table,
              where: 'id IN (${List.filled(chunk.length, '?').join(',')})',
              whereArgs: chunk,
              orderBy: '$time $order, id $order',
            ),
          );
        }
        return result;
      }

      final last = rows.length > limit ? rows[limit - 1] : null;
      return HistoryPage(
        (await fetch(0, 'calls', 'started_at')).map(CallRecord.fromRow).toList(),
        (await fetch(1, 'messages', 'at')).map(ChatMessage.fromRow).toList(),
        next: last == null ? null : (stamp: last['stamp'] as int, source: last['source'] as int, id: last['id'] as int),
      );
    }, exclusive: false);
  }

  static const _inlineKeys = 350;

  String _source(bool messages, Set<String> keys, List<Object> args) {
    final table = messages ? 'messages' : 'calls';
    final time = messages ? 'at' : 'started_at';
    final number = messages ? 'peer' : 'number';
    final detail = messages ? 'body' : 'name';
    final (range, dates) = LocalDb._between(time, from, to);
    final where = [
      ?range,
      if (scope == HistoryScope.missed) "result = 'missed'",
      if (scope == HistoryScope.recorded) "TRIM(recording) <> ''",
    ];
    if (dates != null) args.addAll(dates);
    if (direction != null) {
      where.add(messages ? 'outgoing = ?' : 'direction = ?');
      args.add(messages ? (direction == CallDirection.outgoing ? 1 : 0) : direction!.name);
    }

    final q = normalizedSearch(text.trim());
    var source = table;
    if (q.isNotEmpty) {
      // Keep the nested replacements shallow enough for older mobile SQLite
      // parsers by separating digit folding and number punctuation removal.
      source = '(SELECT *, ${_fold(number, keys.isEmpty ? q : null)} AS address, ${_fold(detail, q)} AS detail FROM $table)';
      final conditions = ['instr(address, ?) > 0', 'instr(detail, ?) > 0'];
      args.addAll([q, q]);
      if (!messages && q.contains('@')) {
        conditions.add('instr(${_fold('remote_uri', q)}, ?) > 0');
        args.add(q);
      }
      final digits = _compact(q);
      final address = _strip('address');
      if (RegExp(r'^\d+$').hasMatch(digits)) {
        conditions.add('(instr($address, ?) > 0 OR instr(${_strip('detail')}, ?) > 0)');
        args.addAll([digits, digits]);
      }
      if (keys.isNotEmpty) {
        final options = keys.length > _inlineKeys ? 'SELECT value FROM temp.history_contacts' : List.filled(keys.length, '?').join(',');
        conditions.add("(CASE WHEN instr(address, '@') > 0 THEN address ELSE substr($address, -9) END) IN ($options)");
        if (keys.length <= _inlineKeys) args.addAll(keys);
      }
      where.add("(${conditions.join(' OR ')})");
    }
    final predicate = where.isEmpty ? '' : "WHERE ${where.join(' AND ')}";
    return 'SELECT $time AS stamp, ${messages ? 1 : 0} AS source, id FROM $source $predicate';
  }

  static String _compact(String text) => text.replaceAll(RegExp(r'[ +().-]'), '');

  static String _contactKey(String value) {
    final key = normalizedSearch(value);
    if (key.contains('@')) return key;
    final digits = _compact(key);
    return digits.length > 9 ? digits.substring(digits.length - 9) : digits;
  }

  static String _strip(String sql) => ' +().-'.split('').fold(sql, (s, c) => "replace($s, '$c', '')");

  /// SQLite lower() alone lacks Arabic/Persian variants and both digit sets.
  static String _fold(String column, String? query) => 'يك٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹'.split('').fold('lower($column)', (s, char) {
    final replacement = normalizedSearch(char);
    return query != null && !query.contains(replacement) ? s : "replace($s, '$char', '$replacement')";
  });
}
