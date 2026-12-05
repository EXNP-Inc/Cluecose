//
//  CluecoseCoreTests
//
//  Golden tests for GlucoseTrends — the shared trend math behind the
//  analytics surfaces. Runs the SAME `trends-*.json` fixture files the
//  Android `:core` tests run, so Swift and Kotlin stay behaviorally
//  identical (same mechanism as the parse/insight/patterns fixtures).
//
//  Comparison is field-by-field with a small numeric tolerance; a JSON
//  `null` (or absent key) means "expect nil".
//

import XCTest
@testable import CluecoseCore

// MARK: - Fixture loading (same helpers as FoodTests, private per file)

private func fixtureFiles(_ prefix: String) throws -> [URL] {
    guard let base = CluecoseCoreResources.bundle.url(forResource: "tests", withExtension: nil, subdirectory: "food") else {
        throw FixtureError.missing
    }
    let all = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
    let files = all.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "json" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    guard !files.isEmpty else { throw FixtureError.missing }
    return files
}

private enum FixtureError: LocalizedError {
    case missing
    var errorDescription: String? { "food/tests fixture directory not found" }
}

private func loadObject(_ url: URL) throws -> [String: Any] {
    let raw = try String(contentsOf: url, encoding: .utf8)
    guard let d = raw.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
        throw FixtureError.missing
    }
    return obj
}

/// Compare an optional number against a fixture value. A JSON `null` in a
/// fixture decodes to NSNull via JSONSerialization (not Swift nil), so the
/// two are normalized together: "expect null" / absent key both mean nil.
private func assertClose(_ got: Double?, _ want: Any?, _ ctx: String) {
    if want is NSNull {
        XCTAssertNil(got, ctx)
        return
    }
    guard let want else {
        XCTAssertNil(got, ctx)
        return
    }
    guard let w = (want as? NSNumber)?.doubleValue else {
        return XCTFail("\(ctx): expected number, got \(String(describing: want))")
    }
    let g = got ?? 0
    XCTAssertEqual(g, w, accuracy: 1e-6, "\(ctx): got \(g), want \(w)")
}

/// An Int-valued (possibly nil) fixture number: JSON null/absent → nil.
private func assertIntClose(_ got: Int?, _ want: Any?, _ ctx: String) {
    if want is NSNull {
        XCTAssertNil(got, ctx)
        return
    }
    guard let want else {
        XCTAssertNil(got, ctx)
        return
    }
    guard let w = (want as? NSNumber)?.intValue else {
        return XCTFail("\(ctx): expected int, got \(String(describing: want))")
    }
    XCTAssertEqual(got, w, ctx)
}

private func samples(from obj: [String: Any], _ name: String) throws -> [GlucosePoint] {
    let arr = try XCTUnwrap(obj["samples"] as? [[String: Any]], "\(name): missing samples")
    return arr.map { s in
        GlucosePoint(epochSeconds: (s["epochSeconds"] as? Double) ?? 0,
                     mgdl: (s["mgdl"] as? Double) ?? 0)
    }
}

// MARK: - Hourly TIR (golden)

final class GlucoseTrendsHourlyTests: XCTestCase {

    func testHourlyGoldenFixtures() throws {
        for url in try fixtureFiles("trends-hourly-") {
            let obj = try loadObject(url)
            let name = (obj["name"] as? String) ?? url.lastPathComponent
            let now = try XCTUnwrap(num(obj["nowEpochSeconds"]), "\(name): missing nowEpochSeconds")
            let window = try XCTUnwrap(num(obj["windowSeconds"]), "\(name): missing windowSeconds")
            let points = try samples(from: obj, name)
            let expect = try XCTUnwrap(obj["expect"] as? [String: Any], "\(name): missing expect")

            let got = GlucoseTrends.hourlyTimeInRange(points, windowSeconds: window, nowEpochSeconds: now)
            let ctx = "\(name):"
            XCTAssertEqual(got.count, (expect["bucketCount"] as? NSNumber)?.intValue ?? 0, ctx + " bucketCount")

            let wantBuckets = (expect["buckets"] as? [[String: Any]]) ?? []
            XCTAssertEqual(got.count, wantBuckets.count, ctx + " bucket array size")
            for (i, w) in wantBuckets.enumerated() {
                let b = got[i]
                let c = "\(ctx) bucket[\(i)]:"
                assertClose(b.startEpochSeconds, w["startEpochSeconds"], c + " startEpochSeconds")
                assertClose(b.coveredSeconds, w["coveredSeconds"], c + " coveredSeconds")
                assertClose(b.tir, w["tir"], c + " tir")
                assertClose(b.tar, w["tar"], c + " tar")
                assertClose(b.tbr, w["tbr"], c + " tbr")
                assertClose(b.minMgdl, w["minMgdl"], c + " minMgdl")
                assertClose(b.medianMgdl, w["medianMgdl"], c + " medianMgdl")
                assertClose(b.maxMgdl, w["maxMgdl"], c + " maxMgdl")
            }
        }
    }

