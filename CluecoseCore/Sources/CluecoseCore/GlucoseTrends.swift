//
//  GlucoseTrends.swift
//  CluecoseCore
//
//  Deterministic, on-device trend math for the analytics surfaces:
//
//    • `hourlyTimeInRange` — time-in-range stacked by hour of the trailing
//      window (the TIR band chart and the hour-of-day heatmap).
//    • `dailyGlucoseStats` — per-UTC-day stats for the trailing N days
//      (the 7-day metric trends, the daily bars, the Balance trend).
//    • `windowGlucoseStats` — the same stats block `GlucoseAnalytics.stats`
//      produces, but with an explicit `nowEpochSeconds` so it is
//      deterministic and golden-testable (the live 24 h stats use `Date()`).
//    • `balanceScore` — a 0–100 composite "glucose balance" index from TIR,
//      CV and storage AUC. An ESTIMATE / index, not a medical score; the UI
//      says so.
//    • `macroSplit` — macro kcal split from daily food totals (4/4/9 kcal/g).
//
//  Cross-platform contract (same idiom as PatternsEngine / MealInsightEngine):
//    • Inputs are (epochSeconds, mgdl) points, NOT Date — no time-zone or
//      clock coupling, and the golden fixtures carry plain numbers.
//    • Day boundaries are UTC calendar days (`floor(epoch/86400)`), matching
//      PatternsEngine. Hour buckets are UTC hours (`floor(epoch/3600)`).
//      The UI may relabel boundaries in the local calendar.
//    • Gaps: an interval between two consecutive samples counts toward
//      covered time and AUC only when 0 < dt <= 15 minutes (the same rule
//      `GlucoseAnalytics.stats` uses — a sensor dropout makes no claim about
//      the missing stretch). The last sample covers up to `min(now, +60 s)`
//      toward the time categories, never toward AUC.
//    • TIR/TAR/TBR category per interval is the LEFT sample's value
//      (consistent with `GlucoseAnalytics.stats`); AUC>140 is the trapezoid
//      of `max(0, v - 140)` in mg/dL·min.
//
//  Internal note: all bucket math below is done in TIMESTAMP space
//  (bucket start = `floor(t / period) * period`), never in bucket-index
//  space, so the clipping loops are trivially correct.
//
//  The NUMERIC outputs below are the parity contract, golden-tested from the
//  shared `trends-*.json` fixtures (the Android `:core` tests run the same
//  files).
//

import Foundation

// MARK: - Inputs / outputs

/// One glucose reading as plain numbers (no Date): the golden-test currency.
public struct GlucosePoint: Equatable, Sendable {
    public var epochSeconds: Double
    public var mgdl: Double

    public init(epochSeconds: Double, mgdl: Double) {
        self.epochSeconds = epochSeconds
        self.mgdl = mgdl
    }
}

/// Time-in-range coverage for one UTC hour of the trailing window.
///
/// `tir/tar/tbr` are fractions of the hour's COVERED time (0…1); they are 0
/// when the hour has no covered time (a gap or a boundary hour outside the
/// data). `coveredSeconds` tells the UI how much of the hour is real.
public struct HourBucket: Equatable, Sendable {
    public var startEpochSeconds: Double = 0
    public var coveredSeconds: Double = 0
    public var tir: Double = 0
    public var tar: Double = 0
    public var tbr: Double = 0
    public var minMgdl: Double?
    public var medianMgdl: Double?
    public var maxMgdl: Double?

    public init() {}
}

/// Per-UTC-day stats for one day of the trailing window. Everything is nil
/// when the day has no data (or no covered time for the time-based fields),
/// so the UI can render gaps honestly.
public struct DailyGlucoseStats: Equatable, Sendable {
    /// Start of the UTC day, in epoch seconds (multiple of 86 400).
    public var dayEpochSeconds: Double = 0
    public var count: Int = 0
    public var mean: Double?
    public var cv: Double?
    /// GMI = 3.31 + 0.0239 × mean, in %.
    public var gmi: Double?
    public var tir: Double?
    public var tar: Double?
    public var tbr: Double?
    /// AUC above 140 mg/dL for the day, in mg/dL·min.
    public var aucAbove140: Double?
    /// The 0–100 Balance index for the day (nil when the day is not
    /// meaningful: < 4 samples or missing time-based numbers).
    public var balance: Int?

