/// The rules of connection recovery, as engine/Recovery.kt on Android and
/// Recovery in EngineSupport.swift: the reconnect ladder, the gap between
/// connection resets, the grace for a call with no audio. Free of clocks, so
/// tests can pin them.
library;

/// How long an account may stay unregistered before the engine stops trusting
/// the stack's own retries and resets the connections (or, with a call up,
/// asks for a retry). A ladder, so a network that is really down is not
/// answered with a reset every 20 s; it stretches to 5 minutes and stays.
const reconnectLadder = [Duration(seconds: 20), Duration(seconds: 45), Duration(seconds: 120), Duration(seconds: 300)];

/// Least time between two connection resets: each costs every account a REGISTER.
const flushGap = Duration(seconds: 15);

/// A call with no audio this long is gone: it is hung up, with a call back offered.
const lostGrace = Duration(seconds: 60);

Duration rungDelay(int rung) => reconnectLadder[rung.clamp(0, reconnectLadder.length - 1)];

bool flushAllowed(DateTime? last, DateTime now) => last == null || now.difference(last) >= flushGap;

/// A refusal no retry fixes (wrong password, unknown user): the ladder leaves it alone.
bool escalates(int sipCode) => !const {401, 403, 404, 407}.contains(sipCode);

/// The call has had no audio since [lostSince] for the whole grace: it is gone.
bool lostTooLong(DateTime? lostSince, DateTime now) => lostSince != null && now.difference(lostSince) >= lostGrace;
