import 'dart:async';

/// Coalesce account edits and never overlap SDK teardown and registration.
/// Deferred account IDs are only wake-ups. The next pass reads the current
/// repository, so changing an account twice during a call uses the last edit.
class AccountManager {
  AccountManager(this._apply);

  final Future<void> Function() _apply;
  final _deferred = <String>{};
  Timer? _timer;
  bool _applying = false;
  bool _dirty = false;

  void defer(String id) => _deferred.add(id);

  void released(String id, {required bool stillInUse}) {
    if (!stillInUse && _deferred.remove(id)) schedule();
  }

  void schedule() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 300), apply);
  }

  Future<void> apply() async {
    if (_applying) {
      _dirty = true;
      return;
    }
    _applying = true;
    try {
      do {
        _dirty = false;
        await _apply();
      } while (_dirty);
    } finally {
      _applying = false;
    }
  }

  void dispose() {
    _timer?.cancel();
    _deferred.clear();
    _dirty = false;
  }
}
