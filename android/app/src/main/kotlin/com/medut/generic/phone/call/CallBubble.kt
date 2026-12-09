package com.medut.generic.phone.call

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView
import com.medut.generic.phone.CallSnapshot
import com.medut.generic.phone.CallState
import com.medut.generic.phone.engine.PhoneEngine
import kotlin.math.abs

/**
 * The call in a small card over other apps, while Medut itself is not on
 * screen: who and how long, a tap back to the call screen. Drag it up or
 * down; let go and it settles on the nearer side, and comes back there next
 * time. Needs "Display over other apps" (Settings › Calls asks for it) and
 * the setting on; without either, the ongoing-call notification is the way
 * back, as before. A call still ringing has its own full-screen card.
 */
object CallBubble {
    private const val PREFS = "medut_bubble"
    private val main = Handler(Looper.getMainLooper())
    private var view: LinearLayout? = null
    private var params: WindowManager.LayoutParams? = null
    private var avatar: TextView? = null
    private var line: TextView? = null
    private var shownFor = ""
    private var darkShown: Boolean? = null

    /** Whether the app may draw over others (the user's switch in system settings). */
    fun allowed(context: Context): Boolean = Settings.canDrawOverlays(context)

    /** Shows, updates or hides the card for the call now; main thread. */
    fun sync(context: Context) {
        val s = CallState.latest
        val want = PhoneEngine.config.callBubble && !PhoneEngine.foreground &&
            s.isLive && s.phase != "incoming" && allowed(context)
        if (!want) return hide(context)
        if (view != null && darkShown != s.dark) hide(context) // the theme changed: build it again
        if (view == null) show(context.applicationContext, s)
        render(s)
    }

    private fun dp(context: Context, v: Float): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, context.resources.displayMetrics).toInt()

    @SuppressLint("ClickableViewAccessibility")
    private fun show(context: Context, s: CallSnapshot) {
        val ink = Ink(s.dark)
        darkShown = s.dark
        val wm = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val size = dp(context, 40f)
        val a = TextView(context).apply {
            gravity = Gravity.CENTER
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            layoutParams = LinearLayout.LayoutParams(size, size)
        }
        val l = TextView(context).apply {
            setTextColor(ink.text)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            fontFeatureSettings = "tnum"
            maxLines = 1
            setPadding(dp(context, 10f), 0, dp(context, 6f), 0)
        }
        val card = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutDirection = View.LAYOUT_DIRECTION_LTR // the clock reads left to right
            val pad = dp(context, 6f)
            setPadding(pad, pad, dp(context, 12f), pad)
            background = GradientDrawable().apply {
                cornerRadius = dp(context, 28f).toFloat()
                setColor(ink.sheet)
                setStroke(dp(context, 1f), ink.line)
            }
            elevation = dp(context, 8f).toFloat()
            addView(a)
            addView(l)
        }
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val screen = context.resources.displayMetrics
        val p = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            if (Build.VERSION.SDK_INT >= 26) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            else @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.LEFT
            y = prefs.getInt("y", screen.heightPixels / 4)
        }
        val margin = dp(context, 8f)
        val slop = ViewConfiguration.get(context).scaledTouchSlop
        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        var dragging = false
        card.setOnTouchListener { v, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = e.rawX; downY = e.rawY; startX = p.x; startY = p.y; dragging = false
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = e.rawX - downX
                    val dy = e.rawY - downY
                    if (!dragging && (abs(dx) > slop || abs(dy) > slop)) dragging = true
                    if (dragging) {
                        p.x = startX + dx.toInt()
                        p.y = (startY + dy.toInt()).coerceIn(0, (screen.heightPixels - v.height).coerceAtLeast(0))
                        runCatching { wm.updateViewLayout(v, p) }
                    }
                }
                MotionEvent.ACTION_UP -> {
                    if (!dragging) {
                        v.performClick()
                    } else {
                        // Settle on the nearer side, and keep it for next time.
                        val right = p.x + v.width / 2 > screen.widthPixels / 2
                        p.x = if (right) screen.widthPixels - v.width - margin else margin
                        runCatching { wm.updateViewLayout(v, p) }
                        prefs.edit().putBoolean("right", right).putInt("y", p.y).apply()
                    }
                }
            }
            true
        }
        card.setOnClickListener { CallActivity.open(context) }
        // Right side by default; the real width is known once it is laid out.
        p.x = if (prefs.getBoolean("right", true)) screen.widthPixels else margin
        card.addOnLayoutChangeListener { v, _, _, _, _, _, _, _, _ ->
            if (prefs.getBoolean("right", true) && !dragging && p.x > screen.widthPixels - v.width - margin) {
                p.x = screen.widthPixels - v.width - margin
                runCatching { wm.updateViewLayout(v, p) }
            }
        }
        if (runCatching { wm.addView(card, p) }.isFailure) return
        view = card
        params = p
        avatar = a
        line = l
        main.post(tick)
    }

    private fun render(s: CallSnapshot) {
        val v = view ?: return
        val ink = Ink(s.dark)
        val a = avatar ?: return
        if (shownFor != s.title) {
            shownFor = s.title
            var h = 0L
            for (c in s.title) h = (h * 31 + c.code) and 0x7fffffffL
            val (bg, fg) = ink.avatars[(h % ink.avatars.size).toInt()]
            a.text = initialsOf(s.title)
            a.setTextColor(fg)
            a.background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(bg) }
        }
        val l = line ?: return
        val clock = s.startedAt > 0 && s.phase == "active"
        l.text = when {
            s.held -> s.label("onHold", "On hold")
            clock -> clock(s.startedAt)
            else -> s.status.ifBlank { s.label("calling", "Calling…") }
        } + if (s.muted) "  ·  ${s.label("muted", "Muted")}" else ""
        l.setTextColor(if (clock && s.link == "ok") ink.good else ink.text)
        v.contentDescription = "${s.label("returnToCall", "Return to call")}: ${s.title}"
    }

    private val tick = object : Runnable {
        override fun run() {
            if (view == null) return
            render(CallState.latest)
            main.postDelayed(this, 1000)
        }
    }

    private fun clock(startedAt: Long): String {
        val sec = ((System.currentTimeMillis() - startedAt) / 1000).coerceAtLeast(0)
        fun two(v: Long) = v.toString().padStart(2, '0')
        return if (sec >= 3600) "${sec / 3600}:${two(sec / 60 % 60)}:${two(sec % 60)}" else "${two(sec / 60)}:${two(sec % 60)}"
    }

    private fun hide(context: Context) {
        val v = view ?: return
        main.removeCallbacks(tick)
        val wm = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        runCatching { wm.removeView(v) }
        view = null
        params = null
        avatar = null
        line = null
        shownFor = ""
        darkShown = null
    }
}
