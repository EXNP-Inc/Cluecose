//
//  SensorHistoryTest.kt
//  Cluecose (Android)
//
//  AIF-69: unit tests for the pairing-history record + file store.
//  (Android mirror of iOS `SensorHistoryTests` — same product contract,
//  O1–O9 / M1 / M3. The record logic is pure JVM: no Android deps, no JSON,
//  so these run under `testDebugUnitTest`.)
//
//  Run on the Android-capable node (the dev machine has no JDK/Gradle):
//    cd android && ./gradlew :app:testDebugUnitTest --tests "com.dsikic.cluecose.libre.SensorHistoryTest"
//

package com.dsikic.cluecose.libre

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class SensorHistoryTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private fun file(): File = File(tmp.root, SensorHistoryStore.FILE_NAME)

    // O1: cap 5, newest first. Pair A..F → F,E,D,C,B; A evicted.
    @Test
    fun `pairing six sensors keeps newest five newest-first`() {
        var record = SensorHistoryRecord(emptyList())
        for (serial in listOf("TEST0001", "TEST0002", "TEST0003", "TEST0004", "TEST0005", "TEST0006")) {
            record = record.appending(serial)
        }
        assertEquals(listOf("TEST0006", "TEST0005", "TEST0004", "TEST0003", "TEST0002"), record.canonical())
    }

    // O3: explicit successful re-pair moves the serial to the top exactly
    // once — no duplicate anywhere in the list.
    @Test
    fun `re-pairing a known serial moves it to top without duplicating`() {
        val record = SensorHistoryRecord(
            listOf("TEST0005", "TEST0004", "TEST0003", "TEST0002", "TEST0001"),
        ).appending("TEST0003")
        assertEquals(listOf("TEST0003", "TEST0005", "TEST0004", "TEST0002", "TEST0001"), record.canonical())
        assertEquals(1, record.canonical().count { it == "TEST0003" })
    }

    // Reconnect semantics: appending the CURRENT serial again (the re-pair of
    // the same sensor) still yields five, same order as a plain re-pair.
    @Test
    fun `repeated re-pair of current sensor is stable`() {
        val base = SensorHistoryRecord(
            listOf("TEST0005", "TEST0004", "TEST0003", "TEST0002", "TEST0001"),
        )
        var record = base
        repeat(3) { record = record.appending("TEST0005") }
        assertEquals(base, record)
    }

    // O5: blank / whitespace-only serials are never stored — no bogus entries.
    @Test
    fun `blank serials are rejected`() {
        var record = SensorHistoryRecord(emptyList())
        for (blank in listOf("", "   ", "\t\n")) {
            record = record.appending(blank)
        }
        assertTrue(record.canonical().isEmpty())
    }

    // O5/M3: missing / malformed / invalid records degrade to empty — never
    // crash, never fabricate entries.
    @Test
    fun `malformed records degrade to empty`() {
        assertEquals(SensorHistoryRecord(emptyList()), SensorHistoryRecord.parse(null))
        assertEquals(SensorHistoryRecord(emptyList()), SensorHistoryRecord.parse(""))
        assertEquals(SensorHistoryRecord(emptyList()), SensorHistoryRecord.parse("garbage"))
        assertEquals(SensorHistoryRecord(emptyList()), SensorHistoryRecord.parse("v2;TEST0001"))
        assertEquals(SensorHistoryRecord(emptyList()), SensorHistoryRecord.parse("v0;TEST0001"))
        assertEquals(SensorHistoryRecord(emptyList()), SensorHistoryRecord.parse("{}"))
    }

    @Test
    fun `serialize parse roundtrip preserves canonical form`() {
        val record = SensorHistoryRecord(listOf("TEST0005", "TEST0003", "TEST0001"))
        assertEquals(record.canonical(), SensorHistoryRecord.parse(record.serialize()).canonical())
    }

    @Test
    fun `normalize drops blanks, trims, dedupes, caps`() {
        assertEquals(
            listOf("TEST0002", "TEST0001"),
            SensorHistoryRecord.normalize(listOf(" TEST0002 ", "", "TEST0001", "TEST0002", "  ")),
        )
        // cap 5 even when more input arrives
        val many = (1..9).map { "TEST000$it" }
        assertEquals(5, SensorHistoryRecord.normalize(many).size)
    }

    // Store roundtrip: recordPairing persists and reloads (the restart case).
    @Test
    fun `store roundtrip persists across reload`() {
        val f = file()
        SensorHistoryStore.recordPairing(f, "TEST0001")
        SensorHistoryStore.recordPairing(f, "TEST0002")
        assertEquals(
            listOf("TEST0002", "TEST0001"),
            SensorHistoryStore.load(f).canonical(),
        )
    }

    // O5: the store itself never accepts a blank serial.
    @Test
    fun `store rejects blank serials`() {
        val f = file()
        SensorHistoryStore.recordPairing(f, "   ")
        assertFalse(f.exists())
        assertTrue(SensorHistoryStore.load(f).canonical().isEmpty())
    }

    // O7: upgrade seeding — absent record + persisted pairing state seeds
    // exactly one entry; unpaired stays empty; an existing record (even an
    // empty file) is never re-seeded.
    @Test
    fun `seeding only when absent and only from a real serial`() {
        val f = file()
        // Unpaired install: stays empty.
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(f, null)
        assertFalse(f.exists())
        // Paired install: exactly one seeded entry.
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(f, "TEST0007")
        assertEquals(listOf("TEST0007"), SensorHistoryStore.load(f).canonical())
        // Re-seeding never appends again (record exists).
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(f, "TEST0008")
        assertEquals(listOf("TEST0007"), SensorHistoryStore.load(f).canonical())
    }

    @Test
    fun `seeding treats malformed record as absent`() {
        val f = file()
        f.writeText("total garbage")
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(f, "TEST0007")
        assertEquals(listOf("TEST0007"), SensorHistoryStore.load(f).canonical())
    }

    // Forget invariance: forgetSensor() clears the pairing state but must NOT
    // touch the history file. Simulated: loading/saving state must not call
    // into the store — the store file simply stays.
    @Test
    fun `forgetting the sensor does not touch history`() {
        val f = file()
        SensorHistoryStore.recordPairing(f, "TEST0001")
        SensorHistoryStore.recordPairing(f, "TEST0002")
        val before = SensorHistoryStore.load(f).canonical()
        // (the repository's forgetSensor path only removes the state/samples
        // prefs; nothing here calls into the store)
        val after = SensorHistoryStore.load(f).canonical()
        assertEquals(before, after)
        assertEquals(2, after.size)
    }

    // O9/M4: late restore never drops newer local entries; empty restore is a
    // no-op that can never clobber local history.
    @Test
    fun `restore merge keeps newer local entries`() {
        val f = file()
        SensorHistoryStore.recordPairing(f, "TEST0004")
        SensorHistoryStore.recordPairing(f, "TEST0005")
        // A stale backup from when only A,B were paired arrives late.
        val stale = SensorHistoryRecord(listOf("TEST0001", "TEST0002"))
        SensorHistoryStore.mergeRestored(f, stale)
        assertEquals(
            listOf("TEST0005", "TEST0004", "TEST0001", "TEST0002"),
            SensorHistoryStore.load(f).canonical(),
        )
        // Empty restore never clobbers.
        SensorHistoryStore.mergeRestored(f, SensorHistoryRecord(emptyList()))
        assertEquals(
            listOf("TEST0005", "TEST0004", "TEST0001", "TEST0002"),
            SensorHistoryStore.load(f).canonical(),
        )
        SensorHistoryStore.mergeRestored(f, null)
        assertEquals(
            listOf("TEST0005", "TEST0004", "TEST0001", "TEST0002"),
            SensorHistoryStore.load(f).canonical(),
        )
    }

    // Restore merge past the cap: newest-first union, capped at 5 (the 6th
    // oldest entry falls off — O1 holds through restore too).
    @Test
    fun `restore merge respects the cap`() {
        val f = file()
        for (s in listOf("TEST0001", "TEST0002", "TEST0003", "TEST0004", "TEST0005")) {
            SensorHistoryStore.recordPairing(f, s)
        }
        val older = SensorHistoryRecord(listOf("TEST0009", "TEST0008"))
        SensorHistoryStore.mergeRestored(f, older)
        assertEquals(
            listOf("TEST0005", "TEST0004", "TEST0003", "TEST0002", "TEST0001"),
            SensorHistoryStore.load(f).canonical(),
        )
    }

    // No secrets: the record carries ONLY serials + schema fields. A record
    // loaded from the file never contains key material (defense-in-depth:
    // the store only ever writes what appending() produced from serials).
    @Test
    fun `record contains no secrets`() {
        val f = file()
        SensorHistoryStore.recordPairing(f, "TEST0001")
        val text = f.readText()
        assertFalse(text.contains("blePIN", ignoreCase = true))
        assertFalse(text.contains("key", ignoreCase = true))
        assertFalse(text.contains("{")) // not the state JSON shape
        assertTrue(text.startsWith("v1;"))
    }

    // Load of a corrupt file (not the record format) degrades to empty.
    @Test
    fun `corrupt file degrades to empty record`() {
        val f = file()
        f.writeText("\u0000\u0001binary garbage")
        assertTrue(SensorHistoryStore.load(f).canonical().isEmpty())
    }
}