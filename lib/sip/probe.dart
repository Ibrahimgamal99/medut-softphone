import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'dns_srv.dart';

/// Finds how a SIP server can be reached before signing in: TLS, TCP, UDP and
/// SIP over secure WebSocket are all checked at the same time. Nothing here
/// sends credentials, so a wrong password is never tried more than once.
///
/// For any server, not one PBX: TLS, TCP and UDP are tried on their usual
/// ports and, when those don't answer, where the server's SIP DNS (SRV)
/// records say; WebSocket at the paths and ports PBXs and proxies use, a
/// server that accepts the connection without naming the `sip` protocol
/// counting after one that does; plain ws:// only when nothing else answers.

/// A way in that answered.
class ProbeHit {
  const ProbeHit(this.transport, {this.url = ''});

  /// tls | tcp | udp | wss | ws (not encrypted: only when nothing else answered)
  final String transport;

  /// The wss:// (or ws://) link that accepted a WebSocket.
  final String url;
}

enum CheckState { running, ok, failed, skipped }

/// What one check found, as a code the UI translates ([detail]) plus a value
/// shown as-is ([extra]: an address, a path).
typedef ProbeListener = void Function(String key, CheckState state, String detail, String extra);

class ProbeReport {
  const ProbeReport({required this.resolved, required this.hits, required this.log});

  /// The server's name resolved to an address.
  final bool resolved;

  /// In the order sign-in should try them: TLS, TCP, UDP, then web link.
  final List<ProbeHit> hits;

  /// One line per check, for the "What happened" log.
  final List<String> log;
}

/// Default ports, shown next to each check.
const probePorts = {'tls': 5061, 'tcp': 5060, 'udp': 5060, 'wss': 443};

/// Where SIP over WebSocket usually lives: Asterisk and FreePBX `/ws` on
/// 8089, FreeSWITCH `/` on 7443, reverse proxies on 443, Kamailio and
/// OpenSIPS on 443, 4443, 5065, 8443 or 10443. Earlier ones win.
const _wssTargets = [
  (443, '/ws'), (443, '/sip-ws'), (443, '/'), (8089, '/ws'), (7443, '/'), (8443, '/ws'), //
  (443, '/wss'), (443, '/sip'), (443, '/websocket'), (8443, '/'), (4443, '/ws'), (4443, '/'),
  (5065, '/ws'), (5065, '/'), (10443, '/ws'), (10443, '/'),
];

/// Plain ws://, not encrypted: Asterisk's `/ws` on 8088, FreeSWITCH `/` on
/// 5066, a web server on 80. Used only when nothing else answers.
const _wsTargets = [(8088, '/ws'), (5066, '/'), (80, '/ws')];

/// Paths tried on a port the address names (`pbx.example.com:9000`).
const _wsPaths = ['/ws', '/sip-ws', '/', '/wss', '/sip', '/websocket'];

