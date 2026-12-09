import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/accounts.dart';
import 'package:medut_phone/core/db.dart';
import 'package:medut_phone/core/settings.dart';
import 'package:medut_phone/desktop/platform.dart' show systemSqlite;
import 'package:medut_phone/sip/quality.dart';
import 'package:medut_phone/sip/sip_service.dart';
import 'package:medut_phone/ui/widgets.dart' show callClock;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  test('every account turned off: the default one is still shown, as off', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // No native side: the accounts come from the app's own storage.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('medut/native'), (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (_) async => null);
    SharedPreferences.setMockInitialValues({
      'accounts': '[{"id":"a1","name":"Office","user":"1002","domain":"pbx","isDefault":true,"enabled":false},'
          '{"id":"a2","name":"Home","user":"7","domain":"pbx","enabled":false}]',
    });
    final store = await AccountStore.load();
    expect(store.defaultAccount, isNull);
    expect(store.shownAccount?.id, 'a1');
  });

  group('provisioning', () {
    test('reads a Medut-SDK account JSON', () {
      final a = SipAccountConfig.parseProvisioning('''
        {"uri": "100@pbx.example.com:5061", "password": "secret", "display_name": "Ext 100",
         "transport": "tls", "media_enc": "dtls_srtp", "ice_enabled": true,
         "stun_server": "stun:stun.l.google.com:19302", "audio_codecs": ["opus", "alaw"]}''')!;
      expect(a.user, '100');
      expect(a.domain, 'pbx.example.com');
      expect(a.port, 5061);
      expect(a.password, 'secret');
      expect(a.transport, 'tls');
      expect(a.mediaEnc, 'dtls');
      expect(a.ice, isTrue);
    });

    test('reads a SIP URI with password and transport', () {
      final a = SipAccountConfig.parseProvisioning('sip:201:p%40ss@pbx.acme.local:5080;transport=tcp')!;
      expect(a.user, '201');
      expect(a.password, 'p@ss');
      expect(a.domain, 'pbx.acme.local');
      expect(a.port, 5080);
      expect(a.transport, 'tcp');
    });

    test('a port after the server is split off, and only 1–65535 is a port', () {
      expect(SipAccountConfig.splitHostPort('pbx.example.com:5070'), (host: 'pbx.example.com', port: 5070));
      expect(SipAccountConfig.splitHostPort('pbx.example.com'), (host: 'pbx.example.com', port: 0));
      expect(SipAccountConfig.splitHostPort('[2001:db8::1]:5061'), (host: '[2001:db8::1]', port: 5061));
      expect(SipAccountConfig.splitHostPort('2001:db8::1'), (host: '2001:db8::1', port: 0));
      for (final bad in ['pbx:', 'pbx:0', 'pbx:70000', 'pbx:tls']) {
        expect(SipAccountConfig.splitHostPort(bad), isNull, reason: bad);
      }
    });

    test('rejects anything else', () {
      expect(SipAccountConfig.parseProvisioning('hello'), isNull);
      expect(SipAccountConfig.parseProvisioning('{"uri": "nope"}'), isNull);
    });

    test('every example in docs/account-setup.md reads', () {
      final doc = File('docs/account-setup.md').readAsStringSync();
      final json = [for (final m in RegExp(r'```json\n(.*?)```', dotAll: true).allMatches(doc)) m.group(1)!];
      final uris = [
        for (final m in RegExp(r'```text\n(.*?)```', dotAll: true).allMatches(doc)) ...m.group(1)!.trim().split('\n')
      ];
      expect(json.length + uris.length, greaterThan(8));
      final read = {for (final e in [...json, ...uris]) e: SipAccountConfig.parseProvisioning(e)};
      read.forEach((e, a) => expect(a, isNotNull, reason: e));

      final web = read.values.firstWhere((a) => a!.transport == 'wss')!;
      expect(web.serverUrl, startsWith('wss://'));
      expect(web.mediaEnc, 'dtls');
      expect(web.ice, isTrue);

      // The export example is exactly what Share as QR code writes for it.
      final export = json.firstWhere((e) => e.contains('"verify_tls"'));
      expect(jsonDecode(read[export]!.toProvisioning()), jsonDecode(export));
    });
  });

  test('the codec order is app-wide, and a web link puts Opus first', () {
    const tls = SipAccountConfig(id: 'a', name: '', user: '201', domain: 'pbx.example.com', transport: 'tls');
    expect(tls.codecsFrom(kCodecs), ['alaw', 'ulaw', 'opus']);
    expect(tls.copyWith(transport: 'wss').codecsFrom(kCodecs), ['opus', 'alaw', 'ulaw']);
    expect(tls.copyWith(transport: 'ws').codecsFrom(['ulaw']), ['opus', 'ulaw'], reason: 'even with Opus turned off');
  });

  group('dial rules', () {
    test('X matches one digit and length must match', () {
      const r = DialRule(pattern: '0XXXXXXXXXX', accountId: 'a');
      expect(r.matches('01005550192'), isTrue);
      expect(r.matches('0100 555 0192'), isTrue);
      expect(r.matches('0100555019'), isFalse);
      expect(r.matches('11005550192'), isFalse);
    });

    test('a plain pattern is a prefix', () {
      const r = DialRule(pattern: '1', accountId: 'a');
      expect(r.matches('1004'), isTrue);
      expect(r.matches('2004'), isFalse);
    });
  });

  group('addresses', () {
    const cfg = SipAccountConfig(id: 'x', name: 'PBX', user: '201', domain: 'pbx.example.com');

    test('numbers go to the account domain', () {
      expect(SipService.uriFor(cfg, '204'), '204@pbx.example.com');
      expect(SipService.uriFor(cfg, '+20 100-555 0192'), '+201005550192@pbx.example.com');
      expect(SipService.uriFor(cfg.copyWith(port: 5080), '204'), '204@pbx.example.com:5080');
    });

    test('SIP addresses are kept', () {
      expect(SipService.uriFor(cfg, 'sip:bob@other.example'), 'bob@other.example');
    });

    test('user part of a From header', () {
      expect(SipService.userPart('"Sara" <sip:204@pbx.example.com>;tag=1'), '204');
      expect(SipService.userPart('sip:+201005550192@carrier.net'), '+201005550192');
    });
  });

  group('call quality grade', () {
    test('checking until a sample', () => expect(callQualityLevel(), 0));
    test('a call clock', () {
      final now = DateTime.now();
      expect(callClock(now.subtract(const Duration(seconds: 65))), '01:05');
      expect(callClock(now.subtract(const Duration(seconds: 3725))), '1:02:05');
      expect(callClock(now.add(const Duration(seconds: 5))), '00:00');
    });
    test('codec names as people write them', () {
      expect(codecLabel('opus'), 'Opus');
      expect(codecLabel('pcmu'), 'PCMU');
      expect(codecLabel('G722'), 'G722');
    });
    test('excellent needs a high MOS and clean network', () {
      expect(callQualityLevel(mos: 4.4, rttMs: 40, jitterMs: 5, lossPct: 0), 4);
      expect(callQualityLevel(rttMs: 40, jitterMs: 5, lossPct: 0), 3);
    });
    test('the grade goes with the score as shown: 4.27 reads 4.3, as 4.31 does', () {
      expect(callQualityLevel(mos: 4.27, rttMs: 40, jitterMs: 5, lossPct: 0), 4);
      expect(callQualityLevel(mos: 4.24, rttMs: 40, jitterMs: 5, lossPct: 0), 3);
    });
    test('one missed target drops to fair, a bad one to poor', () {
      expect(callQualityLevel(mos: 4.4, rttMs: 350, jitterMs: 5, lossPct: 0), 2);
      expect(callQualityLevel(mos: 4.4, rttMs: 40, jitterMs: 5, lossPct: 3), 1);
    });
    test('a figure misses only above its target: 300 ms, 30 ms, 1 %', () {
      expect(callQualityLevel(mos: 4.4, rttMs: 300, jitterMs: 30, lossPct: 1), 4);
      expect(callQualityLevel(mos: 4.4, rttMs: 200, jitterMs: 25, lossPct: 0.5), 4);
      expect(callQualityLevel(mos: 4.4, rttMs: 40, jitterMs: 31, lossPct: 0), 2);
    });
    test('MOS caps the grade', () {
      expect(callQualityLevel(mos: 3.8, rttMs: 40, jitterMs: 5, lossPct: 0), 3);
      expect(callQualityLevel(mos: 2.5), 1);
    });
  });

  group('call quality ticks', () {
    QualityTick tick({
      int packets = 500,
      double mosRx = 4.3,
      double mosTx = 4.2,
      double jitter = 4,
      double txJitter = 3,
      double loss = 0.2,
      double lossTx = 0.1,
      int lost = 1,
      double rtt = 60,
      int fec = 0,
      int plc = 0,
    }) =>
        QualityTick.of(
          packetsReceived: packets, mosRx: mosRx, mosTx: mosTx, jitterMs: jitter, txJitterMs: txJitter,
          lossPctRx: loss, lossPctTx: lossTx, packetsLostRx: lost, rttMs: rtt, fecRecovered: fec, plcConcealed: plc,
        );

    test('no audio measures nothing, however good the MOS reads', () {
      final t = tick(packets: 0, mosRx: 4.41, mosTx: 4.41, jitter: 0, txJitter: 0, loss: 0, lossTx: 0, lost: 0, rtt: 0);
      expect([t.audio, t.mos, t.mosThem, t.jitterMs, t.lossPct, t.rttMs], [false, null, null, null, null, null]);
      expect(t.level, 0);
    });
    test('audio before the first RTCP figures is not a flawless call', () {
      final t = tick(mosRx: 4.43, mosTx: 4.43, jitter: 0, txJitter: 0, loss: 0, lossTx: 0, lost: 0, rtt: 0);
      expect(t.audio, isTrue);
      expect([t.mos, t.mosThem, t.jitterMs, t.rttMs], [null, null, null, null]);
    });
    test('a measured tick: you hear the receive MOS, they hear the send MOS', () {
      final t = tick();
      expect([t.mos, t.mosThem, t.jitterMs, t.lossPct, t.rttMs], [4.3, 4.2, 4, 0.2, 60]);
    });
    test('loss Opus FEC rebuilt is not heard', () {
      expect(tick(loss: 4, fec: 3, plc: 1).audibleLossPct, 1);
      expect(tick(loss: 4).audibleLossPct, 4);
    });
    test('the history averages measured talk-time ticks only', () {
      final f = CallFigures()
        ..add(tick(packets: 0, mosRx: 4.41, jitter: 0, loss: 0, lost: 0, rtt: 0), talking: false)
        ..add(tick(mosRx: 4.43, jitter: 0, loss: 0, lost: 0, rtt: 0), talking: true)
        ..add(tick(mosRx: 4.2, jitter: 6, rtt: 50), talking: true)
        ..add(tick(mosRx: 4.0, jitter: 10, rtt: 70), talking: true)
        ..add(tick(mosRx: 1.5, jitter: 200, rtt: 900), talking: false);
      expect(f.mos, closeTo(4.1, 1e-9));
      expect(f.mosMin, 4.0);
      expect(f.jitterMs, 8);
      expect(f.rttMs, 60);
      expect(f.mosThem, 4.2);
      expect(f.audio, isTrue);
    });
    test('a call no audio reached keeps no figures', () {
      final f = CallFigures()
        ..add(tick(packets: 0, mosRx: 4.41, mosTx: 4.41, jitter: 0, txJitter: 0, loss: 0, lossTx: 0, lost: 0, rtt: 0),
            talking: true);
      expect([f.audio, f.mos, f.jitterMs, f.rttMs, f.mosThem], [false, null, null, null, null]);
    });
    test('the link is weak after two bad ticks in a row, not after one', () {
      final f = CallFigures()..add(tick(mosRx: 3.2), talking: true);
      expect(f.weak, isFalse);
      f.add(tick(jitter: 60), talking: true);
      expect(f.weak, isTrue);
      f.add(tick(), talking: true);
      expect(f.weak, isFalse);
      f
        ..add(tick(rtt: 450), talking: true)
        ..add(tick(loss: 4, fec: 3, plc: 1), talking: true); // 1 % heard: not bad
      expect(f.weak, isFalse);
    });
  });

  group('history repair (schema v5)', () {
    test('swaps the two MOS, drops unmeasured figures and a missed call\'s media', () async {
      final db = await systemSqlite().openDatabase(inMemoryDatabasePath);
      await db.execute('CREATE TABLE calls(id INTEGER PRIMARY KEY, duration INTEGER, mos REAL, mos_min REAL, mos_rx REAL, '
          'rtt REAL, jitter REAL, loss REAL, packets_lost INTEGER, codec TEXT, ice TEXT, remote_media TEXT, encryption TEXT)');
      Future<void> row(int id, List<Object?> v) => db.insert('calls', {
            'id': id,
            for (final (i, k) in ['duration', 'mos', 'mos_min', 'mos_rx', 'rtt', 'jitter', 'loss', 'packets_lost',
              'codec', 'ice', 'remote_media', 'encryption'].indexed)
              k: v[i],
          });
      // A real call, a 4-second call before any RTCP, a missed call.
      await row(1, [35, 4.43, 4.41, 4.05, 90.9, 4.2, 0.07, 1, 'opus', 'prflx → host', '10.0.0.5:4000', 'DTLS-SRTP']);
      await row(2, [4, 4.43, 4.43, 4.43, 0.0, 0.0, 0.0, 0, 'opus', 'prflx → host', '10.0.0.5:4002', 'DTLS-SRTP']);
      await row(3, [0, 4.41, null, 4.41, null, null, null, 0, '', 'none → none', '?', 'dtls']);
      await LocalDb.repairQuality(db);
      final r = {for (final m in await db.query('calls')) m['id']: m};
      expect([r[1]!['mos'], r[1]!['mos_rx'], r[1]!['mos_min'], r[1]!['rtt']], [4.05, 4.43, null, 90.9]);
      expect([r[2]!['mos'], r[2]!['mos_rx'], r[2]!['rtt'], r[2]!['jitter'], r[2]!['loss'], r[2]!['codec']],
          [null, null, null, null, null, 'opus']);
      expect([r[3]!['mos'], r[3]!['mos_rx'], r[3]!['ice'], r[3]!['remote_media'], r[3]!['encryption']],
          [null, null, '', '', '']);
      await db.close();
    });
  });

  group('call record', () {
    final start = DateTime(2026, 10, 12, 10, 0, 0);
    final rec = CallRecord(
      accountId: 'a', accountName: 'Office', number: '204', name: 'Sara',
      direction: CallDirection.outgoing, result: CallResult.answered,
      startedAt: start, answeredAt: start.add(const Duration(seconds: 8)),
      endedAt: start.add(const Duration(seconds: 128)), durationSec: 120,
      mos: 4.2, mosMin: 3.9, mosRx: 4.1, rttMs: 60, jitterMs: 6, lossPct: 0.2, packetsLost: 3,
      codec: 'opus', transport: 'TLS', encryption: 'AES_CM_128_HMAC_SHA1_80', icePath: 'host → host',
      remoteMedia: '10.0.0.5:4000', callId: 'abc@pbx', remoteUri: 'sip:204@pbx', localUri: 'sip:201@pbx',
      setupMs: 850, endReason: 'BYE', sipCode: 200, endedBy: 'local', recordingPath: '/rec/1.wav', recordingSec: 118,
    );

    test('every field survives the database row', () {
      final back = CallRecord.fromRow({...rec.toRow(), 'id': 1});
      expect(back.toRow(), rec.toRow());
      expect(back.ringSec, 8);
      expect(back.totalSec, 128);
    });

    test('CSV row matches the header', () => expect(rec.toCsv().length, CallRecord.csvHeader.length));
  });

  test('recording length comes from the WAV header', () async {
    // 8 kHz, 16-bit mono = 16000 bytes/s; 3 s of silence.
    final bytes = BytesBuilder()
      ..add('RIFF'.codeUnits)..add(Uint8List(4))..add('WAVEfmt '.codeUnits)
      ..add([16, 0, 0, 0, 1, 0, 1, 0, 0x40, 0x1F, 0, 0, 0x80, 0x3E, 0, 0, 2, 0, 16, 0])
      ..add('data'.codeUnits)..add(Uint8List(4))..add(Uint8List(48000));
    final f = File('${Directory.systemTemp.path}/medut_wav_test.wav')..writeAsBytesSync(bytes.toBytes());
    expect(await SipService.wavSeconds(f.path), 3);
    expect(await SipService.wavSeconds('${f.path}.missing'), isNull);
    f.deleteSync();
  });
}
