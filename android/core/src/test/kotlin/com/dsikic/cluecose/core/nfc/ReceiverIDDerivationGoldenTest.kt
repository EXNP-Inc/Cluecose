package com.dsikic.cluecose.core.nfc

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Golden vectors for the two LibreView Account ID → receiver ID folds,
 * taken verbatim from LibreCRKit `protocol.md` (the DiaBLE-documented sample
 * account `2977dec2-…` — not a real one).
 *
 * These pin the "sensor paired to another app" takeover path: the sensor
 * stores the receiver ID it was activated with and answers any other ID with
 * NFC error `0xB1`, so the fold must be bit-exact with what the Abbott app
 * sent at activation time.
 */
class ReceiverIDDerivationGoldenTest {

    private val sampleAccount = "2977dec2-492a-11ea-9702-0242ac110002"

    @Test
    fun freeStyleLibre3FoldMatchesProtocolVector() {
        val v = Libre3ReceiverID.Derivation.FREE_STYLE_LIBRE3.valueForAccountID(sampleAccount)
        assertEquals(0x1f416d8d, v)
        // On the wire the value is 4-byte little-endian.
        assertEquals("8d6d411f", Libre3ReceiverID(v).littleEndianHex)
    }

    @Test
    fun libreByAbbottFoldMatchesProtocolVector() {
        val v = Libre3ReceiverID.Derivation.LIBRE_BY_ABBOTT.valueForAccountID(sampleAccount)
        // 0x8356f9c7 does not fit a Kotlin Int; compare the unsigned 32-bit value.
        assertEquals(0x8356f9c7L, v.toLong() and 0xFFFFFFFFL)
        assertEquals("c7f95683", Libre3ReceiverID(v).littleEndianHex)
    }

    @Test
    fun foldsAreCaseInsensitive() {
        for (d in Libre3ReceiverID.Derivation.entries) {
            assertEquals(
                d.valueForAccountID(sampleAccount),
                d.valueForAccountID(sampleAccount.uppercase()),
            )
        }
    }

    @Test
    fun theTwoFoldsDisagreeOnTheSampleAccount() {
        // Sanity: the two Abbott apps fold the SAME account differently, which
        // is exactly why the caller must know which app activated the sensor.
        val f3 = Libre3ReceiverID.Derivation.FREE_STYLE_LIBRE3.valueForAccountID(sampleAccount)
        val la = Libre3ReceiverID.Derivation.LIBRE_BY_ABBOTT.valueForAccountID(sampleAccount)
        org.junit.Assert.assertNotEquals(f3, la)
    }
}
