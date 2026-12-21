import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/local_date.dart';
import 'package:medut_phone/core/peer.dart';
import 'package:medut_phone/desktop/platform.dart';
import 'package:medut_phone/features/activity.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late LocalDb db;
  final at = DateTime(2026, 3, 21, 12);
  ChatMessage message(String id, String peer, String body) => ChatMessage(accountId: id, peer: peer, body: body, at: at, outgoing: false);
  CallRecord call(int i) => CallRecord(
    accountId: 'A',
    accountName: 'Office',
    number: i == 0 ? '۰۱۰۰ 987-6543' : '201',
    name: i == 0 ? 'كيان' : '',
    direction: i == 0 ? CallDirection.incoming : CallDirection.outgoing,
    result: i == 0 ? CallResult.missed : CallResult.cancelled,
    recordingPath: i == 0 ? 'test.wav' : '',
    startedAt: at,
  );

  setUp(() async {
    db = await LocalDb.open(path: inMemoryDatabasePath, factory: systemSqlite());
  });
  tearDown(() => db.close());

  test('canonical SIP address preserves user, domain, port and legacy extension', () {
    expect(canonicalPeer('"Sara" <sips:Sara@PBX2.EXAMPLE:5061;transport=tls>;tag=x'), 'Sara@pbx2.example:5061');
    expect(canonicalPeer('sip:۲۰۱@[2001:DB8::1]:5070?subject=x'), '201@[2001:db8::1]:5070');
    expect(canonicalPeer('٢٠١'), '201');
    expect(parseChatRoute('chat:A:Sara@[2001:db8::1]:5070'), (accountId: 'A', peer: 'Sara@[2001:db8::1]:5070'));
    expect(parseChatRoute('chat:201'), (accountId: null, peer: '201'));
    expect(parseChatRoute('chat:alice@pbx:5061'), (accountId: null, peer: 'alice@pbx:5061'));
  });

  test('account and full destination isolate history, latest message and read state', () async {
    for (final m in [
      message('A', 'sip:201@PBX2', 'first'),
      message('A', '201@pbx2', 'latest'),
      message('B', '201@pbx2', 'other line'),
      message('A', '201@pbx3', 'other domain'),
      message('A', '201', 'legacy'),
    ]) {
      await db.addMessage(m);
    }
    expect((await db.thread('A', '201@pbx2')).map((m) => m.body), ['first', 'latest']);
    expect((await db.conversations()).map((m) => m.body), ['legacy', 'other domain', 'other line', 'latest']);
    expect(groupByPerson([], await db.messages()), hasLength(4));
    await db.markRead('A', '201@pbx2');
    expect(await db.unreadCount(), 3);
    expect((await db.thread('B', '201@pbx2')).single.read, isFalse);
    expect((await db.thread('A', '201')).single.read, isFalse);
    expect(await db.legacyChatAccount('201'), 'A');
    expect(await db.legacyChatAccount('201@pbx2'), isNull);
  });

  test('SQL filters precede the limit, including saved contacts and localized text', () async {
    await db.restoreCalls(List.generate(301, call));
    await db.addMessage(message('A', 'alex@pbx2', 'پیام ٢٠١ %_'));
    for (var i = 0; i < 300; i++) {
      await db.addMessage(message('B', '201', 'hello'));
    }
    for (final q in [
      const HistoryQuery(scope: HistoryScope.missed),
      const HistoryQuery(scope: HistoryScope.recorded),
      const HistoryQuery(direction: CallDirection.incoming, text: 'کیان'),
      const HistoryQuery(text: '0100-987'),
      const HistoryQuery(text: 'person', contacts: ['+20 100 987 6543']),
      HistoryQuery(text: 'person', contacts: [for (var i = 0; i < 1050; i++) '5$i', '+20 100 987 6543']),
    ]) {
      final page = await db.historyPage(q);
      expect(page.calls.single.id, 1);
      expect(page.messages, isEmpty);
    }
    for (final text in ['پيام 201', '%_', 'alex@pbx2']) {
      final page = await db.historyPage(HistoryQuery(scope: HistoryScope.messages, text: text));
      expect(page.messages.single.id, 1);
      expect(page.calls, isEmpty);
    }
    expect((await db.historyPage(HistoryQuery(to: at))).calls, isEmpty);
    expect((await db.historyPage(HistoryQuery(from: at))).messages, isNotEmpty);
    expect((await db.calls()).first.toCsv()[4], 'cancelled');
  });

  test('read acknowledgements stop at the most recent loaded id', () async {
    await db.addMessage(message('A', '201', 'visible'));
    final visible = (await db.thread('A', '201')).single;
    await db.addMessage(message('A', '201', 'arrived after loading'));
    await db.markRead('A', '201', throughId: visible.id!);
    expect((await db.thread('A', '201')).map((m) => m.read), [true, false]);
  });

  test('keyset pages cover equal timestamps in both directions exactly once', () async {
    await db.restoreCalls(List.generate(301, call));
    await db.addMessage(message('A', '201', 'timestamp shared with call 1'));
    for (final oldest in [false, true]) {
      final query = HistoryQuery(oldestFirst: oldest);
      HistoryCursor? cursor;
      final ids = <int?>[];
      final messages = <ChatMessage>[];
      do {
        final page = await db.historyPage(query, after: cursor, limit: 50);
        ids.addAll(page.calls.map((c) => c.id));
        messages.addAll(page.messages);
        cursor = page.next;
        expect(ids.length, lessThanOrEqualTo(301));
      } while (cursor != null);
      expect(ids, List.generate(301, (i) => oldest ? i + 1 : 301 - i));
      expect(messages.single.id, 1);
    }
  });

  test('Jalali dates respect the leap day and Nowruz in local time', () {
    expect(localDate(DateTime(2025, 3, 20), 'fa'), '30 اسفند 1403');
    expect(localDate(DateTime(2025, 3, 21), 'fa_IR'), '1 فروردین 1404');
    expect(localDate(DateTime(2026, 3, 21), 'fa', year: false), '1 فروردین');
  });
}