    public init() {}
}

/// Macro split of a day's food totals, in kcal and fractions of the total.
public struct MacroSplit: Equatable, Sendable {
    public var proteinKcal: Double?
    public var carbsKcal: Double?
    public var fatKcal: Double?
    /// Sum of the three macro kcal components (nil when none are known).
    public var totalKcal: Double?
    public var proteinFraction: Double?
    public var carbsFraction: Double?
    public var fatFraction: Double?

    public init() {}
}

// MARK: - Per-bucket accumulators (internal, not part of the contract)

private struct HourAcc {
    var inRange = 0.0
    var above = 0.0
    var below = 0.0
    var covered = 0.0
    var values: [Double] = []
}

private struct DayAcc {
    var values: [Double] = []
    var inRange = 0.0
    var above = 0.0
    var below = 0.0
    var covered = 0.0
    var auc = 0.0
}

// MARK: - Engine

public enum GlucoseTrends {

    public static let daySeconds = 86_400.0
    public static let hourSeconds = 3_600.0
    /// Max interval between two consecutive samples that still counts toward
    /// covered time / AUC (15 minutes), matching GlucoseAnalytics.stats.
    public static let maxGapSeconds: Double = 15 * 60
    /// Storage-pressure threshold (mg/dL·min over a full day) — same value
    /// as GlucoseAnalytics.storageAUC24h.
    public static let storageAUC24h: Double = 2000

    /// Bridge for the app layer: plain points from the shared sample type.
    public static func points(from samples: [GlucoseSample]) -> [GlucosePoint] {
        samples.map { GlucosePoint(epochSeconds: $0.date.timeIntervalSince1970, mgdl: $0.mgdl) }
    }

    // MARK: Hourly TIR

    /// Time-in-range fractions per UTC hour over the trailing `windowSeconds`
    /// ending at `nowEpochSeconds`. Returns one bucket per UTC hour the
    /// window touches (including partial boundary hours), oldest first.
    public static func hourlyTimeInRange(_ points: [GlucosePoint],
                                         windowSeconds: Double,
                                         nowEpochSeconds: Double) -> [HourBucket] {
        let cutoff = nowEpochSeconds - windowSeconds
        let firstHourStart = (cutoff / hourSeconds).rounded(.down) * hourSeconds
        let lastHourStart = (nowEpochSeconds / hourSeconds).rounded(.down) * hourSeconds
        let hourCount = Int((lastHourStart - firstHourStart) / hourSeconds) + 1

        var acc = (0..<hourCount).map { _ in HourAcc() }

        let inWindow = points
            .filter { $0.epochSeconds >= cutoff && $0.epochSeconds <= nowEpochSeconds }
            .sorted { $0.epochSeconds < $1.epochSeconds }

        for (i, p) in inWindow.enumerated() {
            let idx = Int(((p.epochSeconds / hourSeconds).rounded(.down) * hourSeconds
                           - firstHourStart) / hourSeconds)
            guard idx >= 0, idx < hourCount else { continue }
            acc[idx].values.append(p.mgdl)
            // End of the interval this sample covers: the next sample's time,
            // or min(now, +60 s) for the last one (GlucoseAnalytics.stats
            // convention).
            let end: Double
            if i == inWindow.count - 1 {
                end = min(nowEpochSeconds, p.epochSeconds + 60)
            } else {
                let dt = inWindow[i + 1].epochSeconds - p.epochSeconds
                guard dt > 0, dt <= maxGapSeconds else { continue }
                end = inWindow[i + 1].epochSeconds
            }
            addInterval(from: p.epochSeconds, to: end, value: p.mgdl,
                        acc: &acc, firstHourStart: firstHourStart)
        }

        return (0..<hourCount).map { i in
            var b = HourBucket()
            b.startEpochSeconds = firstHourStart + Double(i) * hourSeconds
            let a = acc[i]
            b.coveredSeconds = a.covered
            if a.covered > 0 {
                b.tir = a.inRange / a.covered
                b.tar = a.above / a.covered
                b.tbr = a.below / a.covered
            }
            if !a.values.isEmpty {
                b.minMgdl = a.values.min()
                b.maxMgdl = a.values.max()
                b.medianMgdl = median(a.values)
            }
            return b
        }
    }

