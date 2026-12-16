package com.dsikic.cluecose.libre

import java.io.File

/**
 * AIF-69 — the pairing-history record: the last 5 paired sensor serials,
 * newest first, capped at 5, deduplicated. (Android mirror of iOS
 * `Libre/SensorHistory.swift` — same semantics, different persistence:
 * Android uses a dedicated backup-eligible file, see
 * `docs/restore-sensor-history.md`.)
 *
 * Design rules (product contract O1–O5, M1, M3):
 *   • Written ONLY on a genuine pairing success (RealGlucoseRepository.
 *     nfcPairConnect — after the fresh activation is saved) — never on
 *     reconnect/resume/relaunch, never in demo mode.
 *   • Display-only metadata: never consulted for pairing, identity, or
 *     permissions (no auto-pair, no "was seen before" behavior).
 *   • Never holds secrets: serial strings + schema fields only. Kept in a
 *     SEPARATE file from the state/samples prefs (which contain the BLE PIN
 *     and the Phase-5 key) so backup extraction can scope to this one file.
 *   • Survives Forget untouched; forgetSensor() must not touch this record.
 *   • Missing / malformed / invalid records degrade to an empty list — no
 *     crash, no fabricated entries.
 *
 * Serialization is hand-rolled (one line: `v1;SERIAL1;SERIAL2;…`) instead of
 * JSON so the whole record logic stays pure-JVM unit-testable (org.json is
 * stubbed in JVM unit tests). The format is secret-free and trivially
 * parseable; a parse failure of any kind → empty record.
 */
data class SensorHistoryRecord(val serials: List<String>) {

    companion object {
        /** Schema version (currently 1). Bump only with a migration path. */
        const val VERSION = 1

        /** Cap: the newest 5 serials (product contract O1). */
        const val LIMIT = 5

        /**
         * Canonical form: drop blanks (after trimming), dedupe, cap at [LIMIT],
         * newest first. Pure — same input, same output, no storage.
         */
        fun normalize(serials: List<String>): List<String> {
            val out = mutableListOf<String>()
            for (raw in serials) {
                val s = raw.trim()
                if (s.isEmpty()) continue // blank rejected (O5)
                if (s in out) continue // dedupe (O3)
                out.add(s)
                if (out.size >= LIMIT) break // cap 5 (O1)
            }
            return out
        }

        /** Parse a persisted record string. Any malformed input → empty record. */
        fun parse(text: String?): SensorHistoryRecord {
            if (text.isNullOrBlank()) return SensorHistoryRecord(emptyList())
            val line = text.trim()
            if (!line.startsWith("v$VERSION;")) return SensorHistoryRecord(emptyList())
            val parts = line.split(";").drop(1).filter { it.isNotBlank() }
            return SensorHistoryRecord(normalize(parts))
        }
    }

    private val normalized: List<String> = normalize(serials)

    /** The canonical serial list (blanks dropped, deduped, capped, newest-first). */
    fun canonical(): List<String> = normalized

    /**
     * Append after a GENUINE pairing success (O1/O3): remove any existing
     * occurrence (an explicit re-pair moves the serial to the top exactly
     * once, never duplicated), insert at the front, evict past the cap.
     * Blank serials are a no-op (O5).
     */
    fun appending(serial: String): SensorHistoryRecord {
        val s = serial.trim()
        if (s.isEmpty()) return this
        val list = normalized.toMutableList()
        list.removeAll { it == s }
        list.add(0, s)
        return SensorHistoryRecord(list.take(LIMIT))
    }

    /**
     * Merge a record that arrived later from a restore (O9/M4): newest-first
     * union of local + restored, capped at 5. A stale restore never drops
     * newer local entries; an empty restore is a no-op that can never
     * clobber local history.
     */
    fun merged(with: SensorHistoryRecord): SensorHistoryRecord {
        if (with.normalized.isEmpty()) return this
        return SensorHistoryRecord(normalized + with.normalized)
    }

    /** Serialize: `v1;SERIAL1;SERIAL2;…` (secret-free, single line). */
    fun serialize(): String =
        "v$VERSION;" + normalized.joinToString(";")
}

/**
 * The persisted pairing-history store (Android counterpart of the iOS
 * UserDefaults-backed `SensorHistoryStore`). One dedicated file,
 * `files/sensor_history.json`-style (name kept for platform symmetry with
 * iOS; content is the `v1;…` line), scoped to backup extraction by
 * `res/xml/backup_rules.xml` + `res/xml/data_extraction_rules.xml`.
 *
 * The file lives in app-internal storage under `filesDir`, is world-
 * unreadable, and is covered by Android Auto Backup (device-to-cloud) and
 * Android 12+ device-to-device transfer when the two manifest attributes
 * include it (they do — see AndroidManifest.xml).
 */
object SensorHistoryStore {

    /** File name under `filesDir`. Scoped by the backup rules XMLs. */
    const val FILE_NAME = "sensor_history.json"

    /**
     * Load the record. Absent / unreadable / malformed → empty record (the
     * caller treats empty as "seed from the persisted pairing state").
     */
    fun load(file: File): SensorHistoryRecord {
        return try {
            if (!file.exists()) return SensorHistoryRecord(emptyList())
            SensorHistoryRecord.parse(file.readText())
        } catch (_: Exception) {
            SensorHistoryRecord(emptyList())
        }
    }

    /** Persist a record. Any write failure degrades silently (display-only). */
    fun save(file: File, record: SensorHistoryRecord) {
        try {
            file.writeText(record.serialize())
        } catch (_: Exception) {
            // Never crash over display-only metadata.
        }
    }

    /**
     * Record a genuine pairing success (the ONLY writers: this function,
     * seeding, and restore-merge). No-op on a blank serial — the store never
     * accepts blank/whitespace entries (O5).
     */
    fun recordPairing(file: File, serial: String) {
        val s = serial.trim()
        if (s.isEmpty()) return
        save(file, load(file).appending(s))
    }

    /**
     * Merge a record that arrived from a native restore (same-platform phone
     * replacement). Newest-first union capped 5; an empty/stale restore never
     * drops local entries.
     */
    fun mergeRestored(file: File, restored: SensorHistoryRecord?) {
        if (restored == null || restored.canonical().isEmpty()) return
        save(file, load(file).merged(restored))
    }

    /**
     * Upgrade seeding (O7): when the history record is ABSENT (malformed or
     * never written) but a persisted current-sensor pairing state exists,
     * seed exactly [currentSerial] — once. Never invents entries: an unpaired
     * install stays empty; a malformed record is treated as absent and gets
     * the same single-entry seed.
     */
    fun seedFromCurrentPairingIfAbsent(file: File, currentSerial: String?) {
        // A VALID record already exists (even an empty one) → never seed.
        // Malformed content is treated as absent (O7) → seed below.
        if (file.exists()) {
            val text = try {
                file.readText()
            } catch (_: Exception) {
                null
            }
            val valid = text != null &&
                text.trim().startsWith("v${SensorHistoryRecord.VERSION};")
            if (valid) return
        }
        val serial = currentSerial?.trim()
        if (serial.isNullOrEmpty()) return
        save(file, SensorHistoryRecord(listOf(serial)))
    }
}
