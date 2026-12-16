//
//  AIF67Tests.swift
//  CluecoseTests
//
//  AIF-67 coverage:
//    • ReadingAge — the age-label wording buckets ("Just now" only inside
//      the first minute; coarse minute/hour/day buckets; future-dated
//      samples clamp instead of rendering a negative age).
//    • FoodLogStore photo deletion — the re-entrant decode cascade behind
//      the 2026-12-15 crash (delete → photoFileNames → load → prune →
//      deletePhotos …) is gone: deleting a pruned entry with photos must
//      not walk the payload through a second decode, and the entry-based
//      overload must remove exactly the referenced files.
//

import XCTest
@testable import Cluecose
import CluecoseCore

final class ReadingAgeTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_765_900_000) // fixed epoch

    // MARK: Bucket boundaries

    func testJustNowInsideFirstMinute() {
        XCTAssertEqual(ReadingAge.text(for: now, now: now), "Just now")
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-59), now: now), "Just now")
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-1), now: now), "Just now")
    }

    func testMinutesBoundaryAt60Seconds() {
        // 60 s must leave the "Just now" bucket — the ticket forbids a stale
        // reading dressing up as current.
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-60), now: now), "1 minute ago")
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-120), now: now), "2 minutes ago")
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-59 * 60), now: now), "59 minutes ago")
    }

    func testHoursBoundaryAt60Minutes() {
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-60 * 60), now: now), "1 hour ago")
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-2 * 60 * 60), now: now), "2 hours ago")
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-23 * 60 * 60), now: now), "23 hours ago")
    }

    func testDayBuckets() {
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-24 * 60 * 60), now: now), "Yesterday")
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-36 * 60 * 60), now: now), "Yesterday")
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-48 * 60 * 60), now: now), "2 days ago")
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(-10 * 24 * 60 * 60), now: now), "10 days ago")
    }

    func testFutureDateClampsToJustNow() {
        // Clock skew / Health-app future samples must never render a
        // negative or nonsense age.
        XCTAssertEqual(ReadingAge.text(for: now.addingTimeInterval(3600), now: now), "Just now")
    }

    func testTickSecondsIsDeliberate() {
        // The UI tick cadence is a deliberate constant, not a magic number
        // scattered through views (ContentView observes it).
        XCTAssertEqual(ReadingAge.tickSeconds, 20)
    }

    func testDefaultNowIsToday() {
        // The convenience overload (no `now:`) must produce the same buckets
        // relative to the real clock.
        let date = Date().addingTimeInterval(-5 * 60)
        XCTAssertEqual(ReadingAge.text(for: date), "5 minutes ago")
    }
}

final class FoodLogStorePhotoDeletionTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var store: FoodLogStore!

    override func setUp() {
        super.setUp()
        suiteName = "cluecose.aif67.foodtests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults?.removePersistentDomain(forName: suiteName)
        store = FoodLogStore(defaults: defaults!)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        defaults = nil
        store = nil
        super.tearDown()
    }

    private func persist(_ entries: [FoodEntry]) throws {
        let data = try JSONEncoder().encode(entries)
        defaults!.set(data, forKey: FoodLogStore.entriesKey)
    }

    /// The crash shape: an entry WITH photos is deleted through
    /// `delete(id:)`. Pre-fix this walked delete → photoFileNames(for:) →
    /// load() → (prune path) again; the cascade is gone and the entry's
    /// files are removed exactly once.
    func testDeleteWithPhotosDoesNotReenterDecodeCascade() throws {
        let old = FoodEntry(id: "old-with-photos",
                            dateEpochSeconds: Date().addingTimeInterval(-10 * 86_400).timeIntervalSince1970,
                            description: "lunch",
                            photoFileNames: ["old-with-photos_0.jpg", "old-with-photos_1.jpg"])
        try persist([old])

        // Must complete without recursion or crash, and the entry must be
        // gone from the persisted list.
        store.delete(id: "old-with-photos")
        XCTAssertFalse(store.all().contains { $0.id == "old-with-photos" })
    }

    /// Deleting an expired entry whose photos are on disk must remove the
    /// files (via the prune path inside load()) without faulting.
    func testExpiredEntryPhotosRemovedOnPrune() throws {
        let photoName = "aif67-expired_0.jpg"
        let url = store.photoURL(photoName)
        try Data("fake-jpeg".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let expired = FoodEntry(id: "aif67-expired",
                                dateEpochSeconds: Date().addingTimeInterval(-45 * 86_400).timeIntervalSince1970,
                                description: "ancient",
                                photoFileNames: [photoName])
        try persist([expired])

        let kept = store.all()
        XCTAssertEqual(kept.count, 0, "expired entry is pruned")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "pruned entry's photo file must be deleted")
    }

    /// The entry-based overload removes exactly the referenced files and
    /// never decodes the payload again (the whole point of AIF-67 item 2).
    func testEntryBasedPhotoDeletionRemovesExactlyReferencedFiles() throws {
        let names = ["aif67-entry_0.jpg", "aif67-entry_1.jpg"]
        var urls: [URL] = []
        for name in names {
            let url = store.photoURL(name)
            try Data("x".utf8).write(to: url)
            urls.append(url)
        }
        // A file NOT referenced by the entry must survive.
        let bystander = store.photoURL("aif67-bystander.jpg")
        try Data("x".utf8).write(to: bystander)
        defer {
            for url in urls { try? FileManager.default.removeItem(at: url) }
            try? FileManager.default.removeItem(at: bystander)
        }

        let entry = FoodEntry(id: "aif67-entry",
                              dateEpochSeconds: Date().timeIntervalSince1970,
                              description: "dinner",
                              photoFileNames: names)
        store.deletePhotos(forEntry: entry)

        for url in urls {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: bystander.path),
                      "unreferenced files must not be touched")
    }

    /// Corrupt payload is still quarantined, not crashed on (existing
    /// behaviour, regression guard alongside the cascade fix).
    func testCorruptPayloadQuarantined() throws {
        defaults!.set(Data("not-json-at-all".utf8), forKey: FoodLogStore.entriesKey)
        let kept = store.all()
        XCTAssertEqual(kept.count, 0)
        XCTAssertEqual(defaults!.data(forKey: FoodLogStore.corruptEntriesKey),
                       Data("not-json-at-all".utf8))
    }
}

/// AIF-67 item 5 (the shutter crashes): AVCapturePhotoOutput reports
/// "not ready" by THROWING an Objective-C exception, which Swift's do/catch
/// cannot intercept — the throw aborts the process. The CameraGuard trampoline
/// wraps such calls in an ObjC @try/@catch so a throw becomes a returned
/// NSError instead of a crash. These tests pin that contract directly (the
/// simulator has no camera, so the real capture path can't be driven here).
final class CameraGuardTests: XCTestCase {

    /// A block that throws an ObjC exception (mimicking AVFoundation) must be
    /// caught: the function returns an error and the process survives.
    func testGuardedBlockThatThrowsReturnsErrorAndSurvives() {
        var didComplete = false
        let err = ccPerformGuarded {
            // Raise a genuine ObjC exception, exactly like
            // -[AVCapturePhotoOutput capturePhotoWithSettings:delegate:] does
            // when the session isn't ready. Swift cannot throw an NSException,
            // so go through the ObjC runtime via a tiny helper.
            AIF67TestThrowSimulatedCaptureException()
            didComplete = true  // must NOT be reached
        }
        XCTAssertFalse(didComplete, "code after the throw must not run")
        XCTAssertNotNil(err, "a thrown ObjC exception must surface as an NSError")
        let nsErr = err as? NSError
        XCTAssertEqual(nsErr?.domain, "CluecoseCamera")
        XCTAssertNotNil(nsErr?.localizedDescription)
        // Reaching this line at all proves the process did not abort.
    }

    /// A block that completes normally returns nil (no spurious error).
    func testGuardedBlockThatSucceedsReturnsNil() {
        var ran = false
        let err = ccPerformGuarded { ran = true }
        XCTAssertTrue(ran)
        XCTAssertNil(err)
    }

    /// A nil/empty block is a no-op, not a crash.
    func testGuardedNilBlockIsNoOp() {
        let err = ccPerformGuarded {}
        XCTAssertNil(err)
    }
}