    /// Clip [from, to] to the hour buckets and add the covered seconds to the
    /// bucket counters, categorised by `value` (left-sample rule). All bounds
    /// are timestamps.
    private static func addInterval(from: Double, to: Double, value: Double,
                                    acc: inout [HourAcc], firstHourStart: Double) {
        var t = from
        guard t < to else { return }
        let v = value
        var steps = 0
        while t < to {
            let hourStart = (t / hourSeconds).rounded(.down) * hourSeconds
            let segEnd = min(to, hourStart + hourSeconds)
            guard segEnd > t else { break }   // defensive: impossible with sane input
            let dt = segEnd - t
            let idx = Int((hourStart - firstHourStart) / hourSeconds)
            if idx >= 0, idx < acc.count {
                acc[idx].covered += dt
                if (70...180).contains(v) { acc[idx].inRange += dt }
                else if v > 180 { acc[idx].above += dt }
                else { acc[idx].below += dt }
            }
            t = segEnd
            steps += 1
            guard steps < 1_000 else { break }  // an interval is <= 15 min: at most 2 hours
        }
    }

    // MARK: Daily stats

    /// Per-UTC-day stats for the trailing `days` UTC days ending at the UTC
    /// day containing `nowEpochSeconds` (same day convention as
    /// PatternsEngine). Oldest day first; every field is nil-aware.
    public static func dailyGlucoseStats(_ points: [GlucosePoint],
                                         days: Int,
                                         nowEpochSeconds: Double) -> [DailyGlucoseStats] {
        let n = max(days, 1)
        let nowDayStart = (nowEpochSeconds / daySeconds).rounded(.down) * daySeconds
        let firstDayStart = nowDayStart - Double(n - 1) * daySeconds

        var acc = (0..<n).map { _ in DayAcc() }

        let sorted = points.sorted { $0.epochSeconds < $1.epochSeconds }
        for (i, p) in sorted.enumerated() {
            let dayStart = (p.epochSeconds / daySeconds).rounded(.down) * daySeconds
            guard dayStart >= firstDayStart, dayStart <= nowDayStart else { continue }
            let idx = Int((dayStart - firstDayStart) / daySeconds)
            guard idx >= 0, idx < n else { continue }
            acc[idx].values.append(p.mgdl)

            guard i < sorted.count - 1 else {
                // Last sample covers min(now, +60 s) toward the time
                // categories but never toward AUC (GlucoseAnalytics.stats
                // only integrates intervals between two real samples). May
                // extend into the next day; clipped below.
                addDayInterval(from: p.epochSeconds, to: min(nowEpochSeconds, p.epochSeconds + 60),
                               v1: p.mgdl, v2: p.mgdl, acc: &acc, firstDayStart: firstDayStart,
                               countAUC: false)
                continue
            }
            let next = sorted[i + 1]
            let dt = next.epochSeconds - p.epochSeconds
            guard dt > 0, dt <= maxGapSeconds else { continue }
            addDayInterval(from: p.epochSeconds, to: next.epochSeconds,
                           v1: p.mgdl, v2: next.mgdl, acc: &acc, firstDayStart: firstDayStart)
        }

        return (0..<n).map { i in
            var s = DailyGlucoseStats()
            s.dayEpochSeconds = firstDayStart + Double(i) * daySeconds
            let a = acc[i]
            s.count = a.values.count
            if !a.values.isEmpty {
                let mean = a.values.reduce(0, +) / Double(a.values.count)
                let variance = a.values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(a.values.count)
                let stdDev = sqrt(variance)
                s.mean = mean
                s.cv = mean > 0 ? stdDev / mean * 100 : 0
                s.gmi = 3.31 + 0.0239 * mean
            }
            if a.covered > 0 {
                s.tir = a.inRange / a.covered
                s.tar = a.above / a.covered
                s.tbr = a.below / a.covered
                s.aucAbove140 = a.auc / 60
            }
            if let tir = s.tir, let cv = s.cv, let auc = s.aucAbove140, s.count >= 4 {
                var stats = GlucoseStats()
                stats.count = s.count
                stats.tir = tir
                stats.cv = cv
                stats.aucAbove140 = auc
                s.balance = balanceScore(stats: stats)
            }
            return s
        }
    }

