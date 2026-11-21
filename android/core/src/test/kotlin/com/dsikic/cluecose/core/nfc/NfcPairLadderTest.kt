package com.dsikic.cluecose.core.nfc

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Pins the NFC receiver-ID ladder order — the "scan → keep working vs
 * takeover" contract:
 *
 *   1. own accountless ID FIRST (a scan of an already-ours sensor takes the
 *      first tap — no re-activation, no BLE-PIN rotation, nothing changes),
 *   2. the two Abbott folds of the other app's Account ID,
 *   3. a raw little-endian receiver ID from another Cluecose install.
 */
class NfcPairLadderTest {

    private val own = Libre3ReceiverID(0x12345678)
    private val otherInstallId = "d82eec8f"

    @Test
    fun ownIdIsFirstWithNoOtherFields() {
        val ladder = NfcPairLadder.build(own, null, null)
        assertEquals(listOf("accountless"), ladder.map { it.source })
        assertEquals(own, ladder[0].id)
    }

    @Test
    fun accountFoldsFollowOwnIdInOrder() {
        val ladder = NfcPairLadder.build(own, "2977dec2-492a-11ea-9702-0242ac110002", null)
        assertEquals(listOf("accountless", "freeStyleLibre3", "libreByAbbott"), ladder.map { it.source })
        assertEquals(0x1f416d8d, ladder[1].id.value)
        // 0x8356f9c7 is unsigned; compare the low 32 bits.
        assertEquals(0x8356f9c7L, ladder[2].id.value.toLong() and 0xFFFFFFFFL)
    }

    @Test
    fun rawOtherInstallIdIsLast() {
        val ladder = NfcPairLadder.build(own, null, otherInstallId)
        assertEquals(listOf("accountless", "otherInstall"), ladder.map { it.source })
        // LE parse of "d82eec8f" = 0x8FEC2ED8 (unsigned 32-bit).
        assertEquals(0x8FEC2ED8L, ladder[1].id.value.toLong() and 0xFFFFFFFFL)
    }

    @Test
    fun fullLadderKeepsOwnFirstAndRawLast() {
        val ladder = NfcPairLadder.build(own, "2977dec2-492a-11ea-9702-0242ac110002", otherInstallId)
        assertEquals(
            listOf("accountless", "freeStyleLibre3", "libreByAbbott", "otherInstall"),
            ladder.map { it.source },
        )
    }

    @Test
    fun whitespaceAnd0xPrefixAreToleratedInTheRawId() {
        val ladder = NfcPairLadder.build(own, null, " 0x d82eec8f \n")
        assertEquals("otherInstall", ladder.last().source)
        assertEquals(0x8FEC2ED8L, ladder.last().id.value.toLong() and 0xFFFFFFFFL)
    }

    @Test
    fun garbageRawIdIsDroppedSilently() {
        val ladder = NfcPairLadder.build(own, null, "not hex")
        assertEquals(listOf("accountless"), ladder.map { it.source })
    }

    @Test
    fun rawHexPastedIntoTheAccountFieldIsUsedRawNotFolded() {
        // An 8-hex-digit value in the account field is a receiver ID from
        // another Cluecose install, NOT a LibreView account — it must come
        // through as "otherInstall" (used as-is), never as Abbott folds.
        val ladder = NfcPairLadder.build(own, "d82eec8f", null)
        assertEquals(listOf("accountless", "otherInstall"), ladder.map { it.source })
        assertEquals(0x8FEC2ED8L, ladder[1].id.value.toLong() and 0xFFFFFFFFL)
    }

    @Test
    fun duplicatesAreDroppedByValue() {
        // The raw ID collides with the own ID → kept once, under "accountless".
        val ownHex = own.littleEndianHex // "78563412"
        val ladder = NfcPairLadder.build(own, null, ownHex)
        assertEquals(listOf("accountless"), ladder.map { it.source })
        // The raw ID collides with an Abbott fold (0x1f416d8d = "8d6d411f") →
        // the fold stays, the duplicate raw candidate is dropped.
        val ladder2 = NfcPairLadder.build(own, "2977dec2-492a-11ea-9702-0242ac110002", "8d6d411f")
        assertEquals(
            listOf("accountless", "freeStyleLibre3", "libreByAbbott"),
            ladder2.map { it.source },
        )
    }
}
