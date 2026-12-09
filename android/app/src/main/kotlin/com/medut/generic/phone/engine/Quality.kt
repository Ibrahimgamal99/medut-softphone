package com.medut.generic.phone.engine

import dev.medut.IceCandidateType

/**
 * Call quality: the grade, the weak-link rule, and the figures a call keeps
 * for its history. lib/sip/quality.dart and ios/Runner/EngineSupport.swift
 * hold the same rules: keep the three the same.
 *
 * Targets are the usual VoIP ones (ITU-T G.114 / Cisco): round trip up to
 * 300 ms (G.114's 150 ms is one way), jitter up to 30 ms, loss up to 1 %.
 * A figure misses only when it is above its target.
 */
object Quality {
    const val RTT_TARGET_MS = 300.0
    const val JITTER_TARGET_MS = 30.0
    const val LOSS_TARGET_PCT = 1.0

    /**
     * Where a call sounds bad, not the healthy-network targets above, which a
     * call can miss while still scoring MOS 4+: MOS under 3.6 (E-model R < 70),
     * or one figure in the poor band on its own. Only after [WEAK_AFTER_BAD_TICKS]
     * bad ticks in a row, so a one-tick spike does not flash the warning.
     */
    const val WEAK_MOS_BELOW = 3.6
    const val WEAK_LOSS_PCT = 3.0
    const val WEAK_JITTER_MS = 50.0
    const val WEAK_RTT_MS = 400.0
    const val WEAK_AFTER_BAD_TICKS = 2

    /**
     * Grade 0–4: MOS and the network weighed together, so the bars, the word
     * and their colour always agree. 4 excellent · 3 good · 2 fair · 1 poor ·
     * 0 checking (nothing measured yet). Missing a target counts once, missing
     * it twice over counts twice; a figure not measured is skipped, never a pass.
     */
    fun level(mos: Double?, rttMs: Double?, jitterMs: Double?, lossPct: Double?): Int {
        // Graded as shown (one decimal): 4.27 reads "4.3", the same as 4.31.
        val shown = mos?.let { Math.round(it * 10) / 10.0 }
        val byMos: Int? = when {
            shown == null || shown <= 0 -> null
            shown >= 4.3 -> 4
            shown >= 3.6 -> 3
            shown >= 3.1 -> 2
            else -> 1
        }
        var measured = 0
        var misses = 0
        fun judge(v: Double?, target: Double) {
            if (v == null) return
            measured++
            if (v > target * 2) misses += 2 else if (v > target) misses += 1
        }
        judge(rttMs, RTT_TARGET_MS)
        judge(jitterMs, JITTER_TARGET_MS)
        judge(lossPct, LOSS_TARGET_PCT)
        val byNetwork: Int? = if (measured == 0) null else when (misses) {
            0 -> 4
            1 -> 2
            else -> 1
        }
        // Excellent needs a MOS: clean counters alone are not evidence of one.
        if (byMos == null) return if (byNetwork == null) 0 else minOf(byNetwork, 3)
        if (byNetwork == null) return byMos
        return minOf(byMos, byNetwork)
    }

    /** A codec as people write it: "opus" is Opus, the rest in capitals (PCMU, G722). */
    fun codecLabel(name: String): String =
        if (name.equals("opus", ignoreCase = true)) "Opus" else name.uppercase(java.util.Locale.ROOT)

    /** A network path end as WebRTC writes it (host, srflx, prflx, relay), as on the desktop. */
    fun iceLabel(type: IceCandidateType): String = when (type) {
        IceCandidateType.HOST -> "host"
        IceCandidateType.SERVER_REFLEXIVE -> "srflx"
        IceCandidateType.PEER_REFLEXIVE -> "prflx"
        IceCandidateType.RELAY -> "relay"
        IceCandidateType.NONE -> "none"
    }

    /** Translation key for the grade's word. */
    fun wordKey(level: Int): String = when (level) {
        4 -> "signalExcellent"
        3 -> "signalGood"
        2 -> "signalFair"
        1 -> "signalPoor"
        else -> "signalChecking"
    }

    fun wordFallback(level: Int): String = when (level) {
        4 -> "Excellent"
        3 -> "Good"
        2 -> "Fair"
        1 -> "Poor"
        else -> "Checking…"
    }
}