    /// Clip [from, to] onto the UTC days, adding covered seconds (left-sample
    /// category) and trapezoid AUC above 140 to the days touched. An interval
    /// is at most 15 minutes, so it can touch at most two days. All bounds
    /// are timestamps.
    private static func addDayInterval(from: Double, to: Double, v1: Double, v2: Double,
                                       acc: inout [DayAcc], firstDayStart: Double,
                                       countAUC: Bool = true) {
        var t = from
        guard t < to else { return }
        var vStart = v1
        let fullDt = to - from
        var steps = 0
        while t < to {
            let dayStart = (t / daySeconds).rounded(.down) * daySeconds
            let segEnd = min(to, dayStart + daySeconds)
            guard segEnd > t else { break }
            let dt = segEnd - t
            let idx = Int((dayStart - firstDayStart) / daySeconds)
            // The segment's end value is the original interval linearly
            // interpolated at segEnd (exact when the interval stays in one
            // day; the split value when it crosses midnight).
            let vEnd = v1 + (v2 - v1) * (segEnd - from) / (fullDt == 0 ? 1 : fullDt)
            if idx >= 0, idx < acc.count {
                acc[idx].covered += dt
                // Covered-time category: the LEFT sample of the interval
                // (same convention as GlucoseAnalytics.stats).
                if (70...180).contains(v1) { acc[idx].inRange += dt }
                else if v1 > 180 { acc[idx].above += dt }
                else { acc[idx].below += dt }
                if countAUC {
                    // Trapezoid of (v - 140) over the segment, between the
                    // interpolated values at its two ends.
                    let y1 = max(0, vStart - 140)
                    let y2 = max(0, vEnd - 140)
                    acc[idx].auc += (y1 + y2) / 2 * dt
                }
            }
            vStart = vEnd
            t = segEnd
            steps += 1
            guard steps < 1_000 else { break }
        }
    }

    // MARK: Window stats (deterministic twin of GlucoseAnalytics.stats)

