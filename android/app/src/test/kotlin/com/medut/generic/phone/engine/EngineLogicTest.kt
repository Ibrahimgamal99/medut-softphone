package com.medut.generic.phone.engine

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.time.LocalDateTime

/** The engine's rules, checked against the cases test/core_test.dart checks in Dart. */
class EngineLogicTest {

    @Test
    fun codecNamesAsPeopleWriteThem() {
        assertEquals("Opus", Quality.codecLabel("opus"))
        assertEquals("PCMU", Quality.codecLabel("pcmu"))
        assertEquals("G722", Quality.codecLabel("G722"))
        // The desktop's names (its SDK spells them so): one spelling in every history.
        assertEquals("prflx", Quality.iceLabel(dev.medut.IceCandidateType.PEER_REFLEXIVE))
        assertEquals("srflx", Quality.iceLabel(dev.medut.IceCandidateType.SERVER_REFLEXIVE))
    }

    @Test
    fun qualityGradeWeighsMosAndNetwork() {
        assertEquals(0, Quality.level(null, null, null, null))
        assertEquals(4, Quality.level(4.4, 40.0, 5.0, 0.0))
        // As shown: 4.27 reads "4.3", so it grades as 4.3 does.
        assertEquals(4, Quality.level(4.27, 40.0, 5.0, 0.0))
        assertEquals(3, Quality.level(4.24, 40.0, 5.0, 0.0))
        // Clean counters alone are not evidence of excellent.
        assertEquals(3, Quality.level(null, 40.0, 5.0, 0.0))
        // A good MOS on a network missing a target twice over is poor.
        assertEquals(1, Quality.level(4.4, 620.0, 5.0, 0.0))
        assertEquals(2, Quality.level(4.4, 350.0, 5.0, 0.0))
        assertEquals(2, Quality.level(3.2, null, null, null))
        // A figure misses only above its target: 300 ms, 30 ms, 1 %.
        assertEquals(4, Quality.level(4.4, 300.0, 30.0, 1.0))
        assertEquals(2, Quality.level(4.4, 40.0, 31.0, 0.0))
        assertEquals("signalChecking", Quality.wordKey(0))
        assertEquals("signalExcellent", Quality.wordKey(4))
    }

    private fun tick(
        packets: Long = 500, mosRx: Float = 4.3f, mosTx: Float = 4.2f, jitter: Float = 4f, txJitter: Float = 3f,
        loss: Float = 0.2f, lossTx: Float = 0.1f, lost: Long = 1, rtt: Float = 60f, fec: Long = 0, plc: Long = 0,
    ) = Tick.of(packets, mosRx, mosTx, jitter, txJitter, loss, lossTx, lost, rtt, fec, plc)

    @Test
    fun ticksMeasureOnlyOnceAudioAndRtcpFiguresExist() {
        val none = tick(packets = 0, mosRx = 4.41f, mosTx = 4.41f, jitter = 0f, txJitter = 0f, loss = 0f, lossTx = 0f, lost = 0, rtt = 0f)
        assertFalse(none.audio)
        assertEquals(listOf(null, null, null, null, null), listOf(none.mos, none.mosThem, none.jitterMs, none.lossPct, none.rttMs))
        assertEquals(0, none.level)
        // Audio before the first RTCP figures is not a flawless call.
        val early = tick(mosRx = 4.43f, mosTx = 4.43f, jitter = 0f, txJitter = 0f, loss = 0f, lossTx = 0f, lost = 0, rtt = 0f)
        assertTrue(early.audio)
        assertEquals(listOf(null, null, null, null), listOf(early.mos, early.mosThem, early.jitterMs, early.rttMs))
        // You hear the receive MOS, they hear the send MOS.
        val t = tick()
        assertEquals(4.3, t.mos!!, 1e-6)
        assertEquals(4.2, t.mosThem!!, 1e-6)
        assertEquals(60.0, t.rttMs!!, 1e-6)
        // Loss Opus FEC rebuilt is not heard.
        assertEquals(1.0, tick(loss = 4f, fec = 3, plc = 1).audibleLossPct!!, 1e-6)
        assertEquals(4.0, tick(loss = 4f).audibleLossPct!!, 1e-6)
    }

