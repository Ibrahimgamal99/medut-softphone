import 'bidi.dart';

/// SIP MESSAGE identity. User names are case-sensitive. A bare extension
/// stays bare because old history has no reliable remote domain to recover.
String canonicalPeer(String raw) {
  var address = RegExp(r'<([^>]+)>').firstMatch(raw)?.group(1) ?? raw;
  address = address.trim().replaceFirst(RegExp(r'^sips?:', caseSensitive: false), '');
  address = address.split(RegExp('[;?]')).first.trim();
  final at = address.lastIndexOf('@');
  final user = at < 0 ? address : address.substring(0, at);
  final digits = latinDigits(user);
  final key = RegExp(r'^[+*#0-9\s().-]+$').hasMatch(digits) ? digits.replaceAll(RegExp(r'[\s().-]'), '') : user;
  return at < 0 ? key : '$key${address.substring(at).toLowerCase()}';
}

/// Split only the account delimiter. A legacy peer may include a SIP scheme,
/// an IPv6 host or an explicit port, all of which contain colons themselves.
({String? accountId, String peer}) parseChatRoute(String route) {
  final value = route.substring('chat:'.length);
  final colon = value.indexOf(':');
  final before = colon < 0 ? '' : value.substring(0, colon);
  final scoped = colon >= 0 && !before.contains('@') && !RegExp(r'^sips?$', caseSensitive: false).hasMatch(before);
  return (accountId: scoped ? before : null, peer: canonicalPeer(scoped ? value.substring(colon + 1) : value));
}