    /// The full stats block for the trailing `windowSeconds` ending at
    /// `nowEpochSeconds`. Same math and conventions as
    /// `GlucoseAnalytics.stats(_:windowSeconds:)` — explicit `now` instead of
    /// `Date()`, points instead of samples.
    public static func windowGlucoseStats(_ points: [GlucosePoint],
                                          windowSeconds: Double,
                                          nowEpochSeconds: Double) -> GlucoseStats {
        let cutoff = nowEpochSeconds - windowSeconds
        let recent = points
            .filter { $0.epochSeconds >= cutoff && $0.epochSeconds <= nowEpochSeconds }
            .sorted { $0.epochSeconds < $1.epochSeconds }
        guard !recent.isEmpty else { return GlucoseStats() }

        let values = recent.map(\.mgdl)
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        let stdDev = sqrt(variance)

        var total = 0.0, inRange = 0.0, above = 0.0, below = 0.0, below2 = 0.0
        var auc = 0.0
        for (i, p) in recent.enumerated() {
            let end: Double
            if i == recent.count - 1 {
                end = min(nowEpochSeconds, p.epochSeconds + 60)
            } else {
                end = recent[i + 1].epochSeconds
            }
            let dt = end - p.epochSeconds
            guard dt > 0, dt <= maxGapSeconds else { continue }
            total += dt
            let v = p.mgdl
            if (70...180).contains(v) { inRange += dt }
            if v > 180 { above += dt }
            if v < 70 { below += dt }
            if v < 54 { below2 += dt }
            if i < recent.count - 1 {
                let v2 = recent[i + 1].mgdl
                let y1 = max(0, v - 140), y2 = max(0, v2 - 140)
                auc += (y1 + y2) / 2 * dt
            }
        }

        var stats = GlucoseStats()
        stats.count = values.count
        stats.mean = mean
        stats.min = values.min() ?? 0
        stats.max = values.max() ?? 0
        stats.stdDev = stdDev
        stats.cv = mean > 0 ? stdDev / mean * 100 : 0
        stats.gmi = 3.31 + 0.0239 * mean
        if total > 0 {
            stats.tir = inRange / total
            stats.tar = above / total
            stats.tbr = below / total
            stats.tbr2 = below2 / total
            stats.aucAbove140 = auc / 60
            stats.aucShare = auc / total / 140
        }
        return stats
    }

    // MARK: Balance score

    /// The 0–100 glucose balance index: a weighted blend of
    ///   • TIR normalized on 40%…90% (weight 0.5),
    ///   • CV normalized on 25%…44% (weight 0.25) — 25% is the CGM target
    ///     the app already references (the 36% "swings are large" threshold
    ///     is where the tip fires; full marks go lower),
    ///   • storage AUC normalized on ≤500…≥2000 mg/dL·min (weight 0.25).
    /// An ESTIMATE, not a medical score. Nil when the stats are not
    /// meaningful (< 4 samples).
    public static func balanceScore(stats: GlucoseStats) -> Int? {
        guard stats.isMeaningful else { return nil }
        let tirNorm = clamp01((stats.tir - 0.40) / 0.50)
        let cvNorm = clamp01((44 - stats.cv) / 19)
        let aucNorm = clamp01((storageAUC24h - stats.aucAbove140) / (storageAUC24h - storageAUC24h / 4))
        return Int((100 * (0.5 * tirNorm + 0.25 * cvNorm + 0.25 * aucNorm)).rounded())
    }

    // MARK: Macro split

    /// Split a day's food totals into macro kcal (4 kcal/g protein, 4 kcal/g
    /// carbs, 9 kcal/g fat) and fractions of the macro-kcal total. Nil-aware:
    /// a missing macro is simply absent from the split.
    public static func macroSplit(totals: FoodTotals) -> MacroSplit {
        var m = MacroSplit()
        if let p = totals.proteinG { m.proteinKcal = p * 4 }
        if let c = totals.carbsG { m.carbsKcal = c * 4 }
        if let f = totals.fatG { m.fatKcal = f * 9 }
        var total = 0.0
        var any = false
        for v in [m.proteinKcal, m.carbsKcal, m.fatKcal] {
            if let v { total += v; any = true }
        }
        if any {
            m.totalKcal = total
            if total > 0 {
                // A missing macro keeps a NIL fraction (it's absent from the
                // split, not a zero share).
                if let p = m.proteinKcal { m.proteinFraction = p / total }
                if let c = m.carbsKcal { m.carbsFraction = c / total }
                if let f = m.fatKcal { m.fatFraction = f / total }
            }
        }
        return m
    }

    // MARK: - Helpers

    static func clamp01(_ x: Double) -> Double {
        min(1, max(0, x))
    }

    static func median(_ values: [Double]) -> Double {
        let v = values.sorted()
        let n = v.count
        if n == 0 { return 0 }
        if n % 2 == 1 { return v[n / 2] }
        return (v[n / 2 - 1] + v[n / 2]) / 2
    }
}
