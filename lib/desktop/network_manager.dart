import '../sip/recovery.dart';

/// Keep stale connectivity queries from overwriting a newer network event.
class NetworkManager {
  DateTime? _lastFlush;
  bool online = true;
  int _query = 0;

  Future<bool> check(Future<bool> Function() read) async {
    final token = ++_query;
    final up = await read();
    if (token != _query || up == online) return false;
    online = up;
    return true;
  }

  Future<bool> flush(Future<void> Function() reset) async {
    final now = DateTime.now();
    if (!flushAllowed(_lastFlush, now)) return false;
    _lastFlush = now;
    try {
      await reset();
      return true;
    } catch (_) {
      return false;
    }
  }
}
