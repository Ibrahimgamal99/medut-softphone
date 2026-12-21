package com.medut.generic.phone.call

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.LayerDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.GridLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.SeekBar
import android.widget.TextView
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import com.medut.generic.phone.CallSnapshot
import com.medut.generic.phone.CallState
import com.medut.generic.phone.MainActivity
import com.medut.generic.phone.R
import com.medut.generic.phone.engine.Numbers
import com.medut.generic.phone.engine.PhoneEngine

/**
 * The call screen's colours. The dark theme keeps a black ground, the way most
 * phones show a call; the light theme uses the app's light page. Built once in
 * [CallActivity.onCreate]; a theme change under a live call recreates it.
 */
internal class Ink(val dark: Boolean) {
    val ground = if (dark) 0xFF000000.toInt() else 0xFFF6F7F8.toInt()
    val text = if (dark) 0xFFECEFF2.toInt() else 0xFF111418.toInt()
    val text2 = if (dark) 0xADFFFFFF.toInt() else 0xFF454D56.toInt() // 68 % white, or the light secondary
    val fill = tint(if (dark) 0x1F else 0x14) // round buttons
    val dock = tint(if (dark) 0x12 else 0x0A) // the dock
    val pill = tint(if (dark) 0x1A else 0x0F)
    val sheet = if (dark) 0xFF131619.toInt() else 0xFFFFFFFF.toInt()
    val line = tint(0x14)
    val good = if (dark) 0xFF22C55E.toInt() else 0xFF16A34A.toInt()
    val onGood = if (dark) 0xFF052E16.toInt() else 0xFFFFFFFF.toInt()
    val fair = if (dark) 0xFFF59E0B.toInt() else 0xFFD97706.toInt()
    val poor = if (dark) 0xFFEF4444.toInt() else 0xFFDC2626.toInt()
    val rec = if (dark) 0xFFF87171.toInt() else 0xFFDC2626.toInt()
    val end = if (dark) 0xFFEF4444.toInt() else 0xFFDC2626.toInt()
    val purple = if (dark) 0xFFA855F7.toInt() else 0xFF9333EA.toInt() // on hold
    val teal = if (dark) 0xFF14B8A6.toInt() else 0xFF0F766E.toInt() // transfer

    /** (background, initials) per person: the app's avatar colours, picked the same way. */
    val avatars = if (dark) listOf(
        0xFF084E65.toInt() to 0xFF9BDCF2.toInt(),
        0xFF2E1A4A.toInt() to 0xFFC4A2FA.toInt(),
        0xFF38261A.toInt() to 0xFFF4B27A.toInt(),
        0xFF162A3D.toInt() to 0xFF8EC0F2.toInt(),
    ) else listOf(
        0xFFD6ECF4.toInt() to 0xFF0B6886.toInt(),
        0xFFEFE4FB.toInt() to 0xFF7E22CE.toInt(),
        0xFFFBE8D7.toInt() to 0xFF9A4A12.toInt(),
        0xFFDBEAFE.toInt() to 0xFF1D4ED8.toInt(),
    )

    /** White on the dark ink, black on the light page, at [alpha] (0–255). */
    fun tint(alpha: Int): Int = (alpha shl 24) or (if (dark) 0xFFFFFF else 0x000000)

    /** An avatar's colours for [title]: the same person, the same colours. */
    fun avatarFor(title: String): Pair<Int, Int> {
        var h = 0L
        for (c in title) h = (h * 31 + c.code) and 0x7fffffffL
        return avatars[(h % avatars.size).toInt()]
    }
}

/** A call's clock since [since] (epoch ms): `04:07`, or `1:02:09` past an hour. */
internal fun callClock(since: Long): String {
    val sec = ((System.currentTimeMillis() - since) / 1000).coerceAtLeast(0)
    return if (sec >= 3600) String.format(java.util.Locale.US, "%d:%02d:%02d", sec / 3600, sec / 60 % 60, sec % 60)
    else String.format(java.util.Locale.US, "%02d:%02d", sec / 60, sec % 60)
}

/** Two letters for an avatar: first and second name, or a number's last two digits. */
internal fun initialsOf(s: String): String {
    // Brackets and marks around a word are skipped: "(Sales) Omar" is SO.
    val parts = s.trim().split(Regex("\\s+"))
        .map { p -> p.trimStart { !it.isLetterOrDigit() && it != '+' }.trimEnd { !it.isLetterOrDigit() } }
        .filter { it.isNotEmpty() }
    if (parts.isEmpty()) return "?"
    val first = parts[0]
    if (first.firstOrNull()?.isLetter() != true) return first.takeLast(2)
    return (parts[0].take(1) + (parts.getOrNull(1)?.take(1) ?: "")).uppercase()
}

/**
 * Native ringing + in-call screen (Pocket). Plain Views, built in code, so it
 * paints in one frame on a cold answer and over the lock screen. Black ink in
 * the dark theme, the app's light page in the light one: the caller, the
 * quality pill (tap it for every figure), four controls in a dock, then
 * Transfer · End · More. It holds no call state of its own: it renders
 * [CallState.latest] and sends every tap to [PhoneEngine]. Transfer and Add
 * call pick their number here too, so a call never needs the Flutter app.
 */
class CallActivity : Activity() {

    private val ui = Handler(Looper.getMainLooper())
    private var snap = CallSnapshot(emptyMap())
    private var ink = Ink(dark = true)
    /** The open sheet: "quality", "more", "transfer" or null. */
    private var sheet: String? = null
    private var keypadOpen = false
    /** The keypad sends DTMF, or dials a second call ("Add call"). */
    private var addCallMode = false
    private var dtmfTyped = ""
    private var secondAction = "swap"

    private lateinit var root: FrameLayout

    // Incoming
    private lateinit var incoming: LinearLayout
    private lateinit var inAccount: TextView
    private lateinit var inAvatar: TextView
    private lateinit var inName: TextView
    private lateinit var inNumber: TextView
    private lateinit var inBusy: TextView
    private lateinit var inMessage: TextView
    private lateinit var inDecline: TextView
    private lateinit var inAnswer: TextView

    // In call
    private lateinit var call: LinearLayout
    private lateinit var account: TextView
    private lateinit var secondPill: LinearLayout
    private lateinit var secondText: TextView
    private lateinit var secondSwap: TextView
    /** The held call's text and answer time: its timer runs in the pill. */
    private var secondBase = ""
    private var secondStartedAt = 0L

    // Call waiting: who is calling, then Decline / End & answer / Hold & answer.
    private lateinit var waitingCard: LinearLayout
    private lateinit var waitingTitle: TextView
    private lateinit var waitingText: TextView
    private lateinit var waitingDecline: TextView
    private lateinit var waitingEnd: TextView
    private lateinit var waitingHold: TextView
    /** The waiting call last shown, to clear the screen for it once. */
    private var waitingShown = ""
    private lateinit var transferCell: View
    private lateinit var transferMute: TextView
    private var backCallback: Any? = null

    // A warm transfer under way: who is being consulted, Back to caller / Join & drop.
    private lateinit var xferBar: LinearLayout
    private lateinit var xferStatus: TextView
    private lateinit var xferHint: TextView
    private lateinit var xferBack: TextView
    private lateinit var xferJoin: TextView
    private lateinit var avatar: TextView
    private lateinit var name: TextView
    private lateinit var timer: TextView
    private lateinit var status: TextView
    private lateinit var qualityPill: LinearLayout
    private lateinit var qualityBars: QualityBars
    private lateinit var qualityWord: TextView
    private lateinit var mosText: TextView
    private lateinit var encrypted: TextView
    private lateinit var rec: TextView
    private val dock = mutableMapOf<String, Pair<ImageView, TextView>>()

