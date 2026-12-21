import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/theme.dart';
import 'package:medut_phone/enterprise/api.dart';
import 'package:medut_phone/enterprise/profile.dart';
import 'package:medut_phone/enterprise/report.dart';

const _base = 'https://example.test/branch';
const _a = SipAccountConfig(id: 'a', name: 'Desk', user: '201', domain: 'office.test');
const _b = SipAccountConfig(id: 'b', name: 'Desk', user: '201', domain: 'home.test');

void main() {
  test('weekly grade and loss use separate measured denominators, by account and local day', () {
    final now = DateTime(2026, 1, 4, 12);
    CallRecord call(int day, {double? loss, double? mos, String id = 'a', bool missed = false}) => CallRecord(
      accountId: id,
      accountName: 'Desk',
      number: '',
      name: '',
      direction: CallDirection.incoming,
      result: missed ? CallResult.missed : CallResult.answered,
      startedAt: DateTime(2026, 1, 4 - day),
      durationSec: missed ? 0 : 20,
      lossPct: loss,
      mos: mos,
    );
    final report = WeeklyReport(now);
    report.addAll([
      call(-1, loss: 9), call(14, loss: 9), // outside the two weeks
      call(13, loss: 1), call(7, loss: 2), // comparison
      call(6, loss: 4), call(0, loss: 0), call(1, mos: 4.3),
      call(1, missed: true), call(2, mos: double.nan, loss: -1),
      call(0, id: 'b'), call(7, id: 'b', loss: 5),
    ]);
    final a = report.lines['a']!;
    expect(a.current.calls, 5);
    expect(a.current.missed, 1);
    expect(a.current.talkSeconds, 80);
    expect(a.current.measured, 3);
    expect(a.current.poorPercent, closeTo(33.33, 0.01));
    expect(a.current.meanLoss, 2);
    expect(a.previous.meanLoss, 1.5);
    expect(a.lossChange, 0.5);
    final b = report.lines['b']!;
    expect(b.current.measured, 0);
    expect(b.current.meanLoss, isNull);
    expect(b.current.poorPercent, isNull);
    expect(b.lossChange, isNull);
  });

  test('all rows count beyond the history screen page', () {
    final report = WeeklyReport(DateTime(2026));
    report.addAll(
      List.generate(
        301,
        (i) => CallRecord(
          accountId: 'a',
          accountName: 'Office',
          number: '',
          name: '',
          direction: CallDirection.outgoing,
          result: CallResult.answered,
          startedAt: DateTime(2026),
          mos: i == 300 ? 2 : null,
        ),
      ),
    );
    expect(report.lines['a']!.current.poorPercent, 100);
  });

  test('connection rejects credentials in URLs, cleartext, query strings, headers and fragments', () {
    for (final bad in ['http://localhost', '$_base?q=x', '$_base#x', 'https://user@example.test', 'https:///']) {
      expect(() => EnterpriseApi(bad, 'token'), throwsFormatException);
    }
    for (final token in ['', 'token\r\nX: y', 'token space']) {
      expect(() => EnterpriseApi(_base, token), throwsFormatException);
    }
  });

  test('caller lookup keeps the full SIP address and number in the authenticated body', () async {
    final api = EnterpriseApi(
      '$_base/',
      'test-token',
      send: (method, uri, headers, body) async {
        expect(method, 'POST');
        expect(uri.toString(), '$_base/crm/lookup');
        expect(headers['authorization'], 'Bearer test-token');
        expect(jsonDecode(body!), {'account': '201@office.test', 'number': 'sara@pbx.example'});
        return {
          'contact': {'name': 'Sara', 'company': 'Support'},
        };
      },
    );
    final customer = await api.caller(_a.aor, 'sara@pbx.example');
    expect(customer?.label, 'Sara · Support');
  });

  test('directory normalizes localized numbers and keeps SIP domains', () async {
    final api = EnterpriseApi(
      _base,
      'token',
      send: (_, _, _, _) async => {
        'contacts': [
          {'name': 'علي', 'number': '۲٠۱'},
          {'name': 'Sara', 'number': 'sara@pbx.example'},
        ],
      },
    );
    final rows = await api.directory();
    expect(rows.map((r) => r.number), ['201', 'sara@pbx.example']);
  });

  test('queue sends a desired state, accepts the actual state, and rejects another account', () async {
    final api = EnterpriseApi(
      _base,
      'token',
      send: (method, uri, _, body) async {
        expect(uri.path, '/branch/queue/status');
        if (method == 'PUT') {
          expect(jsonDecode(body!), {'account': _a.aor, 'state': 'ready'});
          return {'account': _a.aor, 'state': 'out'};
        }
        expect(method, 'POST');
        return {'account': _b.aor, 'state': 'ready'};
      },
    );
    expect(await api.queue(_a.aor, desired: AgentState.ready), AgentState.out);
    await expectLater(api.queue(_a.aor), throwsFormatException);
  });

  test('central provisioning validates all rows with the existing account parser', () async {
    final api = EnterpriseApi(
      _base,
      'token',
      send: (_, _, _, _) async => {
        'accounts': [
          {'uri': 'sip:201@office.test:5061', 'transport': 'tls', 'password': 'secret'},
        ],
      },
    );
    final account = (await api.accounts()).single;
    expect(account.domain, 'office.test');
    expect(account.port, 5061);
    expect(account.password, 'secret');
    final invalid = EnterpriseApi(
      _base,
      'token',
      send: (_, _, _, _) async => {
        'accounts': [
          {'uri': 'broken'},
        ],
      },
    );
    await expectLater(invalid.accounts(), throwsFormatException);
  });

  test('release version compares components numerically and untrusted response links are ignored', () async {
    final api = EnterpriseApi(
      _base,
      'token',
      send: (_, uri, _, _) async {
        expect(uri.queryParameters, {'platform': 'windows'});
        return {'version': '0.10.0+2', 'url': 'https://unexpected.test/download.exe'};
      },
    );
    final release = await api.update('windows', '0.9.1+100');
    expect(release?.page.toString(), '$_base/releases/windows');
    expect(await api.update('windows', '0.10.0+2'), isNull);
    expect(await api.update('windows', '1.0.0'), isNull);
    expect(await api.update('windows', '0.10.0+1'), isNotNull);
    await expectLater(api.update('windows', 'dev'), throwsFormatException);
  });

  test('a token cannot accidentally follow a changed endpoint and CRM stays account-specific', () {
    final profile = EnterpriseProfile.configure(endpoint: _base, token: 'secret', callers: [_a]);
    expect(profile.canLookup(_a), isTrue);
    expect(profile.canLookup(_b), isFalse);
    expect(profile.canLookup(_a.copyWith(domain: 'other.test')), isFalse);
    final restored = EnterpriseProfile.decode(profile.encode());
    expect(restored.canLookup(_a), isTrue);
    expect(restored.canLookup(_b), isFalse);
    expect(
      () => EnterpriseProfile.configure(endpoint: 'https://another.test', token: '', previous: profile),
      throwsFormatException,
    );
  });

  test('brand retains status colors and keeps contrast when a light accent is chosen', () {
    const brand = EnterpriseBrand('Desk', Color(0xFFFFFF00));
    final day = brand.apply(Tokens.light);
    expect(day.accent, const Color(0xFFFFFF00));
    expect(day.onAccent, Colors.black);
    expect(day.accentText.computeLuminance(), lessThan(0.2));
    expect(day.success, Tokens.light.success);
    expect(brand.apply(Tokens.darkTokens).dark, isTrue);
  });
}