    @Test
    fun historyAveragesMeasuredTalkTimeTicksOnly() {
        val f = CallFigures()
        f.add(tick(packets = 0, mosRx = 4.41f, jitter = 0f, loss = 0f, lost = 0, rtt = 0f), talking = false)
        f.add(tick(mosRx = 4.43f, jitter = 0f, loss = 0f, lost = 0, rtt = 0f), talking = true)
        f.add(tick(mosRx = 4.2f, jitter = 6f, rtt = 50f), talking = true)
        f.add(tick(mosRx = 4.0f, jitter = 10f, rtt = 70f), talking = true)
        f.add(tick(mosRx = 1.5f, jitter = 200f, rtt = 900f), talking = false)
        assertEquals(4.1, f.mos!!, 1e-6)
        assertEquals(4.0, f.mosMin!!, 1e-6)
        assertEquals(8.0, f.jitterMs!!, 1e-6)
        assertEquals(60.0, f.rttMs!!, 1e-6)
        assertEquals(4.2, f.mosThem!!, 1e-6)
        assertTrue(f.audio)

        val missed = CallFigures()
        missed.add(tick(packets = 0, mosRx = 4.41f, mosTx = 4.41f, jitter = 0f, txJitter = 0f, loss = 0f, lossTx = 0f, lost = 0, rtt = 0f), talking = true)
        assertFalse(missed.audio)
        assertNull(missed.mos)
        assertNull(missed.jitterMs)
        assertNull(missed.rttMs)
        assertNull(missed.mosThem)
    }

    @Test
    fun linkIsWeakAfterTwoBadTicksInARow() {
        val f = CallFigures()
        f.add(tick(mosRx = 3.2f), talking = true)
        assertFalse(f.weak)
        f.add(tick(jitter = 60f), talking = true)
        assertTrue(f.weak)
        f.add(tick(), talking = true)
        assertFalse(f.weak)
        f.add(tick(rtt = 450f), talking = true)
        f.add(tick(loss = 4f, fec = 3, plc = 1), talking = true) // 1 % heard: not bad
        assertFalse(f.weak)
    }

    @Test
    fun dialRulesMatchPatternsAndPrefixes() {
        assertTrue(DialRule("0XXXXXXXXXX", "a").matches("010 1234 5678"))
        assertFalse(DialRule("0XXXXXXXXXX", "a").matches("0101234567"))
        assertTrue(DialRule("9", "a").matches("9123"))
        assertFalse(DialRule("9", "a").matches("123"))
    }

    @Test
    fun numbersBecomeAddressesOnTheAccountsDomain() {
        assertEquals("201@pbx.example.com", Numbers.uriFor("201", "pbx.example.com", 0, "", ""))
        assertEquals("201@pbx.example.com:5080", Numbers.uriFor("sip:201", "pbx.example.com", 5080, "", ""))
        assertEquals("sara@other.org", Numbers.uriFor("sip:sara@other.org", "pbx.example.com", 0, "", ""))
        // + becomes the international prefix, the line-out prefix only on outside numbers.
        assertEquals("900201001234567@pbx", Numbers.uriFor("+20 100 123-4567", "pbx", 0, "00", "9"))
        assertEquals("*78@pbx", Numbers.uriFor("*78", "pbx", 0, "00", "9"))
        assertEquals("201@pbx", Numbers.uriFor("201", "pbx", 0, "00", "9"))
        assertEquals("sip:202@pbx", Numbers.referUri("202@pbx"))
        assertEquals("sips:202@pbx", Numbers.referUri("sips:202@pbx"))
        assertEquals("201", Numbers.userPart("\"Sara\" <sip:201@pbx;transport=tls>"))
        assertEquals("201", Numbers.userPart("sip:201@pbx"))
        assertTrue(Numbers.sameNumber("+20 100 123 4567", "0100-123-4567"))
        assertFalse(Numbers.sameNumber("", ""))
    }