    // Microphone and speaker (MicroSIP's two sliders): mute, volume, live level.
    private class AudioRow(val mute: ImageView, val title: TextView, val value: TextView, val seek: SeekBar, val level: View, val box: View) {
        var dragging = false
    }
    private lateinit var micRow: AudioRow
    private lateinit var spkRow: AudioRow
    private lateinit var audioCard: LinearLayout

    /** Reads the levels a few times a second while the call has audio. */
    private val meters = object : Runnable {
        override fun run() {
            renderLevels()
            ui.postDelayed(this, 150)
        }
    }
    private lateinit var transfer: TextView
    private lateinit var more: TextView

    // Sheets
    private lateinit var dim: View
    private lateinit var qualitySheet: LinearLayout
    private lateinit var sheetTitle: TextView
    private lateinit var sheetPill: LinearLayout
    private lateinit var sheetBars: QualityBars
    private lateinit var sheetWord: TextView
    private lateinit var sheetMos: TextView
    private lateinit var mosYouLabel: TextView
    private lateinit var mosYou: TextView
    private lateinit var mosThemLabel: TextView
    private lateinit var mosThem: TextView
    private lateinit var sheetRows: LinearLayout
    private lateinit var moreSheet: LinearLayout
    private lateinit var moreAdd: TextView
    private lateinit var moreKeypad: TextView
    private lateinit var moreMessage: TextView

    // Keypad
    private lateinit var keypad: LinearLayout
    private lateinit var keypadTitle: TextView
    private lateinit var keypadDigits: TextView
    private lateinit var keypadHide: TextView
    private lateinit var keypadBack: ImageView
    private lateinit var keypadEnd: ImageView
    private lateinit var keypadCall: ImageView

    // Transfer: who to send the caller to, then blind or warm.
    private lateinit var transferSheet: LinearLayout
    private lateinit var transferTitle: TextView
    private lateinit var transferInput: EditText
    private lateinit var transferList: LinearLayout
    private lateinit var blindOption: LinearLayout
    private lateinit var warmOption: LinearLayout

    private val listener: (CallSnapshot) -> Unit = { s -> ui.post { render(s) } }

