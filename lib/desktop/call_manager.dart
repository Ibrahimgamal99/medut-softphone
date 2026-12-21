part of 'engine.dart';

/// Keep the foreground call and the live list consistent while recording
/// cleanup, PBX events and callbacks run asynchronously.
class CallManager {
  final calls = <ActiveCall>[];
  ActiveCall? focused;

  ActiveCall? find(sdk.Call c) {
    for (final ac in calls) {
      if (ac.call.id == c.id) return ac;
    }
    return null;
  }

  ActiveCall? byId(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final ac in calls) {
      if (ac.id == id) return ac;
    }
    return null;
  }

  /// A second call ringing on top of one already up.
  ActiveCall? get waiting => calls.every((c) => c.phase == Phase.incoming)
      ? null
      : calls.where((c) => c.phase == Phase.incoming && c != focused).firstOrNull;

  bool release(ActiveCall call) {
    if (!calls.remove(call)) return false;
    if (focused == call) focused = calls.firstOrNull;
    return true;
  }
}
