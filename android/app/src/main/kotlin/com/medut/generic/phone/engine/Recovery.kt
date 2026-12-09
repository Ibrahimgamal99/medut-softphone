package com.medut.generic.phone.engine

/**
 * The rules of connection recovery, free of clocks and Android so the JVM
 * tests can pin them. Each takes "now" as an argument for the same reason.
 * The same rules are in EngineSupport.swift (iOS) and lib/sip/recovery.dart
 * (desktop).
 */
object Recovery {
    /**
     * How long an account may stay unregistered before the engine stops
     * trusting the stack's own retries: it resets the connections (or, with
     * a call up, asks for a retry). A ladder, so a network that is really
     * down is not answered with a reset every 20 s; it stretches to 5 minutes
     * and stays there. Registering resets it.
     */
    val LADDER_S = intArrayOf(20, 45, 120, 300)

    /** Least time between two connection resets: each costs every account a REGISTER. */
    const val FLUSH_GAP_MS = 15_000L

    /** A call push and no INVITE this long after: the registration the server holds is stale. */
    const val PUSH_INVITE_DEADLINE_MS = 6_000L

    /** A call with no audio this long is gone: it is hung up, with a call back offered. */
    const val LOST_GRACE_MS = 60_000L

    fun rungDelayMs(rung: Int): Long = LADDER_S[rung.coerceIn(0, LADDER_S.size - 1)] * 1000L

    fun flushAllowed(lastMs: Long?, nowMs: Long): Boolean = lastMs == null || nowMs - lastMs >= FLUSH_GAP_MS

    /** A refusal that no retry fixes (wrong password, unknown user): the ladder leaves it alone. */
    fun escalates(sipCode: Int): Boolean = sipCode !in setOf(401, 403, 404, 407)

    enum class PushDeadline { EXTEND, FLUSH }

    /**
     * No INVITE [PUSH_INVITE_DEADLINE_MS] after a call push. An account that
     * registered only just now gets one more period (the server has only just
     * been able to route); otherwise the connections are reset.
     */
    fun pushDeadline(registeredAgoMs: Long?, extended: Boolean): PushDeadline =
        if (!extended && registeredAgoMs != null && registeredAgoMs < PUSH_INVITE_DEADLINE_MS) PushDeadline.EXTEND
        else PushDeadline.FLUSH

    /** The call has had no audio since [lostSinceMs] for the whole grace: it is gone. */
    fun lostTooLong(lostSinceMs: Long?, nowMs: Long): Boolean =
        lostSinceMs != null && nowMs - lostSinceMs >= LOST_GRACE_MS
}