    private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
}

// MARK: - Daily stats (golden)

final class GlucoseTrendsDailyTests: XCTestCase {

    func testDailyGoldenFixtures() throws {
        for url in try fixtureFiles("trends-daily-") {
            let obj = try loadObject(url)
            let name = (obj["name"] as? String) ?? url.lastPathComponent
            let now = try XCTUnwrap(num(obj["nowEpochSeconds"]), "\(name): missing nowEpochSeconds")
            let days = (obj["days"] as? NSNumber)?.intValue ?? 7
            let points = try samples(from: obj, name)
            let expect = try XCTUnwrap(obj["expect"] as? [String: Any], "\(name): missing expect")

            let got = GlucoseTrends.dailyGlucoseStats(points, days: days, nowEpochSeconds: now)
            let ctx = "\(name):"
            XCTAssertEqual(got.count, (expect["dayCount"] as? NSNumber)?.intValue ?? 0, ctx + " dayCount")

            let wantDays = (expect["days"] as? [[String: Any]]) ?? []
            XCTAssertEqual(got.count, wantDays.count, ctx + " day array size")
            for (i, w) in wantDays.enumerated() {
                let d = got[i]
                let c = "\(ctx) day[\(i)]:"
                assertClose(d.dayEpochSeconds, w["dayEpochSeconds"], c + " dayEpochSeconds")
                XCTAssertEqual(d.count, (w["count"] as? NSNumber)?.intValue ?? 0, c + " count")
                assertClose(d.mean, w["mean"], c + " mean")
                assertClose(d.cv, w["cv"], c + " cv")
                assertClose(d.gmi, w["gmi"], c + " gmi")
                assertClose(d.tir, w["tir"], c + " tir")
                assertClose(d.tar, w["tar"], c + " tar")
                assertClose(d.tbr, w["tbr"], c + " tbr")
                assertClose(d.aucAbove140, w["aucAbove140"], c + " aucAbove140")
                assertIntClose(d.balance, w["balance"], c + " balance")
            }
        }
    }

    private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
}

// MARK: - Window stats (golden)

final class GlucoseTrendsWindowTests: XCTestCase {

    func testWindowGoldenFixtures() throws {
        for url in try fixtureFiles("trends-window-") {
            let obj = try loadObject(url)
            let name = (obj["name"] as? String) ?? url.lastPathComponent
            let now = try XCTUnwrap(num(obj["nowEpochSeconds"]), "\(name): missing nowEpochSeconds")
            let win = try XCTUnwrap(num(obj["windowSeconds"]), "\(name): missing windowSeconds")
            let points = try samples(from: obj, name)
            let expect = try XCTUnwrap(obj["expect"] as? [String: Any], "\(name): missing expect")

            let got = GlucoseTrends.windowGlucoseStats(points, windowSeconds: win, nowEpochSeconds: now)
            let ctx = "\(name):"
            XCTAssertEqual(got.count, (expect["count"] as? NSNumber)?.intValue ?? 0, ctx + " count")
            if (expect["count"] as? NSNumber)?.intValue == 0 { continue }
            assertClose(got.mean, expect["mean"], ctx + " mean")
            assertClose(got.min, expect["min"], ctx + " min")
            assertClose(got.max, expect["max"], ctx + " max")
            assertClose(got.stdDev, expect["stdDev"], ctx + " stdDev")
            assertClose(got.cv, expect["cv"], ctx + " cv")
            assertClose(got.gmi, expect["gmi"], ctx + " gmi")
            assertClose(got.tir, expect["tir"], ctx + " tir")
            assertClose(got.tar, expect["tar"], ctx + " tar")
            assertClose(got.tbr, expect["tbr"], ctx + " tbr")
            assertClose(got.tbr2, expect["tbr2"], ctx + " tbr2")
            assertClose(got.aucAbove140, expect["aucAbove140"], ctx + " aucAbove140")
            assertClose(got.aucShare, expect["aucShare"], ctx + " aucShare")
        }
    }

    private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
}

// MARK: - Balance score (golden)

final class GlucoseTrendsBalanceTests: XCTestCase {