    @Test
    fun recordingsAreNamedLikeThePhonesRecorder() {
        val at = LocalDateTime.of(2026, 10, 13, 18, 24, 5)
        assertEquals("201 Sara_261013_182405.wav", Recordings.name("201", "Sara", at))
        assertEquals("201_261013_182405.wav", Recordings.name("201", "201", at))
        assertEquals("call_261013_182405.wav", Recordings.name("", "", at))
        assertEquals("a_b_261013_182405.wav", Recordings.name("a/b", "", at))
    }

    @Test
    fun anUnfinishedWavGetsItsSizesBack() {
        val f = File.createTempFile("medut", ".wav")
        try {
            // A 44-byte header saying "no data", then one second of 8 kHz 16-bit mono.
            val header = ByteArray(44)
            "RIFF".toByteArray().copyInto(header, 0)
            "WAVE".toByteArray().copyInto(header, 8)
            "fmt ".toByteArray().copyInto(header, 12)
            "data".toByteArray().copyInto(header, 36)
            fun le(v: Int, at: Int) { for (i in 0..3) header[at + i] = (v shr (8 * i) and 0xff).toByte() }
            le(16000, 28) // byte rate
            header[32] = 2 // block align
            f.writeBytes(header + ByteArray(16000))
            Recordings.repairWav(f.path)
            assertEquals(1, Recordings.wavSeconds(f.path))
            val h = f.readBytes()
            fun u32(at: Int) = (0..3).sumOf { (h[at + it].toInt() and 0xff) shl (8 * it) }
            assertEquals(16000, u32(40))
            assertEquals(36 + 16000, u32(4))
        } finally {
            f.delete()
        }
        assertNull(Recordings.wavSeconds("/nonexistent.wav"))
    }

    private fun account(extra: Map<String, Any> = emptyMap()) = AccountCfg(JSONObject(mapOf(
        "id" to "a1", "name" to "Office", "user" to "201", "domain" to "pbx.example.com",
        "transport" to "tls", "password" to "secret",
    ) + extra))

    @Test
    fun accountsReadDartsJson() {
        val a = account()
        assertEquals("201@pbx.example.com", a.aor)
        assertEquals("Office", a.label)
        // PBX presets fill the codes, and an account can override them.
        assertEquals("*78", a.code("dndOn"))
        assertEquals("*63", account(mapOf("pbx" to "3cx")).code("queueLogout"))
        assertEquals("*90", account(mapOf("codes" to JSONObject(mapOf("dndOn" to "*90")))).code("dndOn"))
        // A web link puts Opus first.
        assertEquals(listOf("alaw", "ulaw", "opus"), a.codecsFrom(listOf("alaw", "ulaw", "opus")))
        assertEquals(listOf("opus", "alaw", "ulaw"), account(mapOf("transport" to "wss")).codecsFrom(listOf("alaw", "ulaw", "opus")))
        assertEquals(listOf("X-A" to "1", "X-B" to "two: parts"), account(mapOf("headers" to "X-A: 1\nX-B: two: parts\nbad")).headerPairs())
    }

    @Test
    fun renamingAnAccountKeepsItsRegistration() {
        val config = EngineConfig(JSONObject())
        val sig = account().signature(config, "NONE")
        assertEquals(sig, account(mapOf("name" to "Home", "dialPrefix" to "9", "isDefault" to true)).signature(config, "NONE"))
        assertNotEquals(sig, account(mapOf("password" to "other")).signature(config, "NONE"))
        assertNotEquals(sig, account().signature(EngineConfig(JSONObject(mapOf("forceRelay" to true))), "NONE"))
    }

