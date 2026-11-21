package com.dsikic.cluecose.core.nfc

/**
 * The NFC receiver-ID candidate ladder: the ordered identities a sensor scan
 * presents, most likely first.
 *
 *   1. `accountless`   — this install's own stable receiver ID. FIRST, so a
 *      scan of a sensor we already paired takes the very first tap (the
 *      "keep working, change nothing" contract) instead of burning rejected
 *      attempts.
 *   2. Abbott folds    — the LibreView Account ID folded the way the two
 *      Abbott apps do (the sensor was activated by the Libre app).
 *   3. `otherInstall`  — a raw 8-hex-digit little-endian receiver ID pasted
 *      from another Cluecose install's "Your receiver ID" (cross-phone
 *      Cluecose takeover).
 *
 * 1:1 of iOS `LibreDirectReader.receiverIDCandidates` (same order, same
 * sources, same dedupe). Pure + Android-framework-free so the JVM tests pin
 * the order exactly.
 */
object NfcPairLadder {

    data class Candidate(val id: Libre3ReceiverID, val source: String) {
        override fun toString() = "Candidate(${id.displayString}, $source)"
    }

    /**
     * @param own this install's accountless receiver ID (stable per install).
     * @param ownerAccountID the other app's LibreView Account ID (UUID), when
     *   known; trimmed + lowercased before folding; null/blank = not set.
     * @param ownerReceiverIdLEHex a raw little-endian receiver ID (8 hex
     *   digits) from another Cluecose install; null/blank = not set.
     */
    fun build(
        own: Libre3ReceiverID,
        ownerAccountID: String?,
        ownerReceiverIdLEHex: String?,
    ): List<Candidate> {
        val out = mutableListOf(Candidate(own, "accountless"))
        fun knownValues() = out.map { it.id.value }.toSet()
        // The account field may hold EITHER a LibreView Account UUID (fold it)
        // or — if the user pasted a Cluecose "Your receiver ID" by mistake —
        // an 8-hex raw receiver ID (use it as-is). Shape-detect so a raw value
        // never gets folded into a garbage candidate. The dedicated raw field
        // is handled separately below.
        val (account, rawFromAccountField) = shapeIdentifier(ownerAccountID)
        if (!account.isNullOrEmpty()) {
            val f3 = Libre3ReceiverID(account, Libre3ReceiverID.Derivation.FREE_STYLE_LIBRE3)
            val la = Libre3ReceiverID(account, Libre3ReceiverID.Derivation.LIBRE_BY_ABBOTT)
            if (f3.value !in knownValues()) out.add(Candidate(f3, "freeStyleLibre3"))
            if (la.value !in knownValues()) out.add(Candidate(la, "libreByAbbott"))
        }
        for (rawHex in listOfNotNull(rawFromAccountField, ownerReceiverIdLEHex?.trim())) {
            if (rawHex.isEmpty()) continue
            runCatching { Libre3ReceiverID.fromLittleEndianHex(rawHex) }
                .getOrNull()
                ?.let { if (it.value !in knownValues()) out.add(Candidate(it, "otherInstall")) }
        }
        return out
    }

    /**
     * Shapes a pasted identifier the way iOS's single settings field does:
     * an 8-hex-digit value is a RAW receiver ID (another Cluecose install's
     * "Your receiver ID") — folding it is meaningless and only burns rejected
     * taps — anything else is a LibreView Account ID (UUID) to be folded.
     *
     * @return `(accountID, rawReceiverIdLEHex)` — exactly one non-null when
     *   the input is non-blank, `(null, null)` for blank input.
     */
    fun shapeIdentifier(value: String?): Pair<String?, String?> {
        val v = value?.trim()?.lowercase().orEmpty()
        if (v.length == 8 && v.all { it.isDigit() || ('a'..'f').contains(it) }) {
            return null to v
        }
        return (if (v.isEmpty()) null else v) to null
    }
}
