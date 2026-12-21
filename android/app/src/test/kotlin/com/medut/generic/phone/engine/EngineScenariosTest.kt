package com.medut.generic.phone.engine

import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.File

class EngineScenariosTest {
    @Test fun recordingFailuresAndRemoteEnd() {
        val dir = java.nio.file.Files.createTempDirectory("medut-call").toFile()
        val recording = RecordingSession()
        val file = File(dir, "call.wav")
        val pcm = ByteArray(48).apply {
            "RIFF".toByteArray().copyInto(this, 0)
            "WAVEfmt ".toByteArray().copyInto(this, 8)
            "data".toByteArray().copyInto(this, 36)
            this[28] = 4
            this[32] = 2
            this[44] = 7
        }
        try {
            runCatching { recording.start(file) { error("disk full") } }
            assertEquals("", recording.path)
            assertEquals(false, recording.active)
            repeat(2) {
                recording.start(file) { File(it).writeBytes(pcm) }
                recording.finish()
            }
            assertEquals(52L, file.length())
            assertEquals(8, file.readBytes()[40].toInt())
            assertEquals(7, file.readBytes()[48].toInt())
            recording.start(file) { File(it).writeBytes(byteArrayOf()) }
            assertEquals(true, runCatching { recording.finish() }.isFailure)
            assertEquals(file.path, recording.path)
            assertEquals(52L, file.length())
        } finally {
            dir.listFiles()?.forEach { it.delete() }
            dir.delete()
        }
    }

    @Test fun actualTransferRequestInvalidatesEarlierTicketOnFailure() {
        val transfer = TransferAttempt()
        val ticket = transfer.send {}
        assertEquals(true, transfer.pending(ticket))
        val result = runCatching { transfer.send { error("immediate SDK refusal") } }
        assertEquals(true, result.isFailure)
        assertEquals(false, transfer.waiting)
        assertEquals(false, transfer.pending(ticket))
        val interrupted = transfer.send { transfer.cancel() }
        assertEquals(false, transfer.pending(interrupted))
    }

    @Test fun sharedScenarios() {
        val cases = generateSequence(File("").absoluteFile) { it.parentFile }
            .map { File(it, "test/fixtures/engine_scenarios.tsv") }.first { it.isFile }
        for (row in cases.readLines().filter { it.isNotBlank() && !it.startsWith("#") }) {
            val (scenario, raw, expected) = row.split('\t')
            val p = raw.split(',')
            val actual = when (scenario) {
                "transfer" -> simulateTransfer(p[0], p[1].toLong())
                "history" -> EnginePolicy.outcome(p[0] == "incoming", p[1], p[2] == "1", p[3] == "1")
                "account" -> EnginePolicy.line(p[0].takeUnless { it == "-" }, p[1], p[2].split('+')) ?: "-"
                "queue" -> EnginePolicy.queueStatus(p[0] == "registered", p[1])
                "peer" -> EnginePolicy.peer(raw)
                else -> error(row)
            }
            assertEquals(row, expected, actual)
        }
    }

    private fun simulateTransfer(event: String, nowMs: Long): String {
        val transfer = TransferAttempt()
        val ticket = transfer.begin()
        if (event == "lateAccept") transfer.cancel()
        if (event == "error") transfer.cancel() else transfer.accept(ticket)
        if (event == "refused") transfer.cancel()
        if (event == "retryError") {
            transfer.begin()
            transfer.cancel()
        }
        if (nowMs >= TransferAttempt.TIMEOUT_MS && transfer.pending(ticket)) return "expired"
        return if (transfer.waiting) "waiting" else "active"
    }
}