    @Test
    fun officeHoursTurnIntoDoNotDisturb() {
        val cfg = EngineConfig(JSONObject(mapOf(
            "status" to "ready", "officeHours" to true, "officeDays" to "7,1,2,3,4",
            "officeStart" to "09:00", "officeEnd" to "17:00",
        )))
        // 2026-10-14 is a Wednesday.
        assertEquals("ready", cfg.effectiveStatus(LocalDateTime.of(2026, 10, 14, 10, 0)))
        assertEquals("dnd", cfg.effectiveStatus(LocalDateTime.of(2026, 10, 14, 17, 0)))
        // Friday is not an office day here.
        assertEquals("dnd", cfg.effectiveStatus(LocalDateTime.of(2026, 10, 16, 10, 0)))
        assertEquals("available", EngineConfig(JSONObject()).effectiveStatus())
    }

    @Test
    fun labelsFillTheirPlaceholders() {
        val cfg = EngineConfig(JSONObject(mapOf("labels" to JSONObject(mapOf("missedCalls" to "{n} missed calls")))))
        assertEquals("3 missed calls", cfg.label("missedCalls", "x", "n" to "3"))
        assertEquals("Fallback", cfg.label("absent", "Fallback"))
    }

    @Test
    fun sipStatusReadsTheCodeAndPhrase() {
        assertEquals(180 to "Ringing", Numbers.sipStatus("180 Ringing"))
        assertEquals(486 to "Busy Here", Numbers.sipStatus(" 486 Busy Here "))
        assertEquals(486 to "Busy Here", Numbers.sipStatus("486 Busy Here,Q.850;cause=17"))
        assertNull(Numbers.sipStatus("Network unreachable"))
        assertNull(Numbers.sipStatus(null))
        assertNull(Numbers.sipStatus("1800 tokens"))
    }

    @Test
    fun onlyA180MeansTheFarEndRings() {
        assertTrue(Numbers.farEndRinging("180 Ringing"))
        assertTrue(Numbers.farEndRinging(null))
        assertTrue(Numbers.farEndRinging(""))
        assertFalse(Numbers.farEndRinging("183 Session Progress"))
    }

    @Test
    fun rangThenTimedOutIsNoAnswer() {
        assertTrue(Numbers.rangOut(true, 480))
        assertTrue(Numbers.rangOut(true, 408))
        assertTrue(Numbers.rangOut(true, 503))
        assertFalse(Numbers.rangOut(false, 480))
        assertFalse(Numbers.rangOut(true, 486))
        assertFalse(Numbers.rangOut(true, 603))
    }

    @Test
    fun aTelLinkGivesItsNumber() {
        assertEquals("+201001234567", Numbers.linkTarget("+20 100 123-4567", fromText = false))
        assertEquals("201", Numbers.linkTarget("201;phone-context=example.com", fromText = false))
        assertEquals("201", Numbers.linkTarget("//201,,5", fromText = false))
        assertEquals("0100", Numbers.linkTarget("\u0660\u0661\u0660\u0660", fromText = false))
        assertEquals("01234", Numbers.linkTarget("\u06F0\u06F1\u06F2\u06F3\u06F4", fromText = false))
    }

    @Test
    fun aSelectionGivesItsFirstNumber() {
        assertEquals("+201001234567", Numbers.linkTarget("Call Sara on +20 (100) 123-4567 today", fromText = true))
        assertEquals("201", Numbers.linkTarget("room 7, ext. 201", fromText = true))
        assertEquals("", Numbers.linkTarget("no number here", fromText = true))
        assertEquals("", Numbers.linkTarget("page 12", fromText = true))
    }

    @Test
    fun theReconnectLadderStretchesAndStays() {
        assertEquals(listOf(20_000L, 45_000L, 120_000L, 300_000L, 300_000L, 300_000L),
            (0..5).map { Recovery.rungDelayMs(it) })
        assertEquals(20_000L, Recovery.rungDelayMs(-1))
    }

    @Test
    fun connectionResetsAreSpacedOut() {
        assertTrue(Recovery.flushAllowed(null, 1_000))
        assertFalse(Recovery.flushAllowed(10_000, 24_999))
        assertTrue(Recovery.flushAllowed(10_000, 25_000))
    }

