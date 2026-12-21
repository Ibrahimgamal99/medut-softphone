package com.medut.generic.phone.engine

import android.app.Activity
import android.app.Application
import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.ContactsContract
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.util.Log
import android.widget.Toast
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import com.medut.generic.phone.CallState
import com.medut.generic.phone.MainActivity
import com.medut.generic.phone.NativeBridge
import com.medut.generic.phone.call.CallActivity
import com.medut.generic.phone.call.CallBubble
import com.medut.generic.phone.call.CallNotifications
import com.medut.generic.phone.call.CallWaitingTone
import com.medut.generic.phone.service.MedutService
import dev.medut.Account
import dev.medut.AecMode
import dev.medut.Call
import dev.medut.CallInfo
import dev.medut.JitterBufferType
import dev.medut.LogLevel
import dev.medut.MediaDirection
import dev.medut.MediaStats
import dev.medut.Medut
import dev.medut.MedutConfig
import dev.medut.MedutEvent
import dev.medut.NetworkStage
import dev.medut.OpusConfig
import dev.medut.PresenceStatus
import dev.medut.PushProvider
import dev.medut.QualityIssue
import dev.medut.RegistrationState
import dev.medut.android.AndroidOptions
import dev.medut.android.AudioRoute
import dev.medut.android.MedutAndroid
import dev.medut.android.PushPayload
import dev.medut.android.telecom.MedutTelecom
import dev.medut.android.telecom.TelecomOptions
import org.json.JSONObject
import java.util.Locale

enum class Phase { INCOMING, OUTGOING, ACTIVE, HELD;
    val wire get() = name.lowercase(Locale.ROOT)
}

/** A configured account and its live SDK object. */
class AccountRuntime(var cfg: AccountCfg, val signature: String) {
    var account: Account? = null
    /** off | registering | registered | reconnecting | failed */
    var status = "registering"
    var error = ""
    var retryInMs = 0L
    var sipCode = 0
    var mwiNew = 0L
    var mwiOld = 0L
    var mwiUrgent = 0L
    /** Registered by sign-in to see whether it works, not saved yet. */
    var probe = false
    /** The reconnect ladder: its rung, and the step waiting to run. */
    var rung = 0
    var escalation: Runnable? = null
    /** The last REGISTER that succeeded (a refresh too), elapsed-realtime ms. */
    var registeredAt = 0L
}

class ActiveCall(
    val id: String,
    call: Call?,
    var runtime: AccountRuntime,
    val incoming: Boolean,
    var number: String,
    var name: String,
    var phase: Phase,
) {
    /** The SIP call; null on a push ring until its INVITE arrives. */
    var sipCall: Call? = call
        private set

    /** Only touched once the INVITE is in: a push ring is answered, declined and ended through Telecom. */
    val call: Call get() = sipCall ?: error("push ring $id has no INVITE yet")

    /** A push ring's key, for MedutTelecom.answerPushRing / declinePushRing. */
    var crmLabel = ""
    var pushKey: String? = null
    var pushPayload: PushPayload? = null

    /** Answered while ringing for a push: the SDK answers the INVITE when it comes. */
    var answerPending = false

    fun bind(c: Call) {
        sipCall = c
    }

    val createdAt = System.currentTimeMillis()
    var answeredAt = 0L
    var muted = false

    /** The speaker silenced for this call (receive muted), the microphone untouched. */
    var speakerMuted = false
    var peer = ""
    val recorder = RecordingSession()
    val recording get() = recorder.active
    val recordingPath get() = recorder.path
    var userDeclined = false
    var remoteRinging = false
    var stats: MediaStats? = null
    var crypto = ""

    /** Media path health: ok | reconnecting (network change, ICE restart) | weak (media stalled). */
    var link = "ok"
    /** Since when no audio has reached either side (the link not ok), elapsed-realtime ms. */
    var lostSince: Long? = null
    var lostCheck: Runnable? = null

    /** SIP details, read while the call is up (they are gone once it ends). */
    var info: CallInfo? = null

    /** This phone hung up / declined (vs the other side or the network). */
    var endedLocally = false

    /** What the stats ticks measured: the live grade, the weak-link run, the history's averages. */
    val figures = CallFigures()

    /** The latest tick with audio in it: codec, network path and media address for the history. */
    var media: MediaStats? = null

    /** [link], or "weak" when the figures have been in the poor band for a while. */
    val linkNow: String get() = if (link == "ok" && figures.weak) "weak" else link
    var autoAnswer: Runnable? = null

    /** On the consult call of an attended transfer: the held call to hand over. */
    var transferOf: ActiveCall? = null
    var heldForSetup: ActiveCall? = null

    /** On a call placed to follow the other side's transfer: the old leg. */
    var replaces: ActiveCall? = null

    val transfer = TransferAttempt()
    val transferring get() = transfer.waiting
    var backstop: Runnable? = null

    /** A status feature code (DND on, queue log-in…): kept out of the history. */
    var featureCode = false
    var codeKey = ""

    /** The ringing screen and ringtone are up (Telecom asked, or no Telecom). */
    var ringShown = false

    val title get() = name.ifEmpty { number }
}

/**
 * The phone: drives Medut-SDK for every account, call, transfer, recording
 * and message, with or without a Flutter engine. The native call screen
 * renders its snapshots ([CallState]); Flutter mirrors its state for the
 * Calls, People and Settings tabs over [NativeBridge].
 *
 * Everything runs on the main thread: SDK events are delivered there
 * (MedutAndroid's default), and so are the channel, the activities and Telecom.
 */
object PhoneEngine {
    private const val TAG = "MedutEngine"
    private const val PREFS = "medut_engine"

    /** How long a push waits for its INVITE (MedutFcmService), and a declined ring stays declined. */
    const val PUSH_WAIT_MS = 20_000L

    lateinit var app: Context
        private set
    private val main = Handler(Looper.getMainLooper())

    var config = EngineConfig(JSONObject())
        private set
    lateinit var repo: AccountRepository
        private set
    private lateinit var history: HistoryWriter

    private var started = false
    var sdkUp = false
        private set

    val runtimes = LinkedHashMap<String, AccountRuntime>()
    val calls = mutableListOf<ActiveCall>()
    var focused: ActiveCall? = null
        private set
    val presence = HashMap<String, String>()
    private var presenceTargets: List<String> = emptyList()
    private val subscribed = HashSet<String>()

    /** Audio outputs the platform offers during a call, and the active one. */
    private var routes: List<AudioRoute> = emptyList()
    private var route = "earpiece"

    private var pushToken: String? = null
    private var pushProvider = PushProvider.NONE
    private var pushParam: String? = null

    /** Feature codes waiting to be dialed: (account id, code key, code). */
    private data class Code(val id: String, val key: String, val code: String, val at: Long = SystemClock.elapsedRealtime())
    private val codeQueue = ArrayDeque<Code>()
    private var codeCall: ActiveCall? = null

    /** Sign-in tries waiting for their registration to settle. */
    private val probeWaiters = HashMap<String, () -> Unit>()

    private var startedActivities = 0
    private var mainActivityResumed = false
    val foreground get() = startedActivities > 0

    private var proximity: PowerManager.WakeLock? = null
    private val names = HashMap<String, String>()

    // ── Start-up ────────────────────────────────────────────────────────────

    /** Application.onCreate: every process start, with or without UI. */
    fun start(context: Context) {
        if (started) return
        started = true
        app = context.applicationContext
        EngineLog.init(app)
        config = EngineConfig.load(app)
        repo = AccountRepository(app)
        history = HistoryWriter(app)
        CallNotifications.createChannels(app)
        CallState.init(app)
        (app as Application).registerActivityLifecycleCallbacks(lifecycle)
        forgetLegacyPhoneAccount()

        // The app draws its own incoming-call screen and ringtone; Telecom
        // only tells us when to show it.
        MedutTelecom.onShowIncomingCallUi = { call -> find(call)?.let(::showRing) }
        // A call push rings at once, with the caller the push names, while
        // the accounts register; the INVITE then takes the ring over.
        MedutTelecom.onShowPushIncomingCallUi = ::onPushRing
        // Blocked, busy and Do not disturb are turned away before Telecom
        // hears of the call, so it never starts to ring.
        MedutTelecom.incomingCallFilter = { call -> refusal(call, call.remoteUri, call.remoteDisplayName) }
        // Mute from a headset button or a watch, and Telecom moving the audio.
        // A held call is silenced by hold() itself: that is not the user's
        // mute, and taking it as one would bring the call back muted.
        MedutTelecom.onCallAudioStateChanged = { call, muted, _ ->
            find(call)?.let { if (it.phase != Phase.HELD) it.muted = muted }
            refreshRoutes()
        }
        MedutTelecom.onOutgoingCallRefused = { notice(config.label("callFailed", "Couldn't place the call")) }
        loadPushToken()

        try {
            MedutAndroid.start(
                app,
                medutConfig(),
                AndroidOptions(
                    telecom = TelecomOptions(label = "Medut", incomingCallNotification = false),
                    restoreAccounts = false,
                ),
            )
            sdkUp = true
        } catch (t: Throwable) {
            Log.e(TAG, "SDK start failed", t)
            EngineLog.conn("SDK failed to start: ${t.message}")
        }
        if (sdkUp) {
            Medut.addListener { onEvent(it) }
            // On a network change, move calls to the new path (re-INVITE) and
            // never hang up because the move failed.
            runCatching { Medut.network.setHandoverPolicy(true, false) }
            applyAudioPrefs()
            runCatching { MedutAndroid.audioRoutes.addListener { onRoutesChanged() } }
        }
        applyAccounts()
        main.postDelayed(statusTick, 60_000)
        syncKeepAlive()
        push()
    }

    // Mobile tuning (SipService._medutConfig).
    private fun medutConfig() = MedutConfig(
        userAgent = "Medut/${versionName()} (android)",
        iceGatheringTimeoutMs = 800,
        statsIntervalMs = 2000,
        mediaStallMs = 3000,
        mosAlertThreshold = 3.5f,
        // DSCP EF for media, CS3 for signalling.
        dscpRtp = 46,
        dscpSip = 26,
        // Opus hardened for weak mobile networks.
        opus = OpusConfig(forwardErrorCorrection = true, discontinuousTransmission = true),
        opusExpectedLossPct = 10,
        // Fail a dead INVITE in 10 s, not RFC 3261's 32 s.
        sipTimerBMs = 10_000,
        regExpires = config.regExpires,
        keepaliveIntervalMs = config.keepaliveSec * 1000,
        logLevel = if (config.debugLogging) LogLevel.INFO else LogLevel.WARNING,
        traceSip = config.traceSip,
        aecMode = AecMode.entries.getOrElse(config.aecMode) { AecMode.WEBRTC },
        noiseSuppression = config.noiseSuppression,
        autoGainControl = config.autoGain,
    )

    private fun versionName(): String = runCatching {
        app.packageManager.getPackageInfo(app.packageName, 0).versionName
    }.getOrNull() ?: "1"

