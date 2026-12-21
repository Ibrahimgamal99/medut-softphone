import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/accounts.dart';
import '../core/bidi.dart';

typedef Json = Map<String, dynamic>;
typedef EnterpriseTransport = Future<Json> Function(String method, Uri uri, Map<String, String> headers, String? body);

/// Endpoints are fixed relative to the user-approved HTTPS root. Never accept
/// server-supplied paths, credentials in a URL or redirects carrying a token.
class EnterpriseApi {
  EnterpriseApi(String endpoint, this._token, {EnterpriseTransport? send})
    : root = validateRoot(endpoint),
      _send = send ?? _https {
    if (!RegExp(r'^[a-zA-Z0-9._~+/-]+=*$').hasMatch(_token)) {
      throw const FormatException('Invalid bearer token');
    }
  }

  final Uri root;
  final String _token;
  final EnterpriseTransport _send;

  static Uri validateRoot(String input) {
    final uri = Uri.tryParse(input);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        RegExp(r'[\s\\]').hasMatch(input)) {
      throw const FormatException('Invalid HTTPS root');
    }
    return uri.path.endsWith('/') ? uri : Uri.parse('$uri/');
  }

  static Future<Json> _https(String method, Uri uri, Map<String, String> headers, String? body) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    Future<Json> run() async {
      final request = await client.openUrl(method, uri);
      request.followRedirects = false;
      headers.forEach((name, value) => request.headers.set(name, value));
      if (body != null) request.add(utf8.encode(body));
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      if (response.headers.contentType?.mimeType != 'application/json') {
        throw const FormatException();
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (bytes.length + chunk.length > 2 * 1024 * 1024) throw const FormatException();
        bytes.add(chunk);
      }
      final result = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (result is! Json) throw const FormatException();
      return result;
    }

    try {
      return await run().timeout(const Duration(seconds: 10));
    } finally {
      client.close(force: true);
    }
  }

  Future<Json> _request(String method, String path, [Json? body]) => _send(method, root.resolve(path), {
    'authorization': 'Bearer $_token',
    'accept': 'application/json',
    'cache-control': 'no-store',
    if (body != null) 'content-type': 'application/json; charset=utf-8',
  }, body == null ? null : jsonEncode(body));

  Future<DirectoryContact?> caller(String account, String number) async {
    final data = await _request('POST', 'crm/lookup', {'account': account, 'number': number});
    final contact = data['contact'];
    if (contact == null) return null;
    if (contact is! Json) throw const FormatException();
    return DirectoryContact.parse(contact, fallback: number);
  }

  Future<List<DirectoryContact>> directory() async => [
    for (final row in _rows(await _request('GET', 'directory'), 'contacts')) DirectoryContact.parse(row),
  ];

  Future<List<SipAccountConfig>> accounts() async {
    final configs = <SipAccountConfig>[];
    final seen = <String>{};
    for (final row in _rows(await _request('GET', 'accounts'), 'accounts')) {
      final cfg = SipAccountConfig.parseProvisioning(jsonEncode(row));
      if (cfg == null || !seen.add(cfg.aor)) throw const FormatException();
      configs.add(cfg);
    }
    return configs;
  }

  Future<AgentState> queue(String account, {AgentState? desired}) async {
    final response = await _request(desired == null ? 'POST' : 'PUT', 'queue/status', {
      'account': account,
      if (desired != null) 'state': desired.name,
    });
    if (response['account'] != account) throw const FormatException();
    final state = AgentState.values.asNameMap()[response['state']];
    if (state == null) throw const FormatException();
    return state;
  }

  Future<AppRelease?> update(String platform, String installed) async {
    if (!const ['windows', 'linux', 'android', 'ios'].contains(platform)) throw const FormatException();
    final current = _version(installed);
    final data = await _request('GET', 'updates?platform=$platform');
    final version = data['version'];
    if (version is! String) throw const FormatException();
    final available = _version(version);
    for (var i = 0; i < current.length; i++) {
      if (available[i] < current[i]) return null;
      if (available[i] > current[i]) {
        // Only a page on this trusted origin. Never launch a supplied URI,
        // download an executable or pass the bearer token to the browser.
        return AppRelease(version, root.resolve('releases/$platform'));
      }
    }
    return null;
  }

  static List<int> _version(String value) {
    if (!RegExp(r'^\d{1,9}\.\d{1,9}\.\d{1,9}(\+\d{1,10})?$').hasMatch(value)) {
      throw const FormatException();
    }
    final parts = value.split(RegExp(r'[.+]')).map(int.parse).toList();
    if (parts.length == 3) parts.add(0);
    return parts;
  }

  static Iterable<Json> _rows(Json data, String key) sync* {
    final rows = data[key];
    if (rows is! List) throw const FormatException();
    for (final row in rows) {
      if (row is! Json) throw const FormatException();
      yield row;
    }
  }
}

class AppRelease {
  const AppRelease(this.version, this.page);
  final String version;
  final Uri page;
}

enum AgentState { ready, paused, out }

class DirectoryContact {
  const DirectoryContact(this.name, this.number, this.company);
  final String name, number, company;
  String get label => company.isEmpty ? name : '$name · $company';

  factory DirectoryContact.parse(Json data, {String? fallback}) {
    final name = data['name'], company = data['company'] ?? '', raw = data['number'] ?? fallback;
    if (name is! String ||
        name.trim().isEmpty ||
        company is! String ||
        raw is! String ||
        name.length > 200 ||
        company.length > 200 ||
        raw.length > 255 ||
        RegExp(r'[\x00-\x1f\u202a-\u202e\u2066-\u2069]').hasMatch('$name$company$raw')) {
      throw const FormatException();
    }
    var number = raw.trim();
    if (number.contains('@')) {
      number = number.replaceFirst(RegExp(r'^sips?:', caseSensitive: false), '');
      if (!RegExp(r'^[^@;?:\s<>]+@[\w.\-\[\]:]+$').hasMatch(number)) throw const FormatException();
    } else {
      number = latinDigits(number).replaceAll(RegExp(r'[\s().-]'), '');
      if (!RegExp(r'^\+?[0-9*#]+$').hasMatch(number)) throw const FormatException();
    }
    return DirectoryContact(name.trim(), number, company.trim());
  }
}