/**
 * One stats tick, reduced to what it measured: a figure is null until there
 * is something behind it. The SDK scores a stream from zeros until its first
 * RTCP figures exist, which reads as a flawless MOS 4.4 with 0 ms jitter, so
 * this side's figures count only once audio has arrived and one of them has
 * moved off zero. Round trip needs the other side's receiver report: 0 is
 * "not measured", never "no delay".
 */
data class Tick(
    /** What this phone hears (receive-path listening MOS). */
    val mos: Double?,
    /** What the other side hears (send-path listening MOS). */
    val mosThem: Double?,
    val jitterMs: Double?,
    /** Receive-side loss over the last window. */
    val lossPct: Double?,
    /** [lossPct] less the share of lost frames Opus FEC rebuilt: what is heard. */
    val audibleLossPct: Double?,
    val rttMs: Double?,
    /** Audio from the other side has arrived. */
    val audio: Boolean,
) {
    val level: Int get() = Quality.level(mos, rttMs, jitterMs, audibleLossPct)

    /** In the poor band: one tick toward the weak-link warning. */
    val bad: Boolean
        get() = (mos != null && mos < Quality.WEAK_MOS_BELOW) ||
            (audibleLossPct != null && audibleLossPct > Quality.WEAK_LOSS_PCT) ||
            (jitterMs != null && jitterMs > Quality.WEAK_JITTER_MS) ||
            (rttMs != null && rttMs > Quality.WEAK_RTT_MS)

    companion object {
        fun of(
            packetsReceived: Long, mosRx: Float, mosTx: Float, jitterMs: Float, txJitterMs: Float,
            lossPctRx: Float, lossPctTx: Float, packetsLostRx: Long, rttMs: Float,
            fecRecovered: Long, plcConcealed: Long,
        ): Tick {
            val audio = packetsReceived > 0
            val heard = audio && mosRx > 0 && (jitterMs > 0 || rttMs > 0 || lossPctRx > 0 || packetsLostRx > 0)
            // The other side's receiver report is what moves these.
            val theirReport = mosTx > 0 && (rttMs > 0 || txJitterMs > 0 || lossPctTx > 0)
            val loss = if (heard) lossPctRx.toDouble() else null
            val gaps = fecRecovered + plcConcealed
            return Tick(
                mos = if (heard) mosRx.toDouble() else null,
                mosThem = if (theirReport) mosTx.toDouble() else null,
                jitterMs = if (heard) jitterMs.toDouble() else null,
                lossPct = loss,
                audibleLossPct = loss?.let { if (gaps == 0L) it else it * plcConcealed / gaps },
                rttMs = if (rttMs > 0) rttMs.toDouble() else null,
                audio = audio,
            )
        }
    }
}

/**
 * A call's quality from its ticks: the latest one for the live grade, the
 * weak-link run, and the talk-time averages the history keeps. Only ticks
 * while talking count toward the averages and the weak link.
 */
class CallFigures {
    var last: Tick? = null
        private set

    /** Audio has arrived at some point: the call had a media path. */
    var audio = false
        private set

    private var badRun = 0
    private var mosSum = 0.0
    private var mosN = 0
    private var mosLow = 0.0
    private var jitterSum = 0.0
    private var lossSum = 0.0
    private var rttSum = 0.0
    private var rttN = 0
    private var themSum = 0.0
    private var themN = 0

    fun add(t: Tick, talking: Boolean) {
        last = t
        if (t.audio) audio = true
        if (!talking) return
        badRun = if (t.bad) badRun + 1 else 0
        if (t.mos != null) {
            mosSum += t.mos
            mosLow = if (mosN == 0) t.mos else minOf(mosLow, t.mos)
            mosN++
            jitterSum += t.jitterMs ?: 0.0
            lossSum += t.lossPct ?: 0.0
        }
        t.rttMs?.let { rttSum += it; rttN++ }
        t.mosThem?.let { themSum += it; themN++ }
    }

    /** Bad ticks in a row: the link is weak even with no SDK event saying so. */
    val weak: Boolean get() = badRun >= Quality.WEAK_AFTER_BAD_TICKS

    val mos: Double? get() = if (mosN > 0) mosSum / mosN else null
    val mosMin: Double? get() = if (mosN > 0) mosLow else null
    val mosThem: Double? get() = if (themN > 0) themSum / themN else null
    val jitterMs: Double? get() = if (mosN > 0) jitterSum / mosN else null
    val lossPct: Double? get() = if (mosN > 0) lossSum / mosN else null
    val rttMs: Double? get() = if (rttN > 0) rttSum / rttN else null
}
