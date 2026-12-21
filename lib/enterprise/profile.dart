import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../core/accounts.dart';
import '../core/theme.dart';
import 'api.dart';

/// Keep the token and endpoint together in a single keyring entry. A blank
/// token in the editor means "keep" only for exactly the same API root.
class EnterpriseProfile {
  const EnterpriseProfile._(this.api, this._token, this._lines, this.autoUpdate, this.brand);
  const EnterpriseProfile.local() : this._(null, '', const {}, false, const EnterpriseBrand());

  final EnterpriseApi? api;
  final String _token;
  final Map<String, String> _lines;
  final bool autoUpdate;
  final EnterpriseBrand brand;

  bool canLookup(SipAccountConfig line) => api != null && _lines[line.id] == line.aor;

  factory EnterpriseProfile.configure({
    required String endpoint,
    required String token,
    EnterpriseProfile? previous,
    Iterable<SipAccountConfig> callers = const [],
    bool autoUpdate = false,
    EnterpriseBrand brand = const EnterpriseBrand(),
    EnterpriseTransport? send,
  }) {
    final value = endpoint.trim();
    var secret = token.trim();
    if (value.isEmpty && secret.isEmpty) {
      return EnterpriseProfile._(null, '', const {}, false, brand);
    }
    if (secret.isEmpty && previous != null && previous.api?.root == EnterpriseApi.validateRoot(value)) {
      secret = previous._token;
    }
    final api = EnterpriseApi(value, secret, send: send);
    return EnterpriseProfile._(api, secret, {for (final line in callers) line.id: line.aor}, autoUpdate, brand);
  }

  String encode() => jsonEncode({
    'endpoint': api?.root.toString(),
    'token': _token,
    'lines': _lines,
    'autoUpdate': autoUpdate,
    'title': brand.title,
    'accent': brand.accent?.toARGB32(),
  });

  factory EnterpriseProfile.decode(String encoded) {
    final data = jsonDecode(encoded) as Json;
    final endpoint = data['endpoint'] as String?;
    final token = data['token'] as String;
    final color = data['accent'] as int?;
    return EnterpriseProfile._(
      endpoint == null ? null : EnterpriseApi(endpoint, token),
      token,
      Map<String, String>.from(data['lines'] as Map),
      data['autoUpdate'] == true,
      EnterpriseBrand(data['title'] as String, color == null ? null : Color(color)),
    );
  }
}

class EnterpriseBrand {
  const EnterpriseBrand([this.title = 'Medut', this.accent]);
  final String title;
  final Color? accent;

  Tokens apply(Tokens base) {
    final color = accent;
    if (color == null) return base;
    final onAccent = color.computeLuminance() > 0.179 ? Colors.black : Colors.white;
    final text = Color.lerp(color, base.dark ? Colors.white : Colors.black, 0.6)!;
    return Tokens(
      bg: base.bg,
      surface: base.surface,
      surface2: base.surface2,
      border: base.border,
      text: base.text,
      text2: base.text2,
      accent: color,
      accentText: text,
      onAccent: onAccent,
      accentSoft: Color.alphaBlend(color.withValues(alpha: 0.12), base.surface),
      success: base.success,
      successSoft: base.successSoft,
      onSuccess: base.onSuccess,
      danger: base.danger,
      dangerSoft: base.dangerSoft,
      missed: base.missed,
      warn: base.warn,
      warnSoft: base.warnSoft,
      info: base.info,
      purple: base.purple,
      purpleSoft: base.purpleSoft,
      grey: base.grey,
      nav: base.nav,
      avatars: base.avatars,
      dark: base.dark,
    );
  }
}

final enterpriseProvider = ChangeNotifierProvider<EnterpriseService>((_) {
  final service = EnterpriseService(const EnterpriseProfile.local());
  unawaited(service.restore());
  return service;
});

class EnterpriseService extends ChangeNotifier {
  EnterpriseService(this._profile);

  static const _storage = FlutterSecureStorage(aOptions: AndroidOptions(encryptedSharedPreferences: true));
  static const _key = 'medut.enterprise.v1';
  EnterpriseProfile _profile;
  EnterpriseProfile get profile => _profile;
  EnterpriseBrand get brand => profile.brand;
  bool loading = false, storageError = false, _disposed = false;

  Future<void> restore() async {
    loading = true;
    try {
      final encoded = await _storage.read(key: _key);
      if (encoded != null) _profile = EnterpriseProfile.decode(encoded);
    } catch (_) {
      storageError = true;
    } finally {
      loading = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<bool> save(EnterpriseProfile next) async {
    if (loading) return false;
    loading = true;
    try {
      await _storage.write(key: _key, value: next.encode());
      _profile = next;
      storageError = false;
      return true;
    } catch (_) {
      storageError = true;
      return false;
    } finally {
      loading = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
