package com.medut.generic.phone

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.medut.generic.phone.call.CallNotifications
import com.medut.generic.phone.call.Ringer
import com.medut.generic.phone.engine.PhoneEngine
import com.medut.generic.phone.service.MedutService

/**
 * One call snapshot, as [PhoneEngine] builds it on every change. Every
 * snapshot is complete, so the latest one is always enough to render.
 */
class CallSnapshot(val raw: Map<String, Any?>) {
    val phase: String get() = raw["phase"] as? String ?: "idle"
    val callId: String get() = raw["callId"] as? String ?: ""
    val name: String get() = raw["name"] as? String ?: ""
    val number: String get() = raw["number"] as? String ?: ""
    val account: String get() = raw["account"] as? String ?: ""
    val accountId: String get() = raw["accountId"] as? String ?: ""
    val status: String get() = raw["status"] as? String ?: ""
    val startedAt: Long get() = (raw["startedAt"] as? Number)?.toLong() ?: 0L
    val muted: Boolean get() = raw["muted"] == true
    val speakerMuted: Boolean get() = raw["speakerMuted"] == true
    val held: Boolean get() = raw["held"] == true
    val route: String get() = raw["route"] as? String ?: "earpiece"
    val bluetooth: Boolean get() = raw["bluetooth"] == true
    val recording: Boolean get() = raw["recording"] == true
    val canRecord: Boolean get() = raw["canRecord"] != false
    /** The ringing screen and ringtone are wanted (Telecom asked for them). */
    val ring: Boolean get() = raw["ring"] == true
    /** File path of the chosen ringtone, or "system". */
    val ringtone: String get() = raw["ringtone"] as? String ?: "system"
    val vibrate: Boolean get() = raw["vibrate"] != false

    @Suppress("UNCHECKED_CAST")
    val routes: List<Map<String, Any?>> get() = (raw["routes"] as? List<Map<String, Any?>>) ?: emptyList()
    val mos: String get() = raw["mos"] as? String ?: ""
    val quality: String get() = raw["quality"] as? String ?: ""
    val qualityLevel: Int get() = (raw["qualityLevel"] as? Number)?.toInt() ?: 0
    val qualityWord: String get() = raw["qualityWord"] as? String ?: ""
    /** MOS of what you hear, and of what the other side hears ("" until measured). */
    val mosThem: String get() = raw["mosThem"] as? String ?: ""
    val encrypted: Boolean get() = raw["encrypted"] == true
    /** ok | reconnecting | weak */
    val link: String get() = raw["link"] as? String ?: "ok"
    val dark: Boolean get() = raw["dark"] == true
    val rtl: Boolean get() = raw["rtl"] == true

    @Suppress("UNCHECKED_CAST")
    val details: List<List<String>>
        get() = (raw["details"] as? List<Any?>)?.mapNotNull { row ->
            (row as? List<Any?>)?.map { it?.toString() ?: "" }
        } ?: emptyList()

    @Suppress("UNCHECKED_CAST")
    val second: Map<String, Any?>? get() = raw["second"] as? Map<String, Any?>

    /** A call waiting: title, text and the labels of its three choices. */
    @Suppress("UNCHECKED_CAST")
    val waiting: Map<String, Any?>? get() = raw["waiting"] as? Map<String, Any?>

    /** The far end answered: Hold and Transfer are offered. */
    val answered: Boolean get() = raw["answered"] != false

    /** A warm transfer under way: phase (calling | talking), status, hint, join, back. */
    @Suppress("UNCHECKED_CAST")
    val transfer: Map<String, Any?>? get() = raw["transfer"] as? Map<String, Any?>

    /** Translated label from Flutter's string table, so native and Flutter share one. */
    fun label(key: String, fallback: String): String = PhoneEngine.config.label(key, fallback)

    val title: String get() = name.ifBlank { number }
    val isLive: Boolean get() = phase != "idle" && phase != "ended"
}

object CallState {
    private const val TAG = "MedutCallState"
    private val main = Handler(Looper.getMainLooper())
    private lateinit var appContext: Context

    @Volatile
    var latest: CallSnapshot = CallSnapshot(emptyMap())
        private set

    private val listeners = mutableSetOf<(CallSnapshot) -> Unit>()

    fun init(context: Context) {
        appContext = context.applicationContext
    }

    fun addListener(l: (CallSnapshot) -> Unit) {
        listeners.add(l)
        l(latest)
    }

    fun removeListener(l: (CallSnapshot) -> Unit) {
        listeners.remove(l)
    }

    /** A debug build's preview is on screen (CallPreviewActivity): the engine's idle snapshots wait. */
    @Volatile
    var previewing = false
        private set

    /**
     * Debug builds: shows [raw] on the call screen as if the engine had sent
     * it, with no ringtone, notification or service. An idle one ends it.
     */
    fun preview(raw: Map<String, Any?>) {
        val next = CallSnapshot(raw)
        previewing = next.isLive
        latest = next
        listeners.toList().forEach { it(next) }
    }

    /** Called on the main thread with each snapshot from the engine. */
    fun update(raw: Map<String, Any?>) {
        if (previewing) {
            // A real call ends the preview; anything else leaves it up.
            if (!CallSnapshot(raw).isLive) return
            previewing = false
        }
        val prev = latest
        val next = CallSnapshot(raw)
        latest = next
        val newCall = next.callId != prev.callId
        if (newCall || next.phase != prev.phase || next.ring != prev.ring) {
            Log.d(TAG, "phase ${prev.phase} -> ${next.phase} (${next.callId}) ring=${next.ring}")
            onTransition(prev, next, newCall)
        }
        if (next.phase == "incoming" && next.ring) CallNotifications.showIncoming(appContext, next)
        // Stats arrive every few seconds; only touch the service notification
        // when something it shows has changed.
        val serviceKey = "${next.callId}|${next.phase}|${next.title}|${next.startedAt}|${next.status}|${next.muted}|${next.route}"
        if (serviceKey != lastServiceKey) {
            lastServiceKey = serviceKey
            MedutService.sync(appContext)
        }
        listeners.toList().forEach { it(next) }
    }

    private var lastServiceKey = ""

    private fun onTransition(prev: CallSnapshot, next: CallSnapshot, newCall: Boolean) {
        if (next.phase == "incoming") {
            if (next.ring && (newCall || !prev.ring)) Ringer.start(appContext, next.ringtone, next.vibrate)
            return
        }
        Ringer.stop()
        CallNotifications.cancelIncoming(appContext)
    }
}