    private fun applyAudioPrefs() {
        if (!sdkUp) return
        runCatching {
            Medut.audio.setAecMode(AecMode.entries.getOrElse(config.aecMode) { AecMode.WEBRTC })
            Medut.audio.setNoiseSuppression(config.noiseSuppression)
            Medut.audio.setAutoGainControl(config.autoGain)
            Medut.audio.setMicGainDb(micGain)
            Medut.audio.setSpeakerGainDb(speakerGain)
            Medut.audio.setJitterBufferType(JitterBufferType.ADAPTIVE)
            when (config.jitterMode) {
                "low" -> Medut.audio.setJitterBuffer(20, 150)
                "robust" -> Medut.audio.setJitterBuffer(60, 500)
            }
        }
    }

    // ── The call screen's volume and meters ─────────────────────────────────

    /**
     * dB the SDK adds to the microphone and the speaker (-20..+20, 0 =
     * unchanged), set from the call screen's sliders and kept here for the
     * next call: the engine's own, as the screen can run with no Flutter up.
     */
    val micGain: Float get() = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getFloat("micGain", 0f)
    val speakerGain: Float get() = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getFloat("speakerGain", 0f)

    /** Applied at once (a slider moving) and kept. */
    fun setGains(mic: Float? = null, speaker: Float? = null) {
        val edit = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
        mic?.coerceIn(-20f, 20f)?.let { db ->
            edit.putFloat("micGain", db)
            if (sdkUp) runCatching { Medut.audio.setMicGainDb(db) }
        }
        speaker?.coerceIn(-20f, 20f)?.let { db ->
            edit.putFloat("speakerGain", db)
            if (sdkUp) runCatching { Medut.audio.setSpeakerGainDb(db) }
        }
        edit.apply()
    }

    /**
     * What the microphone sends and the speaker plays on the call in focus,
     * dBov (0 = full scale, -127 = silent), for the meters; null without a
     * call that has audio.
     */
    fun levels(): Pair<Float, Float>? {
        val f = focused ?: return null
        if (f.phase != Phase.ACTIVE || f.sipCall == null) return null
        val st = runCatching { f.call.stats() }.getOrNull() ?: return null
        fun v(x: Float) = if (x.isNaN()) -127f else x
        return (if (f.muted) -127f else v(st.micLevelDbov)) to (if (f.speakerMuted) -127f else v(st.audioLevelDbov))
    }

    /** The PhoneAccount the app registered before the SDK owned Telecom. */
    private fun forgetLegacyPhoneAccount() {
        val prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (prefs.getBoolean("legacyPhoneAccountGone", false)) return
        runCatching {
            val tm = app.getSystemService(Context.TELECOM_SERVICE) as TelecomManager
            tm.unregisterPhoneAccount(PhoneAccountHandle(
                ComponentName(app.packageName, "com.medut.generic.phone.telecom.MedutConnectionService"),
                "medut_self_managed",
            ))
        }
        prefs.edit().putBoolean("legacyPhoneAccountGone", true).apply()
    }