    func testBalanceGoldenFixtures() throws {
        for url in try fixtureFiles("trends-balance") {
            let obj = try loadObject(url)
            let name = (obj["name"] as? String) ?? url.lastPathComponent
            let cases = try XCTUnwrap(obj["cases"] as? [[String: Any]], "\(name): missing cases")
            for c in cases {
                let cn = (c["name"] as? String) ?? "?"
                let statsRaw = try XCTUnwrap(c["stats"] as? [String: Any], "\(name)/\(cn): missing stats")
                let expect = try XCTUnwrap(c["expect"] as? [String: Any], "\(name)/\(cn): missing expect")

                var stats = GlucoseStats()
                stats.count = (statsRaw["count"] as? NSNumber)?.intValue ?? 0
                stats.tir = (statsRaw["tir"] as? NSNumber)?.doubleValue ?? 0
                stats.cv = (statsRaw["cv"] as? NSNumber)?.doubleValue ?? 0
                stats.aucAbove140 = (statsRaw["aucAbove140"] as? NSNumber)?.doubleValue ?? 0

                assertIntClose(GlucoseTrends.balanceScore(stats: stats), expect["balance"],
                               "\(name)/\(cn): balance")
            }
        }
    }
}

// MARK: - Macro split (golden)

final class GlucoseTrendsMacroTests: XCTestCase {

    func testMacroGoldenFixtures() throws {
        for url in try fixtureFiles("trends-macro") {
            let obj = try loadObject(url)
            let name = (obj["name"] as? String) ?? url.lastPathComponent
            let cases = try XCTUnwrap(obj["cases"] as? [[String: Any]], "\(name): missing cases")
            for c in cases {
                let cn = (c["name"] as? String) ?? "?"
                let totalsRaw = try XCTUnwrap(c["totals"] as? [String: Any], "\(name)/\(cn): missing totals")
                let expect = try XCTUnwrap(c["expect"] as? [String: Any], "\(name)/\(cn): missing expect")

                var totals = FoodTotals()
                totals.proteinG = optNum(totalsRaw["proteinG"])
                totals.carbsG = optNum(totalsRaw["carbsG"])
                totals.fatG = optNum(totalsRaw["fatG"])

                let m = GlucoseTrends.macroSplit(totals: totals)
                let ctx = "\(name)/\(cn):"
                assertClose(m.proteinKcal, expect["proteinKcal"], ctx + " proteinKcal")
                assertClose(m.carbsKcal, expect["carbsKcal"], ctx + " carbsKcal")
                assertClose(m.fatKcal, expect["fatKcal"], ctx + " fatKcal")
                assertClose(m.totalKcal, expect["totalKcal"], ctx + " totalKcal")
                assertClose(m.proteinFraction, expect["proteinFraction"], ctx + " proteinFraction")
                assertClose(m.carbsFraction, expect["carbsFraction"], ctx + " carbsFraction")
                assertClose(m.fatFraction, expect["fatFraction"], ctx + " fatFraction")
            }
        }
    }

    private func optNum(_ v: Any?) -> Double? { v is NSNull ? nil : (v as? NSNumber)?.doubleValue }
}

// MARK: - Invariants (not fixture-driven)

final class GlucoseTrendsInvariantTests: XCTestCase {

    /// windowGlucoseStats must agree with the production
    /// GlucoseAnalytics.stats for the same data window: build samples with
    /// dates relative to Date(), run both, compare the key fields.
    func testWindowMatchesGlucoseAnalyticsStats() {
        let now = Date()
        // 10-minute samples over 5 h 50 min, all strictly inside the 6 h
        // window, the last one 10 min before `now` (so the two `now`
        // values — Date() inside stats() and the one passed here — agree on
        // which intervals count).
        let values: [Double] = (0..<35).map { i -> Double in
            let bonus: Double = i % 7 == 0 ? 30 : 0
            return 130 + 40 * sin(Double(i) / 4) + bonus
        }
        let samples: [GlucoseSample] = values.enumerated().map { i, v in
            GlucoseSample(date: now.addingTimeInterval(-Double(35 - i) * 600), mgdl: v)
        }
        let pts = samples.map { GlucosePoint(epochSeconds: $0.date.timeIntervalSince1970, mgdl: $0.mgdl) }

        let ref = GlucoseAnalytics.stats(samples, windowSeconds: 6 * 3600)
        let got = GlucoseTrends.windowGlucoseStats(pts, windowSeconds: 6 * 3600,
                                                   nowEpochSeconds: now.timeIntervalSince1970)
        XCTAssertEqual(ref.count, got.count)
        XCTAssertEqual(ref.mean, got.mean, accuracy: 1e-9)
        XCTAssertEqual(ref.stdDev, got.stdDev, accuracy: 1e-9)
        XCTAssertEqual(ref.tir, got.tir, accuracy: 1e-9)
        XCTAssertEqual(ref.tar, got.tar, accuracy: 1e-9)
        XCTAssertEqual(ref.tbr, got.tbr, accuracy: 1e-9)
        XCTAssertEqual(ref.tbr2, got.tbr2, accuracy: 1e-9)
        XCTAssertEqual(ref.aucAbove140, got.aucAbove140, accuracy: 1e-9)
        XCTAssertEqual(ref.aucShare, got.aucShare, accuracy: 1e-9)
    }

