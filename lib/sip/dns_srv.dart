import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// SIP DNS (SRV) records, for the sign-in check: where a server says its
/// TLS, TCP and UDP live (RFC 3263), when that is not 5061 and 5060.
///
/// Dart has no SRV lookup, so this asks the network's own DNS server with
/// one small UDP query. The server comes from the system: /etc/resolv.conf
/// (Linux, macOS), or Android's network (via [dnsServersHook]). Without one
/// (iOS, Windows) nothing is looked up here; a real sign-in still follows
/// SRV in the SDK. No public DNS service is ever asked, so the server's
/// name does not leave the network's own DNS.

/// One SRV record: where a service lives, in (priority, weight) order.
class SrvRecord {
  const SrvRecord(this.priority, this.weight, this.port, this.target);
  final int priority;
  final int weight;
  final int port;

  /// Host name, without the trailing dot.
  final String target;

  @override
  String toString() => '$target:$port';
}

/// The DNS servers of the network the app is on; set on Android by the
/// native side. Null where the system has no list to give.
Future<List<String>> Function()? dnsServersHook;

/// The system's DNS servers: [dnsServersHook], else /etc/resolv.conf.
Future<List<InternetAddress>> systemDnsServers() async {
  final out = <InternetAddress>[];
  void add(String s) {
    final a = InternetAddress.tryParse(s.split('%').first.trim());
    if (a != null && !out.contains(a)) out.add(a);
  }

  final hook = dnsServersHook;
  if (hook != null) {
    try {
      (await hook()).forEach(add);
    } catch (_) {}
  }
  if (out.isEmpty && !Platform.isWindows) {
    try {
      for (final line in await File('/etc/resolv.conf').readAsLines()) {
        final m = RegExp(r'^\s*nameserver\s+(\S+)').firstMatch(line);
        if (m != null) add(m.group(1)!);
      }
    } catch (_) {}
  }
  return out;
}

/// The SRV records for [name] (`_sips._tcp.example.com`), sorted by
/// priority, then highest weight; empty when there are none, nothing
/// answers, or there is no DNS server to ask.
Future<List<SrvRecord>> lookupSrv(String name,
    {List<InternetAddress>? servers, Duration timeout = const Duration(seconds: 3), int dnsPort = 53}) async {
  final list = servers ?? await systemDnsServers();
  for (final server in list.take(2)) {
    final found = await _ask(server, dnsPort, name, timeout);
    if (found != null) return found;
  }
  return const [];
}

/// One query to one server: null when it doesn't answer (try the next).
Future<List<SrvRecord>?> _ask(InternetAddress server, int dnsPort, String name, Duration timeout) async {
  RawDatagramSocket? s;
  try {
    final any = server.type == InternetAddressType.IPv6 ? InternetAddress.anyIPv6 : InternetAddress.anyIPv4;
    s = await RawDatagramSocket.bind(any, 0);
    final id = Random().nextInt(0x10000);
    final query = srvQuery(id, name);
    final reply = Completer<List<SrvRecord>?>();
    s.listen((e) {
      if (e != RawSocketEvent.read || reply.isCompleted) return;
      final d = s!.receive();
      if (d == null || d.address != server) return;
      final parsed = parseSrvReply(d.data, id);
      if (parsed != null) reply.complete(parsed);
    });
    s.send(query, server, dnsPort);
    return await reply.future.timeout(timeout);
  } catch (_) {
    return null;
  } finally {
    s?.close();
  }
}

/// A DNS query for [name]'s SRV records (type 33), recursion desired.
Uint8List srvQuery(int id, String name) {
  final b = BytesBuilder()
    ..add([id >> 8, id & 0xFF, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
  for (final label in name.split('.').where((l) => l.isNotEmpty)) {
    final bytes = label.codeUnits;
    b
      ..addByte(bytes.length)
      ..add(bytes);
  }
  b.add([0, 0, 33, 0, 1]);
  return b.toBytes();
}

/// The SRV answers in a reply to query [id]: null when the reply is not
/// for it, empty when the name has none (or doesn't exist).
List<SrvRecord>? parseSrvReply(Uint8List m, int id) {
  if (m.length < 12 || (m[0] << 8 | m[1]) != id || m[2] & 0x80 == 0) return null;
  int u16(int i) => m[i] << 8 | m[i + 1];
  // NXDOMAIN, or any other error: no records.
  if (m[3] & 0x0F != 0) return const [];
  final qd = u16(4), an = u16(6);

  // A name, compressed or not: (text, where it ends here).
  (String, int) readName(int i) {
    final parts = <String>[];
    var end = -1;
    var hops = 0;
    while (i < m.length) {
      final len = m[i];
      if (len == 0) {
        i++;
        break;
      }
      if (len & 0xC0 == 0xC0) {
        if (i + 1 >= m.length || ++hops > 16) throw const FormatException('bad name');
        if (end < 0) end = i + 2;
        i = (len & 0x3F) << 8 | m[i + 1];
        continue;
      }
      if (i + 1 + len > m.length) throw const FormatException('bad label');
      parts.add(String.fromCharCodes(m, i + 1, i + 1 + len));
      i += 1 + len;
    }
    return (parts.join('.'), end < 0 ? i : end);
  }

  try {
    var i = 12;
    for (var q = 0; q < qd; q++) {
      i = readName(i).$2 + 4;
    }
    final out = <SrvRecord>[];
    for (var a = 0; a < an; a++) {
      i = readName(i).$2;
      if (i + 10 > m.length) break;
      final type = u16(i), len = u16(i + 8);
      final data = i + 10;
      if (data + len > m.length) break;
      if (type == 33 && len >= 7) {
        final target = readName(data + 6).$1;
        // "." means the service is not offered here.
        if (target.isNotEmpty) out.add(SrvRecord(u16(data), u16(data + 2), u16(data + 4), target));
      }
      i = data + len;
    }
    out.sort((x, y) => x.priority != y.priority ? x.priority - y.priority : y.weight - x.weight);
    return out;
  } on FormatException {
    return const [];
  }
}
