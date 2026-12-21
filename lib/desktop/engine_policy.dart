import 'dart:async';

/// Side-effect-free decisions shared by the three engine scenario suites.
abstract final class EnginePolicy {
  static String outcome(bool incoming, String state, bool answered, bool local) {
    if (answered) return 'answered';
    if (incoming) return local ? 'declined' : 'missed';
    return state == 'cancelled' || (local && state == 'ended') ? 'cancelled' : 'failed';
  }

  static String? line(String? requested, String? automatic, Iterable<String> enabled) {
    final id = requested ?? automatic;
    return id != null && enabled.contains(id) ? id : null;
  }

  static String queueStatus(bool registered, String event) {
    if (event == 'ended') return 'unknown'; // No PBX acknowledgement.
    return registered && event == 'accepted' ? 'pending' : 'failed';
  }
}

/// One generation per REFER. A synchronous refusal, cancellation or call end
/// invalidates both the timer and a late SDK completion for that generation.
class TransferAttempt {
  static const timeoutMs = 20000;
  int _generation = 0;
  Timer? _timer;
  bool waiting = false;

  int begin() {
    _timer?.cancel();
    waiting = false;
    return ++_generation;
  }

  void accept(int ticket) {
    if (ticket == _generation) waiting = true;
  }

  void cancel() {
    _timer?.cancel();
    waiting = false;
    _generation++;
  }

  /// The timer belongs to the accepted request, including when the SDK
  /// reports failure before its asynchronous request completes.
  Future<bool> send(Future<void> Function() request, void Function() onTimeout) async {
    final ticket = begin();
    try {
      await request();
    } catch (_) {
      if (ticket != _generation) return false;
      cancel();
      rethrow;
    }
    accept(ticket);
    if (!pending(ticket)) return false;
    _timer = Timer(const Duration(milliseconds: timeoutMs), () {
      if (pending(ticket)) onTimeout();
    });
    return true;
  }

  bool pending(int ticket) => waiting && ticket == _generation;
}
