package com.medut.generic.phone.engine

import android.content.Context
import android.util.Log
import java.io.File
import java.time.LocalDateTime
import java.time.LocalTime
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * The two logs Settings shows: the connection log (registration, network,
 * SDK lines) and the SIP message trace. Each line gets a sequence number so
 * Flutter can fetch only what it has not seen.
 *
 * Every line is redacted before it is kept ([redact]): passwords, digest
 * answers and tokens never reach the screen, the file or a shared log.
 * Both logs are also written to `filesDir/logs/medut.log` (and one older
 * file, 1 MB each) every 2 s, so a failure with no screen up, a push at
 * night, can still be read and shared later. The file stays on the phone.
 */
object EngineLog {
    private class Ring(val max: Int) {
        val lines = ArrayDeque<String>()
        var seq = 0L // lines ever added

        fun add(line: String) {
            lines.addLast(line)
            seq++
            while (lines.size > max) lines.removeFirst()
        }

        /** Lines after [since], or all that are left when [since] is too old. */
        fun after(since: Long): List<String> {
            val missing = (seq - since).coerceAtLeast(0)
            return if (missing >= lines.size) lines.toList() else lines.toList().takeLast(missing.toInt())
        }
    }

    private const val MAX_FILE_BYTES = 1024 * 1024L
    private const val FILE = "medut.log"
    private const val OLD_FILE = "medut.log.1"

    private val conn = Ring(1000)
    private val sip = Ring(400)
    private val unwritten = StringBuilder()
    private var dir: File? = null
    private val writer = Executors.newSingleThreadScheduledExecutor { r -> Thread(r, "medut-log").apply { isDaemon = true } }

    /** At engine start: where the file goes. */
    @Synchronized
    fun init(context: Context) {
        if (dir != null) return
        dir = File(context.filesDir, "logs").apply { mkdirs() }
        writer.scheduleWithFixedDelay({ flush() }, 2, 2, TimeUnit.SECONDS)
    }

    @Synchronized
    fun conn(line: String) {
        val clean = redact(line.trimEnd())
        val t = LocalTime.now()
        conn.add(String.format(Locale.US, "%02d:%02d:%02d  %s", t.hour, t.minute, t.second, clean))
        toFile("CONN", clean)
    }

    @Synchronized
    fun sip(entry: String) {
        val clean = redact(entry.trimEnd())
        sip.add(clean)
        toFile("SIP ", clean)
    }

    private fun toFile(tag: String, text: String) {
        if (dir == null) return
        val t = LocalDateTime.now()
        unwritten.append(String.format(Locale.US, "%04d-%02d-%02d %02d:%02d:%02d.%03d %s ",
            t.year, t.monthValue, t.dayOfMonth, t.hour, t.minute, t.second, t.nano / 1_000_000, tag))
        unwritten.append(text.replace("\n", "\n    ")).append('\n')
    }

    private fun ring(kind: String) = if (kind == "sip") sip else conn

    @Synchronized
    fun seq(kind: String): Long = ring(kind).seq

    /** {seq, lines, reset}: reset when the caller must drop what it has. */
    @Synchronized
    fun read(kind: String, since: Long): Map<String, Any> {
        val r = ring(kind)
        val reset = since <= 0 || since > r.seq || r.seq - since > r.lines.size
        return mapOf("seq" to r.seq, "lines" to if (reset) r.lines.toList() else r.after(since), "reset" to reset)
    }

    /** Everything in the files, oldest first, with what is not written yet. */
    fun full(): String {
        val d = dir ?: return synchronized(this) { conn.lines.joinToString("\n") }
        runCatching { writer.submit { flush() }.get(3, TimeUnit.SECONDS) }
        return listOf(OLD_FILE, FILE).joinToString("") { File(d, it).takeIf(File::exists)?.readText() ?: "" }
    }

    /** Both logs, on screen and in the files. */
    @Synchronized
    fun clear() {
        conn.lines.clear()
        sip.lines.clear()
        conn.seq++
        sip.seq++
        unwritten.setLength(0)
        val d = dir ?: return
        writer.execute { listOf(FILE, OLD_FILE).forEach { File(d, it).delete() } }
    }

    /** Writer thread: append what is pending, moving the full file aside first. */
    private fun flush() {
        val d = dir ?: return
        val batch = synchronized(this) {
            if (unwritten.isEmpty()) return
            unwritten.toString().also { unwritten.setLength(0) }
        }
        runCatching {
            val f = File(d, FILE)
            if (f.length() + batch.length > MAX_FILE_BYTES) {
                File(d, OLD_FILE).delete()
                f.renameTo(File(d, OLD_FILE))
            }
            File(d, FILE).appendText(batch)
        }.onFailure { Log.w("MedutLog", "log write failed: ${it.message}") }
    }

    // ── Redaction ──────────────────────────────────────────────────────────

    /**
     * Each keeps the name visible (that an Authorization header was there
     * helps), never the value: a quoted one to its closing quote, commas and
     * spaces too; a bare one to a space, ; or >. pn-prid is the phone's push
     * token, in every REGISTER.
     */
    private val redactions: List<Pair<Regex, (MatchResult) -> String>> = listOf(
        Regex(
            """(password|passwd|pwd|secret|token|credential|auth_pass|turn_pass|turnpass|pass|ice-pwd|apikey|api_key|pn-prid)("?\s*[:=]\s*)"(?:[^"\\]|\\.)*"""",
            RegexOption.IGNORE_CASE,
        ) to { m -> "${m.groupValues[1]}${m.groupValues[2]}\"***\"" },
        Regex(
            """(password|passwd|pwd|secret|token|credential|auth_pass|turn_pass|turnpass|pass|ice-pwd|apikey|api_key|pn-prid)("?\s*[:=]\s*)([^\s"';})>]+)""",
            RegexOption.IGNORE_CASE,
        ) to { m -> "${m.groupValues[1]}${m.groupValues[2]}***" },
        Regex("""(Bearer|Basic)\s+[A-Za-z0-9\-._~+/=]{8,}""", RegexOption.IGNORE_CASE) to { m -> "${m.groupValues[1]} ***" },
        Regex("""(response|nonce|cnonce|opaque)="([^"]*)"""", RegexOption.IGNORE_CASE) to { m -> "${m.groupValues[1]}=\"***\"" },
        Regex("""eyJ[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]+""") to { _ -> "<jwt>" },
    )

    fun redact(text: String): String {
        var out = text
        for ((pattern, replace) in redactions) out = pattern.replace(out, replace)
        return out
    }
}
