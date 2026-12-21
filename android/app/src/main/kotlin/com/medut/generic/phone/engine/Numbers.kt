package com.medut.generic.phone.engine

/** Numbers and SIP addresses, written the way lib/sip/sip_service.dart does. */
object Numbers {
    // ── Numbers in right-to-left text ──────────────────────────────────────
    // In an Arabic line "+20 100 123 4567" comes out as "4567 123 100 20+":
    // the "+", spaces and dashes take the line's direction. A left-to-right
    // isolate (U+2066 … U+2069) keeps a number whole and in order; the marks
    // are invisible.

    // Service codes too: the "*" and "#" of *43 or *72*1002# flip the same way.
    private val numberRun = Regex("[+(*#]?\\d[\\d\\s().\\-*#]*[\\d*#]|[+*#]\\d")
    private val reorderable = Regex("[+*#]\\d|\\d[*#]|\\d[\\s().\\-]+\\d")

    /** [text] with each phone number in it kept left to right; plain digits and names as they are. */
    fun ltrNumbers(text: String): String {
        if (!reorderable.containsMatchIn(text)) return text
        return numberRun.replace(text) { m -> if (reorderable.containsMatchIn(m.value)) "\u2066${m.value}\u2069" else m.value }
    }

    /** "sip:201@pbx;transport=tls" or "Sara <sip:201@pbx>" -> "201". */
    fun userPart(uri: String): String {
        var s = uri.replace(Regex("^.*<"), "").replace(Regex(">.*$"), "")
        s = s.replace(Regex("^sips?:"), "")
        val at = s.indexOf('@')
        return if (at > 0) s.substring(0, at) else s
    }

    /**
     * What was typed, as an AOR on [domain]: a SIP address is used as is;
     * anything else is a number or extension there. A leading + becomes
     * [plusReplace], and outside numbers (7+ digits) get [dialPrefix].
     */
    fun uriFor(input: String, domain: String, port: Int, plusReplace: String, dialPrefix: String): String {
        var s = input.trim().replace(Regex("^sips?:"), "")
        val user = s.substringBefore('@')
        val digits = foldDigits(user)
        if (Regex("[+0-9*#().\\s-]+").matches(digits)) s = digits + s.substring(user.length)
        if (s.contains('@')) return s
        s = s.replace(Regex("[\\s\\-().]"), "")
        if (s.startsWith("+") && plusReplace.isNotEmpty()) s = plusReplace + s.substring(1)
        // The line-out prefix is for outside numbers, not extensions or codes.
        if (dialPrefix.isNotEmpty() && Regex("^\\+?\\d{7,}$").matches(s)) s = dialPrefix + s
        return if (port > 0) "$s@$domain:$port" else "$s@$domain"
    }

    /** The Refer-To of a transfer: a full sip: URI (the SDK takes anything else for a user name). */
    fun referUri(uri: String): String =
        if (Regex("^sips?:", RegexOption.IGNORE_CASE).containsMatchIn(uri)) uri else "sip:$uri"

    /** Arabic-Indic and Persian digits as 0-9, one for one. */
    fun foldDigits(s: String): String = buildString(s.length) {
        for (c in s) append(
            when (c) {
                in '\u0660'..'\u0669' -> '0' + (c - '\u0660')
                in '\u06F0'..'\u06F9' -> '0' + (c - '\u06F0')
                else -> c
            },
        )
    }

    /** A number as written by people, as a dial string: digits, * and #, and a leading + kept. */
    fun dialString(raw: String): String {
        val s = foldDigits(raw).trim()
        val digits = s.replace(Regex("[^0-9*#]"), "")
        return if (s.startsWith("+") && digits.isNotEmpty()) "+$digits" else digits
    }

    /**
     * The number in what another app handed over. A `tel:` link's body
     * ([fromText] false) loses its parameters (`;ext=`, `;phone-context=`)
     * and pauses (`,`); a text selection gives its first number-shaped run
     * with 3 or more digits. Empty when there is nothing to dial.
     */
    fun linkTarget(raw: String, fromText: Boolean): String {
        val s = raw.trim()
        if (!fromText) return dialString(s.split(';', ',').first().trimStart('/'))
        for (m in phoneRun.findAll(s.take(500))) {
            val t = dialString(m.value)
            if (t.count { it in '0'..'9' } >= 3) return t
        }
        return ""
    }

    /** Digits (Arabic-Indic too), * and #, with one-line separators between them. */
    private val phoneRun = Regex(
        "\\+?[0-9\u0660-\u0669\u06F0-\u06F9*#]" +
            "(?:[0-9\u0660-\u0669\u06F0-\u06F9*# \\t\u00A0().\\-]*[0-9\u0660-\u0669\u06F0-\u06F9#])?",
    )

    /** "<code> <phrase>" of a SIP response at the start of [reason], or null. */
    fun sipStatus(reason: String?): Pair<Int, String>? {
        val m = Regex("^\\s*([1-6]\\d\\d)\\b\\s*(.*)$").find(reason ?: "") ?: return null
        // The phrase only: a Reason header's tail (",Q.850;cause=17") is not for people.
        return m.groupValues[1].toInt() to m.groupValues[2].substringBefore(',').substringBefore(';').trim()
    }

    /**
     * An outgoing call's RINGING means the far end rings when it came with
     * "180 Ringing". A "183 Session Progress" is early media only (a carrier
     * announcement rides on one). No status at all reads as ringing.
     */
    fun farEndRinging(reason: String?): Boolean = sipStatus(reason)?.first?.let { it == 180 } ?: true

    /**
     * Rang, then ended with a timeout-like status: nobody picked up. A PBX
     * whose ring time runs out sends 503 (congestion); a far end that gives
     * up sends 408 or 480. Anything else, or one that never rang, was refused.
     */
    fun rangOut(rang: Boolean, code: Int): Boolean = rang && code in setOf(408, 480, 503)

    /** The same number however it is written: the last nine digits (people.dart). */
    fun sameNumber(a: String, b: String): Boolean {
        if ('@' in a || '@' in b) return a.trim() == b.trim()
        fun tail(n: String): String {
            val d = foldDigits(n).filter { it.isDigit() }
            return if (d.length > 9) d.substring(d.length - 9) else d
        }
        val x = tail(a)
        return x.isNotEmpty() && x == tail(b)
    }
}
