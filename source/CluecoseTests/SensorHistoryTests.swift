//
//  SensorHistoryTests.swift
//  CluecoseTests
//
//  AIF-69 — unit tests for the pure pairing-history record logic and the
//  UserDefaults-backed store (append/move-to-top/evict, merge union, parse
//  degradation, seeding). Synthetic serials only (contract M7).
//

import XCTest
@testable import Cluecose

final class SensorHistoryTests: XCTestCase {

    // Synthetic serials (never real sensor serials — contract M7).
    private let a = "TEST0001", b = "TEST0002", c = "TEST0003"
    private let d = "TEST0004", e = "TEST0005", f = "TEST0006"

    // MARK: - Pure record logic

    /// AC1/O1: six consecutive successful pairings of distinct serials A–F
    /// leave exactly F,E,D,C,B (cap 5, newest first, A evicted).
    func testSixPairingsKeepNewestFive() {
        var record = SensorHistoryRecord()
        for serial in [a, b, c, d, e, f] {
            record = record.appending(serial: serial)
        }
        XCTAssertEqual(record.serials, [f, e, d, c, b])
    }

    func testAppendDedupesAndMovesToTopExactlyOnce() {
        // AC3/O3: explicit successful re-pair of an existing serial moves it
        // to the top exactly once — no duplicate anywhere.
        var record = SensorHistoryRecord(serials: [b, a])
        record = record.appending(serial: a)
        XCTAssertEqual(record.serials, [a, b])
        // A second re-pair is idempotent: still exactly one occurrence.
        record = record.appending(serial: a)
        XCTAssertEqual(record.serials, [a, b])
        XCTAssertEqual(record.serials.filter { $0 == a }.count, 1)
    }

    func testAppendCapsAtFive() {
        var record = SensorHistoryRecord()
        for serial in [a, b, c, d, e, f, "TEST0007"] {
            record = record.appending(serial: serial)
        }
        XCTAssertEqual(record.serials.count, 5)
        XCTAssertEqual(record.serials.first, "TEST0007")
        XCTAssertFalse(record.serials.contains(a))
    }

    func testBlankSerialIsNeverStored() {
        // AC5/O5: the store never accepts blank/whitespace serials.
        let record = SensorHistoryRecord(serials: [a])
            .appending(serial: "   ")
            .appending(serial: "")
        XCTAssertEqual(record.serials, [a])
        let normalized = SensorHistoryRecord.normalize(["  ", "", a, " ", b])
        XCTAssertEqual(normalized, [a, b])
    }

    func testNormalizeTrimsAndDedupesAndCaps() {
        XCTAssertEqual(
            SensorHistoryRecord.normalize([" \(a) ", a, "", "  ", b, c, d, e, f, "TEST0007"]),
            [a, b, c, d, e]
        )
    }

    /// AC9/O9: merge is a newest-first union capped 5.
    func testMergeUnionNewestFirstCapped() {
        let local = SensorHistoryRecord(serials: [e, d])
        let restored = SensorHistoryRecord(serials: [c, b, a])
        XCTAssertEqual(local.merged(with: restored).serials, [e, d, c, b, a])
        // Union beyond the cap truncates to the 5 newest.
        let local2 = SensorHistoryRecord(serials: [f, e, d])
        let restored2 = SensorHistoryRecord(serials: [c, b, a])
        XCTAssertEqual(local2.merged(with: restored2).serials, [f, e, d, c, b])
        // Overlapping serials dedupe across the union.
        let local3 = SensorHistoryRecord(serials: [e, d, c])
        let restored3 = SensorHistoryRecord(serials: [c, b, a])
        XCTAssertEqual(local3.merged(with: restored3).serials, [e, d, c, b, a])
    }

    /// AC9/O9: an empty (or stale-empty) restore is a no-op — never clobbers.
    func testEmptyRestoreNeverClobbers() {
        let local = SensorHistoryRecord(serials: [e, d])
        XCTAssertEqual(local.merged(with: SensorHistoryRecord()).serials, [e, d])
        XCTAssertEqual(local.merged(with: SensorHistoryRecord()).serials, [e, d])
    }

    /// AC5/O5: malformed / missing / invalid input parses to nil (empty), no
    /// crash, no fabricated entries.
    func testParseMalformedReturnsNil() {
        XCTAssertNil(SensorHistoryRecord.parse(""))
        XCTAssertNil(SensorHistoryRecord.parse("not json at all"))
        XCTAssertNil(SensorHistoryRecord.parse("{\"version\":1}"))          // serials missing
        XCTAssertNil(SensorHistoryRecord.parse("{\"serials\":[\"TEST0001\"]}")) // version missing
        XCTAssertNil(SensorHistoryRecord.parse("{\"version\":2,\"serials\":[\"TEST0001\"]}")) // unknown version
        XCTAssertNil(SensorHistoryRecord.parse("[1,2,3]"))                  // wrong shape
        XCTAssertNil(SensorHistoryRecord.parse("{\"version\":\"one\",\"serials\":[]}"))
    }

    func testParseValidRecord() {
        let json = "{\"version\":1,\"serials\":[\"TEST0006\",\"TEST0005\"]}"
        XCTAssertEqual(SensorHistoryRecord.parse(json)?.serials, [f, e])
        // Round-trip.
        let record = SensorHistoryRecord(serials: [f, e, d])
        let data = try! JSONEncoder().encode(record)
        XCTAssertEqual(SensorHistoryRecord.parse(String(data: data, encoding: .utf8)!), record)
    }