Future<ProbeReport> probeServer(String host,
    {int port = 0, ProbeListener? onStep, Duration timeout = const Duration(seconds: 4)}) async {
  final log = <String>[];
  void step(String key, CheckState s, [String detail = '', String extra = '']) => onStep?.call(key, s, detail, extra);
  for (final k in const ['dns', 'tls', 'tcp', 'udp', 'wss']) {
    step(k, CheckState.running);
  }

  InternetAddress? addr;
  try {
    final all = await InternetAddress.lookup(host).timeout(timeout);
    addr = all.firstWhere((a) => a.type == InternetAddressType.IPv4, orElse: () => all.first);
    step('dns', CheckState.ok, 'found', addr.address);
    log.add('DNS  $host → ${addr.address}');
  } catch (_) {
    step('dns', CheckState.failed, 'notFound');
    log.add('DNS  $host: no address');
  }
  if (addr == null) {
    // SIP DNS (SRV) records may still lead somewhere: the SDK looks those up.
    for (final k in const ['tls', 'tcp', 'udp', 'wss']) {
      step(k, CheckState.skipped);
    }
    return ProbeReport(resolved: false, hits: const [], log: log);
  }

  // SIP DNS (SRV): asked at once, used for a way whose usual port is
  // silent. Not when the address names a port: that is where it lives.
  Future<List<SrvRecord>> srv(String name) =>
      port > 0 ? Future.value(const <SrvRecord>[]) : lookupSrv('$name.$host').catchError((Object _) => const <SrvRecord>[]);
  const srvNames = {'tls': '_sips._tcp', 'tcp': '_sip._tcp', 'udp': '_sip._udp'};
  final srvOf = {for (final e in srvNames.entries) e.key: srv(e.value)};

  /// [check] on the usual port, then on the SRV targets; the result's extra
  /// is where it answered when that is not the usual port.
  Future<ProbeHit?> run(String key, int usual, Future<(bool, String, String)> Function(String host, int port) check) async {
    final at = port > 0 ? port : usual;
    var (ok, detail, extra) = await check(host, at);
    var where = '$at';
    if (!ok && port == 0) {
      final records = await srvOf[key]!;
      // In the "What happened" log: what the server's DNS says, if anything.
      log.add('SRV  ${srvNames[key]}.$host  ${records.isEmpty ? 'none' : records.take(3).join(', ')}');
      for (final r in records.take(3)) {
        if (r.target == host && r.port == at) continue;
        final (rOk, rDetail, _) = await check(r.target, r.port);
        if (!rOk) continue;
        (ok, detail) = (true, rDetail);
        where = r.target == host ? '${r.port}' : '${r.target}:${r.port}';
        extra = where;
        break;
      }
    }
    step(key, ok ? CheckState.ok : CheckState.failed, detail, extra);
    log.add('${key.toUpperCase().padRight(4)} :$where  ${_words[detail] ?? detail}${extra.isNotEmpty ? ' (SRV)' : ''}');
    return ok ? ProbeHit(key) : null;
  }

  final a = addr;
  Future<(bool, String, String)> udp(String h, int p) async {
    if (h == host) return _udp(a, host, p, timeout);
    try {
      final t = (await InternetAddress.lookup(h).timeout(timeout)).first;
      return await _udp(t, h, p, timeout);
    } catch (_) {
      return (false, 'noAnswer', '');
    }
  }

  final web = _web(host, port, timeout);
  final found = await Future.wait([
    run('tls', 5061, (h, p) => _tls(h, p, timeout)),
    run('tcp', 5060, (h, p) => _tcp(h, p, timeout)),
    run('udp', 5060, udp),
  ]);
  final hits = found.whereType<ProbeHit>().toList();

  // WebSocket: a server that names `sip` first, then one that only accepts
  // the connection; plain ws:// only when nothing at all answered.
  final w = await web;
  final url = w.sip ?? w.loose ?? (hits.isEmpty ? w.plain : null);
  final plain = url != null && url == w.plain;
  step('wss', url == null ? CheckState.failed : CheckState.ok, url == null ? 'noSip' : (plain ? 'plain' : 'found'), url ?? '');
  log.add('WSS  ${url == null ? 'no SIP WebSocket found' : '$url${plain ? '  (not encrypted)' : w.sip == null ? '  (no sip protocol named)' : ''}'}');
  if (url != null) hits.add(ProbeHit(plain ? 'ws' : 'wss', url: url));
  return ProbeReport(resolved: true, hits: hits, log: log);
}

const _words = {
  'answered': 'answered',
  'badCert': 'answered, certificate not trusted',
  'noAnswer': 'no answer',
  'refused': 'connection refused',
  'notTls': 'answered, but not with TLS',
};

String _failure(Object e) {
  final m = (e is SocketException ? (e.osError?.message ?? e.message) : '$e').toLowerCase();
  return m.contains('refused') ? 'refused' : 'noAnswer';
}

Future<(bool, String, String)> _tls(String host, int port, Duration timeout) async {
  var badCert = false;
  try {
    final s = await SecureSocket.connect(host, port, timeout: timeout, onBadCertificate: (_) => badCert = true)
        .timeout(timeout);
    s.destroy();
    return (true, badCert ? 'badCert' : 'answered', '');
  } on HandshakeException {
    return (false, 'notTls', '');
  } catch (e) {
    return (false, _failure(e), '');
  }
}

