/// Track subscriptions by line and target. A failed SUBSCRIBE is retried
/// on the next sync. Requests for one line cannot mask another line's state.
class PresenceManager {
  List<String> targets = const [];
  final _active = <(String, String)>{};
  Future<void> _tail = Future<void>.value();

  void forget(String id) => _active.removeWhere((key) => key.$1 == id);

  Future<void> sync(String id, Future<void> Function(String, String, bool) change) {
    final desired = {for (final t in targets) (id, t)};
    return _tail = _tail.then((_) async {
      for (final (line, target) in _active.difference(desired)) {
        try {
          await change(line, target, false);
          _active.remove((line, target));
        } catch (_) {
          // Keep the subscription for a later retry.
        }
      }
      for (final (line, target) in desired.difference(_active)) {
        try {
          await change(line, target, true);
          _active.add((line, target));
        } catch (_) {
          // The line may have disappeared while another change was pending.
        }
      }
    });
  }
}
