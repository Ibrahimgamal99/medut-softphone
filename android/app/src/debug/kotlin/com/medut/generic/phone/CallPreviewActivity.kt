package com.medut.generic.phone

import android.app.Activity
import android.os.Bundle
import com.medut.generic.phone.call.CallActivity
import com.medut.generic.phone.engine.PhoneEngine

/**
 * Debug builds only: the call screen in a chosen state, with no call, for
 * checking its layout (sizes, languages, large text) and taking screenshots.
 *
 *     adb shell am start -n com.medut.generic.phone/.CallPreviewActivity \
 *         --es scene waiting [--ez dark true] [--ez rtl true]
 *
 * Scenes: incoming, calling, ringing, active, held, waiting, second,
 * transfer, poor, reconnecting, recording; "idle" closes the preview. Taps
 * do nothing (there is no call); a real call ends the preview.
 */
class CallPreviewActivity : Activity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val scene = intent?.getStringExtra("scene") ?: "active"
        val dark = intent?.getBooleanExtra("dark", false) == true
        val rtl = intent?.getBooleanExtra("rtl", false) == true
        CallState.preview(scene(scene, dark, rtl))
        if (scene != "idle") CallActivity.open(this)
        finish()
    }

    private fun scene(scene: String, dark: Boolean, rtl: Boolean): Map<String, Any?> {
        fun l(key: String, fallback: String) = PhoneEngine.config.label(key, fallback)
        val now = System.currentTimeMillis()
        val base = mutableMapOf<String, Any?>(
            "dark" to dark, "rtl" to rtl,
            "phase" to "active", "callId" to "preview-$scene",
            "name" to "Sara Ahmed", "number" to "+201001234567",
            "account" to "Office PBX · 201", "accountId" to "preview",
            "status" to "", "link" to "ok", "canRecord" to true,
            "startedAt" to now - 83_000, "outgoing" to true, "muted" to false, "held" to false,
            "route" to "earpiece", "bluetooth" to false, "routes" to emptyList<Any>(),
            "ringtone" to "system", "vibrate" to false, "recording" to false,
            "mos" to "4.3", "mosYou" to "4.3", "mosThem" to "4.2", "encrypted" to true,
            "qualityLevel" to 3, "qualityWord" to l("qualityGood", "Good"), "quality" to "good",
            "details" to listOf(listOf(l("codec", "Codec"), "Opus 48 kHz"), listOf(l("jitter", "Jitter"), "4 ms")),
            "answered" to true,
        )
        when (scene) {
            "idle" -> return mapOf("phase" to "idle")
            "incoming" -> base += mapOf("phase" to "incoming", "outgoing" to false, "startedAt" to 0L, "answered" to false,
                "qualityWord" to "", "status" to "")
            "calling" -> base += mapOf("phase" to "outgoing", "startedAt" to 0L, "answered" to false, "qualityWord" to "",
                "status" to l("calling", "Calling…"))
            "ringing" -> base += mapOf("phase" to "outgoing", "startedAt" to 0L, "answered" to false, "qualityWord" to "",
                "status" to l("ringing", "Ringing"))
            "held" -> base += mapOf("phase" to "held", "held" to true, "status" to l("onHold", "On hold"))
            "waiting" -> base += mapOf("waiting" to mapOf(
                "name" to "Omar Khaled", "number" to "+201112223334", "title" to "Omar Khaled",
                "text" to l("callWaiting", "Call waiting"), "decline" to l("decline", "Decline"),
                "endAnswer" to l("endAndAnswer", "End & answer"), "holdAnswer" to l("holdAndAnswer", "Hold & answer")))
            "second" -> base += mapOf("second" to mapOf(
                "name" to "Omar Khaled", "text" to "Omar Khaled · ${l("onHold", "On hold")}",
                "label" to l("swap", "Swap"), "action" to "swap", "startedAt" to now - 245_000))
            "transfer" -> base += mapOf("transfer" to mapOf(
                "phase" to "talking", "status" to l("xferConnectedTo", "Connected to {name}").replace("{name}", "Omar Khaled"),
                "hint" to l("xferHintTalking", "Join & drop connects them and you leave the call."),
                "join" to l("xferJoin", "Join & drop"), "back" to l("xferBack", "Back to caller")),
                "second" to mapOf("name" to "Sara Ahmed", "text" to "Sara Ahmed · ${l("onHold", "On hold")}",
                    "label" to l("complete", "Complete"), "action" to "completeTransfer", "startedAt" to now - 60_000))
            "poor" -> base += mapOf("link" to "weak", "qualityLevel" to 1, "qualityWord" to l("qualityPoor", "Poor"),
                "mos" to "2.9", "status" to l("poorConnection", "Poor connection"))
            "reconnecting" -> base += mapOf("link" to "reconnecting", "qualityLevel" to 1,
                "status" to l("reconnectingStay", "Reconnecting… don't hang up"))
            "recording" -> base += mapOf("recording" to true, "status" to l("recordingNow", "This call is being recorded"))
        }
        return base
    }
}