    func testParseDropsBlankEntriesButKeepsRecord() {
        // A record with a blank entry is structurally valid; normalize drops it.
        let json = "{\"version\":1,\"serials\":[\"TEST0006\",\"  \",\"TEST0005\"]}"
        XCTAssertEqual(SensorHistoryRecord.parse(json)?.serials, [f, e])
    }

    // MARK: - Store (UserDefaults round-trips; isolated key)

    private var defaults: UserDefaults { .standard }

    override func setUp() {
        super.setUp()
        defaults.removeObject(forKey: SensorHistoryStore.defaultsKey)
    }

    override func tearDown() {
        defaults.removeObject(forKey: SensorHistoryStore.defaultsKey)
        super.tearDown()
    }

    func testStoreRecordPairingRoundTrip() {
        SensorHistoryStore.recordPairing(serial: a)
        SensorHistoryStore.recordPairing(serial: b)
        XCTAssertEqual(SensorHistoryStore.current().serials, [b, a])
        // Blank serial is a no-op (never written).
        SensorHistoryStore.recordPairing(serial: "   ")
        XCTAssertEqual(SensorHistoryStore.current().serials, [b, a])
    }

    func testStoreAbsentMalformedTreatedAsEmpty() {
        // Absent → empty.
        XCTAssertNil(SensorHistoryStore.load())
        XCTAssertEqual(SensorHistoryStore.current().serials, [])
        // Malformed → load() nil (treated as absent), current() empty.
        defaults.set("{corrupt", forKey: SensorHistoryStore.defaultsKey)
        XCTAssertNil(SensorHistoryStore.load())
        XCTAssertEqual(SensorHistoryStore.current().serials, [])
    }

    /// AC7/O7: upgrade seeding — a paired install (persisted current serial,
    /// no history record) seeds exactly [currentSerial]; an unpaired install
    /// stays empty; seeding never overwrites an existing (even malformed →
    /// absent) record twice.
    func testSeedingPairedInstall() {
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(currentSerial: a)
        XCTAssertEqual(SensorHistoryStore.load()?.serials, [a])
        // Second call is a no-op: the record exists now.
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(currentSerial: b)
        XCTAssertEqual(SensorHistoryStore.load()?.serials, [a])
    }

    func testSeedingUnpairedInstallStaysEmpty() {
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(currentSerial: nil)
        XCTAssertNil(SensorHistoryStore.load())
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(currentSerial: "  ")
        XCTAssertNil(SensorHistoryStore.load())
        XCTAssertEqual(SensorHistoryStore.current().serials, [])
    }

    func testSeedingMalformedRecordSeedsOnce() {
        // A pre-existing malformed record is treated as absent → seeded once
        // from the persisted current serial (never invented beyond that).
        defaults.set("garbage", forKey: SensorHistoryStore.defaultsKey)
        SensorHistoryStore.seedFromCurrentPairingIfAbsent(currentSerial: a)
        XCTAssertEqual(SensorHistoryStore.load()?.serials, [a])
    }

    /// AC9/O9: restore merge through the store — stale/empty restore never
    /// drops local entries; union capped 5.
    func testStoreMergeRestored() {
        SensorHistoryStore.recordPairing(serial: e)
        SensorHistoryStore.recordPairing(serial: d)
        // Local is now [d, e] (newest first). Stale restore (older serials)
        // — union, local kept first.
        SensorHistoryStore.mergeRestored(SensorHistoryRecord(serials: [c, b]))
        XCTAssertEqual(SensorHistoryStore.current().serials, [d, e, c, b])
        // Empty restore — no-op.
        SensorHistoryStore.mergeRestored(SensorHistoryRecord())
        SensorHistoryStore.mergeRestored(nil)
        XCTAssertEqual(SensorHistoryStore.current().serials, [d, e, c, b])
    }

    /// AC10/O10: Forget must not touch the history record — the store API has
    /// no forget path at all (verified by construction); this pins the record
    /// against an unrelated UserDefaults mutation.
    func testForgetLeavesHistoryUntouched() {
        SensorHistoryStore.recordPairing(serial: a)
        SensorHistoryStore.recordPairing(serial: b)
        // What forget() does: remove the pairing state + samples keys.
        defaults.removeObject(forKey: LibreDirectReader.stateKey)
        let afterForget = SensorHistoryStore.current().serials
        XCTAssertEqual(afterForget, [b, a])
    }

    /// AC13/M3: the persisted record contains only serial strings + schema
    /// fields — no secrets (no PIN/key material keys).
    func testRecordContainsOnlySerialsAndSchemaFields() {
        SensorHistoryStore.recordPairing(serial: a)
        let json = defaults.string(forKey: SensorHistoryStore.defaultsKey) ?? ""
        XCTAssertFalse(json.lowercased().contains("pin"))
        XCTAssertFalse(json.lowercased().contains("key"))
        XCTAssertFalse(json.lowercased().contains("secret"))
        // Only the two schema fields exist.
        let parsed = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        XCTAssertEqual(Set(parsed.keys), ["version", "serials"])
        XCTAssertEqual(parsed["version"] as? Int, 1)
        XCTAssertEqual(parsed["serials"] as? [String], [a])
    }
}
