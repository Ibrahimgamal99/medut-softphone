/// What a SIP status in an SDK reason says about a call ("180 Ringing",
/// "486 Busy Here"). The same rules as the phone engines' Numbers.
library;

/// The code and phrase of a SIP response at the start of [reason], or null.
(int, String)? sipStatus(String? reason) {
  final m = RegExp(r'^\s*([1-6]\d\d)\b\s*(.*)$').firstMatch(reason ?? '');
  if (m == null) return null;
  // The phrase only: a Reason header's tail (",Q.850;cause=17") is not for people.
  return (int.parse(m.group(1)!), m.group(2)!.split(RegExp('[,;]')).first.trim());
}

/// An outgoing call's RINGING means the far end rings when it came with
/// "180 Ringing". A "183 Session Progress" is early media only (a carrier
/// announcement rides on one). No status at all reads as ringing.
bool farEndRinging(String? reason) {
  final st = sipStatus(reason);
  return st == null || st.$1 == 180;
}

/// Rang, then ended with a timeout-like status: nobody picked up. A PBX whose
/// ring time runs out sends 503 (congestion); a far end that gives up sends
/// 408 or 480. Anything else, or one that never rang, was refused.
bool rangOut(bool rang, int code) => rang && const {408, 480, 503}.contains(code);
