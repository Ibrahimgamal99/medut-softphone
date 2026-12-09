package com.medut.generic.phone

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import com.medut.generic.phone.engine.Numbers
import com.medut.generic.phone.engine.PhoneEngine

/**
 * Click-to-call: a phone number handed over by another app.
 *
 * Android lists Medut in its "Open with" chooser for `tel:` links (VIEW, DIAL
 * and CALL) and adds "Call with Medut" to the text-selection menu
 * (PROCESS_TEXT). With "One-tap calls from links" on, the engine places the
 * call and the call screen opens over the app the number came from. Otherwise
 * (or with no account, a call already up, no number in the selection) the
 * number is filled in the keypad and the user presses Call.
 *
 * A trampoline with no UI: it opens MainActivity in Medut's own task, not in
 * the caller's (most apps start a link without NEW_TASK), and finishes.
 */
class DialLinkActivity : Activity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val (raw, fromText) = read(intent)
        // Call back on a dropped call's notification: always a call. Only
        // Medut can open that alias (it is not exported); an extra or an
        // action any app could send would let it place calls through Medut.
        val callBack = intent?.component?.className == CALL_BACK
        if (callBack) com.medut.generic.phone.call.CallNotifications.cancelLost(this)
        val called = runCatching { PhoneEngine.callFromLink(raw, fromText, oneTap = callBack) }.getOrDefault(false)
        if (!called) {
            runCatching { MainActivity.open(this, "dial:${Numbers.linkTarget(raw, fromText)}") }
        }
        finish()
    }

    /** The number as it came: a `tel:` link's body (percent-decoded), or a selection. */
    private fun read(i: Intent?): Pair<String, Boolean> {
        if (i?.action == Intent.ACTION_PROCESS_TEXT) {
            return i.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString().orEmpty().take(MAX_TEXT) to true
        }
        val uri = i?.data
        val number = if (uri?.scheme.equals("tel", ignoreCase = true)) uri?.schemeSpecificPart.orEmpty() else ""
        return number.take(MAX_TEXT) to false
    }

    companion object {
        /** A selection can be a whole page; the number is near the start or not worth finding. */
        private const val MAX_TEXT = 500
        /** The alias the dropped-call notification opens (AndroidManifest.xml). */
        const val CALL_BACK = "com.medut.generic.phone.CallBackActivity"
    }
}
