import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/sip/dns_srv.dart';
import 'package:medut_phone/sip/probe.dart';

/// A throwaway self-signed certificate for a local wss:// server (the
/// checks accept any certificate: they only ask whether SIP is there).
const _cert = """-----BEGIN CERTIFICATE-----
MIIBgDCCASWgAwIBAgIURp8rKThndKaIZsygnBX4+1+m/F0wCgYIKoZIzj0EAwIw
FDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIxMjE0MzExNFoYDzIxMjYxMTE4
MTQzMTE0WjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjOPQIBBggqhkjO
PQMBBwNCAASB3w/GO/Gfyjf32L4X4gTMd2KZgCtYu3I6Dem2dr/ull3FBDa+nZHr
NcU0o/cPmdvtSEa2/1BK6dZdNGdTwUPLo1MwUTAdBgNVHQ4EFgQUilSUbRQFvfkU
FC2Y7yMzU5nHBb8wHwYDVR0jBBgwFoAUilSUbRQFvfkUFC2Y7yMzU5nHBb8wDwYD
VR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNJADBGAiEA3KmL9K4vgWSsFv/uQnwE
xKEkY2y5Um2+g4dYqMQepEkCIQCB4+CmILKbBHwB27whZsfZBN2WLe7MCsQsuCrU
L58B6Q==
-----END CERTIFICATE-----""";
const _key = """-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgAJJRlufCm7zyZXHW
xYM6W1jxtLyApA5q5gdpTYhgUmmhRANCAASB3w/GO/Gfyjf32L4X4gTMd2KZgCtY
u3I6Dem2dr/ull3FBDa+nZHrNcU0o/cPmdvtSEa2/1BK6dZdNGdTwUPL
-----END PRIVATE KEY-----""";

/// A DNS reply to [query] with SRV answers [(priority, weight, port, target)],
/// the answers' names compressed to the question's.
Uint8List _reply(Uint8List query, List<(int, int, int, String)> answers, {int rcode = 0}) {
  final b = BytesBuilder()
    ..add([query[0], query[1], 0x81, 0x80 | rcode, 0, 1, 0, answers.length, 0, 0, 0, 0])
    ..add(query.sublist(12));
  for (final (pri, w, port, target) in answers) {
    final name = BytesBuilder();
    for (final l in target.split('.').where((l) => l.isNotEmpty)) {
      name
        ..addByte(l.length)
        ..add(l.codeUnits);
    }
    name.addByte(0);
    final data = [pri >> 8, pri & 255, w >> 8, w & 255, port >> 8, port & 255, ...name.toBytes()];
    b.add([0xC0, 12, 0, 33, 0, 1, 0, 0, 0, 60, data.length >> 8, data.length & 255, ...data]);
  }
  return b.toBytes();
}

/// A local WebSocket server: [sip] names the protocol, [secure] is wss://.
Future<HttpServer> _wsServer({required bool sip, bool secure = false}) async {
  final server = secure
      ? await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0,
          SecurityContext()
            ..useCertificateChainBytes(_cert.codeUnits)
            ..usePrivateKeyBytes(_key.codeUnits))
      : await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    if (!WebSocketTransformer.isUpgradeRequest(req)) {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }
    final ws = await WebSocketTransformer.upgrade(req, protocolSelector: sip ? (p) => 'sip' : null);
    ws.listen((_) {}, onDone: () {});
  });
  return server;
}

void main() {
  group('SIP DNS (SRV)', () {
    test('the query asks for SRV records of the name', () {
      final q = srvQuery(0x1234, '_sips._tcp.pbx.example.com');
      expect(q.sublist(0, 4), [0x12, 0x34, 0x01, 0x00]);
      expect(String.fromCharCodes(q.sublist(13, 18)), '_sips');
      expect(q.sublist(q.length - 4), [0, 33, 0, 1]);
    });

    test('answers come back by priority, then highest weight; "." is skipped', () {
      final q = srvQuery(7, '_sip._udp.example.com');
      final r = parseSrvReply(
          _reply(q, [(20, 0, 5070, 'b.example.com'), (10, 5, 5080, 'c.example.com'), (10, 60, 5090, 'a.example.com'), (5, 0, 0, '.')]), 7);
      expect(r!.map((s) => '$s'), ['a.example.com:5090', 'c.example.com:5080', 'b.example.com:5070']);
    });

    test('a reply to another query is ignored; a missing name has no records', () {
      final q = srvQuery(9, '_sip._tcp.example.com');
      expect(parseSrvReply(_reply(q, const []), 8), isNull);
      expect(parseSrvReply(_reply(q, const [(1, 1, 5060, 'x.example.com')], rcode: 3), 9), isEmpty);
    });

    test('a broken reply has no records instead of throwing', () {
      final q = srvQuery(3, '_sip._tcp.example.com');
      final bad = _reply(q, const [(1, 1, 5060, 'x.example.com')]);
      expect(parseSrvReply(Uint8List.fromList(bad.sublist(0, bad.length - 3)), 3), isEmpty);
    });

    test('lookupSrv asks the given DNS server over UDP', () async {
      final dns = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      dns.listen((e) {
        final d = dns.receive();
        if (d != null) dns.send(_reply(d.data, const [(10, 0, 5099, 'sip.example.com')]), d.address, d.port);
      });
      final r = await lookupSrv('_sips._tcp.example.com', servers: [InternetAddress.loopbackIPv4], dnsPort: dns.port);
      dns.close();
      expect(r.single.port, 5099);
      expect(r.single.target, 'sip.example.com');
    });

    test('no DNS server answering means no records', () async {
      final silent = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      final r = await lookupSrv('_sip._udp.example.com',
          servers: [InternetAddress.loopbackIPv4], dnsPort: silent.port, timeout: const Duration(milliseconds: 300));
      silent.close();
      expect(r, isEmpty);
    });
  });

  group('WebSocket checks', () {
    const t = Duration(seconds: 2);

    test('wss:// naming sip is found, as before', () async {
      final s = await _wsServer(sip: true, secure: true);
      final port = s.port;
      final w = await probeWebSockets('127.0.0.1', port, timeout: t);
      await s.close(force: true);
      expect(w.sip, 'wss://127.0.0.1:$port/ws');
    });

    test('wss:// that accepts without naming sip counts, after one that does', () async {
      final s = await _wsServer(sip: false, secure: true);
      final port = s.port;
      final w = await probeWebSockets('127.0.0.1', port, timeout: t);
      await s.close(force: true);
      expect(w.sip, isNull);
      expect(w.loose, 'wss://127.0.0.1:$port/ws');
    });

    test('plain ws:// is found only from a server naming sip', () async {
      final named = await _wsServer(sip: true);
      final loose = await _wsServer(sip: false);
      final port = named.port;
      final a = await probeWebSockets('127.0.0.1', port, timeout: t);
      final b = await probeWebSockets('127.0.0.1', loose.port, timeout: t);
      await named.close(force: true);
      await loose.close(force: true);
      expect(a.plain, 'ws://127.0.0.1:$port/ws');
      expect(a.sip, isNull, reason: 'no TLS there');
      expect(b.plain, isNull);
    });
  });
}