    private val ticker = object : Runnable {
        override fun run() {
            updateTimer()
            ui.postDelayed(this, 1000)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        showOverLockScreen(true)
        window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        ink = Ink(CallState.latest.dark)
        buildViews()
        setContentView(root)
        isShowing = true
        CallState.addListener(listener)
        handleAnswerExtra(intent)
        // Android 13+: Back as an OnBackInvokedCallback (onBackPressed is never
        // called on Android 16 for an app that targets it).
        if (Build.VERSION.SDK_INT >= 33) {
            val cb = OnBackInvokedCallback { handleBack() }
            onBackInvokedDispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT, cb)
            backCallback = cb
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleAnswerExtra(intent)
    }

    override fun onResume() {
        super.onResume()
        isForeground = true
        PhoneEngine.onCallScreenShown()
        ui.post(ticker)
        ui.post(meters)
    }

    override fun onPause() {
        ui.removeCallbacks(ticker)
        ui.removeCallbacks(meters)
        isForeground = false
        PhoneEngine.onCallScreenShown()
        super.onPause()
    }

    override fun onDestroy() {
        CallState.removeListener(listener)
        isShowing = false
        if (Build.VERSION.SDK_INT >= 33) {
            (backCallback as? OnBackInvokedCallback)?.let(onBackInvokedDispatcher::unregisterOnBackInvokedCallback)
        }
        super.onDestroy()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() = handleBack()

    private fun handleBack() {
        // Back closes a sheet or the keypad first, then leaves the call running
        // and shows the app, like the system dialer.
        when {
            sheet != null -> openSheet(null)
            keypadOpen -> closeKeypad()
            else -> MainActivity.open(this)
        }
    }

    private fun handleAnswerExtra(intent: Intent?) {
        // Hold & answer on the call-waiting card.
        if (intent?.getBooleanExtra(EXTRA_ACCEPT_WAITING, false) == true) {
            intent.removeExtra(EXTRA_ACCEPT_WAITING)
            answerWithMic { PhoneEngine.action("acceptWaiting", mapOf("endCurrent" to false)) }
        }
        if (intent?.getBooleanExtra(EXTRA_ANSWER, false) == true) {
            intent.removeExtra(EXTRA_ANSWER)
            Ringer.stop()
            CallNotifications.cancelIncoming(this)
            answerWithMic { PhoneEngine.action("answer") }
        }
    }

    /** What waits for the microphone prompt; it runs whatever the answer. */
    private var afterMic: (() -> Unit)? = null

    /**
     * Answer with the microphone allowed: if it was taken away since sign-in,
     * ask first. A refusal still answers (the call is up, only silent).
     */
    private fun answerWithMic(answer: () -> Unit) {
        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            answer()
            return
        }
        afterMic = answer
        requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO), REQ_MIC)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQ_MIC) return
        val next = afterMic
        afterMic = null
        next?.invoke()
    }

    @Suppress("DEPRECATION")
    private fun showOverLockScreen(on: Boolean) {
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(on)
            setTurnScreenOn(on)
        } else {
            val f = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            if (on) window.addFlags(f) else window.clearFlags(f)
        }
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    // ── Rendering ────────────────────────────────────────────────────────────

    private fun render(s: CallSnapshot) {
        snap = s
        if (!s.isLive) {
            showOverLockScreen(false)
            finish()
            return
        }
        if (s.dark != ink.dark) {
            // The theme changed under a live call: come back in the other ink.
            recreate()
            return
        }
        root.layoutDirection = if (s.rtl) View.LAYOUT_DIRECTION_RTL else View.LAYOUT_DIRECTION_LTR

        val isIncoming = s.phase == "incoming"
        if (isIncoming) {
            sheet = null
            keypadOpen = false
        }
        incoming.visibility = vis(isIncoming)
        call.visibility = vis(!isIncoming && !keypadOpen)
        keypad.visibility = vis(!isIncoming && keypadOpen)

        val unlocked = !(getSystemService(android.content.Context.KEYGUARD_SERVICE) as android.app.KeyguardManager).isKeyguardLocked
        val crm = if (unlocked) s.raw["crm"] as? String ?: "" else ""
        val (avBg, avFg) = ink.avatarFor(s.title)
        if (isIncoming) {
            // An arrow, not words; screen readers still hear them.
            inAccount.text = if (s.account.isNotBlank()) "${CallNotifications.INCOMING}  ${s.account}"
            else CallNotifications.INCOMING
            inAccount.contentDescription = if (s.account.isNotBlank()) s.label("incomingOn", "Incoming on") + " " + s.account
            else s.label("incomingCall", "Incoming call")
            inAvatar.text = initialsOf(s.title)
            inAvatar.background = rings(avBg)
            inAvatar.setTextColor(avFg)
            inName.text = Numbers.ltrNumbers(crm.ifEmpty { s.title })
            inNumber.text = if (crm.isNotEmpty() || s.name.isNotBlank()) Numbers.ltrNumbers(s.number) else ""
            inBusy.text = s.label("busy", "Busy")
            inMessage.text = s.label("message", "Message")
            inDecline.text = s.label("decline", "Decline")
            inAnswer.text = s.label("answer", "Answer")
            renderSheets(s)
            return
        }

        account.text = s.account
        avatar.text = initialsOf(s.title)
        avatar.background = rings(avBg)
        avatar.setTextColor(avFg)
        name.text = Numbers.ltrNumbers(s.title)
        updateTimer()
        // Calling / ringing / on hold, or a connection in trouble; otherwise the
        // number under a name until the call is answered.
        val line = when {
            s.phase == "outgoing" || s.phase == "held" || s.link != "ok" -> s.status
            crm.isNotEmpty() -> "CRM · $crm"
            s.startedAt <= 0 && s.name.isNotBlank() -> s.number
            else -> ""
        }
        status.text = Numbers.ltrNumbers(line)
        status.setTextColor(when {
            s.phase == "held" -> ink.purple
            s.link != "ok" -> ink.fair
            else -> ink.text2
        })
        status.visibility = vis(line.isNotBlank())

        // Quality pill: 3 bars, the grade word and the MOS, in the grade's colour.
        if (s.qualityWord.isNotBlank()) {
            val fg = gradeColor(s.qualityLevel)
            qualityPill.visibility = View.VISIBLE
            qualityPill.background = pill(withAlpha(fg, 0x26), 18f)
            qualityBars.setQuality(s.qualityLevel, fg, ink.tint(0x40))
            qualityWord.text = s.qualityWord
            qualityWord.setTextColor(fg)
            mosText.text = s.mos
            mosText.visibility = vis(s.mos.isNotBlank())
        } else {
            qualityPill.visibility = View.GONE
        }
        encrypted.text = s.label("encrypted", "Encrypted")
        encrypted.visibility = vis(s.encrypted)
        rec.text = "● " + s.label("recShort", "Rec")
        rec.visibility = vis(s.recording)

        val second = s.second
        if (second != null) {
            secondPill.visibility = View.VISIBLE
            val sName = second["name"] as? String ?: ""
            secondBase = Numbers.ltrNumbers(second["text"] as? String ?: (sName + " · " + s.label("onHold", "On hold")))
            secondStartedAt = (second["startedAt"] as? Number)?.toLong() ?: 0L
            secondText.text = if (secondStartedAt > 0) "$secondBase · ${callClock(secondStartedAt)}" else secondBase
            secondSwap.text = second["label"] as? String ?: s.label("swap", "Swap")
            secondAction = second["action"] as? String ?: "swap"
        } else {
            secondPill.visibility = View.GONE
            secondStartedAt = 0L
        }

        val waiting = s.waiting
        if (waiting != null) {
            val title = waiting["title"] as? String ?: ""
            waitingTitle.text = Numbers.ltrNumbers(title)
            waitingText.text = "${CallNotifications.INCOMING} " + (waiting["text"] as? String ?: s.label("callWaiting", "Call waiting"))
            waitingDecline.text = waiting["decline"] as? String ?: s.label("decline", "Decline")
            waitingEnd.text = waiting["endAnswer"] as? String ?: s.label("endAndAnswer", "End & answer")
            waitingHold.text = waiting["holdAnswer"] as? String ?: s.label("holdAndAnswer", "Hold & answer")
            // A ringing call is never left unseen under a sheet or the keypad.
            val key = "${s.callId}|$title"
            if (key != waitingShown) {
                waitingShown = key
                if (sheet != null || keypadOpen) {
                    hideKeyboard()
                    sheet = null
                    keypadOpen = false
                    call.visibility = View.VISIBLE
                    keypad.visibility = View.GONE
                }
            }
        } else {
            waitingShown = ""
        }
        waitingCard.visibility = vis(waiting != null)
        // The avatar steps aside for the card, so the controls stay on screen.
        avatarForWaiting = waiting != null
        applyAvatar()

        val xfer = s.transfer
        if (xfer != null) {
            // The bar replaces the "on hold · Complete" pill while it is up.
            secondPill.visibility = View.GONE
            xferBar.visibility = View.VISIBLE
            xferStatus.text = xfer["status"] as? String ?: ""
            xferHint.text = xfer["hint"] as? String ?: ""
            xferBack.text = xfer["back"] as? String ?: "Back to caller"
            xferJoin.text = xfer["join"] as? String ?: "Join & drop"
            val talking = xfer["phase"] == "talking"
            xferJoin.isEnabled = talking
            xferJoin.alpha = if (talking) 1f else 0.45f
        } else {
            xferBar.visibility = View.GONE
        }

        setDock("keypad", R.drawable.ic_dialpad, s.label("keypad", "Keypad"), false)
        renderAudio(s)
        val routeIcon = if (s.route == "bluetooth") R.drawable.ic_bluetooth else R.drawable.ic_speaker
        val routeLabel = when (s.route) {
            "bluetooth" -> s.label("bluetooth", "Bluetooth")
            "wired" -> s.label("headset", "Headset")
            else -> s.label("speaker", "Speaker")
        }
        setDock("speaker", routeIcon, routeLabel, s.route == "speaker" || s.route == "bluetooth")
        // Record sits in the dock (red while recording); with recording turned
        // off its place goes.
        dock["third"]?.let { (img, _) -> (img.parent as View).visibility = vis(s.canRecord) }
        if (s.canRecord) {
            setDock("third", R.drawable.ic_record,
                if (s.recording) s.label("stopRecord", "Stop rec") else s.label("record", "Record"),
                s.recording, onFill = ink.end, onTint = Color.WHITE)
        }
        setDock("hold", R.drawable.ic_pause, if (s.held) s.label("resume", "Resume") else s.label("hold", "Hold"), s.held)
        // Hold and Transfer wait, greyed, for the far end to answer.
        dock["hold"]?.let { (img, label) ->
            img.isEnabled = s.answered
            img.alpha = if (s.answered) 1f else 0.4f
            label.alpha = img.alpha
        }
        transferCell.isEnabled = s.answered
        transferCell.alpha = if (s.answered) 1f else 0.4f
        (transferCell as ViewGroup).getChildAt(0).isEnabled = s.answered
        transfer.text = s.label("transfer", "Transfer")
        more.text = s.label("more", "More")
        keypadHide.text = s.label("hide", "Hide")
        renderKeypad(s)
        renderSheets(s)
        // Screen-off at the ear is the engine's (PhoneEngine.setProximity), so
        // it also works while the Flutter app is in front during a call.
    }

    private fun renderSheets(s: CallSnapshot) {
        if (sheet == "quality" && (s.details.isEmpty() || s.phase == "incoming")) sheet = null
        dim.visibility = vis(sheet != null)
        qualitySheet.visibility = vis(sheet == "quality")
        moreSheet.visibility = vis(sheet == "more")
        transferSheet.visibility = vis(sheet == "transfer")
        if (sheet == "transfer") renderTransfer(s)
        if (sheet == "quality") {
            val fg = gradeColor(s.qualityLevel)
            sheetTitle.text = s.label("callQuality", "Call quality")
            sheetPill.background = pill(withAlpha(fg, 0x26), 18f)
            sheetBars.setQuality(s.qualityLevel, fg, ink.tint(0x40))
            sheetWord.text = s.qualityWord
            sheetWord.setTextColor(fg)
            sheetMos.text = s.mos
            mosYouLabel.text = s.label("youHear", "You hear")
            mosYou.text = s.mos.ifBlank { "—" }
            mosThemLabel.text = s.label("theyHear", "They hear")
            mosThem.text = s.mosThem.ifBlank { "—" }
            sheetRows.removeAllViews()
            s.details.forEachIndexed { i, r ->
                if (i > 0) sheetRows.addView(View(this).apply {
                    setBackgroundColor(ink.line)
                    layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, dp(1))
                })
                sheetRows.addView(detailRow(r.getOrElse(0) { "" }, r.getOrElse(1) { "" }, missed = r.getOrNull(2) == "1"))
            }
        }
        if (sheet == "more") {
            moreAdd.text = s.label("addCall", "Add call")
            moreKeypad.text = s.label("keypad", "Keypad")
            moreKeypad.visibility = View.GONE // in the dock now
            moreMessage.text = s.label("message", "Message")
        }
    }

    private fun updateTimer() {
        if (!::timer.isInitialized) return
        // How long the other call has been on: "Sara · On hold · 01:23".
        secondText.text = if (secondStartedAt > 0) "$secondBase · ${callClock(secondStartedAt)}" else secondBase
        val start = snap.startedAt
        if (start <= 0) {
            timer.visibility = View.GONE
            return
        }
        timer.visibility = View.VISIBLE
        timer.text = callClock(start)
    }

    // ── Actions ──────────────────────────────────────────────────────────────

    private fun onDock(key: String) {
        val s = snap
        when (key) {
            "keypad" -> openKeypad()
            "speaker" -> chooseRoute(s)
            "third" -> if (s.canRecord) PhoneEngine.action("record")
            "hold" -> PhoneEngine.action(if (s.held) "unhold" else "hold")
        }
    }

    private fun openSheet(which: String?) {
        if (sheet == "transfer" && which != "transfer") hideKeyboard()
        sheet = which
        render(snap)
    }

    /** One tap toggles the speaker; with a headset connected, pick the output. */
    private fun chooseRoute(s: CallSnapshot) {
        val routes = s.routes
        if (!s.bluetooth || routes.isEmpty()) {
            PhoneEngine.action("toggleSpeaker")
            return
        }
        val names = routes.map { it["name"] as? String ?: "" }.toTypedArray()
        val current = routes.indexOfFirst { it["kind"] == s.route }.coerceAtLeast(0)
        AlertDialog.Builder(this)
            .setTitle(s.label("audioOutput", "Audio output"))
            .setSingleChoiceItems(names, current) { d, which ->
                PhoneEngine.action("route", mapOf("routeId" to routes[which]["id"]))
                d.dismiss()
            }
            .show()
    }

    private fun openTransfer() {
        sheet = "transfer"
        transferInput.setText("")
        render(snap)
        transferInput.requestFocus()
        (getSystemService(INPUT_METHOD_SERVICE) as InputMethodManager)
            .showSoftInput(transferInput, InputMethodManager.SHOW_IMPLICIT)
    }

    private fun hideKeyboard() {
        (getSystemService(INPUT_METHOD_SERVICE) as InputMethodManager)
            .hideSoftInputFromWindow(root.windowToken, 0)
    }

    private fun transferTo(warm: Boolean) {
        val target = transferInput.text.toString().trim()
        if (target.isEmpty()) return
        hideKeyboard()
        sheet = null
        PhoneEngine.action(if (warm) "transferWarm" else "transferBlind", mapOf("target" to target))
        render(snap)
    }

    // ── View construction ────────────────────────────────────────────────────

    private fun dp(v: Int): Int = TypedValue.applyDimension(
        TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), resources.displayMetrics).toInt()

    private fun vis(on: Boolean) = if (on) View.VISIBLE else View.GONE

    private fun withAlpha(color: Int, alpha: Int) = color and 0x00FFFFFF or (alpha shl 24)

    private fun pill(color: Int, radiusDp: Float): GradientDrawable = GradientDrawable().apply {
        setColor(color)
        cornerRadius = radiusDp * resources.displayMetrics.density
    }

    private fun oval(color: Int): GradientDrawable = GradientDrawable().apply {
        shape = GradientDrawable.OVAL
        setColor(color)
    }

    /** The avatar disc inside two faint rings; the view is 44 dp wider than the disc. */
    private fun rings(fill: Int): Drawable = LayerDrawable(arrayOf(oval(ink.tint(0x08)), oval(ink.tint(0x0D)), oval(fill))).apply {
        setLayerInset(1, dp(10), dp(10), dp(10), dp(10))
        setLayerInset(2, dp(22), dp(22), dp(22), dp(22))
    }

    private fun gradeColor(level: Int) = when (level) {
        4, 3 -> ink.good
        2 -> ink.fair
        1 -> ink.poor
        else -> ink.text2
    }

    private fun text(sizeSp: Float, weight: Int = 400, color: Int = ink.text, mono: Boolean = false): TextView =
        TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, sizeSp)
            typeface = when {
                mono -> Typeface.MONOSPACE
                Build.VERSION.SDK_INT >= 28 -> Typeface.create(Typeface.DEFAULT, weight, false)
                weight >= 600 -> Typeface.create("sans-serif-medium", Typeface.BOLD)
                else -> Typeface.create("sans-serif", Typeface.NORMAL)
            }
            setTextColor(color)
            gravity = Gravity.CENTER
        }

    private fun lp(w: Int, h: Int, weight: Float = 0f) = LinearLayout.LayoutParams(w, h, weight)

    private fun wrap() = lp(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)

    private fun spacer(weight: Float = 1f) = View(this).apply { layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, 0, weight) }

    private fun icon(res: Int, sizeDp: Int, bg: Drawable?, tint: Int, description: String, onClick: () -> Unit) =
        ImageView(this).apply {
            setImageResource(res)
            scaleType = ImageView.ScaleType.CENTER
            layoutParams = lp(dp(sizeDp), dp(sizeDp))
            background = bg
            imageTintList = ColorStateList.valueOf(tint)
            contentDescription = description
            setOnClickListener { onClick() }
        }

    /** A round button with its label under it, filling an equal share of a row. */
    private fun cell(img: ImageView, labelSp: Float, labelWeight: Int = 500): Pair<LinearLayout, TextView> {
        val label = text(labelSp, labelWeight, ink.text2).apply { setPadding(0, dp(6), 0, 0) }
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            addView(img)
            addView(label)
        }
        return box to label
    }

    private fun handle() = View(this).apply {
        background = pill(ink.tint(0x33), 3f)
        layoutParams = lp(dp(38), dp(5)).apply { gravity = Gravity.CENTER_HORIZONTAL; bottomMargin = dp(14) }
    }

    private fun sheetPanel(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(dp(20), dp(10), dp(20), dp(24))
        isClickable = true // taps on the sheet don't reach the dim behind it
        background = GradientDrawable().apply {
            setColor(ink.sheet)
            val r = 26f * resources.displayMetrics.density
            cornerRadii = floatArrayOf(r, r, r, r, 0f, 0f, 0f, 0f)
        }
        addView(handle())
    }

    private fun qualityPillView(): Triple<LinearLayout, QualityBars, Pair<TextView, TextView>> {
        val bars = QualityBars(this)
        val word = text(13f, 700).apply { setPadding(dp(7), 0, dp(6), 0) }
        val mos = text(11.5f, color = ink.text2, mono = true)
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(11), dp(6), dp(10), dp(6))
            addView(bars)
            addView(word)
            addView(mos)
        }
        return Triple(box, bars, word to mos)
    }

    private fun buildViews() {
        root = FrameLayout(this)
        root.fitsSystemWindows = true
        buildIncoming()
        buildCall()
        buildKeypad()
        buildSheets()
        root.setBackgroundColor(ink.ground)
        window.statusBarColor = ink.ground
        window.navigationBarColor = ink.ground
        // Light status-bar icons on the dark ink, dark ones on the light page.
        @Suppress("DEPRECATION")
        window.decorView.systemUiVisibility = if (ink.dark) 0 else
            View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR or
                (if (Build.VERSION.SDK_INT >= 26) View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR else 0)
    }

    private fun buildIncoming() {
        incoming = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(16), dp(24), dp(16), dp(28))
        }
        inAccount = text(13f, color = ink.text2).apply {
            setPadding(dp(14), dp(6), dp(14), dp(6))
            background = pill(ink.pill, 16f)
            layoutParams = wrap()
        }
        inAvatar = text(40f, 700).apply { layoutParams = lp(dp(164), dp(164)) }
        inName = text(30f, 800).apply { setPadding(0, dp(18), 0, dp(4)) }
        inNumber = text(16f, color = ink.text2)

        val quick = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        inBusy = text(15f, 600).apply {
            background = pill(ink.pill, 24f)
            layoutParams = lp(0, dp(48), 1f).apply { marginEnd = dp(8) }
            setOnClickListener {
                Ringer.stop()
                PhoneEngine.action("busy")
            }
        }
        inMessage = text(15f, 600).apply {
            background = pill(ink.pill, 24f)
            layoutParams = lp(0, dp(48), 1f)
            setOnClickListener {
                Ringer.stop()
                PhoneEngine.action("reply")
            }
        }
        quick.addView(inBusy)
        quick.addView(inMessage)

        val answerRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(28) }
        }
        val decline = cell(icon(R.drawable.ic_call_end, 72, oval(ink.end), Color.WHITE, "Decline") {
            Ringer.stop()
            CallNotifications.cancelIncoming(this)
            PhoneEngine.action("decline")
        }, 13f, 600)
        val answer = cell(icon(R.drawable.ic_call, 72, oval(ink.good), ink.onGood, "Answer") {
            Ringer.stop()
            CallNotifications.cancelIncoming(this)
            answerWithMic { PhoneEngine.action("answer") }
        }, 13f, 600)
        inDecline = decline.second
        inAnswer = answer.second
        answerRow.addView(decline.first)
        answerRow.addView(answer.first)

        incoming.addView(inAccount)
        incoming.addView(spacer())
        incoming.addView(inAvatar)
        incoming.addView(inName)
        incoming.addView(inNumber)
        incoming.addView(spacer())
        incoming.addView(quick)
        incoming.addView(answerRow)
        root.addView(incoming, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    }

    private fun buildCall() {
        call = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(6), dp(14), dp(18))
        }

        // Minimise · account
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        header.addView(icon(R.drawable.ic_chevron_down, 44, null, ink.text2, "Minimise") { MainActivity.open(this) })
        account = text(12.5f, color = ink.text2).apply { layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }
        header.addView(account)
        header.addView(View(this).apply { layoutParams = lp(dp(44), 1) })

        // The other call: on hold, waiting, or the transfer to complete.
        secondText = text(13f, 600)
        secondSwap = text(12.5f, 700).apply {
            setPadding(dp(12), dp(5), dp(12), dp(5))
            background = pill(ink.tint(0x29), 16f)
            layoutParams = wrap().apply { marginStart = dp(8) }
            setOnClickListener { PhoneEngine.action(secondAction) }
        }
        secondPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(14), dp(5), dp(5), dp(5))
            background = pill(ink.pill, 20f)
            layoutParams = wrap().apply { gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(4) }
            addView(secondText)
            addView(secondSwap)
        }

        waitingTitle = text(17f, 800).apply { isSingleLine = true; ellipsize = android.text.TextUtils.TruncateAt.END }
        waitingText = text(12.5f, 600, ink.good).apply { setPadding(0, dp(2), 0, dp(12)) }
        fun choice(fill: Int, fg: Int, onClick: () -> Unit) = text(14f, 700, fg).apply {
            setPadding(dp(12), dp(12), dp(12), dp(12))
            background = pill(fill, 24f)
            setOnClickListener { onClick() }
        }
        waitingDecline = choice(ink.end, Color.WHITE) { PhoneEngine.action("declineWaiting") }
        waitingEnd = choice(ink.fill, ink.text) { PhoneEngine.action("acceptWaiting", mapOf("endCurrent" to true)) }
        waitingHold = choice(ink.good, ink.onGood) { PhoneEngine.action("acceptWaiting", mapOf("endCurrent" to false)) }
        waitingCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(14), dp(12), dp(14), dp(14))
            background = pill(ink.pill, 22f)
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                .apply { setMargins(dp(20), dp(10), dp(20), 0) }
            addView(waitingTitle)
            addView(waitingText)
            addView(ChoiceRow(this@CallActivity, dp(8)).apply {
                layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                addView(waitingDecline)
                addView(waitingEnd)
                addView(waitingHold)
            })
            visibility = View.GONE
        }

        xferStatus = text(14.5f, 700)
        xferHint = text(12f, color = ink.text2).apply { setPadding(dp(4), dp(3), dp(4), dp(12)) }
        xferBack = text(14f, 700).apply {
            setPadding(dp(14), dp(12), dp(14), dp(12))
            background = pill(ink.fill, 24f)
            layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { marginEnd = dp(8) }
            setOnClickListener { PhoneEngine.action("cancelTransfer") }
        }
        xferJoin = text(14f, 700, ink.onGood).apply {
            setPadding(dp(14), dp(12), dp(14), dp(12))
            background = pill(ink.teal, 24f)
            layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            setOnClickListener { PhoneEngine.action("completeTransfer") }
        }
        xferBar = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(14), dp(12), dp(14), dp(14))
            background = pill(ink.pill, 22f)
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                .apply { setMargins(dp(20), dp(12), dp(20), 0) }
            addView(xferStatus)
            addView(xferHint)
            addView(LinearLayout(this@CallActivity).apply {
                orientation = LinearLayout.HORIZONTAL
                layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                addView(xferBack)
                addView(xferJoin)
            })
            visibility = View.GONE
        }

        // Caller, time, quality, tags
        avatar = text(36f, 700).apply { layoutParams = lp(dp(148), dp(148)).apply { gravity = Gravity.CENTER_HORIZONTAL } }
        name = text(30f, 800).apply { setPadding(dp(8), dp(14), dp(8), 0) }
        timer = text(17f, color = ink.text2).apply { fontFeatureSettings = "tnum" }
        status = text(14f, color = ink.text2).apply { setPadding(dp(8), dp(2), dp(8), 0) }
        val q = qualityPillView()
        qualityPill = q.first.apply {
            layoutParams = wrap().apply { gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(14) }
            contentDescription = "Call quality"
            setOnClickListener { openSheet("quality") }
        }
        qualityBars = q.second
        qualityWord = q.third.first
        mosText = q.third.second
        qualityPill.addView(ImageView(this).apply {
            setImageResource(R.drawable.ic_chevron_down)
            imageTintList = ColorStateList.valueOf(ink.text2)
            rotation = -90f
            layoutParams = lp(dp(16), dp(16)).apply { marginStart = dp(2) }
        })
        encrypted = text(12.5f, color = ink.text2).apply {
            val lock = getDrawable(R.drawable.ic_lock)?.mutate()?.apply { setBounds(0, 0, dp(14), dp(14)) }
            setCompoundDrawablesRelative(lock, null, null, null)
            compoundDrawableTintList = ColorStateList.valueOf(ink.text2)
            compoundDrawablePadding = dp(5)
            layoutParams = wrap().apply { marginEnd = dp(14) }
        }
        rec = text(12.5f, 600, ink.rec).apply { layoutParams = wrap() }
        val tags = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(10) }
            addView(encrypted)
            addView(rec)
        }

        // The dock: Keypad, Speaker (the audio route), Record, Hold. Mute is the
        // microphone row of the audio card above it.
        val dockRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(dp(6), dp(14), dp(6), dp(12))
            background = pill(ink.dock, 28f)
        }
        listOf("keypad", "speaker", "third", "hold").forEach { key ->
            val img = icon(R.drawable.ic_mic, 54, oval(ink.fill), ink.text, key) { onDock(key) }
            val (box, label) = cell(img, 11.5f)
            dock[key] = img to label
            dockRow.addView(box)
        }

        // Transfer · End · More
        val bottom = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(18) }
        }
        val t = cell(icon(R.drawable.ic_transfer, 46, oval(ink.fill), ink.text, "Transfer") { if (snap.answered) openTransfer() }, 11.5f)
        transfer = t.second
        transferCell = t.first
        val hang = icon(R.drawable.ic_call_end, 0, pill(ink.end, 29f), Color.WHITE, "Hang up") { PhoneEngine.action("hangup") }.apply {
            layoutParams = lp(dp(88), dp(60))
        }
        val m = cell(icon(R.drawable.ic_more, 46, oval(ink.fill), ink.text, "More") { openSheet("more") }, 11.5f)
        more = m.second
        bottom.addView(t.first)
        bottom.addView(hang)
        bottom.addView(m.first)

        call.addView(header)
        call.addView(secondPill)
        call.addView(waitingCard)
        call.addView(spacer())
        call.addView(avatar)
        call.addView(name)
        call.addView(timer)
        call.addView(status)
        call.addView(qualityPill)
        call.addView(tags)
        call.addView(xferBar)
        call.addView(spacer())
        audioCard = buildAudioCard()
        call.addView(audioCard)
        call.addView(dockRow)
        call.addView(bottom)
        root.addView(call, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        call.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> fitAvatar() }
    }

    /** The microphone and speaker rows, in a card above the dock. */
    private fun buildAudioCard(): LinearLayout {
        micRow = audioRow(isMic = true)
        spkRow = audioRow(isMic = false)
        return LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(10), dp(14), dp(12))
            background = pill(ink.dock, 20f)
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(12) }
            addView(micRow.box)
            addView(spkRow.box.apply { (layoutParams as LinearLayout.LayoutParams).topMargin = dp(10) })
        }
    }

    private fun audioRow(isMic: Boolean): AudioRow {
        val mute = icon(R.drawable.ic_mic, 44, pill(ink.fill, 12f), ink.text, "") {
            val s = snap
            if (isMic) PhoneEngine.action(if (s.muted) "unmute" else "mute")
            else PhoneEngine.action(if (s.speakerMuted) "unmuteSpeaker" else "muteSpeaker")
        }
        val title = text(12.5f, 700).apply {
            gravity = Gravity.START
            layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        val value = text(11.5f, color = ink.text2, mono = true)
        val seek = SeekBar(this).apply {
            max = 40 // -20..+20 dB in 1 dB steps
            progress = ((if (isMic) PhoneEngine.micGain else PhoneEngine.speakerGain) + 20f).toInt()
            progressTintList = ColorStateList.valueOf(ink.good)
            progressBackgroundTintList = ColorStateList.valueOf(ink.tint(0x40))
            thumbTintList = ColorStateList.valueOf(ink.text)
            setPadding(dp(8), dp(6), dp(8), dp(6))
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }
        // The live level, left to right in every language like a meter.
        val level = View(this).apply {
            background = pill(ink.good, 3f)
            pivotX = 0f
            scaleX = 0f
            layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
        }
        val track = FrameLayout(this).apply {
            layoutDirection = View.LAYOUT_DIRECTION_LTR
            background = pill(ink.tint(0x1A), 3f)
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, dp(5)).apply { marginStart = dp(8); marginEnd = dp(8) }
            addView(level)
        }
        val head = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(8), 0, dp(8), 0)
            addView(title)
            addView(value)
        }
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { marginStart = dp(4) }
            addView(head)
            addView(seek)
            addView(track)
        }
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            addView(mute)
            addView(column)
        }
        val row = AudioRow(mute, title, value, seek, level, box)
        seek.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(bar: SeekBar, p: Int, fromUser: Boolean) {
                if (!fromUser) return
                val db = (p - 20).toFloat()
                // Heard at once, and kept for the next call.
                if (isMic) PhoneEngine.setGains(mic = db) else PhoneEngine.setGains(speaker = db)
                renderAudio(snap)
            }
            override fun onStartTrackingTouch(bar: SeekBar) { row.dragging = true }
            override fun onStopTrackingTouch(bar: SeekBar) { row.dragging = false }
        })
        return row
    }

    private fun renderAudio(s: CallSnapshot) {
        if (!::micRow.isInitialized) return
        fun paint(row: AudioRow, muted: Boolean, name: String, gain: Float, on: Int, off: Int) {
            row.title.text = name
            val db = gain.toInt()
            row.value.text = if (muted) s.label("muted", "Muted") else "${if (db > 0) "+" else ""}$db dB"
            if (!row.dragging) row.seek.progress = db + 20
            row.seek.contentDescription = name
            row.mute.setImageResource(if (muted) off else on)
            row.mute.background = pill(if (muted) ink.text else ink.fill, 12f)
            row.mute.imageTintList = ColorStateList.valueOf(if (muted) ink.ground else ink.text)
            row.mute.contentDescription = "${if (muted) s.label("unmute", "Unmute") else s.label("mute", "Mute")} · $name"
            row.box.alpha = if (muted) 0.6f else 1f
        }
        paint(micRow, s.muted, s.label("microphone", "Microphone"), PhoneEngine.micGain, R.drawable.ic_mic, R.drawable.ic_mic_off)
        paint(spkRow, s.speakerMuted, s.label("speakerDevice", "Speaker"), PhoneEngine.speakerGain, R.drawable.ic_speaker, R.drawable.ic_speaker_off)
        // No audio while ringing out: nothing to set yet but the volume, so it shows dimmed.
        audioCard.alpha = if (s.phase == "active" || s.phase == "held") 1f else 0.7f
    }

    /** dBov to 0..1 across the useful range: -60 dBov (a quiet room) to 0. */
    private fun fill(dbov: Float) = ((dbov + 60f) / 60f).coerceIn(0f, 1f)

    private fun renderLevels() {
        if (!::micRow.isInitialized || call.visibility != View.VISIBLE) return
        val l = PhoneEngine.levels()
        fun show(row: AudioRow, dbov: Float?) {
            val f = if (dbov == null) 0f else fill(dbov)
            row.level.scaleX = f
            val color = if (f > 0.9f) ink.fair else ink.good
            if (row.level.tag != color) { // a new drawable only when the colour changes
                row.level.tag = color
                row.level.background = pill(color, 3f)
            }
        }
        show(micRow, l?.first)
        show(spkRow, l?.second)
    }

    /** The avatar steps aside for the call-waiting card, and when there is no room for it. */
    private var avatarForWaiting = false
    private var avatarNoRoom = false

    /**
     * End ahead of the picture: when the caller and the controls cannot both
     * fit (a small phone at a large font size, in a transfer with a second
     * call), the avatar makes room first. Counted in whether shown or not,
     * so hiding it cannot flip the answer back.
     */
    private fun fitAvatar() {
        val room = call.height
        if (room <= 0 || call.visibility != View.VISIBLE) return
        var needed = call.paddingTop + call.paddingBottom
        for (i in 0 until call.childCount) {
            val c = call.getChildAt(i)
            val lp = c.layoutParams as LinearLayout.LayoutParams
            needed += when {
                c === avatar -> lp.height + lp.topMargin + lp.bottomMargin
                c.visibility == View.GONE || (lp.weight > 0f && lp.height == 0) -> 0 // spacers give way
                else -> c.measuredHeight + lp.topMargin + lp.bottomMargin
            }
        }
        val noRoom = needed > room
        if (noRoom != avatarNoRoom) {
            avatarNoRoom = noRoom
            call.post { applyAvatar() } // not inside this layout pass
        }
    }

    private fun applyAvatar() {
        val show = !avatarForWaiting && !avatarNoRoom
        if ((avatar.visibility == View.VISIBLE) != show) avatar.visibility = vis(show)
    }

    private fun buildKeypad() {
        keypad = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(32), dp(24), dp(32), dp(24))
        }
        keypadTitle = text(13f, color = ink.text2).apply {
            setPadding(dp(14), dp(6), dp(14), dp(6))
            background = pill(ink.pill, 16f)
            layoutParams = wrap().apply { gravity = Gravity.CENTER_HORIZONTAL }
        }
        keypadDigits = text(34f).apply {
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, dp(64))
            textDirection = View.TEXT_DIRECTION_LTR
            isSingleLine = true
            ellipsize = android.text.TextUtils.TruncateAt.START
        }
        // 1 2 3 from the left in every language, as on any phone's keypad.
        val keys = GridLayout(this).apply { columnCount = 3; layoutDirection = View.LAYOUT_DIRECTION_LTR }
        listOf("1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#").forEach { d ->
            keys.addView(text(28f, 500).apply {
                this.text = d
                background = oval(ink.fill)
                layoutParams = GridLayout.LayoutParams().apply {
                    width = dp(74); height = dp(74)
                    setMargins(dp(10), dp(7), dp(10), dp(7))
                }
                setOnClickListener { onKey(d) }
            })
        }
        val bottom = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(16) }
        }
        keypadHide = text(15f, 600, ink.text2).apply {
            layoutParams = lp(0, dp(56), 1f)
            setOnClickListener { closeKeypad() }
        }
        keypadEnd = icon(R.drawable.ic_call_end, 74, oval(ink.end), Color.WHITE, "Hang up") { PhoneEngine.action("hangup") }
        keypadCall = icon(R.drawable.ic_call, 74, oval(ink.good), ink.onGood, "Call") {
            val number = dtmfTyped.trim()
            if (number.isNotEmpty()) {
                closeKeypad()
                PhoneEngine.action("addCall", mapOf("number" to number))
            }
        }
        keypadBack = icon(R.drawable.ic_backspace, 56, null, ink.text2, "Delete") {
            dtmfTyped = dtmfTyped.dropLast(1)
            keypadDigits.text = dtmfTyped
            renderKeypad(snap)
        }
        bottom.addView(keypadHide)
        bottom.addView(keypadEnd)
        bottom.addView(keypadCall)
        bottom.addView(FrameLayout(this).apply {
            layoutParams = lp(0, dp(56), 1f)
            addView(keypadBack, FrameLayout.LayoutParams(dp(56), dp(56), Gravity.CENTER))
        })
        keypad.addView(keypadTitle)
        keypad.addView(spacer())
        keypad.addView(keypadDigits)
        keypad.addView(keys)
        keypad.addView(bottom)
        root.addView(keypad, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    }

    private fun buildSheets() {
        dim = View(this).apply {
            setBackgroundColor(0x80000000.toInt())
            setOnClickListener { openSheet(null) }
        }
        root.addView(dim, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        val bottom = { FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM) }

        // Call quality: the pill again, each direction's MOS, then every figure.
        qualitySheet = sheetPanel()
        val head = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(12) }
        }
        sheetTitle = text(19f, 800).apply {
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
            layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        val sp = qualityPillView()
        sheetPill = sp.first
        sheetBars = sp.second
        sheetWord = sp.third.first
        sheetMos = sp.third.second
        head.addView(sheetTitle)
        head.addView(sheetPill)

        val mosRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(6) }
        }
        fun mosBox(endMargin: Int): Pair<TextView, TextView> {
            val label = text(11.5f, color = ink.text2).apply { gravity = Gravity.START }
            val value = text(24f, 800).apply { gravity = Gravity.START; fontFeatureSettings = "tnum" }
            mosRow.addView(LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(12), dp(9), dp(12), dp(9))
                background = pill(ink.tint(0x0F), 16f)
                layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { marginEnd = endMargin }
                addView(label)
                addView(value)
            })
            return label to value
        }
        mosBox(dp(8)).let { mosYouLabel = it.first; mosYou = it.second }
        mosBox(0).let { mosThemLabel = it.first; mosThem = it.second }
        sheetRows = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        qualitySheet.addView(head)
        qualitySheet.addView(mosRow)
        qualitySheet.addView(sheetRows)
        root.addView(qualitySheet, bottom())

        // More: what doesn't fit in the dock.
        moreSheet = sheetPanel()
        fun row(res: Int, onClick: () -> Unit) = text(16f, 600).apply {
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
            setPadding(0, dp(14), 0, dp(14))
            setCompoundDrawablesRelativeWithIntrinsicBounds(res, 0, 0, 0)
            compoundDrawableTintList = ColorStateList.valueOf(ink.text)
            compoundDrawablePadding = dp(16)
            setOnClickListener { onClick() }
            moreSheet.addView(this)
        }
        moreAdd = row(R.drawable.ic_add) {
            openSheet(null)
            openKeypad(addCall = true)
        }
        moreKeypad = row(R.drawable.ic_dialpad) {
            openSheet(null)
            openKeypad()
        }
        moreMessage = row(R.drawable.ic_message) {
            openSheet(null)
            PhoneEngine.action("message")
        }
        root.addView(moreSheet, bottom())

        buildTransferSheet()
        root.addView(transferSheet, bottom())
    }

    private fun buildTransferSheet() {
        transferSheet = sheetPanel()
        transferTitle = text(19f, 800).apply {
            gravity = Gravity.START
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(12) }
        }
        transferInput = EditText(this).apply {
            inputType = InputType.TYPE_CLASS_PHONE
            setTextColor(ink.text)
            setHintTextColor(ink.text2)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
            isSingleLine = true
            background = pill(ink.fill, 16f)
            setPadding(dp(16), dp(12), dp(16), dp(12))
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
                override fun onTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
                override fun afterTextChanged(e: Editable?) {
                    if (sheet == "transfer") renderTransfer(snap)
                }
            })
        }
        transferList = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        val listScroll = android.widget.ScrollView(this).apply {
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(8) }
            addView(transferList)
        }
        fun option(res: Int, onClick: () -> Unit): LinearLayout = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(14), dp(12), dp(14), dp(12))
            background = pill(ink.tint(0x0F), 16f)
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(10) }
            addView(ImageView(this@CallActivity).apply {
                setImageResource(res)
                scaleType = ImageView.ScaleType.CENTER
                background = oval(withAlpha(ink.good, 0x29))
                imageTintList = ColorStateList.valueOf(ink.good)
                layoutParams = lp(dp(40), dp(40))
            })
            addView(LinearLayout(this@CallActivity).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(14), 0, dp(4), 0)
                layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                addView(text(15f, 700).apply { gravity = Gravity.START })
                addView(text(12.5f, color = ink.text2).apply { gravity = Gravity.START; setPadding(0, dp(2), 0, 0) })
            })
            setOnClickListener { onClick() }
        }
        blindOption = option(R.drawable.ic_transfer) { transferTo(warm = false) }
        warmOption = option(R.drawable.ic_add) { transferTo(warm = true) }
        // The dock is under the sheet: Mute comes along.
        transferMute = text(13f, 700).apply {
            setPadding(dp(14), dp(8), dp(14), dp(8))
            background = pill(ink.fill, 18f)
            layoutParams = wrap().apply { marginStart = dp(8) }
            setOnClickListener { PhoneEngine.action("toggleMute") }
        }
        transferTitle.layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        transferSheet.addView(LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = lp(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(12) }
            addView(transferTitle)
            addView(transferMute)
        })
        transferSheet.addView(transferInput)
        transferSheet.addView(listScroll)
        transferSheet.addView(blindOption)
        transferSheet.addView(warmOption)
    }

    /** Title, the matching Team list with presence, and the two ways to transfer. */
    private fun renderTransfer(s: CallSnapshot) {
        transferTitle.text = s.label("transferWho", "Transfer {a}").replace("{a}", Numbers.ltrNumbers(s.title))
        transferMute.text = if (s.muted) s.label("unmute", "Unmute") else s.label("mute", "Mute")
        transferMute.background = pill(if (s.muted) ink.text else ink.fill, 18f)
        transferMute.setTextColor(if (s.muted) ink.ground else ink.text)
        transferInput.hint = s.label("transferTo", "Transfer to (extension or number)")
        val typed = transferInput.text.toString().trim()
        val q = typed.lowercase()
        val matches = PhoneEngine.config.watched.filter { (n, ext) -> q.isEmpty() || n.lowercase().contains(q) || ext.contains(q) }.take(6)
        transferList.removeAllViews()
        for ((n, ext) in matches) transferList.addView(targetRow(s, n, ext, selected = typed == ext))
        fun fill(option: LinearLayout, title: String, hint: String) {
            val texts = option.getChildAt(1) as LinearLayout
            (texts.getChildAt(0) as TextView).text = Numbers.ltrNumbers(title)
            (texts.getChildAt(1) as TextView).text = Numbers.ltrNumbers(hint)
            option.isEnabled = typed.isNotEmpty()
            option.alpha = if (typed.isNotEmpty()) 1f else 0.5f
        }
        fill(blindOption, s.label("blindTransfer", "Blind transfer"),
            s.label("blindTransferSub", "Sends the caller straight there. You leave the call now."))
        fill(warmOption, s.label("warmTransfer", "Warm transfer"),
            s.label("warmTransferSub", "The caller waits on hold while you talk to them, then you join them."))
    }

    private fun targetRow(s: CallSnapshot, name: String, ext: String, selected: Boolean): View {
        val presence = PhoneEngine.presence[ext]
        val dotColor = when (presence) {
            "open" -> ink.good
            "busy" -> ink.poor
            "closed" -> ink.purple
            else -> ink.text2
        }
        val word = when (presence) {
            "open" -> s.label("presenceOpen", "Available")
            "busy" -> s.label("presenceBusy", "On a call")
            "closed" -> s.label("presenceClosed", "Offline / do not disturb")
            else -> s.label("presenceUnknown", "Unknown")
        }
        val (avBg, avFg) = ink.avatarFor(name.ifBlank { ext })
        return LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(8), dp(8), dp(8), dp(8))
            background = if (selected) pill(withAlpha(ink.good, 0x29), 12f) else null
            addView(FrameLayout(this@CallActivity).apply {
                layoutParams = lp(dp(40), dp(40))
                addView(text(15f, 700, avFg).apply {
                    text = initialsOf(name.ifBlank { ext })
                    background = oval(avBg)
                }, FrameLayout.LayoutParams(dp(40), dp(40)))
                addView(View(this@CallActivity).apply { background = oval(dotColor) },
                    FrameLayout.LayoutParams(dp(11), dp(11), Gravity.BOTTOM or Gravity.END))
            })
            addView(LinearLayout(this@CallActivity).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(12), 0, 0, 0)
                layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                addView(text(15f, 600).apply { gravity = Gravity.START; text = name.ifBlank { ext } })
                addView(text(12f, color = ink.text2).apply { gravity = Gravity.START; text = "$ext · $word" })
            })
            setOnClickListener {
                transferInput.setText(ext)
                transferInput.setSelection(ext.length)
            }
        }
    }

    /** [missed]: the figure is past its target, so it reads in the poor colour. */
    private fun detailRow(k: String, v: String, missed: Boolean = false): View = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        setPadding(0, dp(8), 0, dp(8))
        addView(text(13f, color = ink.text2).apply {
            this.text = k
            gravity = Gravity.START
            layoutParams = lp(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        addView(text(12f, mono = true, color = if (missed) ink.poor else ink.text).apply {
            this.text = v
            gravity = Gravity.END
        })
    }

    private fun setDock(key: String, res: Int, label: String, on: Boolean, onFill: Int = ink.text, onTint: Int = ink.ground) {
        val (img, t) = dock[key] ?: return
        img.setImageResource(res)
        img.contentDescription = label
        img.background = oval(if (on) onFill else ink.fill)
        img.imageTintList = ColorStateList.valueOf(if (on) onTint else ink.text)
        t.text = label
    }

    private fun openKeypad(addCall: Boolean = false) {
        keypadOpen = true
        addCallMode = addCall
        dtmfTyped = ""
        keypadDigits.text = ""
        render(snap)
    }

    private fun closeKeypad() {
        keypadOpen = false
        addCallMode = false
        render(snap)
    }

    private fun renderKeypad(s: CallSnapshot) {
        keypadTitle.text = if (addCallMode) "${s.label("addCallTitle", "Add call")} · ${Numbers.ltrNumbers(s.title)} ${s.label("onHold", "On hold")}" else ""
        keypadTitle.visibility = vis(addCallMode)
        keypadBack.visibility = if (addCallMode && dtmfTyped.isNotEmpty()) View.VISIBLE else View.INVISIBLE
        keypadEnd.visibility = vis(!addCallMode)
        keypadCall.visibility = vis(addCallMode)
        keypadCall.alpha = if (dtmfTyped.isEmpty()) 0.45f else 1f
    }

    private fun onKey(d: String) {
        dtmfTyped = (dtmfTyped + d).takeLast(if (addCallMode) 40 else 24)
        keypadDigits.text = dtmfTyped
        if (!addCallMode) PhoneEngine.action("dtmf", mapOf("digit" to d))
        renderKeypad(snap)
    }


    companion object {
        const val EXTRA_ANSWER = "medut_answer"
        const val EXTRA_ACCEPT_WAITING = "medut_accept_waiting"
        private const val REQ_MIC = 41

        @Volatile
        var isShowing = false

        /** The call screen is resumed: a call waiting needs no heads-up card then. */
        var isForeground = false
            private set

        fun intent(context: Context): Intent =
            Intent(context, CallActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)

        fun open(context: Context) {
            context.startActivity(intent(context))
        }
    }
}

/**
 * Choices side by side, sharing the width, while every label fits on one
 * line; one under the other as soon as one wouldn't (large text, a long
 * translation, a narrow phone).
 */
class ChoiceRow(context: Context, private val gap: Int) : LinearLayout(context) {
    private var arranged: Boolean? = null

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val avail = MeasureSpec.getSize(widthMeasureSpec) - paddingLeft - paddingRight
        val n = childCount
        val share = if (n == 0) avail else (avail - gap * (n - 1)) / n
        val unbounded = MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED)
        var fits = true
        for (i in 0 until n) {
            val c = getChildAt(i)
            c.measure(unbounded, unbounded)
            if (c.measuredWidth > share) fits = false
        }
        if (arranged != fits) {
            arranged = fits
            orientation = if (fits) HORIZONTAL else VERTICAL
            for (i in 0 until n) {
            val c = getChildAt(i)
            (c as? TextView)?.gravity = android.view.Gravity.CENTER
            c.layoutParams = if (fits) LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f).apply { if (i > 0) marginStart = gap }
            else LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { if (i > 0) topMargin = gap }
            }
        }
        super.onMeasure(widthMeasureSpec, heightMeasureSpec)
    }
}