    @Test
    fun aWrongPasswordIsNotRetriedHarder() {
        assertFalse(Recovery.escalates(401))
        assertFalse(Recovery.escalates(403))
        assertFalse(Recovery.escalates(404))
        assertTrue(Recovery.escalates(0))
        assertTrue(Recovery.escalates(408))
        assertTrue(Recovery.escalates(503))
    }

    @Test
    fun noInviteAfterAPushResetsUnlessJustRegistered() {
        assertEquals(Recovery.PushDeadline.EXTEND, Recovery.pushDeadline(2_000, extended = false))
        assertEquals(Recovery.PushDeadline.FLUSH, Recovery.pushDeadline(2_000, extended = true))
        assertEquals(Recovery.PushDeadline.FLUSH, Recovery.pushDeadline(30_000, extended = false))
        assertEquals(Recovery.PushDeadline.FLUSH, Recovery.pushDeadline(null, extended = false))
    }

    @Test
    fun aCallWithNoAudioForAMinuteIsGone() {
        assertFalse(Recovery.lostTooLong(null, 100_000))
        assertFalse(Recovery.lostTooLong(50_000, 109_999))
        assertTrue(Recovery.lostTooLong(50_000, 110_000))
    }

    @Test
    fun theLogKeepsNamesButNeverSecrets() {
        val out = EngineLog.redact("Authorization: Digest username=\"201\", nonce=\"abc123\", response=\"d41d8cd98f00\"")
        assertTrue(out.contains("username=\"201\""))
        assertTrue(out.contains("response=\"***\""))
        assertFalse(out.contains("d41d8cd98f00"))
        assertFalse(out.contains("abc123"))
        assertEquals("password=***;user=201", EngineLog.redact("password=hunter2;user=201"))
        assertEquals("<sip:201@pbx;pn-provider=fcm;pn-prid=***;pn-param=medut>",
            EngineLog.redact("<sip:201@pbx;pn-provider=fcm;pn-prid=dQw4w9WgXcQ:APA91bH-x_y;pn-param=medut>"))
        assertEquals("password=*** user=201", EngineLog.redact("password=ab,cd user=201"))
        assertEquals("{\"password\": \"***\", \"user\": \"201\"}",
            EngineLog.redact("{\"password\": \"two words, and a comma\", \"user\": \"201\"}"))
        assertEquals("Authorization: Bearer ***", EngineLog.redact("Authorization: Bearer abcdefghijkl"))
        assertEquals("Office: registered", EngineLog.redact("Office: registered"))
    }

    @Test
    fun numbersStayInOrderInRightToLeftText() {
        val lri = "\u2066"; val pdi = "\u2069"
        assertEquals("$lri+201001234567$pdi", Numbers.ltrNumbers("+201001234567"))
        assertEquals("Sara · $lri+20 100 123 4567$pdi", Numbers.ltrNumbers("Sara · +20 100 123 4567"))
        assertEquals("1004", Numbers.ltrNumbers("1004"))
        assertEquals("$lri*43$pdi", Numbers.ltrNumbers("*43"))
        assertEquals("$lri*72*1002#$pdi", Numbers.ltrNumbers("*72*1002#"))
        assertEquals("DND $lri*78$pdi / $lri*79$pdi", Numbers.ltrNumbers("DND *78 / *79"))
        assertEquals("Omar (Sales) · 1004", Numbers.ltrNumbers("Omar (Sales) · 1004"))
        assertEquals("سارة", Numbers.ltrNumbers("سارة"))
    }

    @Test
    fun initialsSkipBrackets() {
        assertEquals("SO", com.medut.generic.phone.call.initialsOf("(Sales) Omar"))
        assertEquals("SA", com.medut.generic.phone.call.initialsOf("Sara Ahmed"))
        assertEquals("67", com.medut.generic.phone.call.initialsOf("+201001234567"))
        assertEquals("?", com.medut.generic.phone.call.initialsOf("()"))
    }
}
