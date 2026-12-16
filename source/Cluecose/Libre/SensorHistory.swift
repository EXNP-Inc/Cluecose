//
//  SensorHistory.swift
//  Cluecose
//
//  AIF-69 — the pairing-history record: the last 5 paired sensor serials,
//  newest first, capped at 5, deduplicated.
//
//  Design rules (product contract O1–O5, M1, M3):
//    • Written ONLY on a genuine pairing success (LibreDirectReader.nfcPair →
//      connectAndAuthorize(allowCached: false) success) — never on
//      reconnect/resume/relaunch, never in demo mode.
//    • Display-only metadata: never consulted for pairing, identity, or
//      permissions (no auto-pair, no "was seen before" behavior).
//    • Never holds secrets: serial strings + schema fields only.
//    • Survives Forget untouched; forget() must not touch this record.
//    • Missing / malformed / invalid records degrade to an empty list — no
//      crash, no fabricated entries.
//
//  Persistence: one UserDefaults key holding the JSON record. The app's UserDefaults
//  (app domain) is already in the standard iCloud/device-backup domain — no
//  entitlement changes needed. KVS/CloudKit are documented as the alternative in
//  docs/restore-sensor-history.md (owner-provisioning blocker: no CloudKit/KVS
//  entitlement in this app's provisioning profile).
//

import Foundation

// MARK: - Pure record logic (no storage, no UI — unit-testable on both platforms)

/// The versioned pairing-history record: up to 5 serials, newest first.
struct SensorHistoryRecord: Equatable, Codable {
    /// Schema version (currently 1). Bump only with a migration path.
    static let version = 1
    /// Cap: the newest 5 serials (product contract O1).
    static let limit = 5

    var serials: [String]

    init(serials: [String] = []) {
        self.serials = SensorHistoryRecord.normalize(serials)
    }

    /// Canonical form: drop blanks (after trimming), dedupe, cap at [limit],
    /// newest first. Pure — same input, same output, no storage.
    static func normalize(_ serials: [String]) -> [String] {
        var out: [String] = []
        for raw in serials {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { continue }          // blank rejected (O5)
            if out.contains(s) { continue }              // dedupe (O3)
            out.append(s)
            if out.count >= limit { break }               // cap 5 (O1)
        }
        return out
    }

    /// Append after a GENUINE pairing success (O1/O3): remove any existing
    /// occurrence (an explicit re-pair moves the serial to the top exactly
    /// once, never duplicated), insert at the front, evict past the cap.
    func appending(serial: String) -> SensorHistoryRecord {
        let s = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return self }             // blank never stored (O5)
        var list = serials
        list.removeAll { $0 == s }
        list.insert(s, at: 0)
        return SensorHistoryRecord(serials: Array(list.prefix(SensorHistoryRecord.limit)))
    }

    /// Merge a record that arrived later from a restore (O9/M4): newest-first
    /// union of local + restored, capped at 5. A stale restore never drops
    /// newer local entries; an empty restore is a no-op that can never
    /// clobber local history.
    func merged(with restored: SensorHistoryRecord) -> SensorHistoryRecord {
        if restored.serials.isEmpty { return self }
        return SensorHistoryRecord(serials: serials + restored.serials)
    }

    // MARK: JSON (schema: {"version": 1, "serials": ["…"]})

    private enum CodingKeys: String, CodingKey {
        case version, serials
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard version == SensorHistoryRecord.version else {
            // Unknown schema version: never guess — degrade to empty (O5).
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: c,
                debugDescription: "unsupported sensor-history version \(version)")
        }
        serials = SensorHistoryRecord.normalize(try c.decode([String].self, forKey: .serials))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(SensorHistoryRecord.version, forKey: .version)
        try c.encode(serials, forKey: .serials)
    }

    /// Parse persisted JSON. Malformed / missing / invalid input → nil (the
    /// caller treats nil as "empty, seed from the persisted pairing state").
    /// Never crashes, never fabricates entries (O5).
    static func parse(_ json: String) -> SensorHistoryRecord? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SensorHistoryRecord.self, from: data)
    }
}

// MARK: - Store (UserDefaults-backed; backup-eligible by default)

/// The persisted pairing-history store. iOS counterpart: Android keeps the
/// same record in a dedicated backup-eligible file (see
/// android/.../libre/SensorHistory.kt + the backup rules).
enum SensorHistoryStore {
    /// The single UserDefaults key. The app domain is already in the standard
    /// iCloud/device-backup domain (entitlements carry no iCloud exclusions),
    /// so this record rides native backup for free.
    static let defaultsKey = "cluecose.libre.sensorHistory"

    private static let defaults = UserDefaults.standard

    /// Load the record, or nil when absent/unparseable.
    static func load() -> SensorHistoryRecord? {
        guard let json = defaults.string(forKey: defaultsKey) else { return nil }
        return SensorHistoryRecord.parse(json)
    }

    /// Current list (empty when nothing recorded yet).
    static func current() -> SensorHistoryRecord {
        load() ?? SensorHistoryRecord()
    }

    /// Persist a record.
    static func save(_ record: SensorHistoryRecord) {
        if let data = try? JSONEncoder().encode(record),
           let json = String(data: data, encoding: .utf8) {
            defaults.set(json, forKey: defaultsKey)
        }
    }

    /// Record a genuine pairing success (the ONLY writer besides seeding and
    /// restore-merge). No-op on a blank serial — the store never accepts
    /// blank/whitespace entries (O5).
    static func recordPairing(serial: String) {
        let s = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        save(current().appending(serial: s))
    }

    /// Merge a record that arrived from a native restore (same-platform phone
    /// replacement). Newest-first union capped 5; an empty/stale restore never
    /// drops local entries. Called on app start when the loaded record differs
    /// from what was persisted at that point (e.g. iCloud backup pulled in).
    static func mergeRestored(_ restored: SensorHistoryRecord?) {
        guard let restored, !restored.serials.isEmpty else { return }
        save(current().merged(with: restored))
    }

    /// Upgrade seeding (O7): when the history record is ABSENT (malformed or
    /// never written) but a persisted current-sensor pairing state exists,
    /// seed exactly [currentSerial] — once. Never invents entries: an unpaired
    /// install stays empty; a malformed record is treated as absent and gets
    /// the same single-entry seed.
    static func seedFromCurrentPairingIfAbsent(currentSerial: String?) {
        guard load() == nil else { return }
        guard let serial = currentSerial?.trimmingCharacters(in: .whitespacesAndNewlines),
              !serial.isEmpty else { return }
        save(SensorHistoryRecord(serials: [serial]))
    }
}