    /// dailyGlucoseStats over 1 day must equal the 24h window stats when the
    /// window is the current UTC day (same data, same conventions).
    func testOneDayDailyMatchesWindow() throws {
        // now at UTC 12:00, day = 1704844800; window [1704844800, 1704888000]
        let now = 1704888000.0
        let points: [GlucosePoint] = (0..<73).map { i -> GlucosePoint in
            GlucosePoint(epochSeconds: 1704844800 + Double(i) * 600,
                         mgdl: 140 + 50 * sin(Double(i) / 6))
        }
        let day = GlucoseTrends.dailyGlucoseStats(points, days: 1, nowEpochSeconds: now).first!
        let win = GlucoseTrends.windowGlucoseStats(points, windowSeconds: 3600 * 12, nowEpochSeconds: now)
        XCTAssertEqual(day.count, win.count)
        XCTAssertEqual(try XCTUnwrap(day.mean), win.mean, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(day.cv), win.cv, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(day.tir), win.tir, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(day.tar), win.tar, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(day.tbr), win.tbr, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(day.aucAbove140), win.aucAbove140, accuracy: 1e-9)
    }

    func testHourlyCoveredNeverExceedsHour() {
        let now = 1704888000.0
        let points: [GlucosePoint] = (0..<200).map {
            GlucosePoint(epochSeconds: now - 12 * 3600 + Double($0) * 300, mgdl: 120)
        }
        for b in GlucoseTrends.hourlyTimeInRange(points, windowSeconds: 12 * 3600, nowEpochSeconds: now) {
            XCTAssertLessThanOrEqual(b.coveredSeconds, 3600 + 1e-9)
            XCTAssertGreaterThanOrEqual(b.coveredSeconds, 0)
        }
    }
}

// MARK: - Arrow regression (the sign-flip bug)

/// Regression: `computeTrend` regresses value against TIME (oldest → newest),
/// not age. A rising glucose series must yield a RISE arrow (and a falling
/// series a FALL arrow) — the pre-fix age-based slope inverted every arrow.
/// Samples arrive oldest → newest (the app's storage order).
final class GlucoseTrendArrowTests: XCTestCase {

    /// 8 samples, 5 min apart, oldest → newest, rising 100 → 135 mg/dL
    /// (slope ≈ +1.0 mg/dL/min → rise band, between ±0.4 and ±1.2).
    private func risingSamples() -> [GlucoseSample] {
        let now = Date()
        return (0..<8).map { i in
            GlucoseSample(date: now.addingTimeInterval(Double(i - 7) * 300),
                          mgdl: 100 + Double(i) * 5)
        }
    }

    /// Mirror of [risingSamples] but falling (slope ≈ −1.0 mg/dL/min).
    private func fallingSamples() -> [GlucoseSample] {
        let now = Date()
        return (0..<8).map { i in
            GlucoseSample(date: now.addingTimeInterval(Double(i - 7) * 300),
                          mgdl: 200 - Double(i) * 5)
        }
    }

    func testRisingSeriesIsRiseNotFall() {
        XCTAssertEqual(GlucoseAnalytics.computeTrend(from: risingSamples()), .rise)
    }

    func testFallingSeriesIsFallNotRise() {
        XCTAssertEqual(GlucoseAnalytics.computeTrend(from: fallingSamples()), .fall)
    }

    /// A steep rise (>1.2 mg/dL/min) classifies as sharpRise, not rise.
    func testSteepRiseIsSharpRise() {
        let now = Date()
        let steep = (0..<8).map { i in
            GlucoseSample(date: now.addingTimeInterval(Double(i - 7) * 300),
                          mgdl: 100 + Double(i) * 8)   // ≈ +1.6 mg/dL/min
        }
        XCTAssertEqual(GlucoseAnalytics.computeTrend(from: steep), .sharpRise)
    }

    func testFlatSeriesIsFlat() {
        let now = Date()
        let flat = (0..<8).reversed().map { i in
            GlucoseSample(date: now.addingTimeInterval(Double(i) * -300), mgdl: 120)
        }
        XCTAssertEqual(GlucoseAnalytics.computeTrend(from: flat), .flat)
    }

    func testTooFewSamplesIsUnknown() {
        let now = Date()
        let two = [GlucoseSample(date: now, mgdl: 100),
                   GlucoseSample(date: now.addingTimeInterval(-300), mgdl: 120)]
        XCTAssertEqual(GlucoseAnalytics.computeTrend(from: two), .unknown)
        XCTAssertEqual(GlucoseAnalytics.computeTrend(from: []), .unknown)
    }
}