    private val lifecycle = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityStarted(a: Activity) {
            startedActivities++
            if (startedActivities == 1) publishStatus()
            CallBubble.sync(app)
        }
        override fun onActivityStopped(a: Activity) {
            startedActivities = (startedActivities - 1).coerceAtLeast(0)
            // The call screen or the app went behind another app: the bubble, if wanted.
            CallBubble.sync(app)
        }
        override fun onActivityResumed(a: Activity) {
            if (a is MainActivity) mainActivityResumed = true
        }
        override fun onActivityPaused(a: Activity) {
            if (a is MainActivity) mainActivityResumed = false
        }
        override fun onActivityCreated(a: Activity, b: Bundle?) {}
        override fun onActivitySaveInstanceState(a: Activity, b: Bundle) {}
        override fun onActivityDestroyed(a: Activity) {}
    }

    private val statusTick = object : Runnable {
        override fun run() {
            publishStatus() // office hours may have started or ended
            main.postDelayed(this, 60_000)
        }
    }

    // ── Push (FCM) ──────────────────────────────────────────────────────────

    /** The last FCM token, so an account a push brings up registers with it at once. */
    private fun loadPushToken() {
        if (FirebaseApp.getApps(app).isEmpty()) return // no google-services.json: keep-alive only
        val prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        pushParam = runCatching { FirebaseApp.getInstance().options.projectId }.getOrNull()
        prefs.getString("pushToken", null)?.let {
            pushToken = it
            pushProvider = PushProvider.FCM
        }
        runCatching {
            FirebaseMessaging.getInstance().token.addOnSuccessListener { t -> main.post { setPushToken(t) } }
        }.onFailure { Log.w(TAG, "FCM token: $it") }
    }

    /** A new FCM token (MedutFcmService.onNewToken, or the first one). */
    fun setPushToken(token: String?) {
        if (token == pushToken) return
        val hadProvider = pushProvider != PushProvider.NONE
        pushToken = token
        pushProvider = if (token == null) PushProvider.NONE else PushProvider.FCM
        app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("pushToken", token).apply()
        for (rt in runtimes.values.toList()) {
            if (!rt.cfg.push) continue
            if (hadProvider && token != null) runCatching { rt.account?.setPushToken(token) }
            else recreate(rt.cfg)
        }
    }

    // ── Settings and accounts from Flutter ──────────────────────────────────

    fun setConfig(j: JSONObject) {
        EngineConfig.save(app, j)
        config = EngineConfig(j)
        syncKeepAlive()
        publishStatus()
        applyAudioPrefs()
        scheduleApply() // ICE servers, relay and the codec order live on the accounts
        push()
    }

    fun setAccounts(list: List<AccountCfg>) {
        repo.replace(list)
        scheduleApply()
    }

    private val deferredAccounts = mutableSetOf<String>()
    private val applyRunnable = Runnable { applyAccounts() }

    private fun scheduleApply() {
        main.removeCallbacks(applyRunnable)
        main.postDelayed(applyRunnable, 300)
    }

    private fun applyAccounts() {
        if (!sdkUp) {
            pushState()
            return
        }
        val wanted = repo.all().filter { it.enabled }.associateBy { it.id }
        // A tried account that has been saved is an ordinary account from now on.
        for ((id, rt) in runtimes) if (rt.probe && wanted.containsKey(id)) rt.probe = false
        for (id in runtimes.keys.toList()) {
            val rt = runtimes[id] ?: continue
            if (!wanted.containsKey(id) && !rt.probe) {
                if (calls.any { it.runtime.cfg.id == id }) deferredAccounts.add(id) else destroy(id)
            }
        }
        for (c in wanted.values) {
            val rt = runtimes[c.id]
            if (rt == null || rt.signature != c.signature(config, pushProvider.name)) recreate(c) else rt.cfg = c
        }
        syncKeepAlive()
        syncSubscriptions()
        pushState()
    }

    private fun destroy(id: String) {
        val rt = runtimes.remove(id) ?: return
        runCatching {
            rt.account?.unregister()
            rt.account?.destroy()
        }
        subscribed.removeAll { it.startsWith("$id|") }
    }

    private fun recreate(c: AccountCfg) {
        if (calls.any { it.runtime.cfg.id == c.id }) {
            deferredAccounts.add(c.id)
            return
        }
        val wasProbe = runtimes[c.id]?.probe == true
        destroy(c.id)
        if (!sdkUp) return
        val rt = AccountRuntime(c, c.signature(config, pushProvider.name))
        rt.probe = wasProbe
        runtimes[c.id] = rt
        try {
            require(c.mediaEnc != "sdes" || c.transport in setOf("tls", "wss")) { "SDES requires TLS or WSS" }
            val acct = Medut.createAccount(c.toSdk(config, pushProvider, pushToken, pushParam))
            rt.account = acct
            for ((k, v) in c.headerPairs()) acct.addHeader(k, v)
            acct.register()
        } catch (e: Exception) {
            rt.status = "failed"
            rt.error = e.message ?: e.toString()
        }
    }

    /**
     * Registers [c] without saving it, to see whether it works: sign-in tries
     * TLS, TCP and UDP this way. A registration that succeeds keeps running,
     * so saving the same config afterwards adopts it. Anything else is torn down.
     */
    fun tryRegister(c: AccountCfg, timeoutMs: Long, done: (Map<String, Any?>) -> Unit) {
        if (!sdkUp) {
            done(mapOf("status" to "failed", "sipCode" to 0, "error" to "SIP stack not running"))
            return
        }
        probeWaiters.remove(c.id)?.invoke()
        runtimes[c.id]?.probe = true
        recreate(c)
        val rt = runtimes[c.id]
        if (rt == null) {
            cancelProbe(c.id)
            done(mapOf("status" to "failed", "sipCode" to 0, "error" to ""))
            return
        }
        rt.probe = true
        var finished = false
        lateinit var timeout: Runnable
        fun finish() {
            if (finished) return
            finished = true
            main.removeCallbacks(timeout)
            probeWaiters.remove(c.id)
            val status = if (runtimes[c.id] !== rt) "off" else rt.status // cancelled meanwhile
            if (status != "registered") cancelProbe(c.id)
            done(mapOf("status" to status, "sipCode" to rt.sipCode, "error" to rt.error))
        }
        timeout = Runnable { finish() } // still trying: no answer on this transport
        probeWaiters[c.id] = {
            if (rt.status == "registered" || rt.status == "failed" || rt.status == "reconnecting" ||
                runtimes[c.id] !== rt) finish()
        }
        main.postDelayed(timeout, timeoutMs)
        probeWaiters[c.id]?.invoke()
    }

    /** Drops a tried account that was not saved (failed, or the user left). */
    fun cancelProbe(id: String) {
        val rt = runtimes[id] ?: return
        if (!rt.probe || repo.byId(id) != null) return
        destroy(id)
        probeWaiters.remove(id)?.invoke()
        pushState()
    }

    /**
     * Retry now (the status pill, Accounts): the account shows "connecting"
     * at once and the ladder starts over, so the next reset is a full rung away.
     */
    fun retryNow(id: String) {
        val rt = runtimes[id] ?: return
        if (rt.status != "registered") {
            rt.status = "registering"
            rt.rung = 0
            rt.escalation?.let(main::removeCallbacks)
            rt.escalation = null
            // A refused password gets this one try, not the ladder.
            if (Recovery.escalates(rt.sipCode)) armEscalation(rt)
            pushState()
        }
        runCatching { rt.account?.retryNow() }
    }

    // ── Connection recovery ────────────────────────────────────────────────

    /** The reconnect ladder's next step for [rt] (Recovery.LADDER_S). */
    private fun armEscalation(rt: AccountRuntime) {
        val delay = Recovery.rungDelayMs(rt.rung)
        val step = Runnable {
            rt.escalation = null
            if (runtimes[rt.cfg.id] !== rt || rt.status == "registered" || rt.status == "off") return@Runnable
            // The server answered meanwhile, and refused the account: resetting
            // again only sends the same credentials, and a PBX may lock it out.
            if (!Recovery.escalates(rt.sipCode)) return@Runnable
            EngineLog.conn("${rt.cfg.label}: still not registered after ${delay / 1000}s")
            // A reset drops every connection: with a call up, only this account retries.
            if (calls.isNotEmpty() || !flushConnections("reconnect ladder")) runCatching { rt.account?.retryNow() }
            rt.rung++
            armEscalation(rt)
        }
        rt.escalation = step
        main.postDelayed(step, delay)
    }

    private var lastFlush: Long? = null

    /** Drops every SIP connection and registers again on fresh ones; at most once per FLUSH_GAP_MS. */
    private fun flushConnections(why: String): Boolean {
        val now = SystemClock.elapsedRealtime()
        if (!sdkUp || !Recovery.flushAllowed(lastFlush, now)) return false
        lastFlush = now
        EngineLog.conn("resetting the connections: $why")
        return runCatching { Medut.network.changed() }.isSuccess
    }

    /**
     * A call push rang and no INVITE came within PUSH_INVITE_DEADLINE_MS:
     * the registration the server routes to is stale. Reset the connections,
     * unless the account registered only just now (one more period then).
     */
    private fun armPushDeadline(ac: ActiveCall, extended: Boolean = false) {
        main.postDelayed({
            if (!calls.contains(ac) || ac.sipCall != null) return@postDelayed // the INVITE came
            if (calls.any { it.sipCall != null && it.phase != Phase.INCOMING }) return@postDelayed
            val rt = ac.runtime
            val ago = if (rt.status == "registered" && rt.registeredAt > 0) SystemClock.elapsedRealtime() - rt.registeredAt else null
            when (Recovery.pushDeadline(ago, extended)) {
                Recovery.PushDeadline.EXTEND -> {
                    EngineLog.conn("no INVITE ${Recovery.PUSH_INVITE_DEADLINE_MS / 1000}s after the push, registered ${ago}ms ago: waiting once more")
                    armPushDeadline(ac, extended = true)
                }
                Recovery.PushDeadline.FLUSH -> flushConnections("no INVITE ${Recovery.PUSH_INVITE_DEADLINE_MS / 1000}s after a call push")
            }
        }, Recovery.PUSH_INVITE_DEADLINE_MS)
    }

    /**
     * The link of [ac] changed. While no audio flows the call says
     * "Reconnecting… don't hang up"; after LOST_GRACE_MS of it the call is
     * gone: it is hung up, and a call back is offered.
     */
    private fun setLink(ac: ActiveCall, link: String) {
        if (link == ac.link) return
        ac.link = link
        if (link == "ok") {
            ac.lostSince = null
            ac.lostCheck?.let(main::removeCallbacks)
            ac.lostCheck = null
        } else if (ac.lostSince == null) {
            ac.lostSince = SystemClock.elapsedRealtime()
            armLostCheck(ac, Recovery.LOST_GRACE_MS)
        }
        push()
    }

    /**
     * Hangs [ac] up once it has been silent, and not on hold, for
     * LOST_GRACE_MS. On hold the silence is the hold's: the grace starts
     * again, and runs out after the call resumes if audio still doesn't come.
     */
    private fun armLostCheck(ac: ActiveCall, delayMs: Long) {
        val check = Runnable {
            ac.lostCheck = null
            if (!calls.contains(ac) || ac.link == "ok") return@Runnable
            val now = SystemClock.elapsedRealtime()
            if (ac.phase != Phase.ACTIVE) ac.lostSince = now
            val since = ac.lostSince ?: return@Runnable
            if (!Recovery.lostTooLong(since, now)) {
                armLostCheck(ac, Recovery.LOST_GRACE_MS - (now - since))
                return@Runnable
            }
            EngineLog.conn("call ${ac.id}: no audio for ${Recovery.LOST_GRACE_MS / 1000}s, hanging up")
            hangup(ac, "no audio for ${Recovery.LOST_GRACE_MS / 1000}s")
            val who = ac.title
            notice(config.label("callLost", "The call with {name} dropped: the connection was lost.", "name" to who))
            CallNotifications.showCallLost(app, who, ac.number, config.label("callLostTitle", "Call dropped"),
                config.label("callBack", "Call back"))
        }
        ac.lostCheck = check
        main.postDelayed(check, delayMs)
    }

    private fun runtimeOf(a: Account?): AccountRuntime? =
        if (a == null) null else runtimes.values.firstOrNull { it.account === a }

    // ── SDK events ─────────────────────────────────────────────────────────

    private fun onEvent(e: MedutEvent) {
        when (e) {
            is MedutEvent.Registration -> onRegistration(e)
            is MedutEvent.MessageWaiting -> runtimeOf(e.account)?.let {
                it.mwiNew = e.newVoice
                it.mwiOld = e.oldVoice
                it.mwiUrgent = e.newUrgent
                pushState()
            }
            is MedutEvent.Message -> onMessage(e)
            is MedutEvent.Presence -> {
                presence[userPart(e.targetUri)] = e.status.name.lowercase(Locale.ROOT)
                pushState()
            }
            is MedutEvent.IncomingCall -> onIncoming(e)
            is MedutEvent.CallStateChanged -> onCallState(e)
            is MedutEvent.MediaStatsUpdate -> {
                val ac = e.call?.let(::find) ?: return
                val s = e.stats
                ac.stats = s
                val tick = Tick.of(
                    s.packetsReceived, s.mosLqRx, s.mosLq, s.jitterMs, s.txJitterMs,
                    s.lossPctRx, s.lossPct, s.packetsLostRx, s.rttMs, s.fecRecovered, s.plcConcealed,
                )
                if (tick.audio) ac.media = s
                ac.figures.add(tick, talking = ac.phase == Phase.ACTIVE)
                push()
            }
            is MedutEvent.SdpNegotiation -> e.call?.let(::find)?.let { it.crypto = e.negotiatedCrypto ?: "" }
            is MedutEvent.TransferRequest -> onTransferRequest(e)
            is MedutEvent.TransferFailed -> onTransferFailed(e)
            is MedutEvent.Network -> {
                EngineLog.conn("network ${e.stage.name.lowercase(Locale.ROOT)}${if (e.localAddress.isNotEmpty()) " ${e.localAddress}" else ""}")
                if (e.stage == NetworkStage.DOWN) dropCodes()
                // Online or not: the banner over the app.
                if (e.stage == NetworkStage.DOWN || e.stage == NetworkStage.UP) pushState()
                val ac = e.call?.let(::find) ?: return
                val link = when (e.stage) {
                    NetworkStage.CALL_MIGRATING, NetworkStage.CALL_DEFERRED, NetworkStage.CALL_ICE_STALE -> "reconnecting"
                    NetworkStage.CALL_MIGRATED, NetworkStage.CALL_MIGRATE_ACCEPTED -> "ok"
                    NetworkStage.CALL_MIGRATION_FAILED, NetworkStage.CALL_ICE_FAILED -> "weak"
                    else -> ac.link
                }
                setLink(ac, link)
            }
            is MedutEvent.QualityAlert -> {
                val ac = e.call?.let(::find) ?: return
                if (e.issue == QualityIssue.MEDIA_STALL) setLink(ac, if (e.recovering) "ok" else "weak")
            }
            is MedutEvent.Log -> if (config.debugLogging) EngineLog.conn(e.message.trim())
            is MedutEvent.SipTrace ->
                EngineLog.sip("${if (e.direction == MediaDirection.TX) "→" else "←"} ${e.transport} ${e.remoteAddress}\n${e.message}")
            else -> {}
        }
    }

    private fun onRegistration(e: MedutEvent.Registration) {
        val rt = runtimeOf(e.account) ?: return
        val was = rt.status
        rt.status = when (e.state) {
            RegistrationState.REGISTERED -> "registered"
            RegistrationState.REGISTERING -> "registering"
            RegistrationState.RECONNECTING -> "reconnecting"
            RegistrationState.FAILED -> "failed"
            else -> "off"
        }
        rt.error = e.errorText ?: ""
        rt.retryInMs = e.retryDelayMs
        EngineLog.conn("${rt.cfg.label}: ${e.state.name.lowercase(Locale.ROOT)}" +
            (if (rt.error.isNotEmpty()) " — ${rt.error}" else "") +
            (if (e.retryDelayMs > 0) " (retry ${e.retryDelayMs / 1000}s)" else ""))
        rt.sipCode = Regex("\\b([3-6]\\d\\d)\\b").find(rt.error)?.groupValues?.get(1)?.toIntOrNull() ?: 0
        when (rt.status) {
            "registered" -> {
                rt.registeredAt = SystemClock.elapsedRealtime()
                rt.rung = 0
                rt.escalation?.let(main::removeCallbacks)
                rt.escalation = null
            }
            "reconnecting", "failed" -> when {
                !Recovery.escalates(rt.sipCode) -> {
                    rt.escalation?.let(main::removeCallbacks)
                    rt.escalation = null
                }
                rt.escalation == null -> armEscalation(rt)
            }
            "off" -> {
                rt.escalation?.let(main::removeCallbacks)
                rt.escalation = null
            }
        }
        // Each refresh reports "registered" again: publish and subscribe only on arrival.
        if (rt.status in setOf("failed", "off", "reconnecting")) dropCodes(rt.cfg.id)
        if (rt.status == "registered" && was != "registered") {
            publishStatusFor(rt)
            syncSubscriptions()
        }
        probeWaiters[rt.cfg.id]?.invoke()
        syncKeepAlive()
        pushState()
    }

    private fun onMessage(e: MedutEvent.Message) {
        val rt = runtimeOf(e.account) ?: return
        val peer = EnginePolicy.peer(e.fromUri)
        history.addMessage(rt.cfg.id, peer, e.body, outgoing = false)
        if (!foreground) {
            val who = nameFor(userPart(peer))
            CallNotifications.showMessage(app, rt.cfg.id, peer, who.ifEmpty { peer }, e.body)
        }
        NativeBridge.toDart("historyChanged")
    }

    // ── Presence and your status ───────────────────────────────────────────

    private fun publishStatus() {
        for (rt in runtimes.values) if (rt.status == "registered") publishStatusFor(rt)
    }

    private fun publishStatusFor(rt: AccountRuntime) {
        val dnd = config.effectiveStatus() == "dnd"
        runCatching { rt.account?.publishPresence(if (dnd) PresenceStatus.CLOSED else PresenceStatus.OPEN) }
    }

    /** The extensions Flutter wants followed (presenceTargets in lib/core/people.dart). */
    fun setPresenceTargets(targets: List<String>) {
        presenceTargets = targets
        syncSubscriptions()
    }

    /** Follows [presenceTargets] on the default account. */
    private fun syncSubscriptions() {
        val def = repo.defaultAccount() ?: return
        val rt = runtimes[def.id] ?: return
        if (rt.status != "registered") return
        val want = presenceTargets.map { "${rt.cfg.id}|$it" }.toSet()
        for (key in subscribed.minus(want).toList()) {
            val (id, ext) = key.split('|', limit = 2)
            runtimes[id]?.let { o -> runCatching { o.account?.unsubscribePresence(uriFor(o.cfg, ext)) } }
            subscribed.remove(key)
        }
        for (key in want.minus(subscribed)) {
            runCatching { rt.account?.subscribePresence(uriFor(rt.cfg, key.substringAfter('|'))) }
            subscribed.add(key)
        }
    }

    /**
     * Status feature codes to dial (Flutter works out which, from the status
     * change): one after the other, as ordinary calls, so each PBX
     * announcement is heard. Each entry is {accountId, key, code}.
     */
    fun queueCodes(codes: List<Map<String, Any?>>) {
        for (c in codes) {
            val id = c["accountId"] as? String ?: continue
            val code = c["code"] as? String ?: continue
            codeQueue.addLast(Code(id, c["key"] as? String ?: "", code))
        }
        publishStatus()
        dialNextCode()
    }

    private fun dropCodes(line: String? = null) {
        for ((id, key) in codeQueue) {
            if (line == null || line == id) queueResult(id, key, "failed")
        }
        codeQueue.removeAll { line == null || it.id == line }
        codeCall?.let { if (line == null || it.runtime.cfg.id == line) queueResult(it.runtime.cfg.id, it.codeKey, "unknown") }
    }

    private fun queueResult(id: String, key: String, status: String) {
        NativeBridge.toDart("queueResult", mapOf("accountId" to id, "key" to key, "status" to status))
    }

    /** Dials the next waiting feature code, once no call is up. */
    private fun dialNextCode() {
        if (codeCall != null || codeQueue.isEmpty() || calls.isNotEmpty()) return
        val (id, key, code, at) = codeQueue.removeFirst()
        val fresh = SystemClock.elapsedRealtime() - at < 90_000
        val connected = fresh && runtimes[id]?.status == "registered" && runCatching { Medut.network.isUp }.getOrDefault(false)
        val ac = if (connected) dial(code, id, config.label("code_$key", key)) else null
        queueResult(id, key, EnginePolicy.queueStatus(connected, if (ac == null) "rejected" else "accepted"))
        if (ac == null) {
            dialNextCode()
            return
        }
        ac.featureCode = true
        ac.codeKey = key
        codeCall = ac
        // The PBX hangs up after its announcement; if it does not, we do.
        val backstop = Runnable { if (calls.contains(ac)) hangup(ac, "feature code still up after its announcement") }
        ac.backstop = backstop
        main.postDelayed(backstop, 20_000)
    }

    // ── Keep-alive (foreground service) ─────────────────────────────────────

    private var keepAliveShown = ""

    private fun syncKeepAlive() {
        val enabled = config.keepAlive && repo.all().any { it.enabled }
        val up = runtimes.values.count { it.status == "registered" && !it.probe }
        val title = config.label("appName", "Medut")
        val text = if (up == 0) config.label("keepAliveConnecting", "Connecting your accounts…")
        else config.label("keepAliveOn", "Ready for calls · {n} connected", "n" to "$up")
        // Registration refreshes come every few seconds: only a change is worth a re-post.
        val key = "$enabled|$title|$text"
        if (key == keepAliveShown) return
        keepAliveShown = key
        MedutService.setKeepAlive(app, enabled, title, text)
    }

    // ── Calls ──────────────────────────────────────────────────────────────

    private fun find(c: Call): ActiveCall? = calls.firstOrNull { it.sipCall === c }

    private fun byId(id: String?): ActiveCall? = if (id.isNullOrEmpty()) null else calls.firstOrNull { it.id == id }

    private fun callIdOf(c: Call): String =
        runCatching { c.info().callId }.getOrDefault("").ifEmpty { System.nanoTime().toString() }

    /** Calls the incoming-call filter turned away, until their event arrives. */
    private val refused = HashSet<Call>()

    /**
     * Whether an incoming call is turned away, and with which SIP code:
     * 480 for an account we no longer have, 603 for a blocked number, 486
     * when two calls are already up or under Do not disturb (unless a
     * favourite or a repeat caller gets through; a call turned away by Do
     * not disturb still shows as missed). Null lets it ring.
     */
    private fun refusal(call: Call, fromUri: String, displayName: String?): Int? {
        val code = refusalCode(call, fromUri, displayName) ?: return null
        refused.add(call)
        return code
    }

    private fun refusalCode(call: Call, fromUri: String, displayName: String?): Int? {
        val rt = runtimeOf(call.account) ?: return 480
        val number = userPart(EnginePolicy.peer(fromUri))
        if (config.blocked.contains(number)) {
            EngineLog.conn("blocked call from $number")
            return 603
        }
        // The push ring this INVITE takes over is the same call, not a second one.
        val ring = ringFor(call)
        if (calls.count { it !== ring } >= 2) return 486
        if (config.effectiveStatus() == "dnd") {
            if (!dndLetsThrough(number)) {
                val shown = (displayName ?: "").trim()
                val name = nameFor(number).ifEmpty { if (shown == number) "" else shown }
                history.addCall(missedRow(rt, number, name).apply { put("remote_uri", EnginePolicy.peer(fromUri)) })
                NativeBridge.toDart("historyChanged")
                // Turned away, but still a call you missed: say so.
                notifyMissed(name.ifEmpty { number })
                return 486
            }
        }
        return null
    }

    /** Under Do not disturb: a favourite or a repeat caller still rings. */
    private fun dndLetsThrough(number: String): Boolean =
        (config.letFavourites && config.favourites.any { Numbers.sameNumber(it, number) }) ||
            (config.letRepeat && history.calledRecently(number))

    private fun onIncoming(e: MedutEvent.IncomingCall) {
        val call = e.call
        // Already turned away by the filter, before Telecom was told. The SDK
        // has ended the push ring it would have taken over.
        if (refused.remove(call)) {
            forgetDeclined(call)
            ringFor(call)?.let { calls.remove(it); afterRingGone(it) }
            return
        }
        // Its push ring was declined: the SDK has rejected it.
        if (forgetDeclined(call)) return
        // No Telecom (below API 26): the same rules, applied here.
        if (!MedutAndroid.isTelecomEnabled) {
            refusal(call, e.fromUri, e.displayName)?.let { code ->
                refused.remove(call)
                runCatching { call.reject(code, if (code == 603) "Decline" else if (code == 480) "Temporarily Unavailable" else "Busy Here") }
                return
            }
        }
        val rt = runtimeOf(e.account ?: call.account) ?: return
        val number = userPart(EnginePolicy.peer(e.fromUri))
        val shown = (e.displayName ?: "").trim()
        val name = nameFor(number).ifEmpty { if (shown == number) "" else shown }

        // The INVITE a push rang for: the same call goes on ringing (or, answered
        // already, the SDK has answered it), now with the caller the INVITE names.
        val ring = boundRing(call)
        if (ring == null && pushRings().isNotEmpty()) logUnmatched(call)
        if (ring != null) {
            ring.bind(call)
            ring.runtime = rt
            ring.number = number
            ring.peer = EnginePolicy.peer(e.fromUri)
            ring.name = name.ifEmpty { ring.name }
            push()
            pushState()
            if (!ring.answerPending) armAutoAnswer(ring)
            return
        }

        val ac = ActiveCall(callIdOf(call), call, rt, true, number, name, Phase.INCOMING)
        ac.peer = EnginePolicy.peer(e.fromUri)
        calls.add(ac)
        // A second call while talking is "call waiting": the live one stays in front.
        if (focused == null) focused = ac
        if (MedutAndroid.isTelecomEnabled) {
            // Telecom says when to show it (onShowIncomingCallUi); ring anyway if it never does.
            main.postDelayed({ if (calls.contains(ac) && ac.phase == Phase.INCOMING && !ac.ringShown) showRing(ac) }, 2000)
        } else {
            showRing(ac)
        }
        push()
        pushState()
        armAutoAnswer(ac)
    }

    /** Auto-answer (not over another call). It still rings, so it can be declined. */
    private fun armAutoAnswer(ac: ActiveCall) {
        if (!config.autoAnswer || focused !== ac) return
        val r = Runnable { if (ac.phase == Phase.INCOMING && calls.contains(ac)) answer(ac) }
        ac.autoAnswer = r
        main.postDelayed(r, config.autoAnswerDelay * 1000L)
    }

    // ── Push rings: ringing before the INVITE ───────────────────────────────

    /**
     * Telecom shows a call a push announced (MedutPush.wake): ring now, with
     * the caller the push names. The same rules as for an INVITE apply; one
     * turned away is declined, and the SDK rejects its INVITE when it comes.
     */
    private fun onPushRing(key: String, payload: PushPayload) {
        if (calls.any { it.pushKey == key }) return
        val peer = EnginePolicy.peer(payload.callerUri ?: "")
        val number = userPart(peer)
        val rt = runtimeForPush(payload)
        val refuse = rt == null || calls.size >= 2 ||
            (number.isNotEmpty() && config.blocked.contains(number)) ||
            (config.effectiveStatus() == "dnd" && !dndLetsThrough(number))
        if (refuse) {
            // The INVITE meets the incoming-call filter, which records it as for any call.
            MedutTelecom.declinePushRing(key)
            rememberDeclined(payload)
            return
        }
        val shown = (payload.callerName ?: "").trim()
        val name = nameFor(number).ifEmpty { if (shown == number) "" else shown }
            .ifEmpty { if (number.isEmpty()) config.label("incomingCall", "Incoming call") else "" }
        val ac = ActiveCall(payload.callId ?: key, null, rt!!, true, number, name, Phase.INCOMING)
        ac.peer = peer
        ac.pushKey = key
        ac.pushPayload = payload
        calls.add(ac)
        if (focused == null) focused = ac
        showRing(ac)
        armPushDeadline(ac)
        pushState()
    }

    /** The account a push is for: the one it names, else the default one. */
    private fun runtimeForPush(p: PushPayload): AccountRuntime? {
        val live = runtimes.values.filter { it.account != null && !it.probe }
        p.aor?.let { aor ->
            val user = userPart(aor)
            val domain = aor.substringAfter('@', "").substringBefore(';').substringBefore('>').lowercase(Locale.ROOT)
            live.firstOrNull { it.cfg.user == user && (domain.isEmpty() || it.cfg.domain.lowercase(Locale.ROOT) == domain) }
                ?.let { return it }
        }
        return live.firstOrNull { it.cfg.isDefault } ?: live.firstOrNull()
    }

    private fun pushRings() = calls.filter { it.sipCall == null && it.pushKey != null }

    /**
     * The push ring the SDK bound [call] to. Its Telecom bridge sees the
     * INVITE first: one it did not bind is not this ring's, whatever the push
     * said (Telecom turns it away with 486 while the ring is up).
     */
    private fun boundRing(call: Call): ActiveCall? = pushRings().firstOrNull {
        MedutTelecom.callFor(Intent().putExtra(MedutTelecom.EXTRA_CALL_ID, it.pushKey)) === call
    }

    /**
     * The push ring [call] is for, before the SDK has had its say (the
     * incoming-call filter runs first): bound already, or named by its push.
     */
    private fun ringFor(call: Call): ActiveCall? =
        boundRing(call) ?: pushRings().firstOrNull { pushNames(it.pushPayload, call) }

    /**
     * MedutPush.matches: the push's AOR is the INVITE's account, and its
     * Call-ID the INVITE's. A field the push leaves out matches anything.
     */
    private fun pushNames(p: PushPayload?, call: Call): Boolean {
        p ?: return true
        val aor = p.aor
        val account = call.account?.aor
        if (aor != null && account != null && sipAor(aor) != sipAor(account)) return false
        val want = p.callId ?: return true
        val got = runCatching { call.info().callId }.getOrDefault("")
        return got.isEmpty() || got == want
    }

    private fun sipAor(s: String) = s.trim().lowercase(Locale.ROOT).removePrefix("sips:").removePrefix("sip:")
        .substringBefore(';').substringBefore('>')

    /** A push rang, and an INVITE came that it did not name: say why, for the Connection log. */
    private fun logUnmatched(call: Call) {
        val got = runCatching { call.info().callId }.getOrDefault("")
        for (ring in pushRings()) {
            val p = ring.pushPayload ?: continue
            val msg = "push ring not matched: push call_id=${p.callId ?: "-"} aor=${p.aor ?: "-"}; " +
                "INVITE Call-ID=${got.ifEmpty { "-" }} account=${call.account?.aor ?: "-"}"
            Log.w(TAG, msg)
            EngineLog.conn(msg)
        }
    }

    /** Push rings declined before their INVITE, which the SDK rejects when it comes. */
    private val declinedRings = mutableListOf<PushPayload>()

    private fun rememberDeclined(p: PushPayload) {
        declinedRings.add(p)
        main.postDelayed({ declinedRings.remove(p) }, PUSH_WAIT_MS)
    }

    private fun forgetDeclined(call: Call): Boolean {
        val p = declinedRings.firstOrNull { pushNames(it, call) } ?: return false
        declinedRings.remove(p)
        return true
    }

    /**
     * MedutFcmService: a cancel push, or a call push whose INVITE never
     * came. The SDK has ended the ring; it goes in the history as missed.
     */
    fun pushRingOver(payload: PushPayload) {
        val cancel = payload.type == PushPayload.Type.CANCEL
        val ring = pushRings().singleOrNull { ac ->
            val candidate = ac.pushPayload ?: return@singleOrNull false
            if (!cancel) return@singleOrNull candidate === payload
            val id = payload.callId
            val aor = payload.aor
            val caller = payload.callerUri
            (id == null || id == candidate.callId) &&
                (aor == null || EnginePolicy.peer(aor) == EnginePolicy.peer(candidate.aor.orEmpty())) &&
                (caller == null || EnginePolicy.peer(caller) == ac.peer)
        } ?: return
        endRing(ring, if (cancel) "cancelled" else "no INVITE")
    }

    /** A push ring ends before its INVITE: declined here ([ActiveCall.userDeclined]), cancelled or timed out. */
    private fun endRing(ac: ActiveCall, reason: String?) {
        if (!calls.contains(ac) || ac.sipCall != null) return
        if (ac.userDeclined) {
            ac.pushKey?.let(MedutTelecom::declinePushRing)
            ac.pushPayload?.let(::rememberDeclined)
        }
        finish(ac, false, reason, dev.medut.CallState.CANCELLED)
    }

    private fun applyAfterCall(ac: ActiveCall) {
        val id = ac.runtime.cfg.id
        if (calls.none { it.runtime.cfg.id == id } && deferredAccounts.remove(id)) scheduleApply()
    }

    /** A push ring dropped without a history row: the call it announced was turned away. */
    private fun afterRingGone(ac: ActiveCall) {
        applyAfterCall(ac)
        if (focused === ac) focused = calls.firstOrNull()
        push()
        pushState()
    }

    private fun missedRow(rt: AccountRuntime, number: String, name: String) = ContentValues().apply {
        put("account_id", rt.cfg.id)
        put("account_name", rt.cfg.label)
        put("number", number)
        put("name", name)
        put("direction", "incoming")
        put("result", "missed")
        put("started_at", System.currentTimeMillis())
        put("duration", 0)
    }

    /**
     * The ringtone and the incoming-call notification, once Telecom asks for
     * them. Android shows that notification as a pop-up while the phone is
     * unlocked (in Medut or any other app) and its full-screen ringing screen
     * when the phone is locked or the screen is off, so the app never opens
     * the ringing screen itself.
     */
    private fun showRing(ac: ActiveCall) {
        if (ac.ringShown || ac.phase != Phase.INCOMING) return
        ac.ringShown = true
        push()
    }

    private fun onCallState(e: MedutEvent.CallStateChanged) {
        val ac = find(e.call) ?: return
        when (e.state) {
            // "180 Ringing": the far end rings. "183 Session Progress" is early
            // media (a carrier's own tones or a message such as "switched off"):
            // still "Calling…" and no ringback over it; a 180 may follow.
            dev.medut.CallState.RINGING -> if (Numbers.farEndRinging(e.reason)) {
                ac.remoteRinging = true
                if (!ac.incoming && config.ringback && focused === ac) Ringback.start(app)
            } else {
                EngineLog.conn("early media (${e.reason}): not ringing yet")
            }
            dev.medut.CallState.ESTABLISHED -> {
                Ringback.stop()
                // Answered somewhere else (a car, a watch): the call on screen follows.
                if (focused !== ac && focused?.phase != Phase.ACTIVE && ac.phase == Phase.INCOMING) focused = ac
                val first = ac.answeredAt == 0L
                ac.info = runCatching { ac.call.info() }.getOrNull() ?: ac.info
                ac.heldForSetup = null
                if (first) initCallRoute()
                if (first) ac.answeredAt = System.currentTimeMillis()
                ac.phase = Phase.ACTIVE
                // We followed a transfer and the new party answered: the old leg goes.
                val old = ac.replaces
                ac.replaces = null
                if (old != null && calls.contains(old)) hangup(old, "replaced by the transferred call")
                if (first && config.recordingMode == "always" && ac.runtime.cfg.recordCalls && !ac.recording) toggleRecord(ac)
            }
            dev.medut.CallState.HELD -> ac.phase = Phase.HELD
            dev.medut.CallState.ENDED, dev.medut.CallState.CANCELLED, dev.medut.CallState.FAILED -> {
                // Ended from this phone, the app or not (Telecom, a headset, a watch).
                if (e.endedLocally) ac.endedLocally = true
                finish(ac, e.state == dev.medut.CallState.FAILED, e.reason, e.state)
                return
            }
            else -> {}
        }
        push()
        pushState()
    }

    private fun finish(ac: ActiveCall, failed: Boolean, reason: String?, state: dev.medut.CallState) {
        ac.info = runCatching { ac.call.info() }.getOrNull() ?: ac.info // last chance for the final SIP status
        if (!calls.remove(ac)) return
        applyAfterCall(ac)
        ac.autoAnswer?.let(main::removeCallbacks)
        ac.transfer.cancel()
        ac.backstop?.let(main::removeCallbacks)
        if (calls.none { it.phase == Phase.OUTGOING }) Ringback.stop()
        if (calls.isEmpty()) {
            routes = emptyList()
            route = "earpiece"
        }
        // Ended by the other side while recording: the SDK has already closed
        // the file but left its WAV header saying "no audio".
        if (ac.recording) toggleRecord(ac, remoteEnd = true)
        for (c in calls) {
            if (c.transferOf === ac) c.transferOf = null
            if (c.replaces === ac) c.replaces = null
        }
        // The person we were consulting hung up, declined or never answered:
        // the caller waiting on hold comes back rather than being left there.
        val waiting = ac.transferOf ?: ac.heldForSetup
        if (waiting != null && calls.contains(waiting) && !waiting.transferring && waiting.phase == Phase.HELD) resume(waiting)
        if (focused === ac) focused = calls.firstOrNull()

        if (codeCall === ac) codeCall = null
        // A feature code waiting for the line, or the next one in a row.
        if (calls.isEmpty() && codeQueue.isNotEmpty()) main.postDelayed({ dialNextCode() }, 800)
        if (ac.featureCode) {
            queueResult(ac.runtime.cfg.id, ac.codeKey, EnginePolicy.queueStatus(true, if (failed) "rejected" else "ended"))
            push()
            pushState()
            return
        }

        val answered = ac.answeredAt > 0
        val result = EnginePolicy.outcome(ac.incoming, state.name.lowercase(), answered, ac.userDeclined || ac.endedLocally)
        // Figures only from ticks that measured something, the media path only
        // if audio ever arrived: a call that never connected keeps none.
        val q = ac.figures
        val m = ac.media
        val info = ac.info
        val now = System.currentTimeMillis()
        val sipCode = info?.sipStatus?.takeIf { it > 0 }
            ?: Regex("\\b([3-6]\\d\\d)\\b").find(reason ?: "")?.groupValues?.get(1)?.toIntOrNull()
        val cfg = ac.runtime.cfg
        val row = ContentValues().apply {
            put("account_id", cfg.id)
            put("account_name", cfg.label)
            put("number", ac.number)
            put("name", ac.name)
            put("direction", if (ac.incoming) "incoming" else "outgoing")
            put("result", result)
            put("started_at", ac.createdAt)
            if (answered) put("answered_at", ac.answeredAt)
            put("ended_at", now)
            put("duration", if (answered) ((now - ac.answeredAt) / 1000).toInt() else 0)
            // mos / mos_min: what you heard; mos_rx: what the other side heard.
            q.mos?.let { put("mos", it) }
            q.mosMin?.let { put("mos_min", it) }
            q.mosThem?.let { put("mos_rx", it) }
            q.rttMs?.let { put("rtt", it) }
            q.jitterMs?.let { put("jitter", it) }
            q.lossPct?.let { put("loss", it) }
            if (m != null) {
                put("packets_lost", m.packetsLostRx)
                put("codec", m.codecName)
                put("ice", "${Quality.iceLabel(m.iceLocalType)} → ${Quality.iceLabel(m.iceRemoteType)}")
                put("remote_media", m.remoteAddress)
                put("encryption", ac.crypto.ifEmpty { if (cfg.mediaEnc == "none") "none" else cfg.mediaEnc })
            } else {
                put("codec", "")
                put("ice", "")
                put("remote_media", "")
                put("encryption", "")
            }
            put("call_id", info?.callId?.takeIf { it.isNotEmpty() } ?: ac.id)
            put("remote_uri", info?.peerUri?.takeIf { it.contains('@') } ?: ac.peer)
            put("local_uri", info?.localUri ?: "")
            info?.setupDurationMs?.takeIf { it > 0 }?.let { put("setup_ms", it) }
            put("end_reason", reason?.takeIf { it.isNotEmpty() } ?: state.name.lowercase(Locale.ROOT))
            sipCode?.let { put("sip_code", it) }
            put("ended_by", if (ac.endedLocally || ac.userDeclined) "local" else "remote")
            put("transport", cfg.transport.uppercase(Locale.ROOT))
            put("recording", ac.recordingPath)
            Recordings.wavSeconds(ac.recordingPath)?.let { put("rec_seconds", it) }
        }
        history.addCall(row)
        NativeBridge.toDart("historyChanged")
        if (result == "missed") notifyMissed(ac.title)
        if (failed && !reason.isNullOrEmpty() && foreground) notice(failureText(ac, reason, sipCode))
        push()
        pushState()
    }

    /**
     * Why a call didn't go through. An outgoing call that rang and then timed
     * out (408 / 480 / 503) was not answered; one turned away before it was
     * answered was rejected, with the status the far end gave.
     */
    private fun failureText(ac: ActiveCall, reason: String, code: Int?): String {
        if (ac.incoming || ac.answeredAt > 0 || code == null) return reason
        if (Numbers.rangOut(ac.remoteRinging, code)) return config.label("callNoAnswer", "No answer")
        val phrase = Numbers.sipStatus(reason)?.second ?: reason.replace(Regex("^\\s*$code\\b\\s*"), "")
        return config.label("callRejected", "Call rejected ({reason})", "reason" to "$code $phrase".trim())
    }

    private fun notifyMissed(latest: String) {
        val count = history.missedSince(config.activitySeenAt)
        if (count <= 0) return
        CallNotifications.showMissed(
            app, count, latest,
            if (count > 1) config.label("missedCalls", "{n} missed calls", "n" to "$count")
            else config.label("missedCall", "Missed call"),
        )
    }

    /** Flutter showed the Calls tab: the missed-call notification goes away. */
    fun missedSeen() = CallNotifications.cancelMissed(app)

    // ── Actions from the call screen, notifications, Telecom and Flutter ───

    fun action(name: String, args: Map<String, Any?> = emptyMap()) {
        val id = args["callId"] as? String
        val ac = if (id.isNullOrEmpty()) focused else (byId(id) ?: return)
        when (name) {
            "answer" -> ac?.let(::answer)
            "decline" -> ac?.let { decline(it, 603) }
            "busy" -> ac?.let { decline(it, 486) }
            "hangup" -> ac?.let { hangup(it) }
            "mute", "unmute" -> ac?.let { setMute(it, name == "mute") }
            "toggleMute" -> ac?.let { setMute(it, !it.muted) }
            "muteSpeaker", "unmuteSpeaker" -> ac?.let {
                if (it.sipCall != null) runCatching { it.call.setReceiveMuted(name == "muteSpeaker") }
                it.speakerMuted = name == "muteSpeaker"
                push()
            }
            "hold" -> ac?.let(::hold)
            "unhold" -> ac?.let(::resume)
            "route" -> {
                val id = args["routeId"] as? String
                if (id != null) selectRoute(id) else setRoute(args["route"] as? String ?: "earpiece")
            }
            "toggleSpeaker" -> toggleSpeaker()
            "record" -> ac?.let { toggleRecord(it) }
            "dtmf" -> (args["digit"] as? String)?.firstOrNull()?.let { d -> ac?.let { runCatching { it.call.sendDtmf(d) } } }
            "swap" -> swap()
            "answerWaiting" -> acceptWaiting(endCurrent = false)
            "acceptWaiting" -> acceptWaiting(endCurrent = args["endCurrent"] == true)
            "declineWaiting" -> waitingCall()?.let { decline(it, 486) }
            "completeTransfer" -> completeTransfer()
            "cancelTransfer" -> cancelTransfer()
            "transferBlind" -> (args["target"] as? String)?.let(::transferBlind)
            "transferWarm" -> (args["target"] as? String)?.let(::transferAttended)
            "addCall" -> (args["number"] as? String)?.let { dial(it, focused?.runtime?.cfg?.id, null) }
            "reply", "message" -> ac?.let {
                if (name == "reply") decline(it, 486)
                MainActivity.open(app, "chat:${it.runtime.cfg.id}:${it.peer.ifEmpty { it.number }}")
            }
        }
    }

    fun answer(ac: ActiveCall) {
        if (ac.phase != Phase.INCOMING) return
        val previous = calls.firstOrNull { it !== ac && it.phase == Phase.ACTIVE && !it.endedLocally }
        if (previous != null && !hold(previous)) return
        ac.heldForSetup = previous
        focused = ac
        val key = ac.pushKey
        if (ac.sipCall == null && key != null) {
            // No INVITE yet: the SDK answers it the moment it arrives.
            if (!MedutTelecom.answerPushRing(key)) {
                endRing(ac, "no INVITE")
                return
            }
            ac.answerPending = true
            ac.phase = Phase.OUTGOING
        } else {
            runCatching { ac.call.answer() }.onFailure {
                ac.heldForSetup = null
                if (previous != null && previous in calls) resume(previous)
                notice(config.label("callFailed", "Call failed"))
                return
            }
            // "Connecting…" until it is up, not the ringing screen (nor its ringtone).
            if (ac.phase == Phase.INCOMING) {
                ac.answerPending = true
                ac.phase = Phase.OUTGOING
            }
        }
        push()
        pushState()
    }

    // ── Call waiting ────────────────────────────────────────────────────────

    /** A second call ringing on top of one already up. */
    private fun waitingCall(): ActiveCall? =
        if (calls.none { it.phase != Phase.INCOMING }) null
        else calls.firstOrNull { it.phase == Phase.INCOMING && it !== focused }

    /**
     * Answer the call waiting: the call you are on goes on hold (Swap brings
     * it back), or with [endCurrent] it is hung up first.
     */
    private fun acceptWaiting(endCurrent: Boolean) {
        val w = waitingCall() ?: return
        EngineLog.conn("call waiting: ${if (endCurrent) "ending" else "holding"} the call and answering ${w.number}")
        if (endCurrent) {
            for (other in calls.toList()) if (other !== w) hangup(other, "end & answer")
        }
        answer(w)
    }

    private var waitingToneOn = false
    private var waitingCardTitle = ""

    /**
     * The call waiting's tone, in the call audio rather than the ringtone (the
     * phone is at your ear), and a heads-up card with Decline / Hold & answer
     * while the call screen is not in front. Followed on every change.
     */
    private fun syncWaiting() {
        val w = waitingCall()?.takeIf { it.ringShown }
        if (w != null && !waitingToneOn) CallWaitingTone.start()
        if (w == null && waitingToneOn) CallWaitingTone.stop()
        waitingToneOn = w != null
        val title = if (w == null || CallActivity.isForeground) "" else w.title
        if (title == waitingCardTitle) return
        waitingCardTitle = title
        if (title.isEmpty()) CallNotifications.cancelWaiting(app)
        else CallNotifications.showWaiting(app, title, config.label("callWaiting", "Call waiting"),
            config.label("decline", "Decline"), config.label("holdAndAnswer", "Hold & answer"))
    }

    /** The call screen came to the front or left it: the waiting card follows. */
    fun onCallScreenShown() = syncWaiting()

    fun decline(ac: ActiveCall, code: Int = 603) {
        ac.userDeclined = true
        if (ac.sipCall == null) return endRing(ac, null)
        runCatching { ac.call.reject(code, if (code == 486) "Busy Here" else "Decline") }
    }

    /** Ends [ac] from this side; [why] goes in the connection log, so every local end has a cause. */
    fun hangup(ac: ActiveCall, why: String = "hang-up button") {
        EngineLog.conn("hanging up ${ac.id}: $why")
        ac.endedLocally = true
        // Close the recording while the call still exists: once it has ended
        // the SDK has freed it.
        if (ac.recording) toggleRecord(ac)
        if (ac.phase == Phase.INCOMING || ac.sipCall == null) decline(ac) else runCatching { ac.call.hangup() }
    }

    private fun setMute(ac: ActiveCall, on: Boolean) {
        // A held call stays silent; it gets this mute back when it resumes.
        if (ac.phase != Phase.HELD) runCatching { ac.call.setMuted(on) }
        ac.muted = on
        push()
        pushState() // the floating call card shows it too
    }

    private fun hold(ac: ActiveCall): Boolean {
        if (ac.phase != Phase.ACTIVE) return false
        runCatching { ac.call.hold() }.onFailure {
            notice(config.label("holdFailed", "Could not change call hold"))
            return false
        }
        runCatching { ac.call.setMuted(true) }
        ac.phase = Phase.HELD
        push()
        pushState()
        return true
    }

    private fun resume(ac: ActiveCall) {
        val previous = calls.firstOrNull { it !== ac && it.phase == Phase.ACTIVE }
        if (previous != null && !hold(previous)) return
        runCatching { ac.call.resume() }.onFailure {
            if (previous != null && previous in calls) resume(previous)
            notice(config.label("holdFailed", "Could not change call hold"))
            return
        }
        runCatching { ac.call.setMuted(ac.muted) }
        ac.phase = Phase.ACTIVE
        focused = ac
        push()
        pushState()
    }

    private fun swap() {
        calls.firstOrNull { it !== focused && it.phase != Phase.INCOMING }?.let(::resume)
    }

    private fun toggleRecord(ac: ActiveCall, remoteEnd: Boolean = false) {
        if (!ac.recording && config.recordingMode == "off") return
        try {
            if (ac.recording) {
                if (!remoteEnd) ac.call.stopRecording()
                ac.recorder.finish()
            } else {
                val base = java.io.File(Recordings.dir(app, config), Recordings.name(ac.number, ac.name))
                ac.recorder.start(base) { ac.call.startRecording(it) }
            }
        } catch (_: Exception) {
            notice(config.label("recordingFailed", "Could not save the call recording"))
        }
        push()
    }

    // ── Audio routes ───────────────────────────────────────────────────────

    private fun kindName(k: AudioRoute.Kind) = when (k) {
        AudioRoute.Kind.SPEAKER -> "speaker"
        AudioRoute.Kind.BLUETOOTH -> "bluetooth"
        AudioRoute.Kind.WIRED_HEADSET -> "wired"
        AudioRoute.Kind.EARPIECE -> "earpiece"
    }

    private fun applyRoutes(list: List<AudioRoute>) {
        routes = list
        list.firstOrNull { it.isActive }?.let { route = kindName(it.kind) }
    }

    private fun refreshRoutes() {
        runCatching { applyRoutes(MedutAndroid.audioRoutes.list()) }
        push()
    }

    /** A headset or speaker came or went (mute comes from onCallAudioStateChanged). */
    private fun onRoutesChanged() = refreshRoutes()

    /** When a call connects: a connected headset wins, otherwise the earpiece. */
    private fun initCallRoute() {
        refreshRoutes()
        val pick = Runnable {
            if (routes.isEmpty()) refreshRoutes()
            val headset = ofKind(AudioRoute.Kind.BLUETOOTH) ?: ofKind(AudioRoute.Kind.WIRED_HEADSET)
            if (headset != null && !headset.isActive) selectRoute(headset.id)
            else if (headset == null && route == "speaker") setRoute("earpiece")
        }
        if (routes.isEmpty()) main.postDelayed(pick, 400) else pick.run()
    }

    private fun ofKind(k: AudioRoute.Kind) = routes.firstOrNull { it.kind == k }

    /** Off the loudspeaker means back to the best headset: Bluetooth, wired, then the earpiece. */
    private fun preferredNonSpeaker() =
        ofKind(AudioRoute.Kind.BLUETOOTH) ?: ofKind(AudioRoute.Kind.WIRED_HEADSET) ?: ofKind(AudioRoute.Kind.EARPIECE)

    /** One-tap speaker button (call screen and the ongoing-call notification). */
    private fun toggleSpeaker() {
        val on = route == "speaker"
        val target = if (on) preferredNonSpeaker() else ofKind(AudioRoute.Kind.SPEAKER)
        if (target != null) return selectRoute(target.id)
        // No routes enumerated yet (call just connected): plain toggle.
        route = if (on) "earpiece" else "speaker"
        push()
        runCatching { MedutAndroid.audioRoutes.setSpeakerphone(!on) }
    }

    /**
     * Route call audio to an output picked on the call screen. The SDK goes
     * through Telecom while a Telecom call is up. The route asked for is shown
     * at once; the real one comes back through the route listener.
     */
    private fun selectRoute(id: String) {
        val r = routes.firstOrNull { it.id == id }
        if (r != null) route = kindName(r.kind)
        push()
        runCatching { routes = MedutAndroid.audioRoutes.select(id) }
        push()
    }

    private fun setRoute(kind: String) {
        val k = when (kind) {
            "speaker" -> AudioRoute.Kind.SPEAKER
            "bluetooth" -> AudioRoute.Kind.BLUETOOTH
            "wired" -> AudioRoute.Kind.WIRED_HEADSET
            else -> AudioRoute.Kind.EARPIECE
        }
        ofKind(k)?.let { return selectRoute(it.id) }
        if (k == AudioRoute.Kind.SPEAKER || k == AudioRoute.Kind.EARPIECE) {
            route = kind
            push()
            runCatching { MedutAndroid.audioRoutes.setSpeakerphone(k == AudioRoute.Kind.SPEAKER) }
        }
    }

    // ── Placing calls and transfers ────────────────────────────────────────

    /** Which account places a call to [number]: the one asked for, a dial rule, the default. */
    /** No account to use: none at all, or every one turned off (say which). */
    private fun noAccountText(): String {
        val all = repo.all()
        return if (all.isNotEmpty() && all.none { it.enabled }) {
            config.label("accountsOff", "Your account is turned off. Turn it on in Settings › Accounts.")
        } else {
            config.label("noAccount", "Add a SIP account first")
        }
    }

    private fun accountFor(number: String, accountId: String?): AccountRuntime? {
        val enabled = repo.all().filter { it.enabled && runtimes[it.id]?.probe == false }.map { it.id }
        val rule = config.dialRules.firstOrNull { it.matches(number) && it.accountId in enabled }
        val id = EnginePolicy.line(accountId, rule?.accountId ?: repo.defaultAccount()?.id, enabled) ?: return null
        return runtimes[id]
    }

    /**
     * Click-to-call: a number another app handed over (a tapped `tel:` link,
     * "Call with Medut" on a selection). With "One-tap calls from links" on
     * it is called at once, or as soon as its account registers (up to 15 s:
     * a cold start, a phone just back online). False when the number belongs
     * in the keypad instead: the setting is off, no account, a call is up,
     * or there is nothing to dial.
     */
    fun callFromLink(raw: String, fromText: Boolean, oneTap: Boolean = false): Boolean {
        // No account turned on: nothing will register, the keypad says why on Call.
        if (!(oneTap || config.linkOneTap) || repo.defaultAccount() == null || calls.isNotEmpty()) return false
        // The microphone taken away since sign-in: a call would go out silent.
        // The keypad's Call asks for it first.
        if (app.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            return false
        }
        val target = Numbers.linkTarget(raw, fromText)
        if (target.isEmpty()) return false
        linkWait?.let(main::removeCallbacks)
        val since = android.os.SystemClock.elapsedRealtime()
        val wait = object : Runnable {
            override fun run() {
                val rt = accountFor(target, null)
                when {
                    calls.isNotEmpty() -> linkWait = null // a call came in meanwhile
                    rt?.status == "registered" -> {
                        linkWait = null
                        EngineLog.conn("click-to-call: calling $target")
                        if (dial(target, rt.cfg.id, null) == null) MainActivity.open(app, "dial:$target")
                    }
                    android.os.SystemClock.elapsedRealtime() - since > LINK_WAIT_MS -> {
                        linkWait = null
                        EngineLog.conn("click-to-call: not registered after ${LINK_WAIT_MS / 1000}s")
                        notice(config.label("linkNotConnected", "Not connected yet. The number is in the keypad."))
                        MainActivity.open(app, "dial:$target")
                    }
                    else -> main.postDelayed(this, 250)
                }
            }
        }
        linkWait = wait
        accountFor(target, null)?.let { if (it.status == "failed" || it.status == "reconnecting") retryNow(it.cfg.id) }
        wait.run()
        return true
    }

    private var linkWait: Runnable? = null
    private const val LINK_WAIT_MS = 15_000L

    /** Places a call; an active call is put on hold first ("Add call"). */
    fun dial(input: String, accountId: String?, name: String?): ActiveCall? {
        val rt = accountFor(input, accountId)
        val acct = rt?.account
        if (rt == null || acct == null) {
            notice(noAccountText())
            return null
        }
        if (calls.size >= 2) {
            notice(config.label("twoCallsMax", "You can have two calls at once"))
            return null
        }
        val previous = calls.firstOrNull { it.phase == Phase.ACTIVE }
        if (previous != null && !hold(previous)) return null
        return try {
            val call = acct.call(uriFor(rt.cfg, input))
            val number = userPart(input)
            val ac = ActiveCall(callIdOf(call), call, rt, false, number, name ?: nameFor(number), Phase.OUTGOING)
            ac.peer = EnginePolicy.peer(input)
            ac.heldForSetup = previous
            calls.add(ac)
            focused = ac
            push()
            pushState()
            CallActivity.open(app)
            ac
        } catch (e: Exception) {
            if (previous != null && previous in calls && previous.phase == Phase.HELD) resume(previous)
            notice("${config.label("callFailed", "Couldn't place the call")}: ${e.message}")
            null
        }
    }

    /**
     * Sends [ac]'s caller to [target] (REFER). The PBX ends our leg when it
     * takes the call; a refusal comes back as TransferFailed and the call
     * carries on. If neither happens, our leg is hung up after 20 s.
     */
    private fun refer(ac: ActiveCall, target: String) {
        transfer(ac) { ac.call.transfer(referUri(ac.runtime.cfg, target)) }
    }

    private fun transfer(ac: ActiveCall, request: () -> Unit) {
        ac.backstop?.let(main::removeCallbacks)
        ac.backstop = null
        val ticket = try {
            ac.transfer.send(request)
        } catch (e: Exception) {
            rollbackTransfer(ac)
            notice("${config.label("transferFailed", "Transfer failed")}: ${e.message}")
            return
        }
        if (!calls.contains(ac) || !ac.transfer.pending(ticket)) return
        val timer = Runnable {
            if (calls.contains(ac) && ac.transfer.pending(ticket)) hangup(ac, "transfer not confirmed in time")
        }
        ac.backstop = timer
        main.postDelayed(timer, TransferAttempt.TIMEOUT_MS)
        push()
    }

    private fun rollbackTransfer(ac: ActiveCall) {
        ac.backstop?.let(main::removeCallbacks)
        ac.backstop = null
        ac.transfer.cancel()
        if (ac.phase == Phase.HELD && calls.none { it.transferOf === ac }) resume(ac)
        push()
    }

    /** Blind transfer: the caller goes straight to [target] and we leave. */
    fun transferBlind(target: String) {
        val ac = focused ?: return
        if (target.isBlank()) return
        refer(ac, target)
    }

    /** Warm transfer: hold the caller and call [target]; Join & drop joins them. */
    fun transferAttended(target: String) {
        val original = focused ?: return
        if (target.isBlank()) return
        dial(target, original.runtime.cfg.id, null)?.transferOf = original
        push()
    }

    /**
     * Joins the held caller to the person consulted (REFER with Replaces).
     * Still ringing there: the caller is sent to that number instead, since a
     * call nobody answered cannot be replaced.
     */
    private fun completeTransfer() {
        val consult = calls.firstOrNull { it.transferOf != null } ?: return
        val original = consult.transferOf ?: return
        if (consult.phase == Phase.OUTGOING || consult.phase == Phase.INCOMING) {
            consult.heldForSetup = null
            consult.transferOf = null // its end must not take the caller off hold
            hangup(consult, "consulted party not answering; blind transfer instead")
            refer(original, consult.peer.ifEmpty { consult.number })
        } else {
            transfer(original) { original.call.attendedTransfer(consult.call) }
        }
    }

    /** "Back to caller": ends the consult call; the caller comes off hold. */
    private fun cancelTransfer() {
        calls.firstOrNull { it.transferOf != null }?.let { consult ->
            consult.transferOf?.let(::rollbackTransfer)
            hangup(consult)
        }
    }

    private fun onTransferRequest(e: MedutEvent.TransferRequest) {
        // The other side (or the PBX) moves us to another party: follow it,
        // and drop the old leg once the new one answers. The transferor waits
        // for an answer either way, so one we cannot follow is refused.
        if (e.autoFollowed) return
        val c = e.call ?: return
        val old = find(c)
        val next = if (old == null) null else runCatching { c.acceptTransfer() }.getOrNull()
        if (next == null || old == null) {
            runCatching { c.rejectTransfer() }
            return
        }
        val number = userPart(e.referToUri)
        val ac = ActiveCall(callIdOf(next), next, old.runtime, false, number, nameFor(number), Phase.OUTGOING)
        ac.peer = EnginePolicy.peer(e.referToUri)
        ac.replaces = old
        calls.add(ac)
        focused = ac
        push()
        pushState()
    }

    private fun onTransferFailed(e: MedutEvent.TransferFailed) {
        val ac = e.call?.let(::find) ?: calls.singleOrNull { it.transferring }
        if (ac != null) rollbackTransfer(ac)
        val why = e.reason.orEmpty()
        notice(config.label("transferFailed", "Transfer failed") + if (why.isEmpty()) "" else ": $why")
    }

    fun sendMessage(peer: String, body: String, accountId: String?): String? {
        val address = EnginePolicy.peer(peer)
        val rt = accountFor(address, accountId)
        val acct = rt?.account ?: return noAccountText()
        return try {
            acct.sendMessage(uriFor(rt.cfg, address), body)
            history.addMessage(rt.cfg.id, address, body, outgoing = true)
            NativeBridge.toDart("historyChanged")
            null
        } catch (e: Exception) {
            e.message ?: e.toString()
        }
    }

    // ── Names and numbers ──────────────────────────────────────────────────

    /** A Team name, else the phone's contact for [number] ('' when none). */
    fun nameFor(number: String): String {
        config.watched.firstOrNull { it.second == number }?.let { return it.first }
        names[number]?.let { return it }
        val found = try {
            val uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number))
            app.contentResolver.query(uri, arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) c.getString(0) ?: "" else ""
            } ?: ""
        } catch (_: Exception) {
            "" // no contacts permission
        }
        if (names.size > 200) names.clear()
        names[number] = found
        return found
    }

    fun userPart(uri: String) = Numbers.userPart(uri)

    /** What was typed, as an AOR on [cfg]'s domain (SipService.uriFor). */
    fun uriFor(cfg: AccountCfg, input: String) =
        Numbers.uriFor(input, cfg.domain, cfg.port, cfg.plusReplace, cfg.dialPrefix)

    private fun referUri(cfg: AccountCfg, target: String) = Numbers.referUri(uriFor(cfg, target))


    private fun notice(text: String) {
        if (mainActivityResumed) NativeBridge.toDart("notice", mapOf("text" to text))
        else Toast.makeText(app, text, Toast.LENGTH_LONG).show()
    }

    // ── Snapshot for the call screen, state for Flutter ────────────────────

    fun callerLabel(id: String, account: String, number: String, label: String) {
        val ac = calls.firstOrNull {
            it.incoming && it.id == id && it.runtime.cfg.id == account && it.number == number
        } ?: return
        ac.crmLabel = label.take(128)
        push()
    }

    private fun push() {
        syncWaiting()
        CallState.update(snapshot())
        CallBubble.sync(app)
        // Screen off at the ear, whichever screen is showing: a live call on
        // the earpiece. Off for speaker, headsets, ringing and idle.
        setProximity(calls.any { it.phase != Phase.INCOMING } && route == "earpiece")
    }

    private fun setProximity(on: Boolean) {
        if (on) {
            if (proximity?.isHeld == true) return
            val pm = app.getSystemService(Context.POWER_SERVICE) as PowerManager
            if (!pm.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)) return
            proximity = pm.newWakeLock(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, "medut:proximity").apply {
                setReferenceCounted(false)
                acquire(4 * 60 * 60 * 1000L)
            }
        } else {
            proximity?.let { if (it.isHeld) it.release() }
            proximity = null
        }
    }

    private fun fmt(v: Float, d: Int = 0) = String.format(Locale.US, "%.${d}f", v)

    /** A details row for a measured figure: "—" until measured, flagged past its target. */
    private fun figure(label: String, v: Double?, digits: Int, unit: String, target: Double): List<String> =
        if (v == null) listOf(label, "—")
        else listOfNotNull(label, fmt(v.toFloat(), digits) + unit, if (v > target) "1" else null)

    fun snapshot(): Map<String, Any?> {
        val base = mapOf<String, Any?>("dark" to config.dark, "rtl" to config.rtl)
        val f = focused ?: calls.firstOrNull() ?: return base + ("phase" to "idle")
        val other = calls.firstOrNull { it !== f }
        val s = if (config.showCallQuality) f.stats else null
        val tick = if (s == null) null else f.figures.last
        val link = f.linkNow
        var level = tick?.level ?: 0
        if (link != "ok") level = 1
        val l = config
        val w = waitingCall()
        // Call waiting: who is calling, and Decline / End & answer / Hold & answer.
        val waiting = w?.let {
            mapOf("name" to it.name, "number" to it.number, "title" to it.title,
                "text" to l.label("callWaiting", "Call waiting"),
                "decline" to l.label("decline", "Decline"),
                "endAnswer" to l.label("endAndAnswer", "End & answer"),
                "holdAnswer" to l.label("holdAndAnswer", "Hold & answer"))
        }
        // The other call, on hold (with how long it has been on), or the transfer to complete.
        val second: Map<String, Any?>? = other?.takeIf { it !== w && it.phase != Phase.INCOMING }?.let {
            when {
                f.transferOf === it -> mapOf("name" to it.title,
                    "text" to "${it.title} · ${l.label("onHold", "On hold")}",
                    "label" to l.label("complete", "Complete"), "action" to "completeTransfer",
                    "startedAt" to it.answeredAt)
                else -> mapOf("name" to it.title,
                    "text" to "${it.title} · ${l.label("onHold", "On hold")}",
                    "label" to l.label("swap", "Swap"), "action" to "swap",
                    "startedAt" to it.answeredAt)
            }
        }
        // A warm transfer under way: who is being consulted and whether they answered.
        val consult = calls.firstOrNull { it.transferOf != null && calls.contains(it.transferOf) }
        val transfer = consult?.let {
            val talking = it.phase == Phase.ACTIVE
            mapOf(
                "phase" to if (talking) "talking" else "calling",
                "status" to if (talking) l.label("xferConnectedTo", "Connected to {name}", "name" to it.title)
                else l.label("xferCalling", "Calling {name}…", "name" to it.title),
                "hint" to if (talking) l.label("xferHintTalking", "Join & drop connects them and you leave the call.")
                else l.label("xferHintCalling", "Your caller is on hold and can't hear this."),
                "join" to l.label("xferJoin", "Join & drop"),
                "back" to l.label("xferBack", "Back to caller"),
            )
        }
        val status = if (f.transferring) l.label("transferring", "Transferring…") else when (f.phase) {
            Phase.OUTGOING -> when {
                f.answerPending -> l.label("connecting", "Connecting…")
                f.remoteRinging -> l.label("ringing", "Ringing")
                else -> l.label("calling", "Calling…")
            }
            Phase.HELD -> l.label("onHold", "On hold")
            else -> when {
                // No audio either way: the stack is working on it.
                f.link != "ok" -> l.label("reconnectingStay", "Reconnecting… don't hang up")
                // Audio, but bad by the figures.
                link == "weak" -> l.label("poorConnection", "Poor connection")
                // Shown while recording, so it is never silent that a call is recorded.
                else -> if (f.recording) l.label("recordingNow", "This call is being recorded") else ""
            }
        }
        val cfg = f.runtime.cfg
        return base + mapOf(
            "transfer" to transfer,
            "phase" to f.phase.wire,
            "ring" to (f.phase == Phase.INCOMING && f.ringShown),
            "callId" to f.id,
            "crm" to f.crmLabel,
            "name" to f.name,
            "number" to f.number,
            "account" to "${cfg.label} · ${cfg.user}",
            "accountId" to cfg.id,
            "status" to status,
            "link" to link,
            "canRecord" to (config.recordingMode != "off" || f.recording),
            "startedAt" to f.answeredAt,
            "outgoing" to !f.incoming,
            "muted" to f.muted,
            "speakerMuted" to f.speakerMuted,
            "held" to (f.phase == Phase.HELD),
            "route" to route,
            // A picker is only worth showing when a headset is there to choose.
            "bluetooth" to routes.any { it.kind == AudioRoute.Kind.BLUETOOTH || it.kind == AudioRoute.Kind.WIRED_HEADSET },
            "routes" to routes.map {
                mapOf("id" to it.id, "kind" to kindName(it.kind),
                    "name" to it.name.ifEmpty { l.label(kindName(it.kind).let { k -> if (k == "wired") "headset" else k }, kindName(it.kind)) })
            },
            "ringtone" to config.ringtone,
            "vibrate" to config.vibrate,
            "recording" to f.recording,
            // No audio: the last scores are from before it went ("Poor 4.4"), so none.
            "mos" to (tick?.mos?.takeIf { f.link == "ok" }?.let { fmt(it.toFloat(), 1) } ?: ""),
            "mosThem" to (tick?.mosThem?.takeIf { f.link == "ok" }?.let { fmt(it.toFloat(), 1) } ?: ""),
            "encrypted" to f.crypto.isNotEmpty(),
            // 3-bar grade. "Checking…" until the first sample; a link in trouble is never better than poor.
            "qualityLevel" to level,
            "qualityWord" to if (config.showCallQuality && f.phase == Phase.ACTIVE)
                l.label(Quality.wordKey(level), Quality.wordFallback(level)) else "",
            "quality" to when {
                level >= 3 -> "good"
                level == 2 -> "fair"
                level == 1 -> "poor"
                else -> ""
            },
            // A third cell "1" marks a figure past its target (shown in red).
            "details" to if (s == null) emptyList() else listOf(
                figure(l.label("qJitter", "Jitter"), tick?.jitterMs, 0, " ms", Quality.JITTER_TARGET_MS),
                figure(l.label("qLoss", "Packet loss"), tick?.lossPct, 1, " %", Quality.LOSS_TARGET_PCT),
                figure(l.label("qRtt", "Round trip"), tick?.rttMs, 0, " ms", Quality.RTT_TARGET_MS),
                listOf(l.label("qCodec", "Codec"), "${Quality.codecLabel(s.codecName)} ${s.codecClockRate / 1000} kHz"),
                listOf(l.label("qSrtp", "Encryption"), f.crypto.ifEmpty { l.label("encNone", "None") }),
                listOf(l.label("qIce", "Network path"), Quality.iceLabel(s.iceLocalType)),
                listOf(l.label("qJbuf", "Jitter buffer"), "${s.jitterBufferMs} ms"),
                listOf(l.label("connection", "Connection"), "${cfg.transport.uppercase(Locale.ROOT)} · ${cfg.domain}"),
            ),
            "second" to second,
            "waiting" to waiting,
            // Hold and Transfer wait for the far end to answer.
            "answered" to (f.answeredAt > 0),
        )
    }

    private var statePosted = false

    /** Sends Flutter what its tabs show, once per main-loop turn at most. */
    fun pushState() {
        if (statePosted) return
        statePosted = true
        main.post {
            statePosted = false
            NativeBridge.toDart("state", state())
        }
    }

    fun state(): Map<String, Any?> = mapOf(
        "accounts" to runtimes.mapValues { (_, rt) ->
            mapOf(
                "status" to rt.status, "error" to rt.error, "sipCode" to rt.sipCode, "retryInMs" to rt.retryInMs,
                "mwiNew" to rt.mwiNew, "mwiOld" to rt.mwiOld, "mwiUrgent" to rt.mwiUrgent, "probe" to rt.probe,
            )
        },
        "calls" to calls.map {
            mapOf("id" to it.id, "accountId" to it.runtime.cfg.id, "number" to it.number, "name" to it.name,
                "incoming" to it.incoming, "phase" to it.phase.wire, "answeredAt" to it.answeredAt, "muted" to it.muted)
        },
        "focused" to focused?.id,
        "presence" to HashMap(presence),
        "version" to if (sdkUp) runCatching { Medut.version }.getOrDefault("") else "",
        // No network at all: the banner over the app.
        "online" to (!sdkUp || runCatching { Medut.network.isUp }.getOrDefault(true)),
        "connSeq" to EngineLog.seq("conn"),
        "sipSeq" to EngineLog.seq("sip"),
    )
}