Future<(bool, String, String)> _tcp(String host, int port, Duration timeout) async {
  try {
    final s = await Socket.connect(host, port, timeout: timeout).timeout(timeout);
    s.destroy();
    return (true, 'answered', '');
  } catch (e) {
    return (false, _failure(e), '');
  }
}

/// An OPTIONS request: any SIP reply, even an error, means SIP over UDP works.
Future<(bool, String, String)> _udp(InternetAddress addr, String host, int port, Duration timeout) async {
  RawDatagramSocket? s;
  Timer? resend;
  try {
    s = await RawDatagramSocket.bind(
        addr.type == InternetAddressType.IPv6 ? InternetAddress.anyIPv6 : InternetAddress.anyIPv4, 0);
    final sock = s;
    final rnd = Random();
    String hex() => rnd.nextInt(1 << 32).toRadixString(16);
    final msg = utf8.encode('OPTIONS sip:$host SIP/2.0\r\n'
        'Via: SIP/2.0/UDP 0.0.0.0:${sock.port};branch=z9hG4bK${hex()};rport\r\n'
        'Max-Forwards: 70\r\n'
        'From: <sip:probe@$host>;tag=${hex()}\r\n'
        'To: <sip:$host>\r\n'
        'Call-ID: ${hex()}${hex()}\r\n'
        'CSeq: 1 OPTIONS\r\n'
        'User-Agent: Medut\r\n'
        'Content-Length: 0\r\n\r\n');
    final reply = Completer<void>();
    sock.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = sock.receive();
      if (d != null && latin1.decode(d.data.take(7).toList()) == 'SIP/2.0' && !reply.isCompleted) reply.complete();
    });
    sock.send(msg, addr, port);
    resend = Timer.periodic(const Duration(seconds: 1), (_) => sock.send(msg, addr, port));
    await reply.future.timeout(timeout);
    return (true, 'answered', '');
  } catch (e) {
    return (false, 'noAnswer', '');
  } finally {
    resend?.cancel();
    s?.close();
  }
}

/// What the WebSocket checks found: the first link (in target order) whose
/// server agreed to the `sip` protocol (RFC 7118), the first that accepted a
/// WebSocket without naming it, and the first plain ws:// one.
typedef WebFound = ({String? sip, String? loose, String? plain});

/// The WebSocket checks alone, for tests.
@visibleForTesting
Future<WebFound> probeWebSockets(String host, int port, {Duration timeout = const Duration(seconds: 4)}) =>
    _web(host, port, timeout);

Future<WebFound> _web(String host, int port, Duration timeout) async {
  final secure = port > 0 ? [for (final path in _wsPaths) (port, path)] : _wssTargets;
  final plain = port > 0 ? [(port, '/ws'), (port, '/')] : _wsTargets;
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..badCertificateCallback = (_, _, _) => true;

  /// (named sip, the link) or null when no WebSocket.
  Future<(bool, String)?> one(String scheme, (int, String) t) async {
    final standard = (scheme == 'wss' && t.$1 == 443) || (scheme == 'ws' && t.$1 == 80);
    final url = standard ? '$scheme://$host${t.$2}' : '$scheme://$host:${t.$1}${t.$2}';
    try {
      final ws = await WebSocket.connect(url, protocols: const ['sip'], customClient: client).timeout(timeout);
      final sip = ws.protocol == 'sip';
      unawaited(ws.close());
      return (sip, url);
    } catch (_) {
      return null;
    }
  }

  final results = await Future.wait([
    for (final t in secure) one('wss', t),
    for (final t in plain) one('ws', t),
  ]);
  client.close(force: true);
  final wss = results.take(secure.length).whereType<(bool, String)>().toList();
  final ws = results.skip(secure.length).whereType<(bool, String)>().toList();
  return (
    sip: wss.where((r) => r.$1).firstOrNull?.$2,
    loose: wss.firstOrNull?.$2,
    // Plain ws:// only from a server that names sip: unencrypted and loose is too weak a sign.
    plain: ws.where((r) => r.$1).firstOrNull?.$2,
  );
}